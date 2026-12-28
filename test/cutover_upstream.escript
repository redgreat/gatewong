#!/usr/bin/env escript
%%! +S 2:2
-mode(compile).
-export([init/2]).
main([Dir]) ->
    code:add_pathsa(filelib:wildcard("_build/default/lib/*/ebin")),
    {ok, _} = application:ensure_all_started(cowboy),
    Routes = cowboy_router:compile([{'_', [
        {"/v1/chat/completions", ?MODULE, Dir},
        {"/v1/models", ?MODULE, legacy_probe},
        {"/rotated/v1/models", ?MODULE, probe},
        {"/rotated/v1/chat/completions", ?MODULE, {rotated, Dir}}
    ]}]),
    {ok, _} = cowboy:start_clear(upstream, [{ip, {127, 0, 0, 1}}, {port, 0}], #{
        env => #{dispatch => Routes}
    }),
    ok = file:write_file(filename:join(Dir, "origin"), [
        "http://127.0.0.1:", integer_to_list(ranch:get_port(upstream))
    ]),
    receive
    after 480000 -> ok
    end.
init(Req, legacy_probe) ->
    <<"Bearer test-channel-key">> = cowboy_req:header(<<"authorization">>, Req),
    {ok, cowboy_req:reply(200, #{}, <<"{}">>, Req), legacy_probe};
init(Req, probe) ->
    <<"Bearer rotated-channel-key">> = cowboy_req:header(<<"authorization">>, Req),
    {ok, cowboy_req:reply(200, #{}, <<"{}">>, Req), probe};
init(Req, {rotated, Dir}) ->
    <<"Bearer rotated-channel-key">> = cowboy_req:header(<<"authorization">>, Req),
    chat(Req, Dir);
init(Req, Dir) ->
    <<"Bearer test-channel-key">> = cowboy_req:header(<<"authorization">>, Req),
    chat(Req, Dir).

chat(Req, Dir) ->
    {ok, Body, Req1} = cowboy_req:read_body(Req),
    #{<<"model">> := <<"model">>} = json:decode(Body),
    ok = file:write_file(filename:join(Dir, "calls"), <<"hit\n">>, [append]),
    Json = json:encode(#{
        model => <<"model">>,
        choices => [#{message => #{role => <<"assistant">>, content => <<"OK">>}}],
        usage => #{prompt_tokens => 5, completion_tokens => 3, total_tokens => 8}
    }),
    {ok, cowboy_req:reply(200, #{<<"x-request-id">> => <<"vendor-id">>, <<"content-type">> => <<"application/json">>}, Json, Req1), Dir}.
