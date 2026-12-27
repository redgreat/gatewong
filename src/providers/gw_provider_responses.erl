-module(gw_provider_responses).
-behaviour(gw_provider).

%% OpenAI Responses API. Chat messages become `input` items, and the assistant
%% text is read back out of the `output` message parts. Parameters the Responses
%% API cannot express are rejected instead of being silently dropped.

-export([encode/3, decode/2, event/2, request_id_header/0, version/0, auth/1]).

version() ->
    <<"v1">>.

auth(Secret) ->
    [{<<"authorization">>, <<"Bearer ", Secret/binary>>}].

-define(MAPPED, [<<"temperature">>, <<"top_p">>, <<"max_tokens">>, <<"max_completion_tokens">>]).
-define(PASSTHROUGH, [<<"model">>, <<"messages">>, <<"stream">>, <<"stream_options">>]).

encode(Payload, Model, Secret) ->
    case maps:keys(maps:without(?PASSTHROUGH ++ ?MAPPED, Payload)) of
        [] ->
            Body = maps:fold(fun map/3, #{<<"model">> => Model,
                                          <<"input">> => [item(M) || M <- maps:get(<<"messages">>, Payload)],
                                          <<"stream">> => maps:get(<<"stream">>, Payload, false)}, Payload),
            {ok, <<"responses">>, Body, auth(Secret)};
        Unsupported ->
            {error, {unsupported_parameter, Unsupported}}
    end.

map(<<"max_tokens">>, V, Acc) -> Acc#{<<"max_output_tokens">> => V};
map(<<"max_completion_tokens">>, V, Acc) -> Acc#{<<"max_output_tokens">> => V};
map(Key, V, Acc) when Key =:= <<"temperature">>; Key =:= <<"top_p">> -> Acc#{Key => V};
map(_, _, Acc) -> Acc.

item(#{<<"role">> := Role, <<"content">> := Text}) ->
    #{<<"role">> => Role, <<"content">> => [#{<<"type">> => part(Role), <<"text">> => Text}]}.

part(<<"assistant">>) -> <<"output_text">>;
part(_) -> <<"input_text">>.

decode(Body, Model) ->
    Usage = usage(maps:get(<<"usage">>, Body, #{})),
    {ok, #{<<"id">> => maps:get(<<"id">>, Body, <<>>),
           <<"object">> => <<"chat.completion">>,
           <<"created">> => erlang:system_time(second),
           <<"model">> => Model,
           <<"choices">> => [#{<<"index">> => 0,
                               <<"message">> => #{<<"role">> => <<"assistant">>,
                                                  <<"content">> => text(maps:get(<<"output">>, Body, []))},
                               <<"finish_reason">> => finish(Body)}],
           <<"usage">> => Usage}}.

text(Items) when is_list(Items) ->
    Parts = [C || #{<<"content">> := Cs} <- Items, is_list(Cs), C <- Cs,
                  maps:get(<<"type">>, C, null) =:= <<"output_text">>],
    iolist_to_binary([maps:get(<<"text">>, C, <<>>) || C <- Parts]);
text(_) -> <<>>.

finish(#{<<"status">> := <<"incomplete">>}) -> <<"length">>;
finish(#{<<"incomplete_details">> := #{<<"reason">> := <<"max_output_tokens">>}}) -> <<"length">>;
finish(_) -> <<"stop">>.

usage(U) when is_map(U) ->
    I = maps:get(<<"input_tokens">>, U, 0),
    O = maps:get(<<"output_tokens">>, U, 0),
    #{<<"prompt_tokens">> => I, <<"completion_tokens">> => O,
      <<"total_tokens">> => maps:get(<<"total_tokens">>, U, I + O)};
usage(_) -> #{}.

event(#{<<"type">> := <<"response.output_text.delta">>, <<"delta">> := Delta}, _Model)
        when is_binary(Delta) ->
    {ok, [#{<<"choices">> => [#{<<"index">> => 0,
                                <<"delta">> => #{<<"content">> => Delta},
                                <<"finish_reason">> => null}]}]};
event(#{<<"type">> := <<"response.completed">>, <<"response">> := R}, _Model) ->
    {stop, [#{<<"choices">> => [], <<"usage">> => usage(maps:get(<<"usage">>, R, #{}))}]};
event(#{<<"type">> := <<"response.incomplete">>, <<"response">> := R}, _Model) ->
    {stop, [#{<<"choices">> => [], <<"usage">> => usage(maps:get(<<"usage">>, R, #{}))}]};
event(_, _) ->
    skip.

request_id_header() ->
    <<"x-request-id">>.
