%%%-------------------------------------------------------------------
%%% @author wangcw
%%% @copyright (C) 2024, REDGREAT
%%% @doc
%%%
%%% 把上游 SSE 字节流增量切分成事件帧，并解析出 data 载荷。
%%%
%%% @end
%%% Created : 2026-12-27 15:28:21
%%%-------------------------------------------------------------------
-module(gw_model_sse).
-author("wangcw").

%%%===================================================================
%%% 导出
%%%===================================================================
-export([feed/2]).

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% 把新到达的字节块追加到未消费缓冲区，返回 {事件列表, 剩余不完整帧}。
%% 事件列表中的 done 表示上游发来了 [DONE] 结束标记。
%% @end
feed(Buffer, Chunk) ->
    split(<<Buffer/binary, Chunk/binary>>, []).

%%====================================================================
%% 内部函数
%%====================================================================

%% @doc
%% 反复按空行切分缓冲区，直到剩余部分不足一帧为止。
%% 单帧或缓冲区超过 1MB 仍无分隔符时抛 invalid_stream，避免无界内存增长。
%% @end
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
        _ ->
            throw(invalid_stream)
    end.

%% @doc
%% 解析单个事件帧，返回 skip（无 data 行或空载荷）、done（[DONE] 标记）
%% 或 json:decode/1 解出的映射。多行 data 按 SSE 规范用换行拼接。
%% @end
event(Frame) ->
    Lines = binary:split(Frame, <<"\n">>, [global]),
    case [Data || <<"data:", Data/binary>> <- Lines] of
        [] ->
            skip;
        Parts ->
            case string:trim(iolist_to_binary(lists:join(<<"\n">>, Parts))) of
                <<"[DONE]">> -> done;
                <<>> -> skip;
                Data -> json:decode(Data)
            end
    end.
