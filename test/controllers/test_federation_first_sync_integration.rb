unless ENV['FEDERATION_INTEGRATION'] == '1'
  require 'minitest/autorun'
  class TestFederationFirstSyncIntegration < Minitest::Test
    def test_first_sync_requires_disposable_backend
      skip 'Set FEDERATION_INTEGRATION=1 with the isolated federation backend'
    end
  end
else
  ENV['FEDERATION_ROUTE_HARNESS'] = '1'
  require_relative 'test_federation_metadata'
  require File.join(Gem.loaded_specs.fetch('ontologies_linked_data').full_gem_path, 'test/services/federation/integration_helper')

  class TestFederationFirstSyncIntegration < Minitest::Test
    include Rack::Test::Methods
    Federation = LinkedData::Services::Federation
    def app; Sinatra::Application; end

    def test_real_routes_preview_confirm_and_retry_against_persisted_models
      @fixture = FederationIntegrationTest.new('bootstrap')
      @fixture.setup
      created = @fixture.instance_variable_get(:@created)
      @owner = @fixture.actor
      [LinkedData::Models::OntologyFormat, LinkedData::Models::OntologyType, LinkedData::Models::SubmissionStatus].each(&:init_enum)
      acronym = 'API' + SecureRandom.hex(4).upcase
      ontology = Ontology.new(acronym: acronym, name: acronym, administeredBy: [@owner], summaryOnly: true, viewingRestriction: 'public')
      ontology.save
      created << ontology
      contact = LinkedData::Models::Contact.new(name: 'API fixture', email: SecureRandom.hex(5) + '@example.org')
      contact.save
      created << contact
      submission = OntologySubmission.new(ontology: ontology, submissionId: 3, URI: RDF::URI.new('https://example.org/' + acronym),
        hasOntologyLanguage: LinkedData::Models::OntologyFormat.find('OWL').first,
        released: DateTime.iso8601('2024-01-01T00:00:00Z'), status: 'production', contact: [contact],
        description: 'Local API metadata', includedInDataCatalog: [RDF::URI.new(LinkedData.settings.rest_url_prefix)],
        pullLocation: RDF::URI.new('https://canonical.example.org/ontologies/A/download'))
      submission.save
      created << submission
      submission.bring_remaining
      data = JSON.parse(LinkedData::Serializers::JSON.serialize(submission,
        only: Federation::FieldPolicy::SYNC_FIELDS + [:submissionId, :pullLocation],
        params: {'display_links' => 'false', 'display_context' => 'false'}))
      data['description'] = 'Canonical API metadata'
      client = Object.new
      client.define_singleton_method(:ontology) { {'viewingRestriction' => 'public'} }
      client.define_singleton_method(:latest_submission) { data }
      factory = ->(record) do
        context = Federation::Context.new(record,
          portals: [{name: 'Canonical', api: 'https://canonical.example.org', ui: 'https://canonical.example.org', apikey: 'fixture-key'}],
          local_origins: ['https://local.example.org'])
        context.define_singleton_method(:service) do |queue: nil|
          Federation::MetadataSync.new(source: source, client: client,
            lock: Federation::RedisLock.new(redis: Redis.new(host: 'federation-850-redis-ut')), queue: queue)
        end
        context
      end
      Sinatra::Application.set :federation_context_factory, [factory]
      path = "/ontologies/#{acronym}/submissions/3/metadata_sync"
      header 'HOST', 'localhost'
      get path, {}, 'REMOTE_USER' => @owner
      assert_equal 200, last_response.status
      status = JSON.parse(last_response.body)
      assert_equal false, status['correspondence_confirmed']
      assert_includes status['managed_fields'], 'description'
      post path, {}, 'REMOTE_USER' => @owner
      assert_equal 409, last_response.status
      post path + '/preview', {}, 'REMOTE_USER' => @owner
      assert_equal 200, last_response.status
      token = JSON.parse(last_response.body).fetch('review_token')
      assert_equal 'review', JSON.parse(last_response.body)['state']
      previous = OntologySubmission.find(submission.id).include(:description, :metadataSyncedAt, :metadataSyncApprovedSource).first
      assert_equal 'Local API metadata', previous.description
      assert_nil previous.metadataSyncedAt
      assert_nil previous.metadataSyncApprovedSource
      post path, {review_token: token}, 'REMOTE_USER' => @owner
      assert_equal 200, last_response.status
      result = JSON.parse(last_response.body)
      assert_equal 'synced', result['state']
      assert_equal false, result['reprocessing_queued']
      assert_equal ['description'], result['changed_fields']
      stored = OntologySubmission.find(submission.id).include(:description, :metadataSyncedAt, :metadataSyncApprovedSource).first
      assert_equal 'Canonical API metadata', stored.description
      refute_nil stored.metadataSyncedAt
      assert_equal 'https://canonical.example.org/ontologies/A', stored.metadataSyncApprovedSource.to_s
      get path, {}, 'REMOTE_USER' => @owner
      assert_equal true, JSON.parse(last_response.body)['correspondence_confirmed']
      post path, {}, 'REMOTE_USER' => @owner
      assert_equal 200, last_response.status
      assert_empty JSON.parse(last_response.body)['changed_fields']
      outsider = @fixture.actor
      LinkedData.settings.enable_security = true
      Thread.current[:remote_user] = @owner
      ["/ontologies/#{acronym}/submissions/3", "/ontologies/#{acronym}/latest_submission"].each do |patch_path|
        patch patch_path, {masterFileName: 'local.owl'}, 'REMOTE_USER' => @owner
        assert_equal 204, last_response.status
        assert_equal 'local.owl', OntologySubmission.find(submission.id).include(:masterFileName).first.masterFileName
        patch patch_path, {masterFileName: 'unauthorized.owl'}, 'REMOTE_USER' => outsider
        assert_equal 403, last_response.status
        patch patch_path, {metadataSyncApprovedSource: 'https://forged.example.org'}, 'REMOTE_USER' => @owner
        assert_equal 409, last_response.status
      end
    ensure
      Thread.current[:remote_user] = nil
      LinkedData.settings.enable_security = false
      Sinatra::Application.set :federation_context_factory, nil
      @fixture.teardown if @fixture
    end
  end
end
