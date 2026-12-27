-module(gw_reports).
-export([query/3]).

query(request_detail, Tenant, Id) ->
    {"SELECT f.request_id,f.status,f.started_at,f.owner_id,f.key_id,f.project,f.alias_id,
        f.alias_name,f.revision,json_agg(json_build_object(
        'seq',f.seq,'status',f.attempt_status,'started_at',f.attempt_started_at,'finished_at',f.finished_at,
        'channel_id',f.channel_id,'channel_name',f.channel_name,'upstream_model',f.upstream_model,
        'config_version',f.config_version,'failure_reason',f.failure_reason,'first_content_ms',f.first_content_ms,
        'usage',f.usage,'usage_source',f.usage_source,'cost_status',f.cost_status,'currency',f.currency,
        'confirmed_amount',f.confirmed_amount::text,'pending_amount',f.pending_amount::text,
        'costs',(SELECT json_agg(d ORDER BY d.kind) FROM gatewong.reviewed_costs d
                 WHERE d.request_id=f.request_id AND d.seq=f.seq)) ORDER BY f.seq) AS attempts
      FROM gatewong.operation_attempts f WHERE f.tenant_id=$1 AND f.request_id=$2
      GROUP BY f.request_id,f.status,f.started_at,f.owner_id,f.key_id,f.project,f.alias_id,f.alias_name,f.revision",
     [Tenant,Id]};
query(Action, Tenant, Q) ->
    {Today,_} = calendar:system_time_to_universal_time(erlang:system_time(second)+8*3600, second),
    From = day(maps:get(<<"date">>, Q, Today)),
    To = day(maps:get(<<"to">>, Q, From)),
    Days = calendar:date_to_gregorian_days(To)-calendar:date_to_gregorian_days(From),
    Days >= 0 andalso Days < 31 orelse invalid(),
    Keys = [<<"key_id">>,<<"owner_id">>,<<"alias_id">>,<<"request_id">>,<<"status">>],
    Filters = [{K,V} || K <- Keys, {ok,V} <- [maps:find(K,Q)]],
    lists:all(fun({_,V}) -> is_binary(V) andalso byte_size(V) =< 64
                             andalso binary:match(V,<<0>>) =:= nomatch end, Filters) orelse invalid(),
    Where = [[" AND ",K,"=$",integer_to_list(N)] || {N,{K,_}} <- lists:enumerate(4, Filters)],
    Sql = ["WITH facts AS (SELECT * FROM gatewong.operation_attempts WHERE tenant_id=$1
          AND started_at >= ($2::date::timestamp AT TIME ZONE 'Asia/Shanghai')
          AND started_at < (($3::date+1)::timestamp AT TIME ZONE 'Asia/Shanghai')", Where, ")",
          report(Action,Q)],
    {Sql,[Tenant,From,To | [V || {_,V} <- Filters]]}.

day({_,_,_}=Date) -> Date;
day(<<Y:4/binary,"-",M:2/binary,"-",D:2/binary>>) ->
    try
        Date = {binary_to_integer(Y),binary_to_integer(M),binary_to_integer(D)},
        calendar:valid_date(Date) andalso element(1,Date) >= 1 orelse invalid(),
        Date
    catch error:badarg -> invalid() end;
day(_) -> invalid().

invalid() -> throw({catalog,invalid_payload}).

calls() ->
    ", calls AS (SELECT request_id,started_at,status,owner_id,key_id,project,alias_id,alias_name,revision,
      count(*) AS attempt_count,min(first_content_ms) AS first_content_ms,sum(tokens) AS total_tokens,
      count(*) FILTER (WHERE tokens IS NULL) AS missing_usage_count,
      count(*) FILTER (WHERE cost_status='PENDING_REVIEW') AS pending_count
      FROM facts GROUP BY request_id,started_at,status,owner_id,key_id,project,alias_id,alias_name,revision)".

money() ->
    "currency,count(DISTINCT request_id) AS request_count,count(*) AS attempt_count,
     sum(tokens) AS total_tokens,sum(confirmed_amount)::text AS confirmed_amount,
     sum(pending_amount)::text AS pending_amount,
     count(*) FILTER (WHERE cost_status='PENDING_REVIEW') AS pending_count,
     count(*) FILTER (WHERE cost_status='PENDING_REVIEW' AND pending_amount IS NULL) AS unknown_count,
     count(*) FILTER (WHERE cost_status='CORRECTED') AS corrected_count".

report(overview, _) ->
    [calls(),", totals AS (SELECT ",money()," FROM facts GROUP BY currency)
     SELECT $2::date AS date,$3::date AS end_date,count(*) AS request_count,
       coalesce(sum(attempt_count),0) AS attempt_count,
       count(*) FILTER (WHERE status='completed') AS success_count,
       round(avg((status='completed')::int)*100,2) AS success_rate,
       count(first_content_ms) AS first_content_samples,
       round((percentile_cont(0.95) WITHIN GROUP (ORDER BY first_content_ms))::numeric,2) AS first_content_p95_ms,
       sum(total_tokens) AS total_tokens,coalesce(sum(missing_usage_count),0) AS missing_usage_count,
       coalesce(sum(pending_count),0) AS pending_count,
       ARRAY(SELECT t FROM totals t ORDER BY currency) AS costs FROM calls"];
report(requests, Q) ->
    [calls(), page("calls","started_at DESC,request_id DESC",Q)];
report(cost_summary, Q) ->
    {Dimension,Label} = case maps:get(<<"group_by">>,Q,<<"channel">>) of
        <<"channel">> -> {"channel_id","channel_name"};
        <<"user">> -> {"owner_id","owner_id"};
        <<"key">> -> {"key_id","project"};
        <<"alias">> -> {"alias_id","alias_name"};
        <<"date">> -> {"(started_at AT TIME ZONE 'Asia/Shanghai')::date","(started_at AT TIME ZONE 'Asia/Shanghai')::date"};
        _ -> invalid()
    end,
    [", totals AS (SELECT ",Dimension," AS group_id,",Label," AS label,",money(),
     " FROM facts GROUP BY 1,2,currency)",page("totals","group_id,currency",Q)].

page(Table, Order, Q) ->
    Page = number(maps:get(<<"page">>,Q,<<"1">>),1000000),
    Size = number(maps:get(<<"page_size">>,Q,<<"25">>),200),
    [" SELECT count(*) AS total,ARRAY(SELECT t FROM ",Table," t ORDER BY ",Order,
     " LIMIT ",integer_to_list(Size)," OFFSET ",integer_to_list((Page-1)*Size),") AS items FROM ",Table].

number(B,Max) when is_binary(B), byte_size(B) =< 7 ->
    try binary_to_integer(B) of
        N when N > 0, N =< Max -> N;
        _ -> invalid()
    catch error:badarg -> invalid() end;
number(_,_) -> invalid().
