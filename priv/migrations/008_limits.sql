BEGIN;
CREATE TABLE IF NOT EXISTS gatewong.key_limits (
    key_id text PRIMARY KEY REFERENCES gatewong.api_keys(id),
    rpm integer NOT NULL CHECK (rpm >= 0),
    tpm bigint NOT NULL CHECK (tpm >= 0),
    concurrency integer NOT NULL CHECK (concurrency >= 0)
);
CREATE TABLE IF NOT EXISTS gatewong.budget_rules (
    key_id text REFERENCES gatewong.api_keys(id),
    currency text CHECK (currency ~ '^[A-Z]{3}$'),
    mode text NOT NULL CHECK (mode IN ('hard','soft','off')),
    ceiling numeric(28,8) NOT NULL CHECK (ceiling >= 0),
    PRIMARY KEY(key_id,currency)
);
CREATE TABLE IF NOT EXISTS gatewong.budget_buckets (
    key_id text, currency text, period date,
    spent numeric(28,8) NOT NULL DEFAULT 0 CHECK (spent >= 0),
    reserved numeric(28,8) NOT NULL DEFAULT 0 CHECK (reserved >= 0),
    PRIMARY KEY(key_id,currency,period),
    FOREIGN KEY(key_id,currency) REFERENCES gatewong.budget_rules(key_id,currency)
);
CREATE TABLE IF NOT EXISTS gatewong.reservations (
    request_id text, seq integer, key_id text NOT NULL, currency text NOT NULL, period date NOT NULL,
    amount numeric(28,8) NOT NULL CHECK (amount >= 0),
    state text NOT NULL DEFAULT 'held' CHECK (state IN ('held','settled','released','review')),
    PRIMARY KEY(request_id,seq),
    FOREIGN KEY(request_id,seq) REFERENCES gatewong.attempts(request_id,seq),
    FOREIGN KEY(key_id,currency,period) REFERENCES gatewong.budget_buckets(key_id,currency,period)
);
CREATE OR REPLACE VIEW gatewong.budget_status AS
SELECT r.key_id,r.currency,r.mode,r.ceiling::text AS ceiling,d.period,
       coalesce(b.spent,0)::text AS spent, coalesce(b.reserved,0)::text AS reserved,
       coalesce(b.spent,0)+coalesce(b.reserved,0) >= r.ceiling AS at_limit
FROM gatewong.budget_rules r
CROSS JOIN (SELECT date_trunc('month',now() AT TIME ZONE 'Asia/Shanghai')::date AS period) d
LEFT JOIN gatewong.budget_buckets b ON b.key_id=r.key_id AND b.currency=r.currency AND b.period=d.period;
COMMIT;
