#!/usr/bin/env escript
%%! +S 2:2
-mode(compile).

%% Only encrypted fields cross the COPY boundary. Never print exception arguments.
main([BeamDir, "delta"]) ->
    try
        true = code:add_patha(BeamDir),
        {ok, Prices} = file:open("prices.in", [read, binary, raw]),
        ok = validate_prices(Prices),
        ok = file:close(Prices)
    catch
        _:_ ->
            io:format(standard_error, "invalid incremental price periods~n", []),
            halt(1)
    end,
    main([BeamDir]);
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
        throw:legacy_key ->
            io:format(standard_error, "legacy channel key unavailable or changed~n", []),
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

validate_prices(Input) ->
    case file:read_line(Input) of
        eof ->
            ok;
        {ok, Line} ->
            ok = gw_price:validate(json:decode(binary:decode_hex(string:trim(Line)))),
            validate_prices(Input)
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

write_result(Output, <<"inspect:", Fields/binary>>, Plain) ->
    verify_old(Output, Fields, Plain, inspect);
write_result(Output, <<"rotate:", Fields/binary>>, Plain) ->
    verify_old(Output, Fields, Plain, rotate);
write_result(Output, <<"compare:", Fields/binary>>, Plain) ->
    verify_old(Output, Fields, Plain, compare);
write_result(Output, <<"check">>, _) ->
    file:write(Output, <<"check\t-\t-\t0\n">>);
write_result(Output, New, Plain) ->
    encrypt(Output, New, New, Plain).

verify_old(Output, Fields, Plain, Mode) ->
    [Id, Cipher, Nonce, Version] = binary:split(Fields, <<":">>, [global]),
    case
        gw_upstream:decrypt(
            binary:decode_hex(Id),
            binary:decode_hex(Cipher),
            binary:decode_hex(Nonce),
            binary_to_integer(Version)
        )
    of
        {ok, Old} when Mode =:= rotate; Mode =:= inspect, Old =/= Plain ->
            encrypt(Output, binary:decode_hex(Id), <<"rotate:", Id/binary>>, Plain);
        {ok, Plain} ->
            write_result(Output, <<"check">>, Plain);
        _ ->
            throw(legacy_key)
    end.

encrypt(Output, New, Label, Plain) ->
    {ok, C, N, V} =
        case gw_upstream:encrypt(New, Plain) of
            {error, encryption_unavailable} -> throw(target_key);
            Encrypted -> Encrypted
        end,
    {ok, Plain} = gw_upstream:decrypt(New, C, N, V),
    file:write(Output, [
        Label,
        $\t,
        binary:encode_hex(C),
        $\t,
        binary:encode_hex(N),
        $\t,
        integer_to_binary(V),
        $\n
    ]).
