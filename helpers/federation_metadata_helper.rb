require 'sinatra/base'
require 'json'

module Sinatra
  module Helpers
    module FederationMetadataHelper
      def federation_context(submission)
        LinkedData::Services::Federation::Context.new(submission)
      end

      def federation_enabled?
        LinkedData::Services::Federation.enabled?
      end

      def protect_federation_metadata!(submission)
        return protect_unsynced_metadata!(submission) unless federation_enabled?
        original = submission
        submission = LinkedData::Services::Federation::FieldPolicy.with_all_languages do
          OntologySubmission.find(submission.id).include(OntologySubmission.attributes).first
        end
        context = federation_context(submission)
        policy = LinkedData::Services::Federation::Correspondence
        current_source = policy.expected_uri(submission, context.source)
        proposed_source = current_source
        proposed = nil
        if params.key?('pullLocation')
          pointer = submission.pullLocation
          begin
            submission.pullLocation = params['pullLocation'].to_s.empty? ? nil : RDF::URI.new(params['pullLocation'])
            proposed = federation_context(submission)
            proposed_source = policy.expected_uri(submission, proposed.source)
          ensure
            submission.pullLocation = pointer
          end
        end
        filtered = LinkedData::Services::Federation::EditPolicy.filter(submission, params,
          context: context, proposed_context: proposed)
        params.replace(filtered)
        pointer_changed = params.key?('pullLocation') && params['pullLocation'].to_s != submission.pullLocation.to_s
        id_changed = params.key?('submissionId') && params['submissionId'].to_i != submission.submissionId
        ontology_changed = params.key?('ontology') && params['ontology'].to_s != submission.ontology.id.to_s
        if id_changed || ontology_changed || (pointer_changed && (current_source.nil? || current_source != proposed_source))
          clear_federation_approval(original)
        end
      rescue LinkedData::Services::Federation::EditPolicy::Rejected
        error 409, {error_code: 'canonical_metadata_read_only'}
      end

      # Sync off: no Context or store read. Provenance stays read-only, and an earlier approval is dropped
      # when the source or identity changes, since it is bound to the canonical ontology and would still match.
      def protect_unsynced_metadata!(submission)
        LinkedData::Services::Federation::EditPolicy.filter(submission, params, context: nil)
        return if submission.metadataSyncSource.to_s.empty? && submission.metadataSyncApprovedSource.to_s.empty?
        changed = (params.key?('pullLocation') && params['pullLocation'].to_s != submission.pullLocation.to_s) ||
          (params.key?('submissionId') && params['submissionId'].to_i != submission.submissionId) ||
          (params.key?('ontology') && params['ontology'].to_s != submission.ontology.id.to_s)
        clear_federation_approval(submission) if changed
      rescue LinkedData::Services::Federation::EditPolicy::Rejected
        error 409, {error_code: 'canonical_metadata_read_only'}
      end

      def clear_federation_approval(submission)
        submission.metadataSyncedAt = nil
        submission.metadataSyncSource = nil
        submission.metadataSyncError = nil
        submission.metadataSyncApprovedSource = nil
        submission.metadataSyncRevision = SecureRandom.uuid
      end

      def reject_federation_provenance!
        fields = LinkedData::Services::Federation::MetadataSync::PROVENANCE_FIELDS
        error 422, {error_code: 'synchronization_provenance_read_only'} if params.keys.any? { |key| fields.include?(key.to_sym) }
      end

      def protect_federated_creation!(ontology, submission_id)
        return unless federation_enabled?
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

      def federation_latest_submission_id(ontology)
        ontology.latest_submission(status: :any)&.submissionId
      end

      # Only the latest submission follows the canonical portal (as in the nightly job), so older
      # versions keep their own version, dates and description.
      def require_latest_federation_submission!(ontology, submission)
        latest = federation_latest_submission_id(ontology)
        return if latest.nil? || latest == submission.submissionId
        error 409, {error_code: 'not_latest_submission', latest_submission_id: latest}
      end

      def require_federation_enabled!
        error 409, {error_code: 'sync_disabled'} unless federation_enabled?
      end

      # Sync off: the status of a submission with no canonical source, so the UI locks nothing.
      def federation_unsynced_status(submission)
        {state: :disabled, source: nil, managed_fields: [], last_synced_at: submission.metadataSyncedAt,
         correspondence_confirmed: false, error_code: nil}
      end

      def federation_payload(result)
        # The linked-data serializer treats Symbol values as resources.
        ::JSON.parse(::JSON.generate(result.to_h))
      end

      def federation_sync_reply(result)
        payload = result.to_h.except(:cleared_fields) # Logged server-side only.
        failure = payload[:error_code]
        code = if failure.nil?
                 200
               elsif %i[submission_correspondence_required review_expired sync_in_progress source_changed local_metadata_changed].include?(failure)
                 409
               elsif %i[invalid_source_metadata incomplete_source_metadata source_visibility_conflict].include?(failure)
                 422
               else
                 503
               end
        reply code, federation_payload(payload)
      end
    end
  end
end

helpers Sinatra::Helpers::FederationMetadataHelper
