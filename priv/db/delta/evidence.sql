-- Only the reference and SHA-256 of the local evidence file cross the client boundary.
CREATE TABLE IF NOT EXISTS gw_cutover.channel_evidence (
    target oid REFERENCES gw_cutover.runs(target), channel text, case_id text, revision bigint,
    parent text NOT NULL, reference text NOT NULL, digest text NOT NULL,
    submitted_by name NOT NULL DEFAULT session_user, submitted_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY(target,channel,case_id,revision)
);
COMMENT ON TABLE gw_cutover.channel_evidence IS '运维_渠道审计矛盾外部证据版本';
COMMENT ON COLUMN gw_cutover.channel_evidence.target IS '切换目标模式OID';
COMMENT ON COLUMN gw_cutover.channel_evidence.channel IS '现行渠道编号';
COMMENT ON COLUMN gw_cutover.channel_evidence.case_id IS '证据补录前的冲突指纹';
COMMENT ON COLUMN gw_cutover.channel_evidence.revision IS '证据版本号';
COMMENT ON COLUMN gw_cutover.channel_evidence.parent IS '补录时核对指纹';
COMMENT ON COLUMN gw_cutover.channel_evidence.reference IS '外部证据编号';
COMMENT ON COLUMN gw_cutover.channel_evidence.digest IS '证据文件SHA256';
COMMENT ON COLUMN gw_cutover.channel_evidence.submitted_by IS '补录账号';
COMMENT ON COLUMN gw_cutover.channel_evidence.submitted_at IS '补录时间';
CREATE TEMP TABLE submission ON COMMIT DROP AS
SELECT :'channel' AS channel, :'fingerprint' AS parent, :'ticket' AS reference, :'evidence' AS digest;
DO $$
DECLARE d record; latest record;
BEGIN
    SELECT s.*,i.case_id,i.fingerprint INTO d FROM submission s JOIN review_items i USING(channel)
    WHERE i.reason='audit_conflict' AND s.reference ~ '^[a-zA-Z0-9][a-zA-Z0-9._/-]{0,95}$'
        AND s.digest ~ '^[0-9a-f]{64}$';
    IF NOT FOUND THEN RAISE EXCEPTION 'invalid channel conflict or evidence'; END IF;
    SELECT * INTO latest FROM gw_cutover.channel_evidence e
    WHERE e.target='gatewong'::regnamespace AND e.channel=d.channel AND e.case_id=d.case_id
    ORDER BY revision DESC LIMIT 1;
    IF FOUND AND (latest.digest,latest.reference)=(d.digest,d.reference)
       AND d.parent IN (latest.parent,d.fingerprint) THEN RETURN; END IF;
    IF d.parent<>d.fingerprint THEN RAISE EXCEPTION 'stale evidence fingerprint'; END IF;
    INSERT INTO gw_cutover.channel_evidence(target,channel,case_id,revision,parent,reference,digest)
    VALUES ('gatewong'::regnamespace,d.channel,d.case_id,coalesce(latest.revision,0)+1,d.parent,d.reference,d.digest);
END $$;
