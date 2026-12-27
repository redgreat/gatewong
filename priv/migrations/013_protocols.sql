BEGIN;
-- Native upstream protocols. The gateway's public contract stays Chat
-- Completions; each adapter translates to and from its vendor's wire format.
ALTER TABLE gatewong.channels DROP CONSTRAINT IF EXISTS chk_channels_protocol;
ALTER TABLE gatewong.channels DROP CONSTRAINT IF EXISTS channels_protocol_check;
ALTER TABLE gatewong.channels ADD CONSTRAINT chk_channels_protocol CHECK (
    protocol IN ('openai_compatible','openai_responses','anthropic_messages','gemini'));

-- The vendor's own request number, captured from the response header. It is the
-- join key for offline reconciliation against a vendor billing statement.
ALTER TABLE gatewong.attempts ADD COLUMN IF NOT EXISTS upstream_request_id text;
COMMENT ON COLUMN gatewong.attempts.upstream_request_id IS '上游请求编号(对账关联键)';
COMMIT;
