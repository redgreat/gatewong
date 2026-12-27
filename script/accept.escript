#!/usr/bin/env escript
%%! +S 2:2
-mode(compile).

main([]) ->
    try
        Root = os:getenv("GW_ACCEPT_ROOT"),
        code:add_pathsa(filelib:wildcard(filename:join(Root, "_build/default/lib/*/ebin"))),
        logger:set_primary_config(level, emergency),
        application:load(gatewong),
        application:set_env(gatewong, http_ip, {127, 0, 0, 1}),
        application:set_env(gatewong, http_port, 0),
        application:set_env(gatewong, jobs_enabled, false),
        {ok, _} = application:ensure_all_started(gatewong),
        {ok, Conn} = gun:open({127, 0, 0, 1}, ranch:get_port(gw_http_listener), #{retry => 0}),
        {ok, _} = gun:await_up(Conn),
        ready(Conn, 50),
        Model = unicode:characters_to_binary(os:getenv("GW_ACCEPT_ALIAS")),
        Headers = [
            {<<"authorization">>, iolist_to_binary(["Bearer ", os:getenv("GW_ACCEPT_TOKEN")])}
        ],
        {_, #{<<"data">> := Models}} = expect(
            Conn, gun:get(Conn, <<"/v1/models">>, Headers), models
        ),
        true = lists:any(fun(#{<<"id">> := Id}) -> Id =:= Model end, Models),
        Payload = json:encode(#{
            model => Model,
            max_tokens => 8,
            messages => [#{role => <<"user">>, content => <<"Reply OK">>}]
        }),
        Ref = gun:post(
            Conn,
            <<"/v1/chat/completions">>,
            [{<<"content-type">>, <<"application/json">>} | Headers],
            Payload
        ),
        {Reply, #{<<"choices">> := [_ | _]}} = expect(Conn, Ref, chat),
        Id = proplists:get_value(<<"x-request-id">>, Reply),
        true = binary_to_integer(Id) > 0,
        gun:close(Conn),
        ok = application:stop(gatewong),
        ok = file:write_file("request.id", Id, [exclusive])
    catch
        throw:{http, Stage, Status} ->
            io:format(standard_error, "acceptance ~p HTTP ~p~n", [Stage, Status]),
            halt(1);
        _:_ ->
            io:format(
                standard_error,
                "gateway acceptance failed; check identity, alias, credentials and upstream~n",
                []
            ),
            halt(1)
    end.

ready(_, 0) ->
    error(not_ready);
ready(Conn, N) ->
    Ref = gun:get(Conn, <<"/ready">>),
    {response, Fin, Status, _} = gun:await(Conn, Ref),
    case Fin of
        nofin -> gun:await_body(Conn, Ref);
        fin -> ok
    end,
    case Status of
        200 ->
            ok;
        _ ->
            timer:sleep(100),
            ready(Conn, N - 1)
    end.

expect(Conn, Ref, Stage) ->
    case gun:await(Conn, Ref, 60000) of
        {response, nofin, 200, Headers} ->
            {ok, Body} = gun:await_body(Conn, Ref, 60000),
            {Headers, json:decode(Body)};
        {response, _, Status, _} ->
            throw({http, Stage, Status})
    end.
