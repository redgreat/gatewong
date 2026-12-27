-module(gw_ledger).
-export([settle/2, switch/2, recover/3]).

settle(Call, Status) ->
    case gw_db:transaction(fun(Conn) -> settle_locked(Conn, Call, Status, true) end) of
        ok -> ok;
        _ -> error
    end.

%% Finish the old attempt and reserve the next sequence in one transaction.
switch(#{id := Id, seq := 1} = Call, Candidate) ->
    #{<<"channel_id">> := Channel, <<"channel_model_id">> := Model,
      <<"config_version">> := Version} = Candidate,
    gw_db:transaction(fun(Conn) ->
        ok = settle_locked(Conn, Call, failed, false),
        Sql = "WITH next AS (
            INSERT INTO gatewong.attempts(request_id,seq,channel_model_id,config_version,
                                           billing_mode,purchase_price,reference_price)
            SELECT r.id,2,m.id,c.config_version,r.frozen_prices->m.id->>'mode',
                   nullif(r.frozen_prices->m.id->'price','null'::jsonb),a.reference_price
            FROM gatewong.requests r JOIN gatewong.attempts a ON a.request_id=r.id AND a.seq=1
            JOIN gatewong.channel_models m ON m.id=$2 JOIN gatewong.channels c ON c.id=m.channel_id
            WHERE r.id=$1 AND r.status='running' AND r.frozen_prices ? m.id AND c.id=$3
              AND c.config_version=$4 AND c.status='active' AND c.verified_version=c.config_version
            RETURNING request_id)
            SELECT base_url,secret_ciphertext,secret_nonce,secret_key_version
            FROM gatewong.channels WHERE id=$3 AND EXISTS (SELECT 1 FROM next)",
        {ok, _, [Target]} = epgsql:equery(Conn, Sql, [Id, Model, Channel, Version]),
        gw_budget:reserve(Conn, Id, 2, maps:get(bounds, Call)),
        {ok, Target}
    end).

settle_locked(Conn, #{id := Id} = Call, Status, Final) ->
    Seq = maps:get(seq, Call, 1),
    Sql = "SELECT finished_at IS NOT NULL, billing_mode, purchase_price::text, reference_price::text
           FROM gatewong.attempts WHERE request_id=$1 AND seq=$2 FOR UPDATE",
    case epgsql:equery(Conn, Sql, [Id, Seq]) of
        {ok, _, [{true, _, _, _}]} when Final -> ok;
        {ok, _, [{false, Mode, Purchase, Reference}]} ->
            Usage = maps:get(usage, Call, #{}),
            Amount = entry(Conn, Id, Seq, <<"purchase">>, Mode, Purchase, Usage, Status),
            gw_budget:settle(Conn, Id, Seq, Amount, maps:get(reason, Call, null)),
            case Final of
                true ->
                    entry(Conn, Id, Seq, <<"reference">>, <<"metered">>, Reference, Usage, Status),
                    {ok, 1} = epgsql:equery(Conn, "UPDATE gatewong.requests SET status=$2 WHERE id=$1",
                                             [Id, atom_to_binary(Status)]);
                false -> ok
            end,
            close(Conn, Call, Seq, Status, Usage)
    end.

entry(Conn, Id, Seq, Kind, Mode, Frozen, Usage, Status) ->
    Price = case Frozen of null -> #{}; _ -> json:decode(Frozen) end,
    {State, Amount, Items} = cost(Mode, Price, Usage, Status),
    Sql = "INSERT INTO gatewong.cost_entries(request_id,seq,kind,status,version_id,currency,amount,items)
           VALUES ($1,$8,$2,$3,$4,$5,$6::text::numeric,$7::text::jsonb)",
    {ok, 1} = epgsql:equery(Conn, Sql, [Id, Kind, State, maps:get(<<"version_id">>, Price, null),
                                      maps:get(<<"currency">>, Price, null), Amount, Items, Seq]),
    Amount.

cost(<<"subscription">>, _, _, _) -> {<<"SUBSCRIPTION">>, null, null};
cost(_, Price, Usage, Status) ->
    case {gw_usage:complete(Usage), Price} of
        {false, _} -> {<<"NO_USAGE">>, null, null};
        {true, #{<<"rates">> := Rates}} ->
            {Amount, Items} = gw_price:calculate(Usage, Rates),
            State = case Status of completed -> <<"PRICED">>; _ -> <<"PENDING_REVIEW">> end,
            {State, Amount, json:encode(Items)};
        _ -> {<<"NO_POLICY">>, null, null}
    end.

close(Conn, #{id := Id} = Call, Seq, Status, Usage) ->
    {Source, Json} = case map_size(Usage) of
        0 -> {<<"MISSING">>, null};
        _ -> {<<"UPSTREAM">>, json:encode(Usage)}
    end,
    Sql = "UPDATE gatewong.attempts SET status=$2,finished_at=now(),usage=$3::text::jsonb,
           first_content_ms=$4,usage_source=$5, failure_reason=$7, upstream_request_id=$8
           WHERE request_id=$1 AND seq=$6",
    State = atom_to_binary(Status),
    {ok, 1} = epgsql:equery(Conn, Sql, [Id, State, Json, maps:get(first, Call, null), Source, Seq,
                                      maps:get(reason, Call, null),
                                      maps:get(upstream_request_id, Call, null)]),
    ok.

%% The scanner holds the same attempt lock as settle_locked/4. Never overwrite
%% an existing ledger row, or close a request that has a newer attempt.
recover(Conn, Id, Seq) ->
    Sql = "SELECT a.billing_mode,a.purchase_price::text,a.reference_price::text,a.usage::text,
        NOT EXISTS (SELECT 1 FROM gatewong.attempts n WHERE n.request_id=$1 AND n.seq>$2),
        EXISTS (SELECT 1 FROM gatewong.cost_entries WHERE request_id=$1 AND seq=$2 AND kind='purchase'),
        EXISTS (SELECT 1 FROM gatewong.cost_entries WHERE request_id=$1 AND kind='reference')
        FROM gatewong.attempts a WHERE request_id=$1 AND seq=$2 AND finished_at IS NULL",
    case epgsql:equery(Conn,Sql,[Id,Seq]) of
        {ok,_,[]} -> ok;
        {ok,_,[{Mode,Price,Ref,Raw,Final,Charged,Referenced}]} ->
            Usage = case Raw of null -> #{}; _ -> json:decode(Raw) end,
            Charged orelse entry(Conn,Id,Seq,<<"purchase">>,Mode,Price,Usage,interrupted),
            case Final of
                true ->
                    Referenced orelse entry(Conn,Id,Seq,<<"reference">>,<<"metered">>,Ref,Usage,interrupted),
                    {ok,_} = epgsql:equery(Conn,"UPDATE gatewong.requests SET status='interrupted'
                        WHERE id=$1 AND status='running'",[Id]);
                false -> ok
            end,
            {ok,1} = epgsql:equery(Conn,"UPDATE gatewong.attempts SET finished_at=now(),status='interrupted',
                failure_reason=coalesce(failure_reason,'orphaned'),
                usage_source=coalesce(usage_source,CASE WHEN usage IS NULL THEN 'MISSING' ELSE 'UPSTREAM' END)
                WHERE request_id=$1 AND seq=$2",[Id,Seq]),
            ok
    end.
