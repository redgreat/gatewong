BEGIN;
ALTER TABLE gatewong.attempts ADD COLUMN IF NOT EXISTS failure_reason text;
COMMENT ON COLUMN gatewong.attempts.failure_reason IS '失败原因(connection_failed/credentials/http_429等)';

ALTER TABLE gatewong.requests ADD COLUMN IF NOT EXISTS frozen_prices jsonb;
COMMENT ON COLUMN gatewong.requests.frozen_prices IS '准入时冻结的各渠道模型价格';
COMMIT;
