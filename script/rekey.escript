#!/usr/bin/env escript
%%! +S 2:2
-mode(compile).

%% Only encrypted fields cross the COPY boundary. Never print exception arguments.
main([BeamDir]) ->
    try
        true = code:add_patha(BeamDir),
        {ok, Input} = file:open("channels.in", [read, binary, raw]),
        {ok, Output} = file:open("channels.tmp", [write, binary, raw, exclusive]),
        convert(Input, Output),
        ok = file:close(Input),
        ok = file:close(Output),
        ok = file:rename("channels.tmp", "channels.out")
    catch
        throw:{unreadable, V} ->
            io:format(
                standard_error,
                "channel re-encryption failed; check stored key version ~B or ciphertext~n",
                [V]
            ),
            halt(1);
        throw:target_key ->
            io:format(
                standard_error,
                "channel re-encryption failed; check target GW_CHANNEL_KEY_VERSION and key~n",
                []
            ),
            halt(1);
        _:_ ->
            io:format(
                standard_error, "channel re-encryption failed; check keys and ciphertext~n", []
            ),
            halt(1)
    end.

convert(Input, Output) ->
    case file:read_line(Input) of
        eof ->
            ok;
        {ok, Line} ->
            [OldHex, New, Cipher, Nonce, Version] = binary:split(string:trim(Line), <<"\t">>, [
                global
            ]),
            V = binary_to_integer(Version),
            Plain =
                case
                    gw_upstream:decrypt(
                        binary:decode_hex(OldHex),
                        binary:decode_hex(Cipher),
                        binary:decode_hex(Nonce),
                        V
                    )
                of
                    {ok, P} -> P;
                    {error, _} -> throw({unreadable, V})
                end,
            ok = write_result(Output, New, Plain),
            convert(Input, Output)
    end.

write_result(Output, <<"check">>, _) ->
    file:write(Output, <<"check\t-\t-\t0\n">>);
write_result(Output, New, Plain) ->
    {ok, C, N, V} =
        case gw_upstream:encrypt(New, Plain) of
            {error, encryption_unavailable} -> throw(target_key);
            Encrypted -> Encrypted
        end,
    {ok, Plain} = gw_upstream:decrypt(New, C, N, V),
    file:write(Output, [
        New,
        $\t,
        binary:encode_hex(C),
        $\t,
        binary:encode_hex(N),
        $\t,
        integer_to_binary(V),
        $\n
    ]).
