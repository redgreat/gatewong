GRANT USAGE ON SCHEMA gatewong TO :"runtime";
GRANT USAGE, SELECT ON SEQUENCE gatewong.pr, gatewong.ch, gatewong.cm, gatewong.al,
    gatewong.ak, gatewong.pp, gatewong.pv TO :"runtime";
GRANT SELECT, UPDATE ON gatewong.snapshot TO :"runtime";
GRANT SELECT, INSERT ON gatewong.providers, gatewong.channel_models, gatewong.alias_revisions
    TO :"runtime";
GRANT SELECT, INSERT, UPDATE ON gatewong.aliases TO :"runtime";
GRANT SELECT, INSERT, DELETE ON gatewong.routes TO :"runtime";
GRANT SELECT, INSERT, UPDATE, DELETE ON gatewong.channels TO :"runtime";
GRANT SELECT ON gatewong.channel_details, gatewong.draft_candidates, gatewong.live_candidates
    TO :"runtime";
GRANT SELECT, INSERT, UPDATE ON gatewong.api_keys TO :"runtime";
GRANT SELECT, INSERT, DELETE ON gatewong.key_aliases TO :"runtime";
GRANT SELECT ON gatewong.key_details TO :"runtime";
GRANT SELECT, INSERT, UPDATE ON gatewong.requests, gatewong.attempts TO :"runtime";
GRANT SELECT, INSERT ON gatewong.price_policies, gatewong.price_versions, gatewong.price_periods,
    gatewong.cost_entries TO :"runtime";
GRANT SELECT, INSERT ON gatewong.corrections TO :"runtime";
GRANT SELECT, INSERT ON gatewong.statement_lines TO :"runtime";
GRANT SELECT ON gatewong.repair_queue TO :"runtime";
GRANT DELETE ON gatewong.jobs TO :"runtime";
GRANT SELECT, INSERT, UPDATE ON gatewong.jobs, gatewong.daily_reports TO :"runtime";
GRANT SELECT ON gatewong.operation_attempts, gatewong.reconciliation, gatewong.reviewed_costs, gatewong.cost_details TO :"runtime";
GRANT UPDATE(price_policy_id, capabilities) ON gatewong.channel_models TO :"runtime";
GRANT SELECT, INSERT, UPDATE ON gatewong.key_limits, gatewong.budget_rules,
    gatewong.budget_buckets, gatewong.reservations TO :"runtime";
GRANT SELECT ON gatewong.budget_status TO :"runtime";
GRANT INSERT ON gatewong.admin_audit TO :"runtime";
GRANT SELECT, INSERT, DELETE ON gatewong.admin_sessions TO :"runtime";
