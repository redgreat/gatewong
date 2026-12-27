BEGIN;
CREATE TABLE IF NOT EXISTS gatewong.requests (
    id text PRIMARY KEY,
    key_id text NOT NULL REFERENCES gatewong.api_keys(id),
    owner_id char(12) NOT NULL,
    alias_id text NOT NULL,
    revision bigint NOT NULL,
    started_at timestamptz NOT NULL DEFAULT now(),
    status text NOT NULL DEFAULT 'running',
    FOREIGN KEY (alias_id, revision) REFERENCES gatewong.alias_revisions(alias_id, revision)
);
CREATE TABLE IF NOT EXISTS gatewong.attempts (
    request_id text REFERENCES gatewong.requests(id),
    seq integer NOT NULL,
    channel_model_id text NOT NULL REFERENCES gatewong.channel_models(id),
    config_version bigint NOT NULL,
    started_at timestamptz NOT NULL DEFAULT now(),
    finished_at timestamptz,
    status text NOT NULL DEFAULT 'running',
    first_content_ms bigint,
    usage jsonb,
    PRIMARY KEY (request_id, seq)
);
CREATE INDEX IF NOT EXISTS requests_key_time ON gatewong.requests(key_id, started_at);
CREATE INDEX IF NOT EXISTS attempts_model_time ON gatewong.attempts(channel_model_id, started_at);
CREATE INDEX IF NOT EXISTS attempts_open ON gatewong.attempts(started_at) WHERE finished_at IS NULL;
COMMIT;
