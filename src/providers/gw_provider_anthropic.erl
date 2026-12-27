-module(gw_provider_anthropic).
-behaviour(gw_provider).

%% Anthropic Messages API. System and developer turns collapse into the
%% top-level `system` field, and Anthropic requires max_tokens, so a caller that
%% omits it gets a documented default rather than a vendor-side error.

-export([encode/3, decode/2, event/2, request_id_header/0, version/0, auth/1]).

version() ->
    <<"v1">>.

auth(Secret) ->
    [{<<"x-api-key">>, Secret}, {<<"anthropic-version">>, <<"2023-06-01">>}].

-define(DEFAULT_MAX_TOKENS, 4096).
-define(MAPPED, [<<"temperature">>, <<"top_p">>, <<"max_tokens">>, <<"stop">>]).
-define(PASSTHROUGH, [<<"model">>, <<"messages">>, <<"stream">>, <<"stream_options">>]).

encode(Payload, Model, Secret) ->
    case maps:keys(maps:without(?PASSTHROUGH ++ ?MAPPED, Payload)) of
        [] ->
            {System, Messages} = split(maps:get(<<"messages">>, Payload), <<>>, []),
            Body = maps:fold(fun map/3, #{<<"model">> => Model,
                                          <<"max_tokens">> => maps:get(<<"max_tokens">>, Payload, ?DEFAULT_MAX_TOKENS),
                                          <<"messages">> => Messages,
                                          <<"stream">> => maps:get(<<"stream">>, Payload, false)}, Payload),
            WithSystem = case System of <<>> -> Body; _ -> Body#{<<"system">> => System} end,
            {ok, <<"messages">>, WithSystem, auth(Secret)};
        Unsupported ->
            {error, {unsupported_parameter, Unsupported}}
    end.

map(<<"max_tokens">>, _, Acc) -> Acc;
map(<<"stop">>, V, Acc) -> Acc#{<<"stop_sequences">> => stop_sequences(V)};
map(Key, V, Acc) when Key =:= <<"temperature">>; Key =:= <<"top_p">> -> Acc#{Key => V};
map(_, _, Acc) -> Acc.

split([], System, Messages) -> {System, lists:reverse(Messages)};
split([#{<<"role">> := Role, <<"content">> := Text} | Rest], System, Messages)
        when Role =:= <<"system">>; Role =:= <<"developer">> ->
    split(Rest, join(System, Text), Messages);
split([#{<<"role">> := Role, <<"content">> := Text} | Rest], System, Messages) ->
    split(Rest, System, [#{<<"role">> => Role, <<"content">> => Text} | Messages]).

join(<<>>, Text) -> Text;
join(System, Text) -> <<System/binary, "\n\n", Text/binary>>.

stop_sequences(S) when is_binary(S) -> [S];
stop_sequences(L) when is_list(L) -> L;
stop_sequences(_) -> [].

decode(Body, Model) ->
    {ok, #{<<"id">> => maps:get(<<"id">>, Body, <<>>),
           <<"object">> => <<"chat.completion">>,
           <<"created">> => erlang:system_time(second),
           <<"model">> => Model,
           <<"choices">> => [#{<<"index">> => 0,
                               <<"message">> => #{<<"role">> => <<"assistant">>,
                                                  <<"content">> => text(maps:get(<<"content">>, Body, []))},
                               <<"finish_reason">> => finish(maps:get(<<"stop_reason">>, Body, null))}],
           <<"usage">> => usage(maps:get(<<"usage">>, Body, #{}))}}.

text(Blocks) when is_list(Blocks) ->
    iolist_to_binary([maps:get(<<"text">>, B, <<>>) || #{<<"type">> := <<"text">>} = B <- Blocks]);
text(_) -> <<>>.

finish(<<"end_turn">>) -> <<"stop">>;
finish(<<"max_tokens">>) -> <<"length">>;
finish(<<"stop_sequence">>) -> <<"stop">>;
finish(_) -> <<"stop">>.

usage(U) when is_map(U) ->
    I = maps:get(<<"input_tokens">>, U, 0),
    O = maps:get(<<"output_tokens">>, U, 0),
    #{<<"prompt_tokens">> => I, <<"completion_tokens">> => O, <<"total_tokens">> => I + O};
usage(_) -> #{}.

event(#{<<"type">> := <<"message_start">>, <<"message">> := M}, _Model) ->
    {ok, [#{<<"usage">> => usage(maps:get(<<"usage">>, M, #{}))}]};
event(#{<<"type">> := <<"content_block_delta">>, <<"delta">> := #{<<"type">> := <<"text_delta">>,
        <<"text">> := Text}}, _Model) ->
    {ok, [#{<<"choices">> => [#{<<"index">> => 0,
                                <<"delta">> => #{<<"content">> => Text},
                                <<"finish_reason">> => null}]}]};
event(#{<<"type">> := <<"message_delta">>, <<"usage">> := U}, _Model) ->
    {ok, [#{<<"usage">> => usage(U)}]};
event(#{<<"type">> := <<"message_stop">>}, _Model) ->
    {stop, []};
event(_, _) ->
    skip.

request_id_header() ->
    <<"request-id">>.
