%%-------------------------------------------------------------------
%% @author wangcw
%% @copyright (C) 2024, REDGREAT
%% @doc
%%
%% 配置目录的只读查询：按动作返回用户、密钥、费率、任务、报表、渠道与别名等数据。
%%
%% @end
%% Created : 2026-12-30 10:00:00
%%-------------------------------------------------------------------
-module(gw_catalog_read).
-author("wangcw").

-export([handle/2]).

-import(gw_catalog_util, [identity/0, list/2, one/1, fail/1, request_id/1, eligible/1]).

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% 只读查询入口：按动作分发到具体查询子句。
%% @end
handle(Action, Id) ->
    read_data(Action, Id).

read_data(users, Query) when is_binary(Query), byte_size(Query) =< 200 ->
    {Tenant, Schema} = identity(),
    list(
        [
            "SELECT id, loginname, username FROM ",
            Schema,
            ".eadm_user\n"
            "           WHERE tenantid = $1 AND NOT deleted AND userstatus = 0\n"
            "           AND (strpos(lower(loginname),lower($2)) > 0 OR strpos(lower(username),lower($2)) > 0)\n"
            "           ORDER BY loginname, id LIMIT 30"
        ],
        [Tenant, Query]
    );
read_data(users, _) ->
    fail(invalid_payload);
read_data(keys, _) ->
    {Tenant, _} = identity(),
    list("SELECT * FROM gatewong.key_details WHERE tenant_id = $1 ORDER BY created_at DESC", [
        Tenant
    ]);
read_data(key, Id) ->
    {Tenant, _} = identity(),
    one(list("SELECT * FROM gatewong.key_details WHERE tenant_id = $1 AND id = $2", [Tenant, Id]));
read_data(limits, Id) ->
    read_data(key, Id),
    case list("SELECT rpm,tpm,concurrency FROM gatewong.key_limits WHERE key_id=$1", [Id]) of
        [] -> #{rpm => 0, tpm => 0, concurrency => 0};
        [Limits] -> Limits
    end;
read_data(budgets, Id) ->
    read_data(key, Id),
    list("SELECT * FROM gatewong.budget_status WHERE key_id=$1 ORDER BY currency", [Id]);
read_data(policies, _) ->
    list("SELECT * FROM gatewong.price_policies ORDER BY name", []);
read_data(versions, Id) ->
    list(
        "SELECT v.*, (SELECT jsonb_agg(p.rates || (to_jsonb(p) - 'rates' - 'version_id')\n"
        "          ORDER BY day_type,start_min) FROM gatewong.price_periods p WHERE p.version_id=v.id) periods\n"
        "          FROM gatewong.price_versions v WHERE v.policy_id=$1 ORDER BY version DESC",
        [Id]
    );
read_data(jobs, Status) ->
    {Tenant, _} = identity(),
    lists:member(Status, [null, <<"failed">>, <<"running">>, <<"queued">>, <<"done">>]) orelse
        fail(invalid_payload),
    list(
        "SELECT job_key,kind,channel_id,report_day,state,attempts,run_at,lease_until,last_error,finished_at\n"
        "          FROM gatewong.jobs WHERE tenant_id=$1 AND ($2::text IS NULL OR state=$2)\n"
        "          ORDER BY coalesce(finished_at,run_at) DESC,job_key LIMIT 100",
        [Tenant, Status]
    );
read_data(daily_reports, _) ->
    {Tenant, _} = identity(),
    list(
        "SELECT d.report_day,d.generated_at,d.summary,j.state AS job_state\n"
        "          FROM gatewong.daily_reports d JOIN gatewong.jobs j ON j.tenant_id=d.tenant_id\n"
        "          AND j.job_key='daily:'||to_char(d.report_day,'YYYY-MM-DD')\n"
        "          WHERE d.tenant_id=$1 ORDER BY d.report_day DESC LIMIT 31",
        [Tenant]
    );
read_data(review_page, Query) ->
    bill_page(
        "r.* FROM gatewong.reconciliation r WHERE r.tenant_id=$1",
        "corrected_at DESC NULLS FIRST,started_at,request_id,seq",
        Query
    );
read_data(cost_page, Query) ->
    bill_page(
        "r.* FROM gatewong.reviewed_costs r JOIN gatewong.api_keys k ON k.id=r.key_id WHERE k.tenant_id=$1",
        "started_at DESC,request_id DESC,seq,kind",
        Query
    );
read_data(reconciliation, _) ->
    {Tenant, _} = identity(),
    list(
        "SELECT * FROM gatewong.reconciliation WHERE tenant_id=$1\n"
        "          ORDER BY corrected_at DESC NULLS FIRST,started_at,request_id,seq LIMIT 200",
        [Tenant]
    );
read_data(Action, Query) when
    Action =:= request_count;
    Action =:= cost_count
->
    {Tenant, _} = identity(),
    {Sql, Params} = gw_reports:query(Action, Tenant, Query),
    one(list(Sql, Params));
read_data(trend, Query) ->
    {Tenant, _} = identity(),
    {Sql, Params} = gw_reports:query(trend, Tenant, Query),
    #{items => list(Sql, Params)};
read_data(Action, Query) when
    Action =:= overview;
    Action =:= requests;
    Action =:= cost_summary;
    Action =:= request_detail
