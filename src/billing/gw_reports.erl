%%%-------------------------------------------------------------------
%%% @author wangcw
%%% @copyright (C) 2024, REDGREAT
%%% @doc
%%%
%%% 报表查询：把请求明细与各类聚合统计拼成参数化 SQL，业务日按 Asia/Shanghai 计算。
%%%
%%% @end
%%% Created : 2026-12-27 15:28:21
%%%-------------------------------------------------------------------
-module(gw_reports).
-author("wangcw").

%%%===================================================================
%%% 导出
%%%===================================================================
-export([query/3]).

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% 按动作构造报表查询，返回 {SQL 片段, 参数列表}。
%% 两个子句分别处理：request_detail 取单个请求的明细与各次尝试；
%% 其余动作为聚合报表，先校验日期范围与过滤条件，再拼出带分页的统计 SQL。
%% @end
query(request_detail, Tenant, Id) ->
    {
        "SELECT f.request_id,f.status,f.started_at,f.owner_id,f.key_id,f.project,f.alias_id,\n"
        "        f.alias_name,f.revision,json_agg(json_build_object(\n"
        "        'seq',f.seq,'status',f.attempt_status,'started_at',f.attempt_started_at,'finished_at',f.finished_at,\n"
        "        'channel_id',f.channel_id,'channel_name',f.channel_name,'upstream_model',f.upstream_model,\n"
        "        'config_version',f.config_version,'failure_reason',f.failure_reason,'first_content_ms',f.first_content_ms,\n"
        "        'usage',f.usage,'usage_source',f.usage_source,'cost_status',f.cost_status,'currency',f.currency,\n"
        "        'confirmed_amount',f.confirmed_amount::text,'pending_amount',f.pending_amount::text,\n"
        "        'costs',(SELECT json_agg(d ORDER BY d.kind) FROM gatewong.reviewed_costs d\n"
        "                 WHERE d.request_id=f.request_id AND d.seq=f.seq)) ORDER BY f.seq) AS attempts\n"
        "      FROM gatewong.operation_attempts f WHERE f.tenant_id=$1 AND f.request_id=$2\n"
        "      GROUP BY f.request_id,f.status,f.started_at,f.owner_id,f.key_id,f.project,f.alias_id,f.alias_name,f.revision",
        [Tenant, request_id(Id)]
    };
query(Action, Tenant, Q) ->
    {Today, _} = calendar:system_time_to_universal_time(
        erlang:system_time(second) + 8 * 3600, second
    ),
    From = day(maps:get(<<"date">>, Q, Today)),
    To = day(maps:get(<<"to">>, Q, From)),
    Days = calendar:date_to_gregorian_days(To) - calendar:date_to_gregorian_days(From),
    Days >= 0 andalso Days < 31 orelse invalid(),
    Keys = [<<"key_id">>, <<"owner_id">>, <<"alias_id">>, <<"request_id">>, <<"status">>],
    Found = [{K, V} || K <- Keys, {ok, V} <- [maps:find(K, Q)]],
    lists:all(
        fun({_, V}) ->
            is_binary(V) andalso byte_size(V) =< 64 andalso
                binary:match(V, <<0>>) =:= nomatch
        end,
        Found
    ) orelse invalid(),
    Filters = [{K, filter_value(K, V)} || {K, V} <- Found],
    Where = [[" AND ", K, "=$", integer_to_list(N)] || {N, {K, _}} <- lists:enumerate(4, Filters)],
    Sql = [
        "WITH facts AS (SELECT * FROM gatewong.operation_attempts WHERE tenant_id=$1\n"
        "          AND started_at >= ($2::date::timestamp AT TIME ZONE 'Asia/Shanghai')\n"
        "          AND started_at < (($3::date+1)::timestamp AT TIME ZONE 'Asia/Shanghai')",
        Where,
        ")",
        report(Action, Q)
    ],
    {Sql, [Tenant, From, To | [V || {_, V} <- Filters]]}.

%%====================================================================
%% 内部函数
%%====================================================================

