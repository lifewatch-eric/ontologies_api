unless ENV['FEDERATION_ROUTE_HARNESS'] == '1'
  require 'minitest/autorun'
  require 'open3'
  require 'rbconfig'

  class TestFederationMetadataIsolatedRoutes < Minitest::Test
    def test_real_routes_in_isolated_sinatra_process
      output, status = Open3.capture2e({'FEDERATION_ROUTE_HARNESS' => '1'}, RbConfig.ruby, __FILE__)
      assert status.success?, output
    end
  end
else
ENV['RACK_ENV'] = 'test'
require 'sinatra'
require 'sinatra/namespace'
require 'sinatra/json'
require 'rack/test'
require 'minitest/autorun'
require 'ontologies_linked_data'
require 'json'

set :run, false
set :show_exceptions, false
set :raise_errors, true
register Sinatra::Namespace

class ApplicationController
  include Sinatra::Delegator
  extend Sinatra::Delegator
end

Ontology = LinkedData::Models::Ontology unless defined?(Ontology)
OntologySubmission = LinkedData::Models::OntologySubmission unless defined?(OntologySubmission)
require_relative '../../helpers/access_control_helper'
require_relative '../../helpers/federation_metadata_helper'
require_relative '../../helpers/metadata_helper'
require_relative '../../controllers/ontology_submissions_controller'
require_relative '../../controllers/ontologies_controller'

helpers do
  def error(code, value)
    halt code, JSON.generate(value)
  end
  def reply(*values)
    code = values.first.is_a?(Integer) ? values.shift : 200
    halt code, {'Content-Type' => 'application/json'}, LinkedData::Serializers::JSON.serialize(values.first)
  end
  def current_user
    env['REMOTE_USER']
  end
  def federation_context(record)
    return settings.federation_context_factory.first.call(record) if settings.respond_to?(:federation_context_factory) && settings.federation_context_factory
    settings.federation_context
  end
  def populate_from_params(record, values)
    values.each { |field, value| record.public_send("#{field}=", value) if record.respond_to?("#{field}=") }
  end
  def add_file_to_submission(*); end
  def request_has_file?; false; end
end

post '/federation_creation_probe' do
  reject_federation_provenance!
  protect_federated_creation!(settings.creation_ontology, 3)
  halt 204
end

get '/federation_metadata_schema_probe' do
  reply klass_metadata(OntologySubmission, 'submission_metadata')
end

