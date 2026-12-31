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
    Dispatch = gw_router:dispatch(),
    IP = application:get_env(gatewong, http_ip, {127, 0, 0, 1}),
    Port = application:get_env(gatewong, http_port, 8080),
    ranch:child_spec(
        gw_http_listener,
        ranch_tcp,
        #{socket_opts => [{ip, IP}, {port, Port}], connection_type => supervisor},
        cowboy_clear,
        #{
            env => #{dispatch => Dispatch},
            %% 在路由之后、处理器之前写入静态资源缓存头。
            middlewares => [cowboy_router, gw_cache, cowboy_handler],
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
