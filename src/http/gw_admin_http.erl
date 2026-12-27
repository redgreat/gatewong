%%%-------------------------------------------------------------------
%%% @author wangcw
%%% @copyright (C) 2024, REDGREAT
%%% @doc
%%%
%%% 管理台登录态端点：登录、查询当前会话、登出，并提供会话与 CSRF 鉴权。
%%%
%%% @end
%%% Created : 2026-12-27 15:28:21
%%%-------------------------------------------------------------------
-module(gw_admin_http).
-author("wangcw").

%%%===================================================================
%%% 导出
%%%===================================================================
-export([init/2, authorize/2]).

%%%===================================================================
%%% 宏定义
%%%===================================================================
-define(COOKIE, <<"__Host-gw_session">>).
-define(BODY_LIMIT, 4096).

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% Cowboy 回调：按端点与方法分发到登录、会话或登出处理。
%% 方法不匹配时回 405 并说明允许的方法。
%% @end
init(Req, Endpoint) ->
    Method = cowboy_req:method(Req),
    Result =
        case {Endpoint, Method} of
            {login, <<"POST">>} -> login(Req);
            {session, <<"GET">>} -> current_session(Req);
            {logout, <<"POST">>} -> logout(Req);
            {session, _} -> method_not_allowed(<<"GET">>, Req);
            {_, _} -> method_not_allowed(<<"POST">>, Req)
        end,
    {ok, Result, Endpoint}.

%% @doc
%% 校验管理台会话与 CSRF，返回 {ok, 用户映射} 或 {error, 原因}。
%% Permission 为 admin 时拒绝只读角色；GET 与 HEAD 不要求 CSRF，
%% 其余写方法要求 x-csrf-token 与会话内的 CSRF 定长相等。
%% @end
authorize(Req, Permission) when Permission =:= read; Permission =:= admin ->
    case gw_admin_auth:session(token(Req)) of
        {ok, #{role := readonly}} when Permission =:= admin -> {error, forbidden};
        {ok, #{csrf_token := Expected} = User} ->
            case cowboy_req:method(Req) of
                <<"GET">> ->
                    {ok, User};
                <<"HEAD">> ->
                    {ok, User};
                _ ->
                    case csrf(Req) of
                        Presented when
                            is_binary(Presented), byte_size(Presented) =:= byte_size(Expected)
                        ->
                            case crypto:hash_equals(Expected, Presented) of
                                true -> {ok, User};
                                false -> {error, csrf}
                            end;
                        _ ->
                            {error, csrf}
                    end
            end;
        Error ->
            Error
    end.

%%====================================================================
%% 内部函数
%%====================================================================

%% @doc
%% 登录端点：只接受 application/json，其余内容类型回 415。
%% @end
login(Req) ->
    case content_type(Req) of
        {<<"application">>, <<"json">>, _} -> read_login(Req);
        _ -> reply(415, #{error => unsupported_media_type}, Req)
    end.

%% @doc
%% 解析 content-type 头，缺失或非法时返回 undefined。
%% @end
content_type(Req) ->
    try
        cowboy_req:parse_header(<<"content-type">>, Req)
    catch
        exit:_ -> undefined
    end.

%% @doc
%% 读取并校验登录请求体，成功后下发会话 Cookie。
%% 请求体超过 4KB 回 413，凭证字段不合法回 400。
%% @end
read_login(Req) ->
    case cowboy_req:read_body(Req, #{length => ?BODY_LIMIT, period => 5000}) of
        {ok, Body, Req1} when byte_size(Body) =< ?BODY_LIMIT ->
            case credentials(Body) of
                {ok, Login, Password} ->
                    case gw_admin_auth:login(Login, Password) of
                        {ok, Token, Lifetime, User} ->
                            reply(200, User, cookie(Token, Lifetime, Req1));
                        {error, Reason} ->
                            error_reply(Reason, Req1)
                    end;
                invalid ->
                    reply(400, #{error => invalid_credentials_payload}, Req1)
            end;
        {_, _, Req1} ->
            reply(413, #{error => body_too_large}, Req1)
    end.

%% @doc
%% 解析登录请求体里的登录名与密码，长度不合规或 JSON 非法时返回 invalid。
%% @end
credentials(Body) ->
    try json:decode(Body) of
        #{<<"loginname">> := Login, <<"password">> := Password} when
            is_binary(Login),
            byte_size(Login) > 0,
            byte_size(Login) =< 200,
            is_binary(Password),
            byte_size(Password) > 0,
            byte_size(Password) =< 1024
        ->
            {ok, Login, Password};
        _ ->
            invalid
    catch
        error:_ -> invalid
    end.

%% @doc
%% 会话端点：返回当前登录用户信息，未登录或无权时回对应的错误码。
%% @end
current_session(Req) ->
    case authorize(Req, read) of
        {ok, User} -> reply(200, User, Req);
        {error, Reason} -> error_reply(Reason, Req)
    end.

%% @doc
%% 登出端点：删除会话并清空 Cookie。
%% @end
logout(Req) ->
    case gw_admin_auth:logout(token(Req), csrf(Req)) of
        ok -> reply(200, #{status => signed_out}, cookie(<<>>, 0, Req));
        {error, Reason} -> error_reply(Reason, Req)
    end.

%% @doc
%% 从 Cookie 里取出会话令牌，Cookie 缺失或非法时返回 undefined。
%% @end
token(Req) ->
    try
        proplists:get_value(?COOKIE, cowboy_req:parse_cookies(Req))
    catch
        exit:_ -> undefined
    end.

%% @doc
%% 读取 x-csrf-token 请求头，缺失时返回 undefined。
%% @end
csrf(Req) ->
    cowboy_req:header(<<"x-csrf-token">>, Req).

%% @doc
%% 设置会话 Cookie：仅 HTTPS、HttpOnly、SameSite=strict，Lifetime 为 0 时等于删除。
%% @end
cookie(Token, Lifetime, Req) ->
    cowboy_req:set_resp_cookie(?COOKIE, Token, Req, #{
        path => <<"/">>, secure => true, http_only => true, same_site => strict, max_age => Lifetime
    }).

%% @doc
%% 回 405 并带上 allow 头。
%% @end
method_not_allowed(Allowed, Req) ->
    reply(
        405, #{error => method_not_allowed}, cowboy_req:set_resp_header(<<"allow">>, Allowed, Req)
    ).

%% @doc
%% 把鉴权失败原因映射成 HTTP 状态码并回复。
%% @end
error_reply(Reason, Req) ->
    Status =
        case Reason of
            unauthenticated -> 401;
            forbidden -> 403;
            csrf -> 403;
            unavailable -> 503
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
