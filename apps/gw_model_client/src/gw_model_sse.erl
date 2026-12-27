-module(gw_model_sse).
-export([feed/2]).

feed(Buffer, Chunk) ->
    split(<<Buffer/binary, Chunk/binary>>, []).

split(Bin, Acc) ->
    case binary:match(Bin, [<<"\n\n">>, <<"\r\n\r\n">>, <<"\n\r\n">>]) of
        {Size, Sep} when Size =< 1048576 ->
            <<Frame:Size/binary, _:Sep/binary, Rest/binary>> = Bin,
            case event(Frame) of
                skip -> split(Rest, Acc);
                done -> {lists:reverse([done | Acc]), <<>>};
                Value -> split(Rest, [Value | Acc])
            end;
        nomatch when byte_size(Bin) =< 1048576 -> {lists:reverse(Acc), Bin};
        _ -> throw(invalid_stream)
    end.

event(Frame) ->
    Lines = binary:split(Frame, <<"\n">>, [global]),
    case [Data || <<"data:", Data/binary>> <- Lines] of
        [] -> skip;
        Parts ->
            case string:trim(iolist_to_binary(lists:join(<<"\n">>, Parts))) of
                <<"[DONE]">> -> done;
                <<>> -> skip;
                Data -> json:decode(Data)
            end
    end.