class TestFederationMetadataRoutes < Minitest::Test
  include Rack::Test::Methods
  Federation = LinkedData::Services::Federation
  Context = Struct.new(:source, :allowed, :runs, :previews, :last_review_token) do
    def managed?; allowed; end
    def status; {state: :warning, managed_fields: [:description], error_code: :submission_correspondence_required}; end
    def preview(**)
      self.previews = previews.to_i + 1
      {state: :review, error_code: nil, review_token: 'fixture-review'}
    end
    def run(review_token: nil, **)
      self.last_review_token = review_token
      self.runs += 1
      Federation::MetadataSync::Result.new(state: :warning, error_code: :submission_correspondence_required)
    end
  end

  def app; Sinatra::Application; end

  def setup
    @sync_setting = LinkedData.settings.enable_metadata_sync
    LinkedData.settings.enable_metadata_sync = true
    LinkedData.settings.enable_security = true
    @ontology = Ontology.new(acronym: 'FED', name: 'Federation')
    @allowed = true
    test = self
    @ontology.define_singleton_method(:writable?) { |_user| test.instance_variable_get(:@allowed) }
    @ontology.define_singleton_method(:read_restricted?) { false }
    @submission = OntologySubmission.new(submissionId: 3, description: 'Canonical')
    @submission.id = RDF::URI.new('http://example.org/ontologies/FED/submissions/3')
    @submission.define_singleton_method(:bring) { |*_| self }
    @submission.define_singleton_method(:valid?) { true }
    @submission.define_singleton_method(:save) { self }
    submission = @submission
    @ontology.define_singleton_method(:submission) { |_| submission }
    @ontology.define_singleton_method(:latest_submission) { |**_| submission }
    source = Federation::SourceResolver.resolve(pull_location: 'https://canonical.example.org/ontologies/FED/download',
      portals: [{name: 'Canonical', api: 'https://canonical.example.org', ui: 'https://canonical.example.org'}], local_origin: [])
    @context = Context.new(source, true, 0)
    Sinatra::Application.set :federation_context, @context
    Sinatra::Application.set :federation_context_factory, nil
    Sinatra::Application.set :creation_ontology, @ontology
    @query = Object.new
    @query.define_singleton_method(:include) { |*_| self }
    @query.define_singleton_method(:first) { test.instance_variable_get(:@ontology) }
    @submission_query = Object.new
    @submission_query.define_singleton_method(:include) { |*_| self }
    @submission_query.define_singleton_method(:first) { submission }
    header 'HOST', 'localhost'
  end

  def teardown
    LinkedData.settings.enable_metadata_sync = @sync_setting
  end

  def sync_off
    LinkedData.settings.enable_metadata_sync = false
    Sinatra::Application.set :federation_context_factory, [->(_) { raise 'Context built while the sync is off' }]
  end

  def with_models
    Ontology.stub(:find, @query) do
      OntologySubmission.stub(:find, @submission_query) { yield }
    end
  end

  def test_read_only_status_does_not_run_sync
    with_models { get '/ontologies/FED/submissions/3/metadata_sync' }
    assert_equal 200, last_response.status
    assert_equal 'no-store', last_response.headers['cache-control']
    assert_equal 0, @context.runs
    value = JSON.parse(last_response.body)
    assert_equal 'warning', value['state']
    assert_equal ['description'], value['managed_fields']
    assert_equal 'submission_correspondence_required', value['error_code']
  end

  def test_preview_requires_write_access_and_confirmation_forwards_only_nonce
    @allowed = false
    with_models { post '/ontologies/FED/submissions/3/metadata_sync/preview' }
    assert_equal 403, last_response.status
    assert_equal 0, @context.previews.to_i
    @allowed = true
    with_models { post '/ontologies/FED/submissions/3/metadata_sync/preview' }
    assert_equal 200, last_response.status
    assert_equal 'no-store', last_response.headers['cache-control']
    assert_equal 'fixture-review', JSON.parse(last_response.body)['review_token']
    assert_equal 'review', JSON.parse(last_response.body)['state']
    assert_equal 0, @context.runs
    with_models { post '/ontologies/FED/submissions/3/metadata_sync', review_token: 'fixture-review', remote_url: 'https://untrusted.example.org' }
    assert_equal 'fixture-review', @context.last_review_token
  end

  def test_equivalent_source_query_cleanup_preserves_approval
    @submission.pullLocation = RDF::URI.new('https://canonical.example.org/ontologies/FED/download?apikey=old-fixture')
    @submission.metadataSyncApprovedSource = RDF::URI.new(@context.source.submission_url(3))
    @submission.metadataSyncedAt = DateTime.iso8601('2024-01-01T00:00:00Z')
    with_models { patch '/ontologies/FED/submissions/3', pullLocation: 'https://canonical.example.org/ontologies/FED/download' }
    assert_equal 204, last_response.status
    assert_equal @context.source.submission_url(3), @submission.metadataSyncApprovedSource.to_s
    refute_nil @submission.metadataSyncedAt
  end

  def test_changed_source_or_submission_identity_clears_approval
    @submission.pullLocation = RDF::URI.new('https://canonical.example.org/ontologies/FED/download')
    @submission.metadataSyncApprovedSource = RDF::URI.new(@context.source.submission_url(3))
    with_models { patch '/ontologies/FED/submissions/3', pullLocation: 'https://canonical.example.org/ontologies/OTHER/download' }
    assert_equal 204, last_response.status
    assert_nil @submission.metadataSyncApprovedSource
    @submission.metadataSyncApprovedSource = RDF::URI.new(@context.source.submission_url(3))
    with_models { patch '/ontologies/FED/submissions/3', submissionId: 4 }
    assert_equal 204, last_response.status
    assert_nil @submission.metadataSyncApprovedSource
  end

  def test_manual_sync_requires_write_access_and_returns_correspondence_warning
    @allowed = false
    with_models { post '/ontologies/FED/submissions/3/metadata_sync' }
    assert_equal 403, last_response.status
    assert_equal 0, @context.runs
    @allowed = true
    with_models { post '/ontologies/FED/submissions/3/metadata_sync' }
    assert_equal 409, last_response.status
    assert_equal 1, @context.runs
    assert_equal 'submission_correspondence_required', JSON.parse(last_response.body)['error_code']
  end

  def test_only_the_latest_submission_can_be_synced
    @submission.metadataSyncSource = RDF::URI.new('https://canonical.example.org/ontologies/FED/submissions/8')
    with_models { get '/ontologies/FED/submissions/3/metadata_sync' }
    assert_equal 3, JSON.parse(last_response.body)['latest_submission_id']
    assert_equal 'https://canonical.example.org/ontologies/FED/submissions/8', JSON.parse(last_response.body)['synced_from']
    newer = OntologySubmission.new(submissionId: 4)
    @ontology.define_singleton_method(:latest_submission) { |**_| newer }
    with_models { get '/ontologies/FED/submissions/3/metadata_sync' }
    assert_equal 4, JSON.parse(last_response.body)['latest_submission_id']
    ['/ontologies/FED/submissions/3/metadata_sync/preview', '/ontologies/FED/submissions/3/metadata_sync'].each do |url|
      with_models { post url }
      assert_equal 409, last_response.status
      assert_match(/not_latest_submission/, last_response.body)
    end
    assert_equal 0, @context.runs
    assert_equal 0, @context.previews.to_i
  end

  def test_both_patch_routes_reject_managed_changes_and_forged_provenance
    ['/ontologies/FED/submissions/3', '/ontologies/FED/latest_submission'].each do |url|
      with_models { patch url, description: 'Changed', pullLocation: '' }
      assert_equal 409, last_response.status, url
      assert_equal 'Canonical', @submission.description
      with_models { patch url, metadataSyncedAt: '2024-01-01' }
      assert_equal 409, last_response.status, url
      with_models { patch url, metadataSyncApprovedSource: 'https://forged.example.org/submissions/3' }
      assert_equal 409, last_response.status, url
    end
  end

  def test_unchanged_managed_echo_does_not_block_local_fields
    ['/ontologies/FED/submissions/3', '/ontologies/FED/latest_submission'].each do |url|
      with_models { patch url, description: 'Canonical', pullLocation: 'https://files.example.org/local.owl' }
      assert_equal 204, last_response.status, url
      assert_equal 'Canonical', @submission.description
      assert_equal 'https://files.example.org/local.owl', @submission.pullLocation.to_s
      refute_nil @submission.metadataSyncRevision
    end
  end

  def test_initial_canonical_creation_is_gated_and_provenance_cannot_be_forged
    post '/federation_creation_probe', pullLocation: 'https://canonical.example.org/ontologies/FED/download'
    assert_equal 409, last_response.status
    post '/federation_creation_probe', metadataSyncRevision: 'forged'
    assert_equal 422, last_response.status
    @context.allowed = false
    post '/federation_creation_probe', pullLocation: 'https://files.example.org/local.owl'
    assert_equal 204, last_response.status
  end

  def test_disabled_sync_leaves_canonical_fields_editable_but_provenance_read_only
    sync_off
    @submission.pullLocation = RDF::URI.new('https://canonical.example.org/ontologies/FED/download')
    ['/ontologies/FED/submissions/3', '/ontologies/FED/latest_submission'].each do |url|
      with_models { patch url, description: "Edited via #{url}" }
      assert_equal 204, last_response.status, url
      assert_equal "Edited via #{url}", @submission.description
      with_models { patch url, metadataSyncApprovedSource: 'https://forged.example.org/submissions/3' }
      assert_equal 409, last_response.status, url
    end
    assert_nil @submission.metadataSyncRevision, 'a never-synced submission gets no sync state'
  end

  def test_disabled_sync_drops_an_earlier_approval_when_identity_or_source_changes
    sync_off
    approved = RDF::URI.new(@context.source.ontology_url)
    @submission.metadataSyncApprovedSource = approved
    with_models { patch '/ontologies/FED/submissions/3', description: 'Local edit' }
    assert_equal 204, last_response.status
    assert_equal approved, @submission.metadataSyncApprovedSource
    with_models { patch '/ontologies/FED/submissions/3', submissionId: 4 }
    assert_equal 204, last_response.status
    assert_nil @submission.metadataSyncApprovedSource
    refute_nil @submission.metadataSyncRevision
  end

  def test_disabled_sync_lets_canonical_creation_through
    sync_off
    post '/federation_creation_probe', pullLocation: 'https://canonical.example.org/ontologies/FED/download'
    assert_equal 204, last_response.status
    post '/federation_creation_probe', metadataSyncRevision: 'forged'
    assert_equal 422, last_response.status
  end

  def test_disabled_sync_routes_answer_without_a_context
    sync_off
    with_models { get '/ontologies/FED/submissions/3/metadata_sync' }
    assert_equal 200, last_response.status
    assert_equal 'no-store', last_response.headers['cache-control']
    value = JSON.parse(last_response.body)
    assert_equal [], value['managed_fields']
    assert_nil value['error_code']
    assert_equal 3, value['latest_submission_id']
    ['/ontologies/FED/submissions/3/metadata_sync/preview', '/ontologies/FED/submissions/3/metadata_sync'].each do |url|
      @allowed = false
      with_models { post url }
      assert_equal 403, last_response.status, url
      @allowed = true
      with_models { post url }
      assert_equal 409, last_response.status, url
      assert_equal 'sync_disabled', JSON.parse(last_response.body)['error_code'], url
    end
    assert_equal 0, @context.runs
    assert_equal 0, @context.previews.to_i
  end

  def test_internal_provenance_is_not_offered_as_editable_metadata
    get '/federation_metadata_schema_probe'
    assert_equal 200, last_response.status
    names = JSON.parse(last_response.body).map { |row| row['attribute'] }
    assert_includes names, 'description'
    assert_empty names & Federation::MetadataSync::PROVENANCE_FIELDS.map(&:to_s)
  end
end
end
