-- Keep the source migration lock until the child proves its isolated call settled.
DO $$ BEGIN
    IF NOT EXISTS (SELECT FROM current_run WHERE phase='frozen') THEN RAISE EXCEPTION 'already accepted'; END IF;
END $$;
\setenv GW_ACCEPT_RUNTIME :runtime
\! sh "$GW_ACCEPT_ROOT/script/accept.sh"
CREATE TEMP TABLE receipt(alias_name text NOT NULL,request_id bigint NOT NULL CHECK (request_id>0));
\copy receipt FROM 'accepted.tsv'
DO $$ BEGIN
    IF (SELECT count(*) FROM receipt)<>1 THEN RAISE EXCEPTION 'missing acceptance receipt'; END IF;
    UPDATE gw_cutover.runs SET phase='accepted',changed_at=clock_timestamp(),
        accepted_alias=r.alias_name,acceptance_request=r.request_id FROM receipt r
    WHERE target='gatewong'::regnamespace;
END $$;
