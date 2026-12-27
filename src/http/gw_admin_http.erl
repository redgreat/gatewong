-module(gw_admin_http).
-export([init/2, authorize/2]).

-define(COOKIE, <<"__Host-gw_session">>).
-define(BODY_LIMIT, 4096).

init(Req, Endpoint) ->
    Method = cowboy_req:method(Req),
    Result = case {Endpoint, Method} of
        {login, <<"POST">>} -> login(Req);
        {session, <<"GET">>} -> current_session(Req);
        {logout, <<"POST">>} -> logout(Req);
        {session, _} -> method_not_allowed(<<"GET">>, Req);
        {_, _} -> method_not_allowed(<<"POST">>, Req)
    end,
    {ok, Result, Endpoint}.

authorize(Req, Permission) when Permission =:= read; Permission =:= admin ->
    case gw_admin_auth:session(token(Req)) of
        {ok, #{role := readonly}} when Permission =:= admin -> {error, forbidden};
        {ok, #{csrf_token := Expected} = User} ->
            case cowboy_req:method(Req) of
                <<"GET">> -> {ok, User};
                <<"HEAD">> -> {ok, User};
                _ ->
                    case csrf(Req) of
                        Presented when is_binary(Presented), byte_size(Presented) =:= byte_size(Expected) ->
                            case crypto:hash_equals(Expected, Presented) of
                                true -> {ok, User};
                                false -> {error, csrf}
                            end;
                        _ -> {error, csrf}
                    end
            end;
        Error -> Error
    end.

login(Req) ->
    case content_type(Req) of
        {<<"application">>, <<"json">>, _} -> read_login(Req);
        _ -> reply(415, #{error => unsupported_media_type}, Req)
    end.

content_type(Req) ->
    try cowboy_req:parse_header(<<"content-type">>, Req)
    catch
        exit:_ -> undefined
    end.

read_login(Req) ->
    case cowboy_req:read_body(Req, #{length => ?BODY_LIMIT, period => 5000}) of
        {ok, Body, Req1} when byte_size(Body) =< ?BODY_LIMIT ->
            case credentials(Body) of
                {ok, Login, Password} ->
                    case gw_admin_auth:login(Login, Password) of
                        {ok, Token, Lifetime, User} -> reply(200, User, cookie(Token, Lifetime, Req1));
                        {error, Reason} -> error_reply(Reason, Req1)
                    end;
                invalid -> reply(400, #{error => invalid_credentials_payload}, Req1)
            end;
        {_, _, Req1} -> reply(413, #{error => body_too_large}, Req1)
    end.

credentials(Body) ->
    try json:decode(Body) of
        #{<<"loginname">> := Login, <<"password">> := Password}
          when is_binary(Login), byte_size(Login) > 0, byte_size(Login) =< 200,
               is_binary(Password), byte_size(Password) > 0, byte_size(Password) =< 1024 ->
            {ok, Login, Password};
        _ -> invalid
    catch
        error:_ -> invalid
    end.

current_session(Req) ->
    case authorize(Req, read) of
        {ok, User} -> reply(200, User, Req);
        {error, Reason} -> error_reply(Reason, Req)
    end.

logout(Req) ->
    case gw_admin_auth:logout(token(Req), csrf(Req)) of
        ok -> reply(200, #{status => signed_out}, cookie(<<>>, 0, Req));
        {error, Reason} -> error_reply(Reason, Req)
    end.

token(Req) ->
    try proplists:get_value(?COOKIE, cowboy_req:parse_cookies(Req))
    catch
        exit:_ -> undefined
    end.

csrf(Req) ->
    cowboy_req:header(<<"x-csrf-token">>, Req).

cookie(Token, Lifetime, Req) ->
    cowboy_req:set_resp_cookie(?COOKIE, Token, Req, #{
        path => <<"/">>, secure => true, http_only => true, same_site => strict, max_age => Lifetime
    }).

method_not_allowed(Allowed, Req) ->
    reply(405, #{error => method_not_allowed}, cowboy_req:set_resp_header(<<"allow">>, Allowed, Req)).

error_reply(Reason, Req) ->
    Status = case Reason of
        unauthenticated -> 401;
        forbidden -> 403;
        csrf -> 403;
        unavailable -> 503
    end,
    reply(Status, #{error => Reason}, Req).

reply(Status, Body, Req) ->
    cowboy_req:reply(Status, #{<<"content-type">> => <<"application/json">>,
                              <<"cache-control">> => <<"no-store">>}, json:encode(Body), Req).
