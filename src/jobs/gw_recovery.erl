-module(gw_recovery).
-export([scan/2]).

%% The job lease is locked by gw_jobs. Skip live settlement and manual review
%% transactions, then recheck candidates after locking to avoid stale decisions.
scan(Conn,Tenant) ->
    Sql = "SELECT a.request_id,a.seq FROM gatewong.repair_queue q
        JOIN gatewong.attempts a USING(request_id,seq) WHERE q.tenant_id=$1
        ORDER BY a.started_at,a.request_id,a.seq LIMIT 20 FOR UPDATE OF a SKIP LOCKED",
    {ok,_,Rows} = epgsql:equery(Conn,Sql,[Tenant]),
    lists:foreach(fun({Id,Seq}) -> repair(Conn,Tenant,Id,Seq) end,Rows).

repair(Conn,Tenant,Id,Seq) ->
    case epgsql:equery(Conn,"SELECT 1 FROM gatewong.repair_queue
            WHERE tenant_id=$1 AND request_id=$2 AND seq=$3",[Tenant,Id,Seq]) of
        {ok,_,[]} -> ok;
        {ok,_,[{1}]} ->
            ok = gw_ledger:recover(Conn,Id,Seq),
            apply_statement(Conn,Tenant,Id,Seq),
            repair_budget(Conn,Id,Seq),
            {ok,1} = epgsql:equery(Conn,"INSERT INTO gatewong.admin_audit(actor_id,action,object_id,details)
                SELECT 'gw_recovery','repair_attempt',a.request_id,jsonb_build_object('seq',a.seq,
                  'reservation',b.state,'corrected',x.amount IS NOT NULL,'reason',a.failure_reason)
                FROM gatewong.attempts a LEFT JOIN gatewong.reservations b USING(request_id,seq)
                LEFT JOIN gatewong.corrections x USING(request_id,seq) WHERE a.request_id=$1 AND a.seq=$2",[Id,Seq])
    end.

apply_statement(Conn,Tenant,Id,Seq) ->
    Sql = "INSERT INTO gatewong.corrections(request_id,seq,currency,amount,evidence,actor_id)
        SELECT s.request_id,s.seq,s.currency,s.amount,s.evidence,s.actor_id
        FROM gatewong.statement_lines s JOIN gatewong.reconciliation v USING(request_id,seq)
        JOIN gatewong.channel_models m ON m.id=v.channel_model_id AND m.channel_id=s.channel_id
        WHERE s.request_id=$1 AND s.seq=$2 AND v.tenant_id=$3 AND v.confirmed_amount IS NULL
          AND (v.currency IS NULL OR v.currency=s.currency) ON CONFLICT DO NOTHING",
    case epgsql:equery(Conn,Sql,[Id,Seq,Tenant]) of
        {ok,1} -> gw_budget:correct(Conn,Id,Seq);
        {ok,0} -> ok
    end.

repair_budget(Conn,Id,Seq) ->
    Sql = "SELECT x.amount IS NOT NULL,c.amount::text,a.failure_reason
        FROM gatewong.reservations b JOIN gatewong.attempts a USING(request_id,seq)
        LEFT JOIN gatewong.corrections x USING(request_id,seq)
        LEFT JOIN gatewong.cost_entries c ON c.request_id=b.request_id AND c.seq=b.seq AND c.kind='purchase'
        WHERE b.request_id=$1 AND b.seq=$2 AND b.state IN ('held','review')",
    case epgsql:equery(Conn,Sql,[Id,Seq]) of
        {ok,_,[]} -> ok;
        {ok,_,[{true,_,_}]} -> gw_budget:correct(Conn,Id,Seq);
        {ok,_,[{false,Amount,Reason}]} -> gw_budget:settle(Conn,Id,Seq,Amount,Reason)
    end.
