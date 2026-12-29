%%%-------------------------------------------------------------------
%%% @author wangcw
%%% @copyright (C) 2024, REDGREAT
%%% @doc
%%%
%%% HTTP 入口：编译 Cowboy 路由表、启动 ranch 监听，并提供健康检查与就绪探针。
%%%
%%% @end
%%% Created : 2026-12-27 15:28:21
%%%-------------------------------------------------------------------
-module(gw_http).
-author("wangcw").

%%%===================================================================
%%% 导出
%%%===================================================================
-export([child_spec/0, init/2]).

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% 构造 HTTP 监听器的子进程规范：编译全部路由，并按应用配置绑定地址与端口。
%% 管理台静态资源由 cowboy_static 直接托管。
%% @end
child_spec() ->
    Dispatch = cowboy_router:compile([
        {'_', [
            {"/v1/chat/completions", gw_pipeline, []},
            {"/v1/models", gw_models_http, []},
            {"/api/admin/price-policies", gw_catalog_http, #{
                <<"GET">> => policies, <<"POST">> => new_policy
            }},
            {"/api/admin/price-policies/:id/versions", gw_catalog_http, #{
                <<"GET">> => versions, <<"POST">> => publish_price
            }},
            {"/api/admin/channel-models/:id/token-bounds", gw_catalog_http, #{
                <<"PUT">> => token_bounds
            }},
            {"/api/admin/channel-models/:id/price-policy", gw_catalog_http, #{
                <<"PUT">> => purchase_policy
            }},
            {"/api/admin/aliases/:id/price-policy", gw_catalog_http, #{
                <<"PUT">> => reference_policy
            }},
            {"/api/admin/reconciliation", gw_catalog_http, #{<<"GET">> => reconciliation}},
            {"/api/admin/requests/:id/statement", gw_catalog_http, #{<<"POST">> => statement}},
            {"/api/admin/requests/:id/reconcile", gw_catalog_http, #{<<"POST">> => reconcile}},
            {"/api/admin/aliases/:id/rollback", gw_catalog_http, #{<<"POST">> => rollback_alias}},
            {"/api/admin/jobs", gw_catalog_http, #{<<"GET">> => jobs}},
            {"/api/admin/daily-reports", gw_catalog_http, #{<<"GET">> => daily_reports}},
            {"/api/admin/overview", gw_catalog_http, #{<<"GET">> => overview}},
            {"/api/admin/trend", gw_catalog_http, #{<<"GET">> => trend}},
            {"/api/admin/requests", gw_catalog_http, #{<<"GET">> => requests}},
            {"/api/admin/requests/count", gw_catalog_http, #{<<"GET">> => request_count}},
            {"/api/admin/requests/:id", gw_catalog_http, #{<<"GET">> => request_detail}},
            {"/api/admin/costs/summary", gw_catalog_http, #{<<"GET">> => cost_summary}},
            {"/api/admin/costs/count", gw_catalog_http, #{<<"GET">> => cost_count}},
            {"/api/admin/costs", gw_catalog_http, #{<<"GET">> => costs}},
            {"/api/admin/requests/:id/costs", gw_catalog_http, #{<<"GET">> => request_costs}},
            {"/api/admin/users", gw_catalog_http, #{<<"GET">> => users}},
            {"/api/admin/keys", gw_catalog_http, #{<<"GET">> => keys, <<"POST">> => new_key}},
            {"/api/admin/keys/:id", gw_catalog_http, #{<<"GET">> => key}},
            {"/api/admin/keys/:id/limits", gw_catalog_http, #{
                <<"GET">> => limits, <<"PUT">> => set_limits
            }},
            {"/api/admin/keys/:id/budgets", gw_catalog_http, #{
                <<"GET">> => budgets, <<"PUT">> => set_budget
            }},
            {"/api/admin/keys/:id/aliases", gw_catalog_http, #{<<"PUT">> => key_aliases}},
            {"/api/admin/keys/:id/rotate", gw_catalog_http, #{<<"POST">> => rotate_key}},
            {"/api/admin/keys/:id/revoke", gw_catalog_http, #{<<"POST">> => revoke_key}},
            {"/health", ?MODULE, health},
            {"/ready", ?MODULE, ready},
            {"/api/admin/login", gw_admin_http, login},
            {"/api/admin/session", gw_admin_http, session},
            {"/api/admin/logout", gw_admin_http, logout},
            {"/api/admin/providers", gw_catalog_http, #{
                <<"GET">> => providers, <<"POST">> => new_provider
            }},
            {"/api/admin/channels", gw_catalog_http, #{
                <<"GET">> => channels, <<"POST">> => new_channel
            }},
            {"/api/admin/channels/:id", gw_catalog_http, #{
                <<"GET">> => channel, <<"PATCH">> => edit_channel, <<"DELETE">> => delete_channel
            }},
            {"/api/admin/channels/:id/test", gw_catalog_http, #{<<"POST">> => test_channel}},
            {"/api/admin/channels/:id/activate", gw_catalog_http, #{<<"POST">> => activate_channel}},
            {"/api/admin/channels/:id/disable", gw_catalog_http, #{<<"POST">> => disable_channel}},
            {"/api/admin/channels/:id/references", gw_catalog_http, #{<<"GET">> => references}},
            {"/api/admin/channels/:id/models", gw_catalog_http, #{
                <<"GET">> => models, <<"POST">> => new_model
            }},
            {"/api/admin/aliases", gw_catalog_http, #{
                <<"GET">> => aliases, <<"POST">> => new_alias
            }},
            {"/api/admin/aliases/:id", gw_catalog_http, #{<<"GET">> => alias}},
            {"/api/admin/aliases/:id/routes", gw_catalog_http, #{
                <<"GET">> => routes, <<"PUT">> => replace_routes
            }},
            {"/api/admin/aliases/:id/simulate", gw_catalog_http, #{<<"GET">> => simulate}},
            {"/api/admin/aliases/:id/publish", gw_catalog_http, #{<<"POST">> => publish_alias}},
            {"/api/admin/aliases/:id/disable", gw_catalog_http, #{<<"POST">> => disable_alias}},
            {"/api/admin/aliases/:id/revisions", gw_catalog_http, #{<<"GET">> => revisions}},
            {"/admin", cowboy_static, {priv_file, gatewong, "static/index.html"}},
            %% 图标等根级静态文件与打包资源一并由 static 目录托管。
            {"/admin/[...]", cowboy_static, {priv_dir, gatewong, "static"}}
        ]}
    ]),
    IP = application:get_env(gatewong, http_ip, {127, 0, 0, 1}),
    Port = application:get_env(gatewong, http_port, 8080),
    ranch:child_spec(
        gw_http_listener,
        ranch_tcp,
        #{socket_opts => [{ip, IP}, {port, Port}], connection_type => supervisor},
        cowboy_clear,
        #{
            env => #{dispatch => Dispatch},
            connection_type => supervisor,
            dynamic_buffer => false
        }
    ).

%% @doc
%% 健康检查端点回调：只允许 GET 与 HEAD，其它方法回 405 并带上 allow 头。
%% @end
init(Req, Endpoint) ->
    case cowboy_req:method(Req) of
        <<"GET">> -> respond(Endpoint, Req);
        <<"HEAD">> -> respond(Endpoint, Req);
        _ -> {ok, cowboy_req:reply(405, #{<<"allow">> => <<"GET, HEAD">>}, Req), Endpoint}
    end.

%%====================================================================
%% 内部函数
%%====================================================================

%% @doc
%% 按端点返回探针结果：health 恒为 200，ready 取决于配置快照是否可用。
%% @end
respond(health, Req) ->
    json(200, <<"ok">>, health, Req);
respond(ready, Req) ->
    case gw_snapshot:current() of
        {ok, _, _} -> json(200, <<"ready">>, ready, Req);
        unavailable -> json(503, <<"unavailable">>, ready, Req)
    end.

%% @doc
%% 以 JSON 回复探针状态，并禁用缓存，返回 Cowboy 要求的 {ok, Req, Endpoint}。
%% @end
json(Code, Status, Endpoint, Req) ->
    Headers = #{
        <<"content-type">> => <<"application/json">>, <<"cache-control">> => <<"no-store">>
    },
    {ok, cowboy_req:reply(Code, Headers, json:encode(#{status => Status}), Req), Endpoint}.
