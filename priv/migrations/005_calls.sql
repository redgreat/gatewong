BEGIN;
-- 请求：一次调用方请求，主键由数据库自增生成，x-request-id 回传给调用方。
CREATE TABLE IF NOT EXISTS gatewong.requests (
    id bigint GENERATED ALWAYS AS IDENTITY,
    inserttime timestamptz NOT NULL DEFAULT now(),
    key_id char(12) NOT NULL,
    owner_id char(12) NOT NULL,
    alias_id char(12) NOT NULL,
    revision bigint NOT NULL,
    started_at timestamptz NOT NULL DEFAULT now(),
    status text NOT NULL DEFAULT 'running',
    CONSTRAINT pk_requests PRIMARY KEY (id),
    CONSTRAINT fk_requests_key FOREIGN KEY (key_id)
        REFERENCES gatewong.api_keys(id) ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT fk_requests_alias_revision FOREIGN KEY (alias_id, revision)
        REFERENCES gatewong.alias_revisions(alias_id, revision) ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT chk_requests_status CHECK (status IN ('running', 'completed', 'failed', 'interrupted'))
);

-- 尝试：一次上游调用，seq 区分同一请求内的重试。
CREATE TABLE IF NOT EXISTS gatewong.attempts (
    id bigint GENERATED ALWAYS AS IDENTITY,
    inserttime timestamptz NOT NULL DEFAULT now(),
    request_id bigint NOT NULL,
    seq integer NOT NULL,
    channel_model_id char(12) NOT NULL,
    config_version bigint NOT NULL,
    started_at timestamptz NOT NULL DEFAULT now(),
    finished_at timestamptz,
    status text NOT NULL DEFAULT 'running',
    first_content_ms bigint,
    usage jsonb,
    CONSTRAINT pk_attempts PRIMARY KEY (id),
    CONSTRAINT uni_attempts_request_seq UNIQUE (request_id, seq),
    CONSTRAINT fk_attempts_request FOREIGN KEY (request_id)
        REFERENCES gatewong.requests(id) ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT fk_attempts_channel_model FOREIGN KEY (channel_model_id)
        REFERENCES gatewong.channel_models(id) ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT chk_attempts_status CHECK (status IN ('running', 'completed', 'failed', 'interrupted'))
);
CREATE INDEX IF NOT EXISTS non_attempts_model_time ON gatewong.attempts (channel_model_id, started_at);
CREATE INDEX IF NOT EXISTS non_attempts_open ON gatewong.attempts (started_at) WHERE finished_at IS NULL;
CREATE INDEX IF NOT EXISTS non_requests_key_time ON gatewong.requests (key_id, started_at);

COMMENT ON TABLE gatewong.requests IS '流水_请求';
COMMENT ON COLUMN gatewong.requests.id IS '请求ID(自增,回传为x-request-id)';
COMMENT ON COLUMN gatewong.requests.inserttime IS '写入时间';
COMMENT ON COLUMN gatewong.requests.key_id IS '访问密钥ID';
COMMENT ON COLUMN gatewong.requests.owner_id IS '归属用户ID';
COMMENT ON COLUMN gatewong.requests.alias_id IS '模型别名ID';
COMMENT ON COLUMN gatewong.requests.revision IS '别名发布版本号';
COMMENT ON COLUMN gatewong.requests.started_at IS '请求开始时间';
COMMENT ON COLUMN gatewong.requests.status IS '请求状态(running进行中/completed完成/failed失败/interrupted中断)';

COMMENT ON TABLE gatewong.attempts IS '流水_上游尝试';
COMMENT ON COLUMN gatewong.attempts.id IS '自增主键';
COMMENT ON COLUMN gatewong.attempts.inserttime IS '写入时间';
COMMENT ON COLUMN gatewong.attempts.request_id IS '请求ID';
COMMENT ON COLUMN gatewong.attempts.seq IS '尝试序号(从1开始)';
COMMENT ON COLUMN gatewong.attempts.channel_model_id IS '渠道模型ID';
COMMENT ON COLUMN gatewong.attempts.config_version IS '投递时的渠道配置版本号';
COMMENT ON COLUMN gatewong.attempts.started_at IS '尝试开始时间';
COMMENT ON COLUMN gatewong.attempts.finished_at IS '尝试结束时间';
COMMENT ON COLUMN gatewong.attempts.status IS '尝试状态(running进行中/completed完成/failed失败/interrupted中断)';
COMMENT ON COLUMN gatewong.attempts.first_content_ms IS '首字节耗时(毫秒)';
COMMENT ON COLUMN gatewong.attempts.usage IS '上游返回的用量';
COMMIT;
