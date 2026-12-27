BEGIN;
ALTER TABLE gatewong.attempts ADD COLUMN IF NOT EXISTS failure_reason text;
ALTER TABLE gatewong.requests ADD COLUMN IF NOT EXISTS frozen_prices jsonb;
COMMIT;
