BEGIN;
ALTER TABLE gatewong.jobs DROP CONSTRAINT IF EXISTS chk_jobs_kind,
    DROP CONSTRAINT IF EXISTS chk_jobs_payload;
ALTER TABLE gatewong.jobs ADD CONSTRAINT chk_jobs_kind CHECK (kind IN ('probe','daily','repair')),
    ADD CONSTRAINT chk_jobs_payload CHECK (
        (kind='probe' AND channel_id IS NOT NULL AND config_version IS NOT NULL AND report_day IS NULL)
        OR (kind='daily' AND report_day IS NOT NULL AND channel_id IS NULL)
        OR (kind='repair' AND channel_id IS NULL AND report_day IS NULL AND config_version IS NULL));

-- 对账单行：离线对账时导入的厂商账单明细。
CREATE TABLE IF NOT EXISTS gatewong.statement_lines (
    id bigint GENERATED ALWAYS AS IDENTITY,
    inserttime timestamptz NOT NULL DEFAULT now(),
    request_id bigint NOT NULL,
    seq integer NOT NULL,
    channel_id char(12) NOT NULL,
    currency text NOT NULL,
    amount numeric(28,8) NOT NULL,
    evidence text NOT NULL,
    actor_id char(12) NOT NULL,
    CONSTRAINT pk_statement_lines PRIMARY KEY (id),
    CONSTRAINT uni_statement_lines_request_seq UNIQUE (request_id, seq),
    CONSTRAINT uni_statement_lines_channel_evidence UNIQUE (channel_id, evidence),
    CONSTRAINT fk_statement_lines_request_seq FOREIGN KEY (request_id, seq)
        REFERENCES gatewong.attempts(request_id, seq) ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT fk_statement_lines_channel FOREIGN KEY (channel_id)
        REFERENCES gatewong.channels(id) ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT chk_statement_lines_currency CHECK (currency ~ '^[A-Z]{3}$'),
    CONSTRAINT chk_statement_lines_amount CHECK (amount >= 0)
);
CREATE INDEX IF NOT EXISTS non_reservations_unresolved ON gatewong.reservations (request_id, seq)
    WHERE state IN ('held', 'review');

COMMENT ON TABLE gatewong.statement_lines IS '流水_对账单行';
COMMENT ON COLUMN gatewong.statement_lines.id IS '自增主键';
COMMENT ON COLUMN gatewong.statement_lines.inserttime IS '写入时间';
COMMENT ON COLUMN gatewong.statement_lines.request_id IS '请求ID';
COMMENT ON COLUMN gatewong.statement_lines.seq IS '尝试序号';
COMMENT ON COLUMN gatewong.statement_lines.channel_id IS '渠道ID';
COMMENT ON COLUMN gatewong.statement_lines.currency IS '币种';
COMMENT ON COLUMN gatewong.statement_lines.amount IS '账单金额';
COMMENT ON COLUMN gatewong.statement_lines.evidence IS '账单凭证号';
COMMENT ON COLUMN gatewong.statement_lines.actor_id IS '导入人';

-- A review with no evidence is intentionally dormant. Only new evidence or
-- a known charge/rejection makes it eligible for another budget adjustment.
CREATE OR REPLACE VIEW gatewong.repair_queue AS
SELECT k.tenant_id,q.request_id,q.seq FROM (
    SELECT request_id,seq FROM gatewong.attempts
    WHERE finished_at IS NULL AND started_at < now()-interval '5 minutes'
    UNION
    SELECT b.request_id,b.seq FROM gatewong.reservations b
    JOIN gatewong.attempts a USING(request_id,seq)
    LEFT JOIN gatewong.cost_entries c ON c.request_id=b.request_id AND c.seq=b.seq AND c.kind='purchase'
    LEFT JOIN gatewong.corrections x ON x.request_id=b.request_id AND x.seq=b.seq
    WHERE b.state IN ('held','review') AND a.finished_at IS NOT NULL AND
      (b.state='held' OR x.amount IS NOT NULL OR c.amount IS NOT NULL OR
       a.failure_reason IN ('connection_failed','credentials','http_400','http_429'))
    UNION
    SELECT s.request_id,s.seq FROM gatewong.statement_lines s
    LEFT JOIN gatewong.corrections x USING(request_id,seq)
    WHERE x.request_id IS NULL
) q JOIN gatewong.requests r ON r.id=q.request_id JOIN gatewong.api_keys k ON k.id=r.key_id;

COMMENT ON VIEW gatewong.repair_queue IS '待修复队列视图';
COMMIT;
