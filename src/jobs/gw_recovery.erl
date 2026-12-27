%%%-------------------------------------------------------------------
%%% @author wangcw
%%% @copyright (C) 2024, REDGREAT
%%% @doc
%%%
%%% 孤儿尝试修复任务：扫描修复队列，为中断的尝试补记账本、更正与预算。
%%%
%%% @end
%%% Created : 2026-12-27 15:28:21
%%%-------------------------------------------------------------------
-module(gw_recovery).
-author("wangcw").

%%%===================================================================
%%% 导出
%%%===================================================================
-export([scan/2]).

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% 取一批待修复的尝试并在同一事务里逐个修复，每次最多 20 条。
%% 任务租约由 gw_jobs 加锁，这里跳过正在结算与人工复核的事务，
%% 加锁后重新确认候选，避免基于过期判断做修复。
%% @end
scan(Conn, Tenant) ->
    Sql =
        "SELECT a.request_id,a.seq FROM gatewong.repair_queue q\n"
        "        JOIN gatewong.attempts a USING(request_id,seq) WHERE q.tenant_id=$1\n"
        "        ORDER BY a.started_at,a.request_id,a.seq LIMIT 20 FOR UPDATE OF a SKIP LOCKED",
    {ok, _, Rows} = epgsql:equery(Conn, Sql, [Tenant]),
    lists:foreach(fun({Id, Seq}) -> repair(Conn, Tenant, Id, Seq) end, Rows).

%%====================================================================
%% 内部函数
%%====================================================================

%% @doc
%% 修复单条尝试：补记账本、应用对账单更正、校正预算，并写一条审计记录。
%% 候选在加锁后已不在队列中时直接跳过。
%% @end
repair(Conn, Tenant, Id, Seq) ->
    case
        epgsql:equery(
            Conn,
            "SELECT 1 FROM gatewong.repair_queue\n"
            "            WHERE tenant_id=$1 AND request_id=$2 AND seq=$3",
            [Tenant, Id, Seq]
        )
    of
        {ok, _, []} ->
            ok;
        {ok, _, [{1}]} ->
            ok = gw_ledger:recover(Conn, Id, Seq),
            apply_statement(Conn, Tenant, Id, Seq),
            repair_budget(Conn, Id, Seq),
            {ok, 1} = epgsql:equery(
                Conn,
                "INSERT INTO gatewong.admin_audit(actor_id,action,object_id,details)\n"
                "                SELECT 'gw_recovery','repair_attempt',a.request_id,jsonb_build_object('seq',a.seq,\n"
                "                  'reservation',b.state,'corrected',x.amount IS NOT NULL,'reason',a.failure_reason)\n"
                "                FROM gatewong.attempts a LEFT JOIN gatewong.reservations b USING(request_id,seq)\n"
                "                LEFT JOIN gatewong.corrections x USING(request_id,seq) WHERE a.request_id=$1 AND a.seq=$2",
                [Id, Seq]
            )
    end.

%% @doc
%% 把已确认的对账单金额写成更正记录。
%% 只处理尚未确认金额的对账行，且币种要么未指定要么与对账单一致；写入成功才回调预算校正。
%% @end
apply_statement(Conn, Tenant, Id, Seq) ->
    Sql =
        "INSERT INTO gatewong.corrections(request_id,seq,currency,amount,evidence,actor_id)\n"
        "        SELECT s.request_id,s.seq,s.currency,s.amount,s.evidence,s.actor_id\n"
        "        FROM gatewong.statement_lines s JOIN gatewong.reconciliation v USING(request_id,seq)\n"
        "        JOIN gatewong.channel_models m ON m.id=v.channel_model_id AND m.channel_id=s.channel_id\n"
        "        WHERE s.request_id=$1 AND s.seq=$2 AND v.tenant_id=$3 AND v.confirmed_amount IS NULL\n"
        "          AND (v.currency IS NULL OR v.currency=s.currency) ON CONFLICT DO NOTHING",
    case epgsql:equery(Conn, Sql, [Id, Seq, Tenant]) of
        {ok, 1} -> gw_budget:correct(Conn, Id, Seq);
        {ok, 0} -> ok
    end.

%% @doc
%% 修正在途的预算占用：已有更正记录时重算预算桶，否则按采购金额结算或释放预扣。
%% @end
repair_budget(Conn, Id, Seq) ->
    Sql =
        "SELECT x.amount IS NOT NULL,c.amount::text,a.failure_reason\n"
        "        FROM gatewong.reservations b JOIN gatewong.attempts a USING(request_id,seq)\n"
        "        LEFT JOIN gatewong.corrections x USING(request_id,seq)\n"
        "        LEFT JOIN gatewong.cost_entries c ON c.request_id=b.request_id AND c.seq=b.seq AND c.kind='purchase'\n"
        "        WHERE b.request_id=$1 AND b.seq=$2 AND b.state IN ('held','review')",
    case epgsql:equery(Conn, Sql, [Id, Seq]) of
        {ok, _, []} -> ok;
        {ok, _, [{true, _, _}]} -> gw_budget:correct(Conn, Id, Seq);
        {ok, _, [{false, Amount, Reason}]} -> gw_budget:settle(Conn, Id, Seq, Amount, Reason)
    end.
