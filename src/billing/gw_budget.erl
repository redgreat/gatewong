%%%-------------------------------------------------------------------
%%% @author wangcw
%%% @copyright (C) 2024, REDGREAT
%%% @doc
%%%
%%% 预算控制：请求前按上界预扣额度、结束后结算，保证硬预算不会被超支。
%%%
%%% @end
%%% Created : 2026-12-27 15:28:21
%%%-------------------------------------------------------------------
-module(gw_budget).
-author("wangcw").

%%%===================================================================
%%% 导出
%%%===================================================================
-export([bounds/2, reserve/4, settle/5, correct/3]).

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% 从渠道能力与请求体里推出本次请求的输入、输出令牌上界。
%% 任一侧推不出来时该侧返回 unknown，用于后续判断能否估算金额。
%% @end
bounds(#{<<"capabilities">> := Caps}, Payload) ->
    Input = limit(maps:get(<<"input_token_bound">>, Caps, undefined)),
    Output = limit(
        maps:get(
            <<"max_completion_tokens">>,
            Payload,
            maps:get(<<"max_tokens">>, Payload, maps:get(<<"output_token_bound">>, Caps, undefined))
        )
    ),
    {Input, Output}.

%%====================================================================
%% 内部函数
%%====================================================================

%% @doc
%% 校验令牌上界是否落在可用范围内（1 到 10 亿），不合法一律视为 unknown。
%% @end
limit(N) when is_integer(N), N > 0, N =< 1000000000 -> N;
limit(_) -> unknown.

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% 预扣预算：按本次尝试的估算金额占用额度，额度不足时抛 budget_exhausted。
%% 必须在持有尝试锁的事务连接 Conn 上调用，参数 Id 与 Seq 定位这一次尝试。
%% 没有预算规则、订阅计费或价格缺失（且规则非 hard）时直接放行。
%% @end
reserve(Conn, Id, Seq, Bounds) ->
    Sql =
        "SELECT r.key_id, date_trunc('month',r.started_at AT TIME ZONE 'Asia/Shanghai')::date::text,\n"
        "                  a.billing_mode,a.purchase_price::text\n"
        "           FROM gatewong.requests r JOIN gatewong.attempts a ON r.id=a.request_id\n"
        "           WHERE r.id=$1 AND a.seq=$2",
    {ok, _, [{Key, Period, Mode, Price}]} = epgsql:equery(Conn, Sql, [Id, Seq]),
    Rules =
        "SELECT currency,mode FROM gatewong.budget_rules\n"
        "             WHERE key_id=$1 AND mode <> 'off' ORDER BY currency FOR SHARE",
    {ok, _, Rows} = epgsql:equery(Conn, Rules, [Key]),
    case {Rows, Mode} of
        {[], _} ->
            ok;
        {_, <<"subscription">>} ->
            ok;
        _ ->
            case Price of
                null ->
                    require_soft(Rows);
                _ ->
                    #{<<"currency">> := Currency, <<"rates">> := Rates} = json:decode(Price),
                    case lists:keyfind(Currency, 1, Rows) of
                        false ->
                            require_soft(Rows);
                        {_, Rule} ->
                            Amount = estimate(Bounds, Rates, Rule),
                            hold(Conn, [Key, Currency, Period, Amount, Id, Seq])
                    end
            end
    end.

%%====================================================================
%% 内部函数
%%====================================================================

%% @doc
%% 价格为 null 时，只要存在硬预算规则就抛 budget_unpriced，否则放行。
%% @end
require_soft(Rows) ->
    case lists:keymember(<<"hard">>, 2, Rows) of
        true -> throw(budget_unpriced);
        false -> ok
    end.

%% @doc
%% 估算本次尝试的金额上界。
%% 输入输出都有确定上界时按最高单价估算；软预算且无上界时按 0 处理；
%% 硬预算却推不出上界则抛 budget_unbounded 拒绝放行。
%% @end
estimate({I, O}, Rates, _) when is_integer(I), is_integer(O) -> gw_price:upper_bound(I, O, Rates);
estimate(_, _, <<"soft">>) -> <<"0">>;
estimate(_, _, _) -> throw(budget_unbounded).

%% @doc
%% 把预扣写进数据库：先确保预算桶存在，再在硬预算余量足够的前提下增加 reserved 并落一条预扣记录。
%% 更新到 0 行说明额度已耗尽，抛 budget_exhausted。
%% @end
hold(Conn, [Key, Currency, Period | _] = Params) ->
    {ok, _} = epgsql:equery(
        Conn,
        "INSERT INTO gatewong.budget_buckets(key_id,currency,period)\n"
        "        VALUES ($1,$2,$3::text::date) ON CONFLICT DO NOTHING",
        [Key, Currency, Period]
    ),
    Sql =
        "WITH held AS (\n"
        "        UPDATE gatewong.budget_buckets b SET reserved=b.reserved+$4::text::numeric\n"
        "        FROM gatewong.budget_rules r\n"
        "        WHERE b.key_id=$1 AND b.currency=$2 AND b.period=$3::text::date\n"
        "          AND r.key_id=b.key_id AND r.currency=b.currency\n"
        "          AND (r.mode='soft' OR b.spent+b.reserved+$4::text::numeric <= r.ceiling)\n"
        "        RETURNING b.key_id,b.currency,b.period)\n"
        "        INSERT INTO gatewong.reservations(request_id,seq,key_id,currency,period,amount)\n"
        "        SELECT $5,$6,key_id,currency,period,$4::text::numeric FROM held",
    case epgsql:equery(Conn, Sql, Params) of
        {ok, 1} -> ok;
        {ok, 0} -> throw(budget_exhausted)
    end.

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% 结算一次尝试：把预扣额度转为实际花费，或按失败原因释放预扣。
%% Amount 为 null 且原因属于连接失败、凭证、429、400 时释放预扣，其它无金额情况转入人工复核。
%% @end
settle(Conn, Id, Seq, Amount, Reason) ->
    State =
        case {Amount, Reason} of
            {null, <<"connection_failed">>} -> <<"released">>;
            {null, <<"credentials">>} -> <<"released">>;
            {null, <<"http_429">>} -> <<"released">>;
            {null, <<"http_400">>} -> <<"released">>;
            {null, _} -> <<"review">>;
            _ -> <<"settled">>
        end,
    Sql =
        "WITH closed AS (\n"
        "        UPDATE gatewong.reservations SET state=$3\n"
        "        WHERE request_id=$1 AND seq=$2 AND (state='held' OR (state='review' AND $3<>'review'))\n"
        "        RETURNING key_id,currency,period,amount)\n"
        "        UPDATE gatewong.budget_buckets b\n"
        "        SET reserved=b.reserved-CASE WHEN $3='review' THEN 0 ELSE c.amount END,\n"
        "            spent=b.spent+coalesce($4::text::numeric,0)\n"
        "        FROM closed c WHERE b.key_id=c.key_id AND b.currency=c.currency AND b.period=c.period",
    {ok, _} = epgsql:equery(Conn, Sql, [Id, Seq, State, Amount]),
    ok.

%% @doc
%% 按已入账的更正金额重算预算桶：先冲回原预扣，再按更正后的采购金额调整花费。
%% 调用方必须已持有尝试锁并刚写入本次唯一更正记录。
%% @end
correct(Conn, Id, Seq) ->
    Sql =
        "UPDATE gatewong.budget_buckets b\n"
        "        SET reserved=b.reserved-CASE WHEN r.state IN ('held','review') THEN r.amount ELSE 0 END,\n"
        "            spent=b.spent+x.amount-CASE WHEN r.state='settled' THEN coalesce(c.amount,0) ELSE 0 END\n"
        "        FROM gatewong.reservations r JOIN gatewong.corrections x USING(request_id,seq)\n"
        "        LEFT JOIN gatewong.cost_entries c ON c.request_id=r.request_id AND c.seq=r.seq AND c.kind='purchase'\n"
        "        WHERE r.request_id=$1 AND r.seq=$2 AND r.currency=x.currency\n"
        "          AND b.key_id=r.key_id AND b.currency=r.currency AND b.period=r.period",
    {ok, Count} = epgsql:equery(Conn, Sql, [Id, Seq]),
    {ok, Count} = epgsql:equery(
        Conn,
        "UPDATE gatewong.reservations SET state='settled'\n"
        "        WHERE request_id=$1 AND seq=$2",
        [Id, Seq]
    ),
    ok.
