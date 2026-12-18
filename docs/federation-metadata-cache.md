# Federation metadata HTTP caching

Ontology/submission metadata can change independently of ontology-file processing. Its reads must not reuse an older successful snapshot or retain a candidate after synchronization rolls back.

This applies only while the metadata sync is on (`enable_metadata_sync`, checked per request); with it off, metadata reads keep the normal cache behavior.

The API middleware in lib/rack/federation_metadata_cache.rb uses Rack::Cache force-pass for metadata GET/HEAD routes, ignores old conditional validators, and sends no-store without Last-Modified/ETag/Expires. Existing server cache entries are bypassed. Ontology/submission collections and resources, metadata exports and contact/agent references use this policy. Class/term caching retains its existing behavior.

The EcoPortal UI installs its matching Faraday cache extension when client caching is enabled. It uses the pinned client's invalidate_cache request header internally before cache lookup. No-store API replies are not cached again. This handles ordinary reads following manual or nightly synchronization; it does not depend on the curator's refresh URL parameter or a whole-cache flush.

Agent references include the native `/Agents/:id` spelling as well as `/agents/:id` in both layers. Otherwise an ordinary edit or synchronization could update the stored Agent while a subsequent read retained its previous name.

Tests use the real Rack::Cache and UI Faraday::ObjectCache with already-warm entries, covering success and rollback with unchanged HTTP validators. The local acceptance also reads a candidate during a paused publication, forces compensation and confirms immediate normal API/UI reads of the restored description and last-success timestamp.

This cache policy increases metadata reads to the backing API. It does not add read snapshot isolation: a concurrent request can see the validated candidate while a synchronization is in progress. Failed candidate responses cannot persist in these caches after rollback.