%% @doc
%% 把查询参数里的日期归一化成 {年, 月, 日}。
%% 三个子句分别处理：已经是日期元组则原样返回、"YYYY-MM-DD" 二进制则解析并校验、
%% 其它类型一律视为非法。
%% @end
day({_, _, _} = Date) ->
    Date;
day(<<Y:4/binary, "-", M:2/binary, "-", D:2/binary>>) ->
    try
        Date = {binary_to_integer(Y), binary_to_integer(M), binary_to_integer(D)},
        calendar:valid_date(Date) andalso element(1, Date) >= 1 orelse invalid(),
        Date
    catch
        error:badarg -> invalid()
    end;
day(_) ->
    invalid().

%% @doc
%% 把请求 ID 参数转成正整数，非数字或不大于 0 时抛非法参数。
%% @end
request_id(Value) ->
    try binary_to_integer(Value) of
        N when N > 0 -> N;
        _ -> invalid()
    catch
        error:badarg -> invalid()
    end.

%% @doc
%% 归一化过滤条件取值：request_id 转成整数，其余保持原样。
%% @end
filter_value(<<"request_id">>, Value) -> request_id(Value);
filter_value(_, Value) -> Value.

%% @doc
%% 统一抛出非法参数异常，由上层转成 400 响应。
%% @end
invalid() -> throw({catalog, invalid_payload}).

%% @doc
%% 返回把 facts 按请求聚合的 calls CTE 片段，供概览与请求列表复用。
%% @end
calls() ->
    ", calls AS (SELECT request_id,started_at,status,owner_id,key_id,project,alias_id,alias_name,revision,\n"
    "      count(*) AS attempt_count,min(first_content_ms) AS first_content_ms,sum(tokens) AS total_tokens,\n"
    "      count(*) FILTER (WHERE tokens IS NULL) AS missing_usage_count,\n"
    "      count(*) FILTER (WHERE cost_status='PENDING_REVIEW') AS pending_count\n"
    "      FROM facts GROUP BY request_id,started_at,status,owner_id,key_id,project,alias_id,alias_name,revision)".

%% @doc
%% 返回金额与用量的聚合列表达式，按币种分组统计已确认与待复核金额。
%% @end
money() ->
    "currency,count(DISTINCT request_id) AS request_count,count(*) AS attempt_count,\n"
    "     sum(tokens) AS total_tokens,sum(confirmed_amount)::text AS confirmed_amount,\n"
    "     sum(pending_amount)::text AS pending_amount,\n"
    "     count(*) FILTER (WHERE cost_status='PENDING_REVIEW') AS pending_count,\n"
    "     count(*) FILTER (WHERE cost_status='PENDING_REVIEW' AND pending_amount IS NULL) AS unknown_count,\n"
    "     count(*) FILTER (WHERE cost_status='CORRECTED') AS corrected_count".

%% @doc
%% 按动作生成报表主体 SQL。
%% 三个子句分别处理：overview 输出整体概览与分币种成本，requests 输出分页请求列表，
%% cost_summary 按 channel、user、key、alias 或 date 维度分组统计成本。
%% @end
report(overview, _) ->
    [
        calls(),
        ", totals AS (SELECT ",
        money(),
        " FROM facts GROUP BY currency)\n"
        "     SELECT $2::date AS date,$3::date AS end_date,count(*) AS request_count,\n"
        "       coalesce(sum(attempt_count),0) AS attempt_count,\n"
        "       count(*) FILTER (WHERE status='completed') AS success_count,\n"
        "       round(avg((status='completed')::int)*100,2) AS success_rate,\n"
        "       count(first_content_ms) AS first_content_samples,\n"
        "       round((percentile_cont(0.95) WITHIN GROUP (ORDER BY first_content_ms))::numeric,2) AS first_content_p95_ms,\n"
        "       sum(total_tokens) AS total_tokens,coalesce(sum(missing_usage_count),0) AS missing_usage_count,\n"
        "       coalesce(sum(pending_count),0) AS pending_count,\n"
        "       ARRAY(SELECT t FROM totals t ORDER BY currency) AS costs FROM calls"
    ];