->
    {Tenant, _} = identity(),
    {Sql, Params} = gw_reports:query(Action, Tenant, Query),
    one(list(Sql, Params));
read_data(costs, _) ->
    {Tenant, _} = identity(),
    list(
        "SELECT d.* FROM gatewong.reviewed_costs d JOIN gatewong.api_keys k ON k.id=d.key_id\n"
        "          WHERE k.tenant_id=$1 ORDER BY d.started_at DESC,d.seq,d.kind LIMIT 200",
        [Tenant]
    );
read_data(request_costs, Id) ->
    {Tenant, _} = identity(),
    list(
        "SELECT d.* FROM gatewong.reviewed_costs d JOIN gatewong.api_keys k ON k.id=d.key_id\n"
        "          WHERE request_id=$1 AND k.tenant_id=$2 ORDER BY seq,d.kind",
        [request_id(Id), Tenant]
    );
read_data(providers, _) ->
    list("SELECT * FROM gatewong.providers ORDER BY name", []);
read_data(channels, _) ->
    list("SELECT * FROM gatewong.channel_details ORDER BY name, id", []);
read_data(channel, Id) ->
    one(list("SELECT * FROM gatewong.channel_details WHERE id = $1", [Id]));
read_data(all_models, _) ->
    list("SELECT * FROM gatewong.channel_models ORDER BY channel_id,upstream_model", []);
read_data(models, Id) ->
    read_data(channel, Id),
    list("SELECT * FROM gatewong.channel_models WHERE channel_id = $1 ORDER BY upstream_model", [Id]);
read_data(references, Id) ->
    read_data(channel, Id),
    list(
        "SELECT DISTINCT alias_id, name, current_revision FROM gatewong.live_candidates\n"
        "          WHERE channel_id = $1 ORDER BY name",
        [Id]
    );
read_data(aliases, _) ->
    list("SELECT * FROM gatewong.aliases ORDER BY name", []);
read_data(alias, Id) ->
    one(list("SELECT * FROM gatewong.aliases WHERE id = $1", [Id]));
read_data(routes, Id) ->
    read_data(alias, Id),
    list(
        "SELECT * FROM gatewong.draft_candidates WHERE alias_id = $1\n"
        "          ORDER BY priority, channel_model_id",
        [Id]
    );
read_data(revisions, Id) ->
    read_data(alias, Id),
    list("SELECT * FROM gatewong.alias_revisions WHERE alias_id = $1 ORDER BY revision DESC", [Id]);
read_data(simulate, Id) ->
    read_data(alias, Id),
    Routes = list(
        "SELECT d.*,c.config_version FROM gatewong.draft_candidates d\n"
        "                   JOIN gatewong.channels c ON c.id=d.channel_id WHERE alias_id=$1",
        [Id]
    ),
    {Ready, Excluded} = lists:partition(
        fun(R) -> maps:get(<<"eligible">>, R) end,
        [simulation(R) || R <- Routes]
    ),
    gw_selector:order(Ready) ++ Excluded.

%% @doc
%% 给一条候选路由标注是否可用，不可用时写明排除原因。
%% 渠道未激活或未验证时原因为渠道状态，熔断打开时原因为 circuit_open。
%% @end
simulation(Route) ->
    case eligible(Route) of
        true ->
            case gw_breaker:available(Route) of
                true ->
                    Route#{<<"eligible">> => true};
                false ->
                    Route#{<<"eligible">> => false, <<"excluded_reason">> => <<"circuit_open">>}
            end;
        false ->
            Route#{
                <<"eligible">> => false,
                <<"excluded_reason">> => maps:get(<<"status">>, Route)
            }
    end.

%% 条数与明细使用同一语句快照，越界页仍返回总数。
bill_page(Source, Order, Query) ->
    {Tenant, _} = identity(),
    Page = bounded(maps:get(<<"page">>, Query, <<"1">>), 2147483647),
    Size = bounded(maps:get(<<"page_size">>, Query, <<"10">>), 100),
    {Filter, Params} =
        case maps:get(<<"request_id">>, Query, <<>>) of
            <<>> -> {"", []};
            Id -> {" AND r.request_id=$4", [bounded(Id, 9223372036854775807)]}
        end,
    State =
        case maps:get(<<"state">>, Query, <<>>) of
            <<>> -> "";
            <<"pending">> -> " AND r.confirmed_amount IS NULL";
            <<"confirmed">> -> " AND r.confirmed_amount IS NOT NULL";
            _ -> fail(invalid_payload)
        end,
    one(
        list(
            [
                "WITH bills AS NOT MATERIALIZED (SELECT ",
                Source,
                Filter,
                State,
                ") SELECT (SELECT count(*) FROM bills) AS total,",
                " coalesce((SELECT json_agg(p) FROM (SELECT * FROM bills ORDER BY ",
                Order,
                " LIMIT $2 OFFSET $3) p),'[]'::json) AS items"
            ],
            [Tenant, Size, (Page - 1) * Size | Params]
        )
    ).

bounded(Value, Max) when is_binary(Value), byte_size(Value) =< 19 ->
    case request_id(Value) of
        N when N =< Max -> N;
        _ -> fail(invalid_payload)
    end;
bounded(_, _) ->
    fail(invalid_payload).
