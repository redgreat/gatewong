-- The journal lives outside both application schemas and survives a client restart.
CREATE SCHEMA IF NOT EXISTS gw_cutover;
REVOKE ALL ON SCHEMA gw_cutover FROM PUBLIC;
CREATE TABLE IF NOT EXISTS gw_cutover.runs (
    target oid PRIMARY KEY, source oid NOT NULL, runtime oid NOT NULL,
    phase text NOT NULL CHECK (phase IN ('frozen','accepted','released','rolled_back')),
    started_at timestamptz NOT NULL DEFAULT clock_timestamp(), changed_at timestamptz,
    accepted_alias text, acceptance_request bigint
);
CREATE TABLE IF NOT EXISTS gw_cutover.baseline (
    target oid REFERENCES gw_cutover.runs(target), tbl text, rows bigint NOT NULL, digest text NOT NULL,
    PRIMARY KEY(target,tbl)
);
CREATE OR REPLACE FUNCTION gw_cutover.stop_write() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION 'gatewong cutover: writes frozen' USING ERRCODE='25006';
END $$;
INSERT INTO gw_cutover.runs(target,source,runtime,phase)
SELECT 'gatewong'::regnamespace,'gw_old'::regnamespace,oid,'frozen' FROM operator_role;
INSERT INTO gw_cutover.baseline SELECT 'gatewong'::regnamespace,* FROM report;
DO $$
DECLARE t record;
BEGIN
    FOR t IN SELECT schemaname,tablename FROM pg_tables WHERE schemaname IN ('gw_old','gatewong') LOOP
        EXECUTE format('CREATE TRIGGER gw_cutover_stop BEFORE INSERT OR UPDATE OR DELETE OR TRUNCATE
            ON %I.%I FOR EACH STATEMENT EXECUTE FUNCTION gw_cutover.stop_write()',t.schemaname,t.tablename);
        EXECUTE format('ALTER TABLE %I.%I ENABLE ALWAYS TRIGGER gw_cutover_stop',t.schemaname,t.tablename);
    END LOOP;
END $$;
