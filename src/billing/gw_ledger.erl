%%%-------------------------------------------------------------------
%%% @author wangcw
%%% @copyright (C) 2024, REDGREAT
%%% @doc
%%%
%%% 账本：把尝试结果落成采购价与参考价两条成本记录，并维护请求与尝试状态。
%%%
%%% @end
%%% Created : 2026-12-27 15:28:21
%%%-------------------------------------------------------------------
-module(gw_ledger).
-author("wangcw").

%%%===================================================================
%%% 导出
%%%===================================================================
-export([settle/2, switch/2, recover/3]).

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% 结算一次尝试并结束请求。开启独立事务并取行锁，失败时返回 error。
%% @end
settle(Call, Status) ->
    case gw_db:transaction(settlement, fun(Conn) -> settle_locked(Conn, Call, Status, true) end) of
        ok -> ok;
        _ -> error
    end.

%% @doc
%% 在同一个事务里结束上一次尝试并预留下一次尝试的序号。
%% 返回 {ok, 目标连接信息}；渠道或配置版本不满足条件时事务内的 match 会失败。
%% @end
switch(#{id := Id, seq := 1} = Call, Candidate) ->
    #{
        <<"channel_id">> := Channel,
        <<"channel_model_id">> := Model,
        <<"config_version">> := Version
    } = Candidate,
    gw_db:transaction(settlement, fun(Conn) ->
        ok = settle_locked(Conn, Call, failed, false),
        Sql =
            "WITH next AS (\n"
            "            INSERT INTO gatewong.attempts(request_id,seq,channel_model_id,config_version,\n"
            "                                           billing_mode,purchase_price,reference_price)\n"
            "            SELECT r.id,2,m.id,c.config_version,r.frozen_prices->m.id->>'mode',\n"
            "                   nullif(r.frozen_prices->m.id->'price','null'::jsonb),a.reference_price\n"
            "            FROM gatewong.requests r JOIN gatewong.attempts a ON a.request_id=r.id AND a.seq=1\n"
            "            JOIN gatewong.channel_models m ON m.id=$2 JOIN gatewong.channels c ON c.id=m.channel_id\n"
            "            WHERE r.id=$1 AND r.status='running' AND r.frozen_prices ? m.id AND c.id=$3\n"
            "              AND c.config_version=$4 AND c.status='active' AND c.verified_version=c.config_version\n"
            "            RETURNING request_id)\n"
            "            SELECT base_url,secret_ciphertext,secret_nonce,secret_key_version\n"
            "            FROM gatewong.channels WHERE id=$3 AND EXISTS (SELECT 1 FROM next)",
        {ok, _, [Target]} = epgsql:equery(Conn, Sql, [Id, Model, Channel, Version]),
        gw_budget:reserve(Conn, Id, 2, maps:get(bounds, Call)),
        {ok, Target}
    end).

%%====================================================================
%% 内部函数
%%====================================================================

