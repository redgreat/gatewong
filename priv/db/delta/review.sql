-- Approval covers one channel, both sides of the checkpoint and the entire live report.
-- Do not print endpoint URLs, audit payloads, credentials or per-secret hashes.
CREATE TEMP TABLE review_items ON COMMIT DROP AS
WITH snapshot AS (
    SELECT sha256(convert_to(jsonb_agg(to_jsonb(d) ORDER BY tbl)::text,'UTF8')) AS digest
    FROM delta_report d
)
SELECT n.id::text AS channel,e.review AS reason,o.config_version AS old_version,
    n.config_version AS new_version,n.status,e.scope,
    o.name<>n.name AS renamed,o.base_url<>n.base_url AS address_changed,
    o.protocol<>n.protocol AS protocol_changed,o.billing_mode<>n.billing_mode AS billing_changed,
    e.rotate AS credential_changed,n.secret_key_version AS source_key_version,
    coalesce(k.version,o.secret_key_version) AS destination_key_version,
    encode(sha256(convert_to(jsonb_build_array(s.digest,n.id,e.review,e.rotate,e.scope,
        coalesce(k.version,o.secret_key_version),to_jsonb(o),to_jsonb(p))::text,'UTF8')),'hex') AS fingerprint,
    false AS confirmed
FROM channel_edits e JOIN gw_old.channels o ON o.id=e.legacy_id
JOIN gatewong.channels n ON pg_temp.original('channels',n.id)=o.id
LEFT JOIN prior_seals p ON p.legacy_id=o.id
LEFT JOIN checked_channels k ON k.id=o.id AND k.version>0
CROSS JOIN snapshot s WHERE e.review IS NOT NULL;

-- Evidence is append-only. Only the latest revision for this exact snapshot is eligible.
ALTER TABLE review_items ADD COLUMN case_id text;
UPDATE review_items SET case_id=fingerprint WHERE reason='audit_conflict';
DO $$ BEGIN
    IF to_regclass('gw_cutover.channel_evidence') IS NOT NULL THEN
        UPDATE review_items i SET scope=i.scope||jsonb_build_object('evidence',e.record),
            fingerprint=encode(sha256(convert_to(jsonb_build_array(i.case_id,e.record)::text,'UTF8')),'hex')
        FROM (
            SELECT DISTINCT ON (channel,case_id) channel,case_id,
                jsonb_build_object('revision',revision,'reference',reference,'sha256',digest) AS record
            FROM gw_cutover.channel_evidence WHERE target='gatewong'::regnamespace
            ORDER BY channel,case_id,revision DESC
        ) e WHERE i.channel=e.channel AND i.case_id=e.case_id;
    END IF;
    IF to_regclass('gw_cutover.channel_reviews') IS NOT NULL THEN
        UPDATE review_items i SET confirmed=true FROM gw_cutover.channel_reviews r
        WHERE r.target='gatewong'::regnamespace AND r.channel=i.channel
          AND r.fingerprint=i.fingerprint AND r.applied_at IS NULL
          AND r.reason=i.reason AND to_jsonb(r)->'scope'=i.scope;
    END IF;
END $$;
SELECT channel,reason,old_version,new_version,status,scope,renamed,address_changed,
    protocol_changed,billing_changed,credential_changed,source_key_version,destination_key_version,
    fingerprint,confirmed FROM review_items ORDER BY channel;
