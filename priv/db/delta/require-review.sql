DO $$ BEGIN
    IF EXISTS (SELECT FROM review_items WHERE reason='audit_conflict' AND NOT (scope ? 'evidence'))
    THEN RAISE EXCEPTION 'channel edit history conflict: external channel evidence required'; END IF;
    IF EXISTS (SELECT FROM review_items WHERE NOT confirmed)
    THEN RAISE EXCEPTION 'manual channel review required; use review-delta and confirm-delta'; END IF;
END $$;
