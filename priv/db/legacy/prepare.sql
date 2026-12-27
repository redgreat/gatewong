-- Lock all source rows before introspection. Require ownership and full visibility.
SET LOCAL row_security = off;
\if :preflight
-- The repeatable-read snapshot is sufficient for preflight.
\else
DO $$
DECLARE t record;
BEGIN
    FOR t IN SELECT tablename FROM pg_tables WHERE schemaname='gatewong' ORDER BY tablename LOOP
        EXECUTE format('LOCK TABLE gatewong.%I IN ACCESS EXCLUSIVE MODE', t.tablename);
    END LOOP;
END $$;
\endif
DO $$ BEGIN
    IF NOT EXISTS (SELECT FROM gatewong.snapshot WHERE singleton) THEN
        RAISE EXCEPTION 'missing legacy snapshot';
    END IF;
END $$;
SELECT EXISTS (SELECT FROM pg_attribute WHERE attrelid='gatewong.attempts'::regclass
    AND attname='upstream_request_id' AND NOT attisdropped) AS protocols \gset
SAVEPOINT expected_schema;
CREATE SCHEMA gw_expected;
