# frozen_string_literal: true

require 'legion/json'

module Legion
  module Extensions
    module Llm
      module Bedrock
        # Shared by the SDK provider and standalone translator. Explicit controls
        # own placement; enabling automatic caching never moves or augments them.
        module PromptCaching
          MAX_CHECKPOINTS = 4
          # Exact AWS model IDs, not family guesses. Regional inference prefixes
          # do not change a model's cache contract; opaque profile ARNs do.
          # https://docs.aws.amazon.com/bedrock/latest/userguide/prompt-caching.html
          MINIMUM_TOKENS = {
            'anthropic.claude-sonnet-4-20250514-v1:0' => 1024,
            'anthropic.claude-sonnet-4-6' => 1024,
            'anthropic.claude-opus-4-5-20251101-v1:0' => 4096,
            'anthropic.claude-opus-4-6-v1' => 4096,
            'anthropic.claude-opus-4-7' => 4096,
            'anthropic.claude-opus-4-8' => 1024,
            'anthropic.claude-haiku-4-5-20251001-v1:0' => 4096,
            'anthropic.claude-sonnet-5' => 1024,
            'anthropic.claude-opus-5' => 512,
            'anthropic.claude-fable-5' => 512,
            'anthropic.claude-mythos-5' => 512,
            'anthropic.claude-fable-5-1' => 512,
            'anthropic.claude-mythos-5-1' => 512,
            'anthropic.claude-fable-5-2' => 512,
            'anthropic.claude-mythos-5-2' => 512,
            'anthropic.claude-haiku-5-5' => 512,
            'anthropic.claude-sonnet-5-5' => 512,
            'anthropic.claude-opus-5-5' => 512
          }.freeze

          module_function

          def project_block_control(block:, control:, target:, **)
            if target == :converse
              return [] unless block

              blocks = [block]
              blocks << { cache_point: normalize_control(control: control) } if control
              blocks
            elsif block && control
              block.merge(cache_control: control.dup)
            else
              block
            end
          end

          def normalize_control(control:)
            point = control.transform_keys(&:to_sym)
            point[:type] = 'default' if point[:type].to_s == 'ephemeral'
            point
          end

          def project_control(blocks:, control:, target:, **)
            return blocks if blocks.empty? || control.nil?

            if target == :converse
              return blocks if blocks.last.key?(:cache_point)

              blocks << { cache_point: normalize_control(control: control) }
            elsif !blocks.last.key?(:cache_control)
              blocks.last[:cache_control] = control.dup
            end
            blocks
          end

          def apply(payload:, model:, target:, enabled:, exclude_messages:, **)
            tools = target == :converse ? payload.dig(:tool_config, :tools) : payload[:tools]
            system = payload[:system]
            messages = payload.fetch(:messages)
            groups = [tools, system, *messages.map { |message| message.fetch(:content) }].compact
            explicit = groups.sum { |blocks| checkpoint_count(value: blocks) }
            raise ArgumentError, 'Bedrock supports at most four prompt cache checkpoints' if explicit > MAX_CHECKPOINTS
            return payload if explicit.positive? || !enabled

            minimum = MINIMUM_TOKENS[model.to_s.sub(/\A(?:us|eu|ap|apac|global)\./, '')]
            return payload unless minimum

            # AWS evaluates cumulative tools -> system -> messages prefixes.
            # This local estimate avoids an extra paid/network CountTokens call.
            # Media bytes are deliberately excluded. AWS remains authoritative
            # and simply does not cache a prefix below its actual token minimum.
            characters = 0
            [tools, system].compact.each do |blocks|
              characters += prompt_characters(value: blocks)
              if characters / 4 >= minimum
                project_control(blocks: blocks, control: { type: 'ephemeral' },
                                target: target)
              end
            end
            prefix_count = [messages.size - [exclude_messages, 1].max, 0].max
            prefix = messages.first(prefix_count)
            characters += prefix.sum { |message| prompt_characters(value: message[:content]) }
            stable = prefix.reverse_each.find { |message| !message[:content].empty? }
            if stable && characters / 4 >= minimum
              project_control(blocks: stable[:content], control: { type: 'ephemeral' }, target: target)
            end
            payload
          end

          def checkpoint_count(value:)
            case value
            when Array
              value.sum { |entry| checkpoint_count(value: entry) }
            when Hash
              return 1 if value.key?(:cache_control) || value.key?(:cache_point)
              return checkpoint_count(value: value[:content]) if value.key?(:content)

              0
            else
              0
            end
          end

          def prompt_characters(value:)
            case value
            when Array then value.sum { |entry| prompt_characters(value: entry) }
            when Hash
              value.sum do |key, entry|
                case key
                when :text, :name, :description then entry.to_s.length
                when :input_schema, :input then Legion::JSON.dump(entry).length
                when :image, :document, :source, :cache_control, :cache_point then 0
                else prompt_characters(value: entry)
                end
              end
            else 0
            end
          end
        end
      end
    end
  end
end
