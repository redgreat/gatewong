-- Keep private ciphertext fingerprints for both AADs. Business digests deliberately omit them.
CREATE TABLE IF NOT EXISTS gw_cutover.channel_seals (
    target oid REFERENCES gw_cutover.runs(target), legacy_id text,
    frozen bytea NOT NULL, live bytea NOT NULL, PRIMARY KEY(target,legacy_id)
);
COMMENT ON TABLE gw_cutover.channel_seals IS '运维_切换或上次成功恢复时的渠道密文摘要';
COMMENT ON COLUMN gw_cutover.channel_seals.target IS '切换目标模式OID';
COMMENT ON COLUMN gw_cutover.channel_seals.legacy_id IS '渠道文本主键';
COMMENT ON COLUMN gw_cutover.channel_seals.frozen IS '冻结库密文摘要';
COMMENT ON COLUMN gw_cutover.channel_seals.live IS '现行库密文摘要';
INSERT INTO gw_cutover.channel_seals AS s
SELECT 'gatewong'::regnamespace,o.id,
    sha256(o.secret_ciphertext||o.secret_nonce||int4send(o.secret_key_version)),
    sha256(n.secret_ciphertext||n.secret_nonce||int4send(n.secret_key_version))
FROM gatewong.channels n JOIN gw_old.channels o ON o.id=pg_temp.original('channels',n.id)
ON CONFLICT(target,legacy_id) DO UPDATE SET frozen=excluded.frozen,live=excluded.live
WHERE (s.frozen,s.live) IS DISTINCT FROM (excluded.frozen,excluded.live);
