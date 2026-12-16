# frozen_string_literal: true

require 'spec_helper'
require 'aws-eventstream'
require 'stringio'

RSpec.describe Legion::Extensions::Llm::Bedrock::Provider do
  subject(:provider) do
    described_class.new(bedrock_region: 'us-east-1', bedrock_stub_responses: true,
                        llm_cache_enabled: false, model_whitelist: [model])
  end

  let(:model) { 'amazon.nova-pro-v1:0' }
  let(:request) do
    {
      messages: [Legion::Extensions::Llm::Canonical::Message.build(role: :user, content: 'Look up the city.')],
      model: model,
      params: Legion::Extensions::Llm::Canonical::Params.build(max_tokens: 2048),
      tools: {
        lookup: Legion::Extensions::Llm::Canonical::ToolDefinition.build(
          name: 'lookup', description: 'Look up a city',
          parameters: { type: 'object', properties: { city: { type: 'string' } } }
        )
      }
    }
  end
  let(:sdk) { provider.send(:runtime_client) }

  # Raw HTTP stubs retain the SDK's JSON and binary event-stream decoders.
  # Returning typed stub data or calling fake event handlers would bypass them.
  def native_http_response(body:, streaming: false)
    { status_code: 200,
      headers: { 'content-type' => streaming ? 'application/vnd.amazon.eventstream' : 'application/json' },
      body: body }
  end

  def native_event_frame(type:, payload:)
    headers = { ':event-type' => type, ':message-type' => 'event', ':content-type' => 'application/json' }
    message = Aws::EventStream::Message.new(
      headers: headers.transform_values { |value| Aws::EventStream::HeaderValue.new(value: value, type: 'string') },
      payload: StringIO.new(Legion::JSON.dump(payload))
    )
    Aws::EventStream::Encoder.new.encode(message)
  end

  stop_reasons = ['end_turn', 'max_tokens', 'tool_use', nil].freeze
  [[23, 11], [0, 0], [nil, nil]].each do |cache_write, cache_read|
    context "with cache write/read counts #{cache_write.inspect}/#{cache_read.inspect}" do
      let(:expected_usage) do
        { input_tokens: 41, output_tokens: 7, cache_write_tokens: cache_write,
          cache_read_tokens: cache_read, thinking_tokens: nil }
      end
      let(:wire_usage) do
        { inputTokens: 41, outputTokens: 7, totalTokens: 48,
          cacheWriteInputTokens: cache_write, cacheReadInputTokens: cache_read }.compact
      end

      stop_reasons.each do |stop_reason|
        context "with native Converse stop #{stop_reason.inspect}" do
          it 'preserves top-level termination and optional counts through the real SDK synchronous response' do
            response_content = if stop_reason == 'tool_use'
                                 [{ toolUse: { toolUseId: 'tool-1', name: 'lookup', input: { city: 'Seattle' } } }]
                               else
                                 [{ text: 'Seattle' }]
                               end
            wire = { output: { message: { role: 'assistant', content: response_content } },
                     usage: wire_usage, stopReason: stop_reason }.compact
            sdk.stub_responses(:converse, native_http_response(body: Legion::JSON.dump(wire)))

            response = provider.chat(**request)

            expect(response.stop_reason).to eq(stop_reason&.to_sym)
            expect(response.usage).to have_attributes(expected_usage)
            if stop_reason == 'tool_use'
              expect(response.tool_calls.first).to have_attributes(id: 'tool-1', name: 'lookup')
            else
              expect(response.text).to eq('Seattle')
            end
          end

          it 'preserves native metadata on both the terminal chunk and final streamed response' do
            events = [{ type: 'messageStart', payload: { role: 'assistant' } }]
            if stop_reason == 'tool_use'
              events << { type: 'contentBlockStart', payload: { contentBlockIndex: 0,
                                                                start: { toolUse: { toolUseId: 'tool-1',
                                                                                    name: 'lookup' } } } }
              events << { type: 'contentBlockDelta', payload: { contentBlockIndex: 0,
                                                                delta: { toolUse: { input: '{"city":"Seattle"}' } } } }
            else
              events << { type: 'contentBlockDelta', payload: { contentBlockIndex: 0, delta: { text: 'Seattle' } } }
            end
            events << { type: 'contentBlockStop', payload: { contentBlockIndex: 0 } }
            events << { type: 'messageStop', payload: { stopReason: stop_reason } } if stop_reason
            events << { type: 'metadata', payload: { usage: wire_usage, metrics: { latencyMs: 1 } } }
            frames = events.map { |event| native_event_frame(**event) }.join
            sdk.stub_responses(:converse_stream, native_http_response(body: frames, streaming: true))
            chunks = []

            response = provider.stream(**request) { |chunk| chunks << chunk }

            expect(response.stop_reason).to eq(stop_reason&.to_sym)
            expect(response.usage).to have_attributes(expected_usage)
            expect(chunks.select(&:done?)).to contain_exactly(have_attributes(stop_reason: stop_reason&.to_sym,
                                                                              usage: response.usage))
            if stop_reason == 'tool_use'
              expect(response.tool_calls.first).to have_attributes(id: 'tool-1', name: 'lookup')
            else
              expect(chunks.select(&:text_delta?).map(&:delta).join).to eq('Seattle')
              expect(response.text).to eq('Seattle')
            end
          end
        end
      end

      context 'with the Anthropic InvokeModel dialect' do
        let(:model) { 'anthropic.claude-sonnet-4-20250514-v1:0' }
        let(:wire_usage) do
          { input_tokens: 41, output_tokens: 7, cache_creation_input_tokens: cache_write,
            cache_read_input_tokens: cache_read }.compact
        end

        it 'retains cache_creation_input_tokens through the real SDK synchronous response' do
          wire = { content: [{ type: 'text', text: 'Seattle' }], usage: wire_usage, stop_reason: 'end_turn' }
          sdk.stub_responses(:invoke_model, native_http_response(body: Legion::JSON.dump(wire)))

          response = provider.chat(**request)

          expect(response.text).to eq('Seattle')
          expect(response.stop_reason).to eq(:end_turn)
          expect(response.usage).to have_attributes(expected_usage)
        end

        it 'retains Invoke usage through the native event-stream decoder' do
          events = [
            { type: 'message_start', message: { usage: wire_usage.except(:output_tokens) } },
            { type: 'content_block_delta', delta: { type: 'text_delta', text: 'Seattle' } },
            { type: 'message_delta', delta: { stop_reason: 'end_turn' }, usage: { output_tokens: 7 } }
          ]
          frames = events.map do |event|
            native_event_frame(type: 'chunk', payload: { bytes: Base64.strict_encode64(Legion::JSON.dump(event)) })
          end.join
          sdk.stub_responses(:invoke_model_with_response_stream, native_http_response(body: frames, streaming: true))
          chunks = []

          response = provider.stream(**request) { |chunk| chunks << chunk }

          expect(response.text).to eq('Seattle')
          expect(response.usage).to have_attributes(expected_usage)
          expect(chunks.select(&:done?)).to contain_exactly(have_attributes(stop_reason: :end_turn,
                                                                            usage: response.usage))
        end
      end
    end
  end
end