report(requests, Q) ->
    [calls(), page("calls", "started_at DESC,request_id DESC", Q)];
%% 请求总数：与列表共用同一套过滤条件，供分页懒查总数使用。
report(request_count, _) ->
    [calls(), " SELECT count(*) AS count FROM calls"];
%% 趋势图：按小时或按日分桶，返回请求数、成功数、Token 与首字 P95，供概览图表使用。
report(trend, Q) ->
    Expr =
        case maps:get(<<"bucket">>, Q, <<"hour">>) of
            <<"hour">> ->
                "date_trunc('hour',started_at AT TIME ZONE 'Asia/Shanghai')";
            <<"day">> ->
                "((started_at AT TIME ZONE 'Asia/Shanghai')::date)";
            _ ->
                invalid()
        end,
    [
        calls(),
        " SELECT ",
        Expr,
        " AS bucket,count(*) AS request_count,\n"
        "   count(*) FILTER (WHERE status='completed') AS success_count,\n"
        "   coalesce(sum(attempt_count),0) AS attempt_count,\n"
        "   count(first_content_ms) AS first_content_samples,\n"
        "   round((percentile_cont(0.95) WITHIN GROUP (ORDER BY first_content_ms))::numeric,2) AS first_content_p95_ms,\n"
        "   sum(total_tokens) AS total_tokens\n"
        "   FROM calls GROUP BY 1 ORDER BY 1"
    ];
report(cost_summary, Q) ->
    {Dimension, Label} = cost_dimension(Q),
    [
        ", totals AS (SELECT ",
        Dimension,
        " AS group_id,",
        Label,
        " AS label,",
        money(),
        " FROM facts GROUP BY 1,2,currency)",
        page("totals", "group_id,currency", Q)
    ];
report(cost_count, Q) ->
    {Dimension, Label} = cost_dimension(Q),
    [
        ", totals AS (SELECT ",
        Dimension,
        " AS group_id,",
        Label,
        " AS label,",
        money(),
        " FROM facts GROUP BY 1,2,currency)",
        " SELECT count(*) AS count FROM totals"
    ].

%% @doc
%% 生成分页 SELECT 片段，返回总数与当前页条目数组。
%% 参数 Table 是数据来源、Order 是排序表达式、Q 提供页码与每页条数。
%% @end
page(Table, Order, Q) ->
    Page = number(maps:get(<<"page">>, Q, <<"1">>), 1000000),
    Size = number(maps:get(<<"page_size">>, Q, <<"25">>), 200),
    [
        " SELECT count(*) AS total,ARRAY(SELECT t FROM ",
        Table,
        " t ORDER BY ",
        Order,
        " LIMIT ",
        integer_to_list(Size),
        " OFFSET ",
        integer_to_list((Page - 1) * Size),
        ") AS items FROM ",
        Table
    ].

%% @doc
%% 把分页参数解析成 1..Max 之间的正整数，位数过多或越界时抛非法参数。
%% @end
number(B, Max) when is_binary(B), byte_size(B) =< 7 ->
    try binary_to_integer(B) of
        N when N > 0, N =< Max -> N;
        _ -> invalid()
    catch
        error:badarg -> invalid()
    end;
number(_, _) ->
    invalid().

%% @doc
%% 按 group_by 参数返回费用分组的维度列表达式与显示名列表达式，
%% 非法取值直接判定为无效请求。
%% @end
cost_dimension(Q) ->
    case maps:get(<<"group_by">>, Q, <<"channel">>) of
        <<"channel">> ->
            {"channel_id", "channel_name"};
        <<"user">> ->
            {"owner_id", "owner_id"};
        <<"key">> ->
            {"key_id", "project"};
        <<"alias">> ->
            {"alias_id", "alias_name"};
        <<"date">> ->
            {"(started_at AT TIME ZONE 'Asia/Shanghai')::date",
                "(started_at AT TIME ZONE 'Asia/Shanghai')::date"};
        _ ->
            invalid()
    end.