%% @doc
%% 取尝试行锁后按状态结算：已结束的尝试直接跳过，未结束的补记采购成本、结算预算，
%% 并在 Final 为 true 时补记参考成本并把请求置为最终状态。
%% @end
settle_locked(Conn, #{id := Id} = Call, Status, Final) ->
    Seq = maps:get(seq, Call, 1),
    Sql =
        "SELECT finished_at IS NOT NULL, billing_mode, purchase_price::text, reference_price::text\n"
        "           FROM gatewong.attempts WHERE request_id=$1 AND seq=$2 FOR UPDATE",
    case epgsql:equery(Conn, Sql, [Id, Seq]) of
        {ok, _, [{true, _, _, _}]} when Final -> ok;
        {ok, _, [{false, Mode, Purchase, Reference}]} ->
            Usage = maps:get(usage, Call, #{}),
            Amount = entry(Conn, Id, Seq, <<"purchase">>, Mode, Purchase, Usage, Status),
            gw_budget:settle(Conn, Id, Seq, Amount, maps:get(reason, Call, null)),
            case Final of
                true ->
                    entry(Conn, Id, Seq, <<"reference">>, <<"metered">>, Reference, Usage, Status),
                    {ok, 1} = epgsql:equery(
                        Conn,
                        "UPDATE gatewong.requests SET status=$2 WHERE id=$1",
                        [Id, atom_to_binary(Status)]
                    );
                false ->
                    ok
            end,
            close(Conn, Call, Seq, Status, Usage)
    end.

%% @doc
%% 写入一条成本记录，返回金额。Kind 区分采购价与参考价，二者分开记账不叠加。
%% @end
entry(Conn, Id, Seq, Kind, Mode, Frozen, Usage, Status) ->
    Price =
        case Frozen of
            null -> #{};
            _ -> json:decode(Frozen)
        end,
    {State, Amount, Items} = cost(Mode, Price, Usage, Status),
    Sql =
        "INSERT INTO gatewong.cost_entries(request_id,seq,kind,status,version_id,currency,amount,items)\n"
        "           VALUES ($1,$8,$2,$3,$4,$5,$6::text::numeric,$7::text::jsonb)",
    {ok, 1} = epgsql:equery(Conn, Sql, [
        Id,
        Kind,
        State,
        maps:get(<<"version_id">>, Price, null),
        maps:get(<<"currency">>, Price, null),
        Amount,
        Items,
        Seq
    ]),
    Amount.

%% @doc
%% 按计费模式与用量算出成本记录的状态、金额与分项。
%% 订阅模式不计金额；用量不自洽记 NO_USAGE；没有费率策略记 NO_POLICY；
%% 请求未正常完成时即使算出金额也标记为待人工复核。
%% @end
cost(<<"subscription">>, _, _, _) ->
    {<<"SUBSCRIPTION">>, null, null};
cost(_, Price, Usage, Status) ->
    case {gw_usage:complete(Usage), Price} of
        {false, _} ->
            {<<"NO_USAGE">>, null, null};
        {true, #{<<"rates">> := Rates}} ->
            {Amount, Items} = gw_price:calculate(Usage, Rates),
            State =
                case Status of
                    completed -> <<"PRICED">>;
                    _ -> <<"PENDING_REVIEW">>
                end,
            {State, Amount, json:encode(Items)};
        _ ->
            {<<"NO_POLICY">>, null, null}
    end.

%% @doc
%% 关闭尝试：写入结束时间、用量、首字节耗时、用量来源与失败原因。
%% 用量为空时来源记 MISSING，否则记 UPSTREAM。
%% @end
close(Conn, #{id := Id} = Call, Seq, Status, Usage) ->
    {Source, Json} =
        case map_size(Usage) of
            0 -> {<<"MISSING">>, null};
            _ -> {<<"UPSTREAM">>, json:encode(Usage)}
        end,
    Sql =
        "UPDATE gatewong.attempts SET status=$2,finished_at=now(),usage=$3::text::jsonb,\n"
        "           first_content_ms=$4,usage_source=$5, failure_reason=$7, upstream_request_id=$8\n"
        "           WHERE request_id=$1 AND seq=$6",
    State = atom_to_binary(Status),
    {ok, 1} = epgsql:equery(Conn, Sql, [
        Id,
        State,
        Json,
        maps:get(first, Call, null),
        Source,
        Seq,
        maps:get(reason, Call, null),
        maps:get(upstream_request_id, Call, null)
    ]),
    ok.

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% 孤儿尝试修复：为崩溃遗留的未结束尝试补记成本并关闭请求。
%% 调用方与 settle_locked/4 持有同一把尝试锁；绝不覆盖已有账本记录，
%% 也不会关闭已经存在更新尝试的请求。
%% @end
recover(Conn, Id, Seq) ->
    Sql =
        "SELECT a.billing_mode,a.purchase_price::text,a.reference_price::text,a.usage::text,\n"
        "        NOT EXISTS (SELECT 1 FROM gatewong.attempts n WHERE n.request_id=$1 AND n.seq>$2),\n"
        "        EXISTS (SELECT 1 FROM gatewong.cost_entries WHERE request_id=$1 AND seq=$2 AND kind='purchase'),\n"
        "        EXISTS (SELECT 1 FROM gatewong.cost_entries WHERE request_id=$1 AND kind='reference')\n"
        "        FROM gatewong.attempts a WHERE request_id=$1 AND seq=$2 AND finished_at IS NULL",
    case epgsql:equery(Conn, Sql, [Id, Seq]) of
        {ok, _, []} ->
            ok;
        {ok, _, [{Mode, Price, Ref, Raw, Final, Charged, Referenced}]} ->
            Usage =
                case Raw of
                    null -> #{};
                    _ -> json:decode(Raw)
                end,
            Charged orelse entry(Conn, Id, Seq, <<"purchase">>, Mode, Price, Usage, interrupted),
            case Final of
                true ->
                    Referenced orelse
                        entry(
                            Conn, Id, Seq, <<"reference">>, <<"metered">>, Ref, Usage, interrupted
                        ),
                    {ok, _} = epgsql:equery(
                        Conn,
                        "UPDATE gatewong.requests SET status='interrupted'\n"
                        "                        WHERE id=$1 AND status='running'",
                        [Id]
                    );
                false ->
                    ok
            end,
            {ok, 1} = epgsql:equery(
                Conn,
                "UPDATE gatewong.attempts SET finished_at=now(),status='interrupted',\n"
                "                failure_reason=coalesce(failure_reason,'orphaned'),\n"
                "                usage_source=coalesce(usage_source,CASE WHEN usage IS NULL THEN 'MISSING' ELSE 'UPSTREAM' END)\n"
                "                WHERE request_id=$1 AND seq=$2",
                [Id, Seq]
            ),
            ok
    end.
