%%%-------------------------------------------------------------------
%%% @author wangcw
%%% @copyright (C) 2024, REDGREAT
%%% @doc
%%%
%%% 管理台 API 的统一入口：按路由表鉴权、校验路径参数、读取请求体并分发到目录模块。
%%%
%%% @end
%%% Created : 2026-12-27 15:28:21
%%%-------------------------------------------------------------------
-module(gw_catalog_http).
-author("wangcw").

%%%===================================================================
%%% 导出
%%%===================================================================
-export([init/2]).

%%%===================================================================
%%% 宏定义
%%%===================================================================
-define(BODY_LIMIT, 32768).

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% Cowboy 回调：按路由表里的 {方法 => 动作} 映射鉴权并分发。
%% GET 只需只读权限，其余方法要求管理权限；方法不在表里时回 405 并列出允许的方法。
%% @end
init(Req, Actions) ->
    Method = cowboy_req:method(Req),
    Response =
        case maps:find(Method, Actions) of
            {ok, Action} ->
                Permission =
                    case Method of
                        <<"GET">> -> read;
                        _ -> admin
                    end,
                case gw_admin_http:authorize(Req, Permission) of
                    {ok, #{id := Actor}} -> dispatch(Method, Action, Actor, Req);
                    {error, Reason} -> error_reply(Reason, Req)
                end;
            error ->
                Allowed = lists:join(<<", ">>, lists:sort(maps:keys(Actions))),
                reply(
                    405,
                    #{error => method_not_allowed},
                    cowboy_req:set_resp_header(<<"allow">>, iolist_to_binary(Allowed), Req)
                )
        end,
    {ok, Response, Actions}.

%%====================================================================
%% 内部函数
%%====================================================================

%% @doc
%% 校验路径里的 :id 绑定后分发。id 缺失表示集合级操作；
%% 存在时必须匹配 "两位大写字母加 10 位数字" 或纯数字，否则回 404。
%% @end
dispatch(Method, Action, Actor, Req) ->
    case cowboy_req:binding(id, Req) of
        undefined ->
            run(Method, Action, undefined, Actor, Req);
        Id ->
            case re:run(Id, <<"\\A(?:[A-Z]{2}[0-9]{10}|[0-9]{1,18})\\z">>, [{capture, none}]) of
                match -> run(Method, Action, Id, Actor, Req);
                _ -> error_reply(not_found, Req)
            end
    end.

%% @doc
%% 执行动作，五个子句分别处理：
%%   报表类 GET —— 解析查询串后调用目录模块，costs 带参数时等价于 cost_summary；
%%   jobs —— 按可选的 state 过滤任务列表；
%%   users —— 按可选的 q 搜索用户；
%%   其余 GET —— 按 id 读取单个对象；
%%   非 GET —— 需要请求体的动作先读体，否则以空映射写入。
%% @end
run(<<"GET">>, Action, _, _, Req) when
    Action =:= overview;
    Action =:= trend;
    Action =:= request_count;
    Action =:= cost_count;
    Action =:= requests;
    Action =:= cost_summary;
    Action =:= cost_page;
    Action =:= reconciliation;
    Action =:= costs
->
    Query = maps:from_list(cowboy_req:parse_qs(Req)),
    Report =
        case {Action, map_size(Query)} of
            {reconciliation, N} when N > 0 -> review_page;
            {costs, N} when N > 0 -> cost_summary;
            _ -> Action
        end,
    result(200, gw_catalog:read(Report, Query), Req);
run(<<"GET">>, jobs, _, _, Req) ->
    Status = proplists:get_value(<<"state">>, cowboy_req:parse_qs(Req), null),
    result(200, gw_catalog:read(jobs, Status), Req);
run(<<"GET">>, users, _, _, Req) ->
    Query = proplists:get_value(<<"q">>, cowboy_req:parse_qs(Req), <<>>),
    result(200, gw_catalog:read(users, Query), Req);
run(<<"GET">>, Action, Id, _Actor, Req) ->
    result(200, gw_catalog:read(Action, Id), Req);
run(_Method, Action, Id, Actor, Req) ->
    case needs_body(Action) of
        true -> read_body(Action, Id, Actor, Req);
        false -> result(200, gw_catalog:write(Action, Id, #{}, Actor), Req)
    end.

%% @doc
%% 判断该动作是否需要读取 JSON 请求体。
%% @end
needs_body(Action) ->
    lists:member(Action, [
        rollback_alias,
        statement,
        reconcile,
        token_bounds,
        set_limits,
        set_budget,
        new_policy,
        publish_price,
        purchase_policy,
        reference_policy,
        new_key,
        key_aliases,
        new_provider,
        new_channel,
        edit_channel,
        new_model,
        new_alias,
        replace_routes
    ]).

%% @doc
%% 读取并解析 JSON 请求体后调用写入动作。
%% 内容类型不是 application/json 回 415，请求体超过 32KB 回 413，JSON 非法回 400。
%% @end
read_body(Action, Id, Actor, Req) ->
    ContentType =
        try
            cowboy_req:parse_header(<<"content-type">>, Req)
        catch
            exit:_ -> undefined
        end,
    case ContentType of
        {<<"application">>, <<"json">>, _} ->
            case cowboy_req:read_body(Req, #{length => ?BODY_LIMIT, period => 5000}) of
                {ok, Body, Req1} when byte_size(Body) =< ?BODY_LIMIT ->
                    case decode(Body) of
                        {ok, Data} ->
                            result(
                                created_status(Action),
                                gw_catalog:write(Action, Id, Data, Actor),
                                Req1
                            );
                        error ->
                            error_reply(invalid_payload, Req1)
                    end;
                {_, _, Req1} ->
                    reply(413, #{error => body_too_large}, Req1)
            end;
        _ ->
            reply(415, #{error => unsupported_media_type}, Req)
    end.

%% @doc
%% 创建类动作回 201，其余写入动作回 200。
%% @end
created_status(new_policy) -> 201;
created_status(publish_price) -> 201;
created_status(new_key) -> 201;
created_status(new_provider) -> 201;
created_status(new_channel) -> 201;
created_status(new_model) -> 201;
created_status(new_alias) -> 201;
created_status(_) -> 200.

%% @doc
%% 把请求体解码成映射，失败或不是映射时返回 error。
%% @end
decode(Body) ->
    try json:decode(Body) of
        Data when is_map(Data) -> {ok, Data};
        _ -> error
    catch
        error:_ -> error
    end.

%% @doc
%% 把目录模块的返回值转成 HTTP 响应：成功按给定状态码回复，失败交给 error_reply/2。
%% @end
result(Status, {ok, Value}, Req) -> reply(Status, Value, Req);
result(_, {error, Reason}, Req) -> error_reply(Reason, Req).

%% @doc
%% 把错误原因映射成 HTTP 状态码并回复。
%% 两个字句分别处理：渠道仍被别名引用时回 409 并带上引用清单、其余原因按固定映射表转换，
%% 未列出的原因一律按 400 处理。
%% @end
error_reply({channel_in_use, Aliases}, Req) ->
    reply(409, #{error => channel_in_use, aliases => Aliases}, Req);
error_reply(Reason, Req) ->
    Status =
        case Reason of
            unauthenticated -> 401;
            forbidden -> 403;
            csrf -> 403;
            not_found -> 404;
            inactive_key -> 409;
            correction_conflict -> 409;
            duplicate -> 409;
            channel_not_verified -> 409;
            channel_not_deletable -> 409;
            stale_probe -> 409;
            no_eligible_routes -> 409;
            unavailable -> 503;
            encryption_unavailable -> 503;
            _ -> 400
        end,
    reply(Status, #{error => Reason}, Req).

%% @doc
%% 以 JSON 回复并禁用缓存。
%% @end
reply(Status, Body, Req) ->
    cowboy_req:reply(
        Status,
        #{
            <<"content-type">> => <<"application/json">>,
            <<"cache-control">> => <<"no-store">>
        },
        json:encode(Body),
        Req
    ).
