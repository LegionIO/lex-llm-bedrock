# frozen_string_literal: true

# A separate process keeps real LLM startup, registries, and metering isolated
# from the provider-only suite. Only AWS network responses are substituted.
ENV.delete_if { |key, _| key.start_with?('AWS_', 'BEDROCK_', 'ANTHROPIC_') || key == 'CLAUDE_CONFIG_DIR' }
ENV['AWS_EC2_METADATA_DISABLED'] = 'true'
require 'rspec'
require 'spec_helper'
require 'legion/llm'
require 'legion/extensions/llm/bedrock/runners/discovery'

scenario = ARGV.fetch(0)
model = scenario == 'unknown_model' ? 'amazon.titan-embed-text-v1' : 'amazon.titan-embed-text-v2:0'
dimensions = scenario == 'unsupported_dimensions' ? 1536 : Integer(ARGV.fetch(1, '256'))
vector_size = scenario == 'malformed_vector' ? 2 : dimensions
vector = Array.new(vector_size) { |index| (index + 1) / vector_size.to_f }
wire_requests = []
summary = { modelId: model, modelName: 'Titan Text Embeddings', providerName: 'Amazon',
            inputModalities: ['TEXT'], outputModalities: ['EMBEDDING'], responseStreamingSupported: false }
Aws.config[:bedrock] = {
  stub_responses: {
    list_foundation_models: {
      status_code: 200, headers: { 'content-type' => 'application/json' },
      body: Legion::JSON.dump({ modelSummaries: [summary] })
    }
  }
}
Aws.config[:bedrockruntime] = {
  stub_responses: {
    invoke_model: lambda do |context|
      body = context.http_request.body
      body = body.read if body.respond_to?(:read)
      wire_requests << { model: context.params[:model_id], body: Legion::JSON.load(body) }
      { status_code: 200, headers: { 'content-type' => 'application/json' },
        body: Legion::JSON.dump({ embedding: vector, inputTextTokenCount: 4 }) }
    end
  }
}
root = Legion::Settings.loader.settings
root[:llm] = Legion::LLM::Settings.default
root[:llm][:skills][:enabled] = false
root[:llm][:embedding][:cache][:enabled] = false
root[:llm][:metering][:spool][:path] = File.join(Dir.home, 'titan-metering.jsonl')
root[:llm][:compliance][:encrypt_spool] = false
root[:transport] ||= {}
root[:transport][:connected] = false
root[:extensions] = { llm: { bedrock: { instances: { titan: {
  region: 'us-east-1', bedrock_access_key_id: 'fixture-key', bedrock_secret_access_key: 'fixture-secret', enabled: true
} } } } }
begin
  Legion::LLM.start
  Legion::Extensions::Llm::Bedrock::Runners::Discovery.refresh
  result = Legion::LLM.embed('hello Titan', provider: :bedrock, model: model, instance: 'titan', dimensions: dimensions)
  File.write(File.join(Dir.home, 'titan-result.json'), Legion::JSON.dump({ result: result, requests: wire_requests }))
rescue Legion::LLM::Errors::RoutingRejected => e
  warn "#{e.class}: #{e.message}"
  File.write(File.join(Dir.home, 'titan-result.json'),
             Legion::JSON.dump({ rejection: e.rejection.kind, requests: wire_requests }))
ensure
  Legion::LLM.shutdown if Legion::LLM.started?
end
