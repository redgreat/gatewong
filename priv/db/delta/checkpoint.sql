-- The first recovery also supports releases made by P19, which have no delta journal yet.
CREATE TABLE IF NOT EXISTS gw_cutover.recovered (
    target oid REFERENCES gw_cutover.runs(target),tbl text,rows bigint NOT NULL,digest text NOT NULL,
    recovered_at timestamptz NOT NULL DEFAULT transaction_timestamp(), PRIMARY KEY(target,tbl)
);
CREATE TABLE IF NOT EXISTS gw_cutover.request_ids (
    target oid REFERENCES gw_cutover.runs(target),request_id bigint,legacy_id text NOT NULL,
    PRIMARY KEY(target,request_id),UNIQUE(target,legacy_id)
);
COMMENT ON TABLE gw_cutover.recovered IS '运维_已核对的增量恢复检查点';
COMMENT ON COLUMN gw_cutover.recovered.target IS '切换目标模式OID';
COMMENT ON COLUMN gw_cutover.recovered.tbl IS '业务表名';
COMMENT ON COLUMN gw_cutover.recovered.rows IS '累计行数';
COMMENT ON COLUMN gw_cutover.recovered.digest IS '累计归一化摘要';
COMMENT ON COLUMN gw_cutover.recovered.recovered_at IS '最近一次恢复时间';
COMMENT ON TABLE gw_cutover.request_ids IS '运维_放行后新增请求的回切编号';
COMMENT ON COLUMN gw_cutover.request_ids.target IS '切换目标模式OID';
COMMENT ON COLUMN gw_cutover.request_ids.request_id IS '现行请求编号';
COMMENT ON COLUMN gw_cutover.request_ids.legacy_id IS '文本版请求编号';
DO $$ BEGIN
    IF EXISTS (SELECT FROM report r FULL JOIN pg_temp.table_report('gw_old',false) o USING(tbl)
        WHERE (r.rows,r.digest) IS DISTINCT FROM (o.rows,o.digest))
    THEN RAISE EXCEPTION 'recovered data mismatch'; END IF;
END $$;
INSERT INTO gw_cutover.request_ids
SELECT 'gatewong'::regnamespace,request_id,legacy_id FROM new_requests
ON CONFLICT(target,request_id) DO NOTHING;
INSERT INTO gw_cutover.recovered(target,tbl,rows,digest)
SELECT 'gatewong'::regnamespace,tbl,rows,digest FROM report
ON CONFLICT(target,tbl) DO UPDATE SET rows=excluded.rows,digest=excluded.digest,recovered_at=excluded.recovered_at
WHERE (recovered.rows,recovered.digest) IS DISTINCT FROM (excluded.rows,excluded.digest);
CREATE TABLE IF NOT EXISTS gw_cutover.config_ids (
    target oid REFERENCES gw_cutover.runs(target),entity text,new_id text,legacy_id text NOT NULL,
    PRIMARY KEY(target,entity,new_id),UNIQUE(target,entity,legacy_id)
);
COMMENT ON TABLE gw_cutover.config_ids IS '运维_放行后配置反向迁移编号';
COMMENT ON COLUMN gw_cutover.config_ids.target IS '目标模式OID';
COMMENT ON COLUMN gw_cutover.config_ids.entity IS '配置表名';
COMMENT ON COLUMN gw_cutover.config_ids.new_id IS '现行主键';
COMMENT ON COLUMN gw_cutover.config_ids.legacy_id IS '文本版主键';
INSERT INTO gw_cutover.config_ids
SELECT 'gatewong'::regnamespace,entity,new_id,old_id FROM new_config
ON CONFLICT(target,entity,new_id) DO NOTHING;
