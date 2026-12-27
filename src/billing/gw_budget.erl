-module(gw_budget).
-export([bounds/2, reserve/4, settle/5, correct/3]).

bounds(#{<<"capabilities">> := Caps}, Payload) ->
    Input = limit(maps:get(<<"input_token_bound">>, Caps, undefined)),
    Output = limit(maps:get(<<"max_completion_tokens">>, Payload,
                   maps:get(<<"max_tokens">>, Payload, maps:get(<<"output_token_bound">>, Caps, undefined)))),
    {Input, Output}.

limit(N) when is_integer(N), N > 0, N =< 1000000000 -> N;
limit(_) -> unknown.

reserve(Conn, Id, Seq, Bounds) ->
    Sql = "SELECT r.key_id, date_trunc('month',r.started_at AT TIME ZONE 'Asia/Shanghai')::date::text,
                  a.billing_mode,a.purchase_price::text
           FROM gatewong.requests r JOIN gatewong.attempts a ON r.id=a.request_id
           WHERE r.id=$1 AND a.seq=$2",
    {ok, _, [{Key, Period, Mode, Price}]} = epgsql:equery(Conn, Sql, [Id,Seq]),
    Rules = "SELECT currency,mode FROM gatewong.budget_rules
             WHERE key_id=$1 AND mode <> 'off' ORDER BY currency FOR SHARE",
    {ok, _, Rows} = epgsql:equery(Conn, Rules, [Key]),
    case {Rows, Mode} of
        {[], _} -> ok;
        {_, <<"subscription">>} -> ok;
        _ ->
            case Price of
                null -> require_soft(Rows);
                _ ->
                    #{<<"currency">> := Currency, <<"rates">> := Rates} = json:decode(Price),
                    case lists:keyfind(Currency, 1, Rows) of
                        false -> require_soft(Rows);
                        {_, Rule} ->
                            Amount = estimate(Bounds, Rates, Rule),
                            hold(Conn, [Key, Currency, Period, Amount, Id, Seq])
                    end
            end
    end.

require_soft(Rows) ->
    case lists:keymember(<<"hard">>, 2, Rows) of
        true -> throw(budget_unpriced);
        false -> ok
    end.

estimate({I,O}, Rates, _) when is_integer(I), is_integer(O) -> gw_price:upper_bound(I, O, Rates);
estimate(_, _, <<"soft">>) -> <<"0">>;
estimate(_, _, _) -> throw(budget_unbounded).

hold(Conn, [Key, Currency, Period | _] = Params) ->
    {ok, _} = epgsql:equery(Conn, "INSERT INTO gatewong.budget_buckets(key_id,currency,period)
        VALUES ($1,$2,$3::text::date) ON CONFLICT DO NOTHING", [Key,Currency,Period]),
    Sql = "WITH held AS (
        UPDATE gatewong.budget_buckets b SET reserved=b.reserved+$4::text::numeric
        FROM gatewong.budget_rules r
        WHERE b.key_id=$1 AND b.currency=$2 AND b.period=$3::text::date
          AND r.key_id=b.key_id AND r.currency=b.currency
          AND (r.mode='soft' OR b.spent+b.reserved+$4::text::numeric <= r.ceiling)
        RETURNING b.key_id,b.currency,b.period)
        INSERT INTO gatewong.reservations(request_id,seq,key_id,currency,period,amount)
        SELECT $5,$6,key_id,currency,period,$4::text::numeric FROM held",
    case epgsql:equery(Conn, Sql, Params) of
        {ok, 1} -> ok;
        {ok, 0} -> throw(budget_exhausted)
    end.

settle(Conn, Id, Seq, Amount, Reason) ->
    State = case {Amount, Reason} of
        {null, <<"connection_failed">>} -> <<"released">>;
        {null, <<"credentials">>} -> <<"released">>;
        {null, <<"http_429">>} -> <<"released">>;
        {null, <<"http_400">>} -> <<"released">>;
        {null, _} -> <<"review">>;
        _ -> <<"settled">>
    end,
    Sql = "WITH closed AS (
        UPDATE gatewong.reservations SET state=$3
        WHERE request_id=$1 AND seq=$2 AND (state='held' OR (state='review' AND $3<>'review'))
        RETURNING key_id,currency,period,amount)
        UPDATE gatewong.budget_buckets b
        SET reserved=b.reserved-CASE WHEN $3='review' THEN 0 ELSE c.amount END,
            spent=b.spent+coalesce($4::text::numeric,0)
        FROM closed c WHERE b.key_id=c.key_id AND b.currency=c.currency AND b.period=c.period",
    {ok, _} = epgsql:equery(Conn, Sql, [Id, Seq, State, Amount]),
    ok.

%% Caller holds the attempt lock and has just appended its unique correction.
correct(Conn, Id, Seq) ->
    Sql = "UPDATE gatewong.budget_buckets b
        SET reserved=b.reserved-CASE WHEN r.state IN ('held','review') THEN r.amount ELSE 0 END,
            spent=b.spent+x.amount-CASE WHEN r.state='settled' THEN coalesce(c.amount,0) ELSE 0 END
        FROM gatewong.reservations r JOIN gatewong.corrections x USING(request_id,seq)
        LEFT JOIN gatewong.cost_entries c ON c.request_id=r.request_id AND c.seq=r.seq AND c.kind='purchase'
        WHERE r.request_id=$1 AND r.seq=$2 AND r.currency=x.currency
          AND b.key_id=r.key_id AND b.currency=r.currency AND b.period=r.period",
    {ok, Count} = epgsql:equery(Conn, Sql, [Id,Seq]),
    {ok, Count} = epgsql:equery(Conn, "UPDATE gatewong.reservations SET state='settled'
        WHERE request_id=$1 AND seq=$2", [Id,Seq]),
    ok.
