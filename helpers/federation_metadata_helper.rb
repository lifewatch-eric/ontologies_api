require 'sinatra/base'

module Sinatra
  module Helpers
    module FederationMetadataHelper
      def federation_context(submission)
        LinkedData::Services::Federation::Context.new(submission)
      end

      def protect_federation_metadata!(submission)
        original = submission
        submission = LinkedData::Services::Federation::FieldPolicy.with_all_languages do
          OntologySubmission.find(submission.id).include(OntologySubmission.attributes).first
        end
        context = federation_context(submission)
        proposed = nil
        if params.key?('pullLocation')
          pointer = submission.pullLocation
          begin
            submission.pullLocation = params['pullLocation'].to_s.empty? ? nil : RDF::URI.new(params['pullLocation'])
            proposed = federation_context(submission)
          ensure
            submission.pullLocation = pointer
          end
        end
        filtered = LinkedData::Services::Federation::EditPolicy.filter(submission, params,
          context: context, proposed_context: proposed)
        params.replace(filtered)
        if params.key?('pullLocation') && params['pullLocation'].to_s != submission.pullLocation.to_s
          original.metadataSyncedAt = nil
          original.metadataSyncSource = nil
          original.metadataSyncError = nil
          original.metadataSyncRevision = SecureRandom.uuid
        end
      rescue LinkedData::Services::Federation::EditPolicy::Rejected
        error 409, {error_code: 'canonical_metadata_read_only'}
      end

      def reject_federation_provenance!
        fields = LinkedData::Services::Federation::MetadataSync::PROVENANCE_FIELDS
        error 422, {error_code: 'synchronization_provenance_read_only'} if params.keys.any? { |key| fields.include?(key.to_sym) }
      end

      def protect_federated_creation!(ontology, submission_id)
        candidate = OntologySubmission.new(ontology: ontology, submissionId: submission_id)
        candidate.pullLocation = RDF::URI.new(params['pullLocation']) if params['pullLocation']
        if federation_context(candidate).managed?
          error 409, {error_code: 'submission_correspondence_required'}
        end
      end

      def federation_submission
        ontology = Ontology.find(params['acronym']).include(:acronym, :administeredBy, :acl, :viewingRestriction).first
        error 404, {error_code: 'ontology_not_found'} unless ontology
        check_access(ontology)
        submission = ontology.submission(params['ontology_submission_id'])
        error 404, {error_code: 'submission_not_found'} unless submission
        submission.bring(*OntologySubmission.attributes)
        [ontology, submission]
      end
    end
  end
end

helpers Sinatra::Helpers::FederationMetadataHelper
