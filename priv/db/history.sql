CREATE SCHEMA IF NOT EXISTS gatewong;
CREATE TABLE IF NOT EXISTS gatewong.schema_migrations (
    version integer CONSTRAINT pk_schema_migrations PRIMARY KEY CHECK (version > 0),
    filename text NOT NULL UNIQUE,
    checksum text NOT NULL CHECK (checksum ~ '^[0-9a-f]{64}$'),
    applied_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    applied_by text NOT NULL DEFAULT session_user,
    origin text NOT NULL CHECK (origin IN ('upgrade','baseline'))
);
COMMENT ON TABLE gatewong.schema_migrations IS '系统域_数据库迁移历史';
COMMENT ON COLUMN gatewong.schema_migrations.version IS '迁移版本';
COMMENT ON COLUMN gatewong.schema_migrations.filename IS '原始文件名';
COMMENT ON COLUMN gatewong.schema_migrations.checksum IS '原始文件 SHA-256';
COMMENT ON COLUMN gatewong.schema_migrations.applied_at IS '登记时间';
COMMENT ON COLUMN gatewong.schema_migrations.applied_by IS '登记角色';
COMMENT ON COLUMN gatewong.schema_migrations.origin IS '执行迁移或已有库接管';
