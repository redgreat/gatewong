BEGIN;
CREATE SCHEMA IF NOT EXISTS gatewong;

-- 业务表最后更新时间共用的触发器函数，每张业务表各挂一个 before update 触发器。
CREATE OR REPLACE FUNCTION gatewong.lastupdate() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    NEW.updated_at := current_timestamp;
    RETURN NEW;
END $$;
COMMENT ON FUNCTION gatewong.lastupdate() IS '业务表更新时间触发器函数';

-- 配置快照：单行表，配置按版本号原子替换，请求只读内存里的副本。
CREATE TABLE IF NOT EXISTS gatewong.snapshot (
    singleton boolean NOT NULL DEFAULT true,
    version bigint NOT NULL,
    config jsonb NOT NULL,
    CONSTRAINT pk_snapshot PRIMARY KEY (singleton),
    CONSTRAINT chk_snapshot_singleton CHECK (singleton),
    CONSTRAINT chk_snapshot_version CHECK (version >= 0),
    CONSTRAINT chk_snapshot_config CHECK (jsonb_typeof(config) = 'object')
);
INSERT INTO gatewong.snapshot (version, config) VALUES (0, '{}')
ON CONFLICT (singleton) DO NOTHING;

COMMENT ON TABLE gatewong.snapshot IS '目录_配置快照';
COMMENT ON COLUMN gatewong.snapshot.singleton IS '单行标记(恒为真)';
COMMENT ON COLUMN gatewong.snapshot.version IS '快照版本号';
COMMENT ON COLUMN gatewong.snapshot.config IS '快照配置内容';
COMMIT;
