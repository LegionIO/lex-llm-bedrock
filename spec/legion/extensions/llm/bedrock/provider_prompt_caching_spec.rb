# frozen_string_literal: true

require 'spec_helper'
require 'aws-sdk-bedrockruntime'
require 'legion/extensions/llm/bedrock/translator'
require 'stringio'

RSpec.describe Legion::Extensions::Llm::Bedrock::Provider do
  let(:sdk_client) { Aws::BedrockRuntime::Client.new(region: 'us-east-1', stub_responses: true) }
  let(:long_text) { 'stable prompt ' * 350 }
  let(:tool) do
    Legion::Extensions::Llm::Canonical::ToolDefinition.build(
      name: 'search', description: long_text,
      parameters: { type: 'object', properties: { query: { type: 'string' } } }
    )
  end
  let(:explicit_tool) do
    Legion::Extensions::Llm::Canonical::ToolDefinition.build(
      name: 'search', description: 'search stable documents',
      parameters: { type: 'object', properties: { query: { type: 'string' } } },
      metadata: { cache_control: { type: 'ephemeral' } }
    )
  end

  def request(messages:, model:, target:, system: nil, tools: {}, stream: false, cache_enabled: true,
              prefix_tokens: 1)
    provider = Legion::Extensions::Llm::Bedrock::Provider.new(
      bedrock_region: 'us-east-1', bedrock_stub_responses: true,
      llm_cache_enabled: cache_enabled, cache_control_prefix_tokens: prefix_tokens
    )
    canonical = Legion::Extensions::Llm::Canonical::Request.build(
      system: system || long_text,
      messages: messages,
      tools: tools,
      params: Legion::Extensions::Llm::Canonical::Params.from_hash({ max_tokens: 1024 }),
      stream: stream,
      metadata: { model: model }
    )
    provider.translator.render_request(canonical, target: target)
  end

  def serialize_converse(payload:)
    params = payload.except(:stream)
    sdk_client.build_request(:converse, params).send_request
    context = sdk_client.api_requests.last.fetch(:context)
    body = context.http_request.body
    body = body.read if body.respond_to?(:read)
    Legion::JSON.load(body)
  end

  def serialize_invoke(payload:)
    params = {
      model_id: payload.fetch(:model_id, 'anthropic.claude-sonnet-4-6'),
      content_type: 'application/json', accept: 'application/json',
      body: Legion::JSON.dump(payload.except(:model_id))
    }
    sdk_client.stub_responses(:invoke_model, native_http_response(body: '{}'))
    sdk_client.build_request(:invoke_model, params).send_request
    context = sdk_client.api_requests.last.fetch(:context)
    body = context.http_request.body
    body = body.read if body.respond_to?(:read)
    Legion::JSON.load(body)
  end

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

  def provider_request_body(stream:, cache_enabled: true, system_messages: nil)
    provider = Legion::Extensions::Llm::Bedrock::Provider.new(
      bedrock_region: 'us-east-1', bedrock_stub_responses: true,
      llm_cache_enabled: cache_enabled, cache_control_prefix_tokens: 1
    )
    sdk = provider.send(:runtime_client)
    if stream
      frames = [
        native_event_frame(type: 'contentBlockDelta',
                           payload: { contentBlockIndex: 0, delta: { text: 'ok' } }),
        native_event_frame(type: 'messageStop', payload: { stopReason: 'end_turn' })
      ].join
      sdk.stub_responses(:converse_stream, native_http_response(body: frames, streaming: true))
    else
      sdk.stub_responses(
        :converse,
        native_http_response(
          body: Legion::JSON.dump({
                                    output: { message: { role: 'assistant', content: [{ text: 'ok' }] } },
                                    stopReason: 'end_turn', usage: { inputTokens: 1, outputTokens: 1 }
                                  })
        )
      )
    end
    messages = Array(system_messages || [Legion::Extensions::Llm::Canonical::Message.build(
      role: :system, content: long_text
    )]) + [
      text_message,
      text_message(text: 'latest question')
    ]
    params = Legion::Extensions::Llm::Canonical::Params.build(max_tokens: 1024)
    chunks = []
    response = if stream
                 provider.stream(messages: messages, model: 'anthropic.claude-sonnet-4-6',
                                 params: params) { |chunk| chunks << chunk }
               else
                 provider.chat(messages: messages, model: 'anthropic.claude-sonnet-4-6', params: params)
               end
    expect(response.text).to eq('ok')
    expect(response.stop_reason).to eq(:end_turn)
    expect(chunks.select(&:done?)).to contain_exactly(have_attributes(stop_reason: :end_turn)) if stream
    context = sdk.api_requests.last.fetch(:context)
    body = context.http_request.body
    body = body.read if body.respond_to?(:read)
    Legion::JSON.load(body)
  end
  it 'projects native cache points through public Provider chat and stream dispatch' do
    [false, true].each do |stream|
      wire = provider_request_body(stream: stream)

      expect(wire.fetch(:system).last).to eq(cachePoint: { type: 'default' })
      expect(wire.fetch(:messages).first.fetch(:content)).to include(
        cachePoint: { type: 'default' }
      )
    end
  end

  it 'keeps public Provider requests unchanged when caching is disabled' do
    wire = provider_request_body(stream: false, cache_enabled: false)

    expect(wire.to_s).not_to include('cachePoint')
    expect(wire.to_s).not_to include('cache_control')
  end

  it 'counts each explicit folded system boundary toward the four-checkpoint limit' do
    explicit_systems = Array.new(5) do
      Legion::Extensions::Llm::Canonical::Message.build(
        role: :system, content: long_text, cache_control: { type: 'ephemeral' }
      )
    end

    expect do
      provider_request_body(stream: false, system_messages: explicit_systems)
    end.to raise_error(ArgumentError, /at most four/)
  end

  it 'preserves joined system text with automatic caching enabled or disabled' do
    systems = %w[first second].map do |text|
      Legion::Extensions::Llm::Canonical::Message.build(role: :system, content: text)
    end
    [false, true].each do |enabled|
      wire = provider_request_body(stream: false, cache_enabled: enabled, system_messages: systems)

      expect(wire.fetch(:system).filter_map { |block| block[:text] }.join).to eq("first\nsecond")
    end
  end

  it 'keeps multiple explicit content-block boundaries inside one system message' do
    blocks = %w[first second].map do |text|
      Legion::Extensions::Llm::Canonical::ContentBlock.build(
        type: :text, text: text, cache_control: { type: 'ephemeral' }
      )
    end
    system = Legion::Extensions::Llm::Canonical::Message.build(role: :system, content: blocks)
    wire = provider_request_body(stream: false, cache_enabled: false, system_messages: [system])

    expect(wire.fetch(:system)).to eq([
                                        { text: 'first' }, { cachePoint: { type: 'default' } },
                                        { text: "\nsecond" }, { cachePoint: { type: 'default' } }
                                      ])
  end

  it 'counts explicit block checkpoints within a single folded system message' do
    blocks = Array.new(5) do |index|
      Legion::Extensions::Llm::Canonical::ContentBlock.build(
        type: :text, text: "section #{index}", cache_control: { type: 'ephemeral' }
      )
    end
    system = Legion::Extensions::Llm::Canonical::Message.build(role: :system, content: blocks)

    expect do
      provider_request_body(stream: false, system_messages: [system])
    end.to raise_error(ArgumentError, /at most four/)
  end

  def text_message(text: long_text, cache_control: nil, content: nil)
    block = content || Legion::Extensions::Llm::Canonical::ContentBlock.text(text)
    Legion::Extensions::Llm::Canonical::Message.build(role: :user, content: [block], cache_control: cache_control)
  end

  it 'serializes Converse cachePoint blocks after tools, system, and stable history' do
    payload = request(
      target: :converse, model: 'anthropic.claude-sonnet-4-6', tools: { search: tool },
      messages: [text_message, text_message(text: 'latest question')]
    )
    wire = serialize_converse(payload: payload)

    expect(wire.fetch(:toolConfig).fetch(:tools).last).to have_key(:cachePoint)
    expect(wire.fetch(:system).last).to eq(cachePoint: { type: 'default' })
    expect(wire.fetch(:messages).flat_map { |message| message.fetch(:content) }).to include(
      cachePoint: { type: 'default' }
    )
    expect(wire.to_s.scan('cachePoint').size).to be <= 4
  end

  it 'serializes Anthropic cache_control through InvokeModel for streaming and non-streaming bodies' do
    messages = [text_message, text_message(text: 'latest question')]
    [false, true].each do |stream|
      payload = request(
        target: :invoke_model, model: 'anthropic.claude-sonnet-4-6',
        messages: messages, stream: stream
      )
      wire = serialize_invoke(payload: payload)

      expect(wire.fetch(:system).last).to include(type: 'text', cache_control: { type: 'ephemeral' })
      expect(wire.fetch(:messages).first.fetch(:content).last).to include(
        type: 'text', cache_control: { type: 'ephemeral' }
      )
    end
  end

  it 'does not add automatic markers when disabled, unsupported, or below the minimum' do
    explicit = { type: 'ephemeral' }
    disabled = request(
      target: :converse, model: 'anthropic.claude-sonnet-4-6',
      messages: [text_message], cache_enabled: false
    )
    disabled_explicit = request(
      target: :converse, model: 'anthropic.claude-sonnet-4-6',
      messages: [text_message(cache_control: explicit)], tools: { search: explicit_tool },
      cache_enabled: false
    )
    unsupported = request(
      target: :converse, model: 'meta.llama3-2-11b-instruct-v1:0', messages: [text_message]
    )
    short = request(
      target: :converse, model: 'anthropic.claude-sonnet-4-6',
      system: 'short', messages: [text_message(text: 'question')]
    )

    [disabled, unsupported, short].each do |payload|
      expect(payload.to_s).not_to include('cache_point')
      expect(payload.to_s).not_to include('cache_control')
    end
    expect(disabled_explicit.to_s).to include('cache_point')
  end

  it 'preserves explicit controls, media, tools, and caller values without adding markers' do
    explicit = { type: 'ephemeral' }
    image = Legion::Extensions::Llm::Canonical::ContentBlock.build(
      type: :image, data: 'base64-bytes', media_type: 'image/png',
      source_type: :base64, cache_control: explicit
    )
    message = text_message(content: image)
    before = message.to_h
    payload = request(
      target: :converse, model: 'anthropic.claude-sonnet-4-6',
      messages: [message], tools: { search: explicit_tool }
    )

    wire = serialize_converse(payload: payload)
    image_index = wire.fetch(:messages).first.fetch(:content).index { |block| block[:image] }
    expect(wire.fetch(:messages).first.fetch(:content)[image_index + 1]).to eq(
      cachePoint: { type: 'default' }
    )
    expect(message.to_h).to eq(before)
    expect(wire.fetch(:messages).first.fetch(:content)).to include(
      image: { format: 'png', source: { bytes: Base64.strict_encode64('base64-bytes') } }
    )
    expect(wire.fetch(:toolConfig).fetch(:tools)).to include(
      toolSpec: include(name: 'search')
    )
    expect(payload.to_s.scan('cache_point').size).to eq(2)
  end

  it 'rejects more than four explicit checkpoints instead of dropping caller controls' do
    messages = Array.new(5) { text_message(cache_control: { type: 'ephemeral' }) }

    expect do
      request(
        target: :invoke_model, model: 'anthropic.claude-sonnet-4-6', messages: messages
      )
    end.to raise_error(ArgumentError, /at most four/)
  end

  it 'does not auto-cache a retired Claude identifier' do
    payload = request(
      target: :converse, model: 'anthropic.claude-sonnet-4-20250514-v1:0',
      messages: [text_message, text_message(text: 'latest question')]
    )

    expect(payload.fetch(:system)).to eq([{ text: long_text }])
    expect(payload.fetch(:messages).flat_map { |message| message.fetch(:content) })
      .to all(satisfy { |block| !block.key?(:cache_point) })
  end

  %i[converse invoke_model].each do |target|
    it "preserves assistant block controls before tool calls through public #{target} dispatch" do
      model = target == :converse ? 'amazon.nova-pro-v1:0' : 'anthropic.claude-sonnet-4-6'
      provider = described_class.new(bedrock_region: 'us-east-1', bedrock_stub_responses: true,
                                     llm_cache_enabled: true, model_whitelist: [model])
      sdk = provider.send(:runtime_client)
      response_wire = if target == :converse
                        { output: { message: { role: 'assistant', content: [{ text: 'ok' }] } },
                          stopReason: 'end_turn', metrics: { latencyMs: 1 },
                          usage: { inputTokens: 1, outputTokens: 1, totalTokens: 2 } }
                      else
                        { content: [{ type: 'text', text: 'ok' }], stop_reason: 'end_turn',
                          usage: { input_tokens: 1, output_tokens: 1 } }
                      end
      sdk.stub_responses(target, native_http_response(body: Legion::JSON.dump(response_wire)))
      assistant = Legion::Extensions::Llm::Canonical::Message.build(
        role: :assistant,
        content: [Legion::Extensions::Llm::Canonical::ContentBlock.build(
          type: :text, text: 'Search this prefix.', cache_control: { type: 'ephemeral' }
        )],
        tool_calls: [Legion::Extensions::Llm::Canonical::ToolCall.build(
          id: 'cache-tool', name: 'search', arguments: { query: 'cache' }
        )]
      )
      messages = [
        Legion::Extensions::Llm::Canonical::Message.build(role: :system, content: long_text),
        text_message, assistant,
        Legion::Extensions::Llm::Canonical::Message.build(
          role: :tool, tool_call_id: 'cache-tool', content: 'Found it.'
        ),
        text_message(text: 'latest question')
      ]
      original = Legion::JSON.dump(messages.map(&:to_h))

      response = provider.chat(messages: messages, model: model, tools: { search: tool },
                               params: Legion::Extensions::Llm::Canonical::Params.build(max_tokens: 1024))

      expect(response.text).to eq('ok')
      expect(Legion::JSON.dump(messages.map(&:to_h))).to eq(original)
      body = sdk.api_requests.last.fetch(:context).http_request.body
      body = body.read if body.respond_to?(:read)
      wire = Legion::JSON.load(body)
      content = wire.fetch(:messages).find { |message| message[:role] == 'assistant' }.fetch(:content)
      if target == :converse
        expect(content).to eq([
                                { text: 'Search this prefix.' }, { cachePoint: { type: 'default' } },
                                { toolUse: { toolUseId: 'cache-tool', name: 'search', input: { query: 'cache' } } }
                              ])
        expect(wire.fetch(:system)).to eq([{ text: long_text }])
      else
        expect(content).to eq([
                                { type: 'text', text: 'Search this prefix.', cache_control: { type: 'ephemeral' } },
                                { type: 'tool_use', id: 'cache-tool', name: 'search', input: { query: 'cache' } }
                              ])
        expect(wire.fetch(:system)).to eq([{ type: 'text', text: long_text }])
      end
    end
  end
end
