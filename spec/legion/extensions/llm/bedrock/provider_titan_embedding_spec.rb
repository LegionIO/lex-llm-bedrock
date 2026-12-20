# frozen_string_literal: true

require 'spec_helper'
require 'open3'
require 'rbconfig'
require 'tmpdir'

RSpec.describe Legion::Extensions::Llm::Bedrock::Provider do
  def public_embedding(scenario:, dimensions: 256)
    repository = File.expand_path('../../../../..', __dir__)
    Dir.mktmpdir('titan-embedding-') do |home|
      stdout, stderr, status = Open3.capture3(
        { 'HOME' => home, 'LEGION_DNS_BOOTSTRAP' => 'false', 'AWS_EC2_METADATA_DISABLED' => 'true' },
        RbConfig.ruby, '-Ilib', '-Ispec', 'spec/support/titan_embedding_acceptance.rb', scenario, dimensions.to_s,
        chdir: repository
      )
      expect(status.success?).to be(true), "#{stdout}\n#{stderr}"
      Legion::JSON.load(File.read(File.join(home, 'titan-result.json')))
    end
  end

  [256, 512, 1024].each do |dimensions|
    it "routes the public embed facade through the discovered Titan offering with #{dimensions} dimensions" do
      result = public_embedding(scenario: 'supported', dimensions: dimensions)

      expect(result[:result]).to include(
        vector: Array.new(dimensions) { |index| (index + 1) / dimensions.to_f }, dimensions: dimensions, tokens: 4,
        model: 'amazon.titan-embed-text-v2:0', provider: 'bedrock', instance: 'titan', cache_hit: false
      )
      expect(result[:requests]).to eq(
        [{ model: 'amazon.titan-embed-text-v2:0', body: { inputText: 'hello Titan', dimensions: dimensions } }]
      )
    end
  end

  it 'rejects unsupported V2 dimensions before invoking the SDK' do
    result = public_embedding(scenario: 'unsupported_dimensions')

    expect(result).to include(:rejection)
    expect(result[:requests]).to eq([])
  end

  it 'does not advertise V2 dimensions for a different Titan model' do
    result = public_embedding(scenario: 'unknown_model')

    expect(result).to include(:rejection)
    expect(result[:requests]).to eq([])
  end

  it 'rejects a provider response whose vector does not match the requested dimensions' do
    result = public_embedding(scenario: 'malformed_vector')

    expect(result).to include(:rejection)
    expect(result[:requests]).not_to be_empty
    expect(result[:requests]).to all(include(body: { inputText: 'hello Titan', dimensions: 256 }))
  end
end
