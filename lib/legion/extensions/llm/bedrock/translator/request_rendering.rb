# frozen_string_literal: true

module Legion
  module Extensions
    module Llm
      module Bedrock
        class Translator
          # Converse API and invoke_model request rendering helpers.
          module RequestRendering
            private

            def render_converse(canonical)
              mid = model_from_request(canonical)
              payload = {
                model_id: inference_profile_id(mid),
                messages: render_converse_messages(canonical.messages),
                inference_config: build_inference_config(canonical)
              }
              sys = system_text(canonical)
              payload[:system] = [{ text: sys }] if sys
              tool_cfg = build_converse_tool_config(canonical)
              payload[:tool_config] = tool_cfg if tool_cfg
              additional = build_additional_fields(canonical)
              payload[:additional_model_request_fields] = additional if additional
              params = canonical.params
              if params
                payload[:stop_sequences] = params.stop_sequences if params.stop_sequences
                payload[:seed] = params.seed if params.seed
              end
              payload[:stream] = true if canonical.stream
              Legion::Extensions::Llm::Bedrock::PromptCaching.apply(
                payload: payload.compact, model: mid, target: :converse,
                enabled: cache_policy.cache_enabled?, exclude_messages: cache_policy.cache_control_prefix_tokens
              )
            end

            def inference_profile_id(model_id)
              return model_id if model_id.nil? || model_id.start_with?('arn:')

              canonical = model_id.sub(/\A(?:us|eu|ap)\./, '')
              return canonical unless MODEL_PREFIXED_FAMILIES.any? { |p| canonical.start_with?(p) }

              "#{normalize_geo_prefix(@geo_prefix)}.#{canonical}"
            end

            def build_inference_config(canonical)
              return {} unless canonical.params

              cfg = {
                # B18: the single max_tokens owner (params member, then the
                # shared dialect decision) — no model-object fork.
                max_tokens: RenderDefaults.max_tokens(canonical.params, target: :converse),
                temperature: canonical.params.temperature
              }
              cfg[:top_p] = canonical.params.top_p if canonical.params.top_p
              if canonical.params.top_k &&
                 ThinkingModes.anthropic_model?(model_from_request(canonical))
                cfg[:top_k] =
                  canonical.params.top_k
              end
              cfg.compact
            end

            # B2: one shared thinking wire builder (ThinkingModes) — the
            # local budget fabrication (1024) is deleted. Budget is reconciled
            # against effective max_tokens so budget_tokens < max_tokens holds.
            #
            # Adaptive models emit thinking + output_config + beta header
            # into additionalModelRequestFields.
            def build_additional_fields(canonical)
              mid = model_from_request(canonical)
              adaptive = ThinkingModes.adaptive_wire(thinking: canonical.thinking, model_id: mid)
              if adaptive
                result = { thinking: adaptive[:thinking], anthropic_beta: [adaptive[:beta_header]] }
                result[:output_config] = adaptive[:output_config] if adaptive[:output_config]
                return result
              end

              wire = ThinkingModes.thinking_wire(
                thinking: canonical.thinking, model_id: mid, params: canonical.params,
                effective_max_tokens: RenderDefaults.max_tokens(canonical.params, target: :converse)
              )
              wire ? { thinking: wire } : nil
            end

            def normalize_geo_prefix(value)
              candidate = value.to_s.downcase
              %w[us eu ap].include?(candidate) ? candidate : 'us'
            end

            def build_converse_tool_config(canonical)
              return nil unless canonical.tools && !canonical.tools.empty?

              tools = canonical.tools.values.flat_map do |tool|
                blocks = [{ tool_spec: { name: tool.name, description: tool.description.to_s,
                                         input_schema: { json: tool.parameters } } }]
                control = tool.metadata[:cache_control] || tool.metadata['cache_control']
                Legion::Extensions::Llm::Bedrock::PromptCaching.project_control(
                  blocks: blocks, control: control, target: :converse
                )
              end

              result = { tools: tools }
              choice = canonical.tool_choice
              result[:tool_choice] = converse_tool_choice(choice) if choice
              result.compact
            end

            def converse_tool_choice(choice)
              return { auto: {} } if choice.nil? || choice == :auto

              case choice
              when :required, 'required' then { any: {} }
              else { tool: { name: choice.to_s } }
              end
            end

            def render_invoke_model(canonical)
              body = {
                max_tokens: RenderDefaults.max_tokens(canonical.params, target: :invoke_model),
                messages: render_invoke_messages(canonical.messages),
                anthropic_version: 'bedrock-2023-05-31'
              }
              sys = render_invoke_system(canonical)
              body[:system] = sys if sys
              temp = canonical.params&.temperature
              body[:temperature] = temp if temp
              tool_data = build_invoke_tools(canonical)
              body[:tools]       = tool_data[:tools]       if tool_data && tool_data[:tools]
              body[:tool_choice] = tool_data[:tool_choice] if tool_data && tool_data[:tool_choice]
              apply_invoke_thinking!(body, canonical)
              body[:stream] = true if canonical.stream
              Legion::Extensions::Llm::Bedrock::PromptCaching.apply(
                payload: body.compact, model: model_from_request(canonical), target: :invoke_model,
                enabled: cache_policy.cache_enabled?, exclude_messages: cache_policy.cache_control_prefix_tokens
              )
            end

            # B2: one shared thinking wire builder (ThinkingModes) — the
            # local budget fabrication (1024) is deleted. Budget is reconciled
            # against effective max_tokens so budget_tokens < max_tokens holds.
            #
            # Adaptive models emit thinking + output_config + beta header as
            # top-level fields in the invoke_model body.
            def apply_invoke_thinking!(body, canonical)
              mid = model_from_request(canonical)
              adaptive = ThinkingModes.adaptive_wire(thinking: canonical.thinking, model_id: mid)
              if adaptive
                body[:thinking] = adaptive[:thinking]
                body[:output_config] = adaptive[:output_config] if adaptive[:output_config]
                body[:anthropic_beta] = Array(body[:anthropic_beta]) | [adaptive[:beta_header]]
              else
                thinking_cfg = ThinkingModes.thinking_wire(
                  thinking: canonical.thinking, model_id: mid, params: canonical.params,
                  effective_max_tokens: RenderDefaults.max_tokens(canonical.params, target: :invoke_model)
                )
                body[:thinking] = thinking_cfg if thinking_cfg
              end
            end

            def render_invoke_system(canonical)
              sys = system_text(canonical)
              return nil unless sys

              [{ type: 'text', text: sys }]
            end

            # B5: the system MEMBER is the single system source and its
            # canonical shape is String | nil — any other shape (an Array of
            # blocks is the legacy bridge spelling) is poison: request
            # construction folds it into a single String, the translator does
            # not re-source or tolerate it.
            def system_text(canonical)
              sys = canonical.system
              return nil if sys.nil?

              raise ArgumentError, 'bedrock.render_request: the system member must be a String' \
                unless sys.is_a?(::String)

              sys.strip.empty? ? nil : sys
            end

            def build_invoke_tools(canonical)
              return nil unless canonical.tools && !canonical.tools.empty?

              tools = canonical.tools.values.map do |tool|
                wire = { name: tool.name, description: (tool.description || '').to_s,
                         input_schema: tool.parameters }
                control = tool.metadata[:cache_control] || tool.metadata['cache_control']
                Legion::Extensions::Llm::Bedrock::PromptCaching.project_block_control(
                  block: wire, control: control, target: :invoke_model
                )
              end
              result = { tools: tools }
              choice = canonical.tool_choice
              result[:tool_choice] = invoke_tool_choice(choice) if choice
              result
            end

            def invoke_tool_choice(choice)
              return { type: 'auto' } if choice.nil? || choice == :auto

              case choice
              when :required, 'required' then { type: 'any' }
              else { type: 'tool', name: choice.to_s }
              end
            end
          end
        end
      end
    end
  end
end
