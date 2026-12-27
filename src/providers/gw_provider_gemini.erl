-module(gw_provider_gemini).
-behaviour(gw_provider).

%% Gemini generateContent. The model travels in the path, system turns become
%% `systemInstruction`, and every chunk carries cumulative usageMetadata, so the
%% last chunk wins. A chunk with a finishReason ends the stream.

-export([encode/3, decode/2, event/2, request_id_header/0, version/0, auth/1]).

-define(MAPPED, [<<"temperature">>, <<"top_p">>, <<"max_tokens">>, <<"stop">>]).
-define(PASSTHROUGH, [<<"model">>, <<"messages">>, <<"stream">>, <<"stream_options">>]).

version() -> <<"v1beta">>.

auth(Secret) ->
    [{<<"x-goog-api-key">>, Secret}].

encode(Payload, Model, Secret) ->
    case maps:keys(maps:without(?PASSTHROUGH ++ ?MAPPED, Payload)) of
        [] ->
            {System, Contents} = split(maps:get(<<"messages">>, Payload), <<>>, []),
            Body0 = #{<<"contents">> => Contents},
            Body1 = case System of
                <<>> -> Body0;
                _ -> Body0#{<<"systemInstruction">> => #{<<"parts">> => [#{<<"text">> => System}]}}
            end,
            Config = config(Payload),
            Body = case maps:size(Config) of 0 -> Body1; _ -> Body1#{<<"generationConfig">> => Config} end,
            Resource = case maps:get(<<"stream">>, Payload, false) of
                true -> <<"models/", Model/binary, ":streamGenerateContent?alt=sse">>;
                false -> <<"models/", Model/binary, ":generateContent">>
            end,
            {ok, Resource, Body, auth(Secret)};
        Unsupported ->
            {error, {unsupported_parameter, Unsupported}}
    end.

config(Payload) ->
    maps:from_list([{Out, Convert(maps:get(In, Payload))} ||
        {In, Out, Convert} <- [{<<"temperature">>, <<"temperature">>, fun identity/1},
                               {<<"top_p">>, <<"topP">>, fun identity/1},
                               {<<"max_tokens">>, <<"maxOutputTokens">>, fun identity/1},
                               {<<"stop">>, <<"stopSequences">>, fun stop_sequences/1}],
        maps:is_key(In, Payload)]).

identity(V) -> V.

stop_sequences(S) when is_binary(S) -> [S];
stop_sequences(L) when is_list(L) -> L;
stop_sequences(_) -> [].

split([], System, Contents) -> {System, lists:reverse(Contents)};
split([#{<<"role">> := Role, <<"content">> := Text} | Rest], System, Contents)
        when Role =:= <<"system">>; Role =:= <<"developer">> ->
    split(Rest, join(System, Text), Contents);
split([#{<<"role">> := Role, <<"content">> := Text} | Rest], System, Contents) ->
    split(Rest, System, [#{<<"role">> => gemini_role(Role), <<"parts">> => [#{<<"text">> => Text}]} | Contents]).

gemini_role(<<"assistant">>) -> <<"model">>;
gemini_role(_) -> <<"user">>.

join(<<>>, Text) -> Text;
join(System, Text) -> <<System/binary, "\n\n", Text/binary>>.

decode(Body, Model) ->
    {ok, #{<<"id">> => maps:get(<<"responseId">>, Body, <<>>),
           <<"object">> => <<"chat.completion">>,
           <<"created">> => erlang:system_time(second),
           <<"model">> => Model,
           <<"choices">> => [#{<<"index">> => 0,
                               <<"message">> => #{<<"role">> => <<"assistant">>,
                                                  <<"content">> => candidate_text(Body)},
                               <<"finish_reason">> => finish(Body)}],
           <<"usage">> => usage(maps:get(<<"usageMetadata">>, Body, #{}))}}.

candidate_text(#{<<"candidates">> := [C | _]}) -> text(maps:get(<<"content">>, C, #{}));
candidate_text(_) -> <<>>.

text(#{<<"parts">> := Parts}) when is_list(Parts) ->
    iolist_to_binary([maps:get(<<"text">>, P, <<>>) || P <- Parts]);
text(_) -> <<>>.

finish(#{<<"candidates">> := [C | _]}) -> reason(maps:get(<<"finishReason">>, C, null));
finish(_) -> <<"stop">>.

reason(<<"STOP">>) -> <<"stop">>;
reason(<<"MAX_TOKENS">>) -> <<"length">>;
reason(_) -> <<"stop">>.

usage(U) when is_map(U) ->
    I = maps:get(<<"promptTokenCount">>, U, 0),
    O = maps:get(<<"candidatesTokenCount">>, U, 0),
    #{<<"prompt_tokens">> => I, <<"completion_tokens">> => O,
      <<"total_tokens">> => maps:get(<<"totalTokenCount">>, U, I + O)};
usage(_) -> #{}.

event(#{<<"candidates">> := [C | _]} = Event, _Model) ->
    Events = [E || E <- [delta(text(maps:get(<<"content">>, C, #{}))),
                         usage_event(maps:get(<<"usageMetadata">>, Event, #{}))], E =/= skip],
    case maps:get(<<"finishReason">>, C, null) of
        null -> {ok, Events};
        _ -> {stop, Events}
    end;
event(#{<<"usageMetadata">> := U}, _Model) ->
    {ok, [usage_event(U)]};
event(_, _) ->
    skip.

delta(<<>>) -> skip;
delta(Text) ->
    #{<<"choices">> => [#{<<"index">> => 0, <<"delta">> => #{<<"content">> => Text},
                          <<"finish_reason">> => null}]}.

usage_event(U) when is_map(U), map_size(U) > 0 -> #{<<"usage">> => usage(U)};
usage_event(_) -> skip.

request_id_header() ->
    <<"x-goog-request-id">>.
