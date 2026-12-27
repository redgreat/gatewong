-module(gw_key_auth).
-export([lookup_request/1]).

lookup_request(Req) ->
    Auth = try cowboy_req:parse_header(<<"authorization">>, Req)
           catch exit:_ -> undefined end,
    lookup(Auth).

lookup({bearer, <<"gw_", Random:43/binary>> = Token}) ->
    case re:run(Random, <<"[^A-Za-z0-9_-]">>, [{capture, none}]) of
        nomatch -> authorized_models(crypto:hash(sha256, Token));
        match -> invalid
    end;
lookup(_) -> invalid.

authorized_models(Digest) ->
    case gw_admin_auth:identity_config() of
        {ok, Tenant, Schema} ->
            % The outer join distinguishes an empty grant set from an invalid credential.
            Sql = ["SELECT allowed.name, allowed.created, k.id, k.owner_id, allowed.id, allowed.current_revision FROM gatewong.api_keys k JOIN ", Schema,
                   ".eadm_user u ON u.id = k.owner_id AND u.tenantid = k.tenant_id
                    LEFT JOIN LATERAL (
                        SELECT a.name, a.id, a.current_revision, floor(extract(epoch FROM rev.published_at))::bigint AS created
                        FROM gatewong.key_aliases ka JOIN gatewong.aliases a ON a.id = ka.alias_id
                        JOIN gatewong.alias_revisions rev ON rev.alias_id = a.id AND rev.revision = a.current_revision
                        WHERE ka.key_id = k.id AND a.published AND EXISTS (
                            SELECT 1 FROM gatewong.live_candidates l WHERE l.alias_id = a.id AND l.available)
                    ) allowed ON true
                    WHERE k.digest = $1 AND k.tenant_id = $2 AND k.revoked_at IS NULL
                    AND (k.expires_at IS NULL OR k.expires_at > now())
                    AND NOT u.deleted AND u.userstatus = 0 ORDER BY allowed.name"],
            gw_db:query(Sql, [Digest, Tenant]);
        _ -> unavailable
    end.

