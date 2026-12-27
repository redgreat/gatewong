BEGIN;
CREATE TABLE IF NOT EXISTS gatewong.providers (
    id text PRIMARY KEY,
    name text NOT NULL UNIQUE
);
CREATE TABLE IF NOT EXISTS gatewong.channels (
    id text PRIMARY KEY,
    provider_id text NOT NULL REFERENCES gatewong.providers(id),
    name text NOT NULL,
    protocol text NOT NULL DEFAULT 'openai_compatible' CHECK (protocol = 'openai_compatible'),
    base_url text NOT NULL,
    billing_mode text NOT NULL CHECK (billing_mode IN ('metered', 'subscription')),
    secret_ciphertext bytea NOT NULL,
    secret_nonce bytea NOT NULL CHECK (octet_length(secret_nonce) = 12),
    secret_key_version integer NOT NULL CHECK (secret_key_version > 0),
    config_version bigint NOT NULL DEFAULT 1,
    probe_generation bigint NOT NULL DEFAULT 0,
    verified_version bigint,
    tested_at timestamptz,
    probe_error text,
    status text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'active', 'disabled')),
    ever_activated boolean NOT NULL DEFAULT false,
    UNIQUE (provider_id, name)
);
CREATE TABLE IF NOT EXISTS gatewong.channel_models (
    id text PRIMARY KEY,
    channel_id text NOT NULL REFERENCES gatewong.channels(id) ON DELETE CASCADE,
    upstream_model text NOT NULL,
    capabilities jsonb NOT NULL DEFAULT '{}' CHECK (jsonb_typeof(capabilities) = 'object'),
    UNIQUE (channel_id, upstream_model)
);
CREATE TABLE IF NOT EXISTS gatewong.aliases (
    id text PRIMARY KEY,
    name text NOT NULL UNIQUE,
    current_revision bigint,
    published boolean NOT NULL DEFAULT false
);
CREATE TABLE IF NOT EXISTS gatewong.routes (
    alias_id text NOT NULL REFERENCES gatewong.aliases(id),
    channel_model_id text NOT NULL REFERENCES gatewong.channel_models(id),
    priority integer NOT NULL CHECK (priority >= 0),
    weight integer NOT NULL CHECK (weight > 0),
    PRIMARY KEY (alias_id, channel_model_id)
);
CREATE TABLE IF NOT EXISTS gatewong.alias_revisions (
    alias_id text NOT NULL REFERENCES gatewong.aliases(id),
    revision bigint NOT NULL,
    candidates jsonb NOT NULL CHECK (jsonb_typeof(candidates) = 'array'),
    published_by char(12) NOT NULL,
    published_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (alias_id, revision)
);
CREATE TABLE IF NOT EXISTS gatewong.admin_audit (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    actor_id char(12) NOT NULL,
    action text NOT NULL,
    object_id text NOT NULL,
    details jsonb NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now()
);

CREATE OR REPLACE VIEW gatewong.channel_details AS
SELECT id, provider_id, name, protocol, base_url, billing_mode, config_version, verified_version,
       tested_at, probe_error, status, ever_activated
FROM gatewong.channels;

CREATE OR REPLACE VIEW gatewong.draft_candidates AS
SELECT r.alias_id, r.channel_model_id, r.priority, r.weight, m.upstream_model, m.capabilities,
       c.id AS channel_id, c.status, coalesce(c.verified_version = c.config_version, false) AS verified
FROM gatewong.routes r JOIN gatewong.channel_models m ON m.id = r.channel_model_id
JOIN gatewong.channels c ON c.id = m.channel_id;

CREATE OR REPLACE VIEW gatewong.live_candidates AS
SELECT a.id AS alias_id, a.name, a.current_revision, c.id AS channel_id,
       c.status = 'active' AND coalesce(c.verified_version = c.config_version, false) AS available,
       candidate || jsonb_build_object('base_url', c.base_url, 'protocol', c.protocol,
           'config_version', c.config_version, 'billing_mode', c.billing_mode) AS candidate
FROM gatewong.aliases a JOIN gatewong.alias_revisions rev
    ON rev.alias_id = a.id AND rev.revision = a.current_revision
CROSS JOIN LATERAL jsonb_array_elements(rev.candidates) AS candidate
JOIN gatewong.channels c ON c.id = candidate->>'channel_id'
WHERE a.published;

CREATE OR REPLACE FUNCTION gatewong.refresh_catalog() RETURNS void LANGUAGE sql AS $$
    UPDATE gatewong.snapshot
    SET version = version + 1,
        config = jsonb_set(config, '{aliases}', (
            SELECT coalesce(jsonb_object_agg(name, entry), '{}'::jsonb) FROM (
                SELECT name, jsonb_build_object('id', alias_id, 'revision', current_revision,
                    'candidates', jsonb_agg(candidate ORDER BY
                        (candidate->>'priority')::integer, candidate->>'channel_model_id')) AS entry
                FROM gatewong.live_candidates WHERE available
                GROUP BY name, alias_id, current_revision
            ) AS published
        ))
    WHERE singleton;
    SELECT pg_notify('gatewong_snapshot', '');
$$;

COMMIT;
