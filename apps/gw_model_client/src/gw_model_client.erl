-module(gw_model_client).
-export([chat/6, next/1]).

%% Caller owns the Gun connection. Pull one batch at a time for backpressure.
chat(Conn, Host, Path, Secret, Payload, Deadline) ->
    Stream = maps:get(<<"stream">>, Payload, false),
    Headers = [{<<"host">>, Host}, {<<"content-type">>, <<"application/json">>},
               {<<"authorization">>, <<"Bearer ", Secret/binary>>}],
    case gun:await_up(Conn, min(5000, remaining(Deadline))) of
        {ok, _} ->
            case remaining(Deadline) of
                0 -> {error, timeout};
                _ -> send_chat(Conn, Path, Headers, Payload, Stream, Deadline)
            end;
        _ -> {error, connection_failed}
    end.

send_chat(Conn, Path, Headers, Payload, Stream, Deadline) ->
    Ref = gun:post(Conn, Path, Headers, json:encode(Payload), #{flow => 1}),
    State = {Conn, Ref, Deadline, <<>>, nofin},
    case await(State) of
        {response, nofin, 200, H} when Stream ->
            Type = proplists:get_value(<<"content-type">>, H, <<>>),
            case binary:split(string:lowercase(Type), <<";">>) of
                [<<"text/event-stream">> | _] -> {stream, State};
                _ -> {error, invalid_response}
            end;
        {response, nofin, 200, _} -> body(State, <<>>);
        {response, Fin, Status, H} when Status >= 400 ->
            Usage = case Fin of
                fin -> #{};
                nofin ->
                    case body(State, <<>>) of
                        {ok, #{<<"usage">> := U}} when is_map(U) -> U;
                        _ -> #{}
                    end
            end,
            {error, Status, proplists:get_value(<<"retry-after">>, H), Usage};
        {error, timeout} -> {error, timeout};
        _ -> {error, invalid_response}
    end.

remaining(Deadline) ->
    max(0, Deadline - erlang:monotonic_time(millisecond)).

await({Conn, Ref, Deadline, _, _}) ->
    case remaining(Deadline) of
        0 -> {error, timeout};
        Ms -> gun:await(Conn, Ref, Ms)
    end.

body({Conn, Ref, _, _, _} = State, Acc) ->
    case await(State) of
        {data, Fin, Bytes} when byte_size(Acc) + byte_size(Bytes) =< 8388608 ->
            Bin = <<Acc/binary, Bytes/binary>>,
            case Fin of
                fin ->
                    try {ok, json:decode(Bin)}
                    catch error:_ -> {error, invalid_response} end;
                nofin ->
                    gun:update_flow(Conn, Ref, 1),
                    body(State, Bin)
            end;
        {error, timeout} -> {error, timeout};
        _ -> {error, invalid_response}
    end.

next({_, _, _, _, fin}) -> {error, interrupted};
next({Conn, Ref, Deadline, Buffer, nofin} = State) ->
    case await(State) of
        {data, Fin, Bytes} ->
            try gw_model_sse:feed(Buffer, Bytes) of
                {Events, Rest} ->
                    case Fin of nofin -> gun:update_flow(Conn, Ref, 1); fin -> ok end,
                    {ok, Events, {Conn, Ref, Deadline, Rest, Fin}}
            catch _:_ -> {error, invalid_stream} end;
        {error, timeout} -> {error, timeout};
        _ -> {error, interrupted}
    end.
