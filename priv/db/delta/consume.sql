-- Record application atomically with replay, seals and the recovery checkpoint.
DO $$
DECLARE applied integer;
BEGIN
    IF EXISTS (SELECT FROM review_items) THEN
        UPDATE gw_cutover.channel_reviews r SET applied_at=transaction_timestamp()
        FROM review_items i WHERE r.target='gatewong'::regnamespace AND r.channel=i.channel
            AND r.fingerprint=i.fingerprint AND r.applied_at IS NULL
            AND r.reason=i.reason AND r.scope=i.scope;
        GET DIAGNOSTICS applied = ROW_COUNT;
        IF applied<>(SELECT count(*) FROM review_items)
        THEN RAISE EXCEPTION 'channel confirmation no longer valid'; END IF;
    END IF;
END $$;
