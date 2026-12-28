-- Confirmation never changes either business schema.
CREATE TEMP TABLE decision ON COMMIT DROP AS
SELECT :'channel' AS channel, :'fingerprint' AS fingerprint, :'ticket' AS ticket;
DO $$ BEGIN
    IF EXISTS (SELECT FROM decision d JOIN review_items i USING(channel,fingerprint)
        WHERE i.reason='audit_conflict' AND NOT (i.scope ? 'evidence'))
    THEN RAISE EXCEPTION 'external channel evidence required'; END IF;
    IF NOT EXISTS (SELECT FROM decision d JOIN review_items i USING(channel,fingerprint)
        WHERE d.ticket ~ '^[a-zA-Z0-9][a-zA-Z0-9._/-]{0,95}$')
    THEN RAISE EXCEPTION 'invalid channel, fingerprint or review ticket'; END IF;
END $$;
CREATE TABLE IF NOT EXISTS gw_cutover.channel_reviews (
    target oid REFERENCES gw_cutover.runs(target),channel text,fingerprint text,
    reason text NOT NULL, ticket text NOT NULL, reviewer name NOT NULL DEFAULT session_user,
    confirmed_at timestamptz NOT NULL DEFAULT transaction_timestamp(),applied_at timestamptz,
    PRIMARY KEY(target,channel,fingerprint)
);
-- Preserve existing P23 decisions without fabricating the missing historical scope.
ALTER TABLE gw_cutover.channel_reviews ADD COLUMN IF NOT EXISTS scope jsonb;
COMMENT ON COLUMN gw_cutover.channel_reviews.scope IS '核对版本范围、缺失区间及留存审计计数';
COMMENT ON TABLE gw_cutover.channel_reviews IS '运维_早期渠道变更人工核对记录';
COMMENT ON COLUMN gw_cutover.channel_reviews.target IS '切换目标模式OID';
COMMENT ON COLUMN gw_cutover.channel_reviews.channel IS '现行渠道编号';
COMMENT ON COLUMN gw_cutover.channel_reviews.fingerprint IS '本次报告和渠道变更的核对摘要';
COMMENT ON COLUMN gw_cutover.channel_reviews.reason IS '核对原因';
COMMENT ON COLUMN gw_cutover.channel_reviews.ticket IS '外部证据编号';
COMMENT ON COLUMN gw_cutover.channel_reviews.reviewer IS '核对账号';
COMMENT ON COLUMN gw_cutover.channel_reviews.confirmed_at IS '确认时间';
COMMENT ON COLUMN gw_cutover.channel_reviews.applied_at IS '恢复提交事务时间';
INSERT INTO gw_cutover.channel_reviews(target,channel,fingerprint,reason,ticket,scope)
SELECT 'gatewong'::regnamespace,channel,fingerprint,i.reason,d.ticket,i.scope
FROM decision d JOIN review_items i USING(channel,fingerprint)
ON CONFLICT DO NOTHING;
DO $$ BEGIN
    IF NOT EXISTS (SELECT FROM decision d JOIN gw_cutover.channel_reviews r USING(channel,fingerprint,ticket)
        JOIN review_items i USING(channel,fingerprint)
        WHERE r.target='gatewong'::regnamespace AND r.applied_at IS NULL
          AND r.reason=i.reason AND r.scope=i.scope)
    THEN RAISE EXCEPTION 'conflicting or consumed confirmation'; END IF;
END $$;
