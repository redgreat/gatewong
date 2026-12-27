BEGIN;
CREATE SCHEMA IF NOT EXISTS gatewong;
CREATE TABLE IF NOT EXISTS gatewong.snapshot (
    singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
    version bigint NOT NULL CHECK (version >= 0),
    config jsonb NOT NULL CHECK (jsonb_typeof(config) = 'object')
);
INSERT INTO gatewong.snapshot (version, config) VALUES (0, '{}')
ON CONFLICT (singleton) DO NOTHING;
COMMIT;
