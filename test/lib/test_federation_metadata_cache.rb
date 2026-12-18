require 'minitest/autorun'
require 'rack/mock'
require 'rack/cache'
require 'json'
require_relative '../../lib/rack/federation_metadata_cache'

class TestFederationMetadataCache < Minitest::Test
  def setup
    @description = 'Previous successful metadata'
    @stamp = '2026-11-17T10:00:00Z'
    @calls = 0
    backend = lambda do |env|
      @calls += 1
      headers = {'content-type' => 'application/json', 'cache-control' => 'public, max-age=3600',
        'last-modified' => 'Tue, 17 Nov 2026 10:00:00 GMT', 'etag' => '"unchanged-validator"'}
      if env['HTTP_IF_MODIFIED_SINCE'] || env['HTTP_IF_NONE_MATCH']
        [304, headers, []]
      else
        [200, headers, [JSON.generate(description: @description, metadataSyncedAt: @stamp)]]
      end
    end
    @cache = Rack::Cache.new(backend, metastore: 'heap:/', entitystore: 'heap:/')
    @legacy = Rack::MockRequest.new(@cache)
    @sync = true
    @request = Rack::MockRequest.new(Rack::FederationMetadataCache.new(@cache, enabled: -> { @sync }))
  end

  def test_disabled_sync_keeps_the_existing_metadata_cache
    @sync = false
    path = "/ontologies/FED/submissions/3?case=#{object_id}"
    @request.get(path)
    @description = 'Changed'
    response = @request.get(path)
    assert_equal 'Previous successful metadata', JSON.parse(response.body)['description']
    assert_equal 1, @calls
    assert_match(/max-age=3600/, response['cache-control'])
  end

  def test_warm_metadata_reads_are_fresh_after_success_and_rollback
    paths = ['/ontologies', '/submissions', '/ontologies/FED', '/ontologies/FED/submissions',
      '/ontologies/FED/submissions/3', '/ontologies/FED/latest_submission',
      '/ontologies/FED/submissions/3/datacite_metadata_json',
      '/ontologies/FED/latest_submission/ecoportal_metadata_json', '/contacts/1', '/agents/1', '/Agents/1']
    paths.each do |path|
      url = "#{path}?case=#{object_id}"
      @description = 'Previous successful metadata'
      @stamp = '2026-11-17T10:00:00Z'
      @legacy.get(url)
      @legacy.get(url)
      before = @calls
      @description = 'Synchronized metadata'
      @stamp = '2026-11-17T10:00:00.500Z'
      response = @request.get(url, 'HTTP_IF_MODIFIED_SINCE' => 'Tue, 17 Nov 2026 10:00:00 GMT',
        'HTTP_IF_NONE_MATCH' => '"unchanged-validator"')
      assert_equal 200, response.status, path
      assert_equal @stamp, JSON.parse(response.body)['metadataSyncedAt'], path
      assert_equal 'no-store', response['cache-control'], path
      assert_nil response['last-modified'], path
      assert_nil response['etag'], path
      assert_equal before + 1, @calls, path

      @description = 'Rejected candidate'
      assert_equal 'Rejected candidate', JSON.parse(@request.get(url).body)['description']
      @description = 'Synchronized metadata'
      response = @request.get(url)
      assert_equal @description, JSON.parse(response.body)['description'], path
      assert_equal @stamp, JSON.parse(response.body)['metadataSyncedAt'], path
    end
  end

  def test_head_metadata_reads_ignore_old_validators
    response = @request.head('/ontologies/FED/submissions/3',
      'HTTP_IF_MODIFIED_SINCE' => 'Tue, 17 Nov 2026 10:00:00 GMT')
    assert_equal 200, response.status
    assert_equal 'no-store', response['cache-control']
  end

  def test_class_responses_keep_the_existing_cache_behavior
    path = "/ontologies/FED/classes?case=#{object_id}"
    @request.get(path)
    @description = 'Changed'
    response = @request.get(path)
    assert_equal 'Previous successful metadata', JSON.parse(response.body)['description']
    assert_equal 1, @calls
    assert_match(/max-age=3600/, response['cache-control'])
  end
end
