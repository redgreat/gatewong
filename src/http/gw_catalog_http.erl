-module(gw_catalog_http).
-export([init/2]).

-define(BODY_LIMIT, 32768).

init(Req, Actions) ->
    Method = cowboy_req:method(Req),
    Response = case maps:find(Method, Actions) of
        {ok, Action} ->
            Permission = case Method of <<"GET">> -> read; _ -> admin end,
            case gw_admin_http:authorize(Req, Permission) of
                {ok, #{id := Actor}} -> dispatch(Method, Action, Actor, Req);
                {error, Reason} -> error_reply(Reason, Req)
            end;
        error ->
            Allowed = lists:join(<<", ">>, lists:sort(maps:keys(Actions))),
            reply(405, #{error => method_not_allowed},
                cowboy_req:set_resp_header(<<"allow">>, iolist_to_binary(Allowed), Req))
    end,
    {ok, Response, Actions}.

dispatch(Method, Action, Actor, Req) ->
    case cowboy_req:binding(id, Req) of
        undefined -> run(Method, Action, undefined, Actor, Req);
        Id ->
            case re:run(Id, <<"\\A[a-f0-9]{32}\\z">>, [{capture, none}]) of
                match -> run(Method, Action, Id, Actor, Req);
                _ -> error_reply(not_found, Req)
            end
    end.

run(<<"GET">>, Action, _, _, Req) when Action =:= overview; Action =:= requests;
                                      Action =:= cost_summary; Action =:= costs ->
    Query = maps:from_list(cowboy_req:parse_qs(Req)),
    Report = case {Action, map_size(Query)} of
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

needs_body(Action) ->
    lists:member(Action, [rollback_alias, statement, reconcile, token_bounds, set_limits, set_budget, new_policy, publish_price, purchase_policy, reference_policy, new_key, key_aliases, new_provider, new_channel, edit_channel, new_model, new_alias, replace_routes]).

read_body(Action, Id, Actor, Req) ->
    ContentType = try cowboy_req:parse_header(<<"content-type">>, Req)
                  catch exit:_ -> undefined end,
    case ContentType of
        {<<"application">>, <<"json">>, _} ->
            case cowboy_req:read_body(Req, #{length => ?BODY_LIMIT, period => 5000}) of
                {ok, Body, Req1} when byte_size(Body) =< ?BODY_LIMIT ->
                    case decode(Body) of
                        {ok, Data} ->
                            result(created_status(Action), gw_catalog:write(Action, Id, Data, Actor), Req1);
                        error -> error_reply(invalid_payload, Req1)
                    end;
                {_, _, Req1} -> reply(413, #{error => body_too_large}, Req1)
            end;
        _ -> reply(415, #{error => unsupported_media_type}, Req)
    end.

created_status(new_policy) -> 201;
created_status(publish_price) -> 201;
created_status(new_key) -> 201;
created_status(new_provider) -> 201;
created_status(new_channel) -> 201;
created_status(new_model) -> 201;
created_status(new_alias) -> 201;
created_status(_) -> 200.

decode(Body) ->
    try json:decode(Body) of
        Data when is_map(Data) -> {ok, Data};
        _ -> error
    catch error:_ -> error
    end.

result(Status, {ok, Value}, Req) -> reply(Status, Value, Req);
result(_, {error, Reason}, Req) -> error_reply(Reason, Req).

error_reply({channel_in_use, Aliases}, Req) ->
    reply(409, #{error => channel_in_use, aliases => Aliases}, Req);
error_reply(Reason, Req) ->
    Status = case Reason of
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

reply(Status, Body, Req) ->
    cowboy_req:reply(Status, #{<<"content-type">> => <<"application/json">>,
                              <<"cache-control">> => <<"no-store">>}, json:encode(Body), Req).
