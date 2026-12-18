module Rack
  class FederationMetadataCache
    METADATA_PATH = %r{
      \A/(?:
        ontologies(?:/[^/]+(?:/(?:latest_submission|submissions)(?:/\d+)?)?)?
        | submissions
        | (?:contacts|[Aa]gents)(?:/[^/]+)?
      )(?:/(?:datacite_metadata_json|ecoportal_metadata_json))?/?\z
    }x.freeze

    # enabled: callable checked per request; with the sync off, metadata reads keep the normal cache.
    def initialize(app, enabled:)
      @app = app
      @enabled = enabled
    end

    def call(env)
      return @app.call(env) unless @enabled.call && %w[GET HEAD].include?(env['REQUEST_METHOD']) && METADATA_PATH.match?(env['PATH_INFO'])

      # Metadata publication and rollback can share the same second-level cache validator.
      env = env.merge('rack-cache.force-pass' => true)
      env.delete('HTTP_IF_MODIFIED_SINCE')
      env.delete('HTTP_IF_NONE_MATCH')
      status, headers, body = @app.call(env)
      headers = headers.reject { |name, _| %w[cache-control last-modified etag expires].include?(name.downcase) }
      headers['cache-control'] = 'no-store'
      [status, headers, body]
    end
  end
end
