-module(gw_provider_openai).
-behaviour(gw_provider).

%% Chat Completions is the gateway's own contract, so this adapter is the
%% identity: the payload already carries the vendor model and the caller's
%% stream_options, and the response needs no reshaping.

-export([encode/3, decode/2, event/2, request_id_header/0, version/0, auth/1]).

version() ->
    <<"v1">>.

auth(Secret) ->
    [{<<"authorization">>, <<"Bearer ", Secret/binary>>}].

encode(Payload, Model, Secret) ->
    {ok, <<"chat/completions">>, Payload#{<<"model">> => Model}, auth(Secret)}.

decode(Body, _Model) ->
    {ok, Body}.

event(Event, _Model) ->
    {ok, [Event]}.

request_id_header() ->
    <<"x-request-id">>.
