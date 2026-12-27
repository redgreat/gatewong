%%%-------------------------------------------------------------------
%%% @author wangcw
%%% @copyright (C) 2024, REDGREAT
%%% @doc
%%%
%%% OpenAI 兼容的 /v1/models 端点：按访问密钥返回该密钥可用的模型清单。
%%%
%%% @end
%%% Created : 2026-12-27 15:28:21
%%%-------------------------------------------------------------------
-module(gw_models_http).
-author("wangcw").

%%%===================================================================
%%% 导出
%%%===================================================================
-export([init/2]).

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% Cowboy 回调：只接受 GET，其它方法回 405 并带上 allow 头。
%% @end
init(Req, State) ->
    Response =
        case cowboy_req:method(Req) of
            <<"GET">> ->
                models(Req);
            _ ->
                reply(
                    405,
                    #{error => #{message => <<"Method not allowed">>}},
                    cowboy_req:set_resp_header(<<"allow">>, <<"GET">>, Req)
                )
        end,
    {ok, Response, State}.

%%====================================================================
%% 内部函数
%%====================================================================

%% @doc
%% 鉴权后返回模型清单。密钥无效回 401，密钥有效但没有任何授权模型也回 401，
%% 查库失败回 503。返回体遵循 OpenAI 的 {object, data} 形状。
%% @end
models(Req) ->
    case gw_key_auth:lookup_request(Req) of
        {ok, _, []} ->
            unauthorized(Req);
        {ok, _, Rows} ->
            Data = [
                #{id => Name, object => <<"model">>, created => Created, owned_by => <<"gatewong">>}
             || {Name, Created, _, _, _, _} <- Rows, Name =/= null
            ],
            reply(200, #{object => <<"list">>, data => Data}, Req);
        invalid ->
            unauthorized(Req);
        _ ->
            reply(
                503, #{error => #{message => <<"Service unavailable">>, type => server_error}}, Req
            )
    end.

%% @doc
%% 回 401 并带上 WWW-Authenticate 头，提示客户端使用 Bearer 凭证。
%% @end
unauthorized(Req) ->
    reply(
        401,
        #{
            error => #{
                message => <<"Invalid API key">>,
                type => authentication_error,
                code => invalid_api_key
            }
        },
        cowboy_req:set_resp_header(<<"www-authenticate">>, <<"Bearer">>, Req)
    ).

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
