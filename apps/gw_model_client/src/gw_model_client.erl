%%%-------------------------------------------------------------------
%%% @author wangcw
%%% @copyright (C) 2024, REDGREAT
%%% @doc
%%%
%%% 上游 HTTP 客户端：在 Gun 连接上发一次聊天请求，并按需拉取响应体或流式事件。
%%%
%%% @end
%%% Created : 2026-12-27 15:28:21
%%%-------------------------------------------------------------------
-module(gw_model_client).
-author("wangcw").

%%%===================================================================
%%% 导出
%%%===================================================================
-export([chat/7, next/1]).

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% 在调用方持有的 Gun 连接上发起一次聊天请求。
%% Auth 是协议相关的凭证头，返回的响应头交给流水线读取厂商请求号。
%% Stream 为 true 时要求上游返回 SSE，返回 {stream, 状态, 响应头} 供 next/1 逐批拉取。
%% 非流式时返回 {ok, 解码后的映射, 响应头}，失败返回 {error, 原因} 或 {error, 状态码, retry-after, 用量}。
%% @end
chat(Conn, Host, Path, Auth, Payload, Stream, Deadline) ->
    Headers = [{<<"host">>, Host}, {<<"content-type">>, <<"application/json">>} | Auth],
    case gun:await_up(Conn, min(5000, remaining(Deadline))) of
        {ok, _} ->
            case remaining(Deadline) of
                0 -> {error, timeout};
                _ -> send_chat(Conn, Path, Headers, Payload, Stream, Deadline)
            end;
        _ ->
            {error, connection_failed}
    end.

%%====================================================================
%% 内部函数
%%====================================================================

%% @doc
%% 发出 POST 并按背压逐批拉取响应，根据状态码与 content-type 决定走流式还是整体响应。
%% 4xx 与 5xx 会尽量读出错误响应里的用量，供调用方记账。
%% @end
send_chat(Conn, Path, Headers, Payload, Stream, Deadline) ->
    Ref = gun:post(Conn, Path, Headers, json:encode(Payload), #{flow => 1}),
    State = {Conn, Ref, Deadline, <<>>, nofin},
    case await(State) of
        {response, nofin, 200, H} when Stream ->
            Type = proplists:get_value(<<"content-type">>, H, <<>>),
            case binary:split(string:lowercase(Type), <<";">>) of
                [<<"text/event-stream">> | _] -> {stream, State, H};
                _ -> {error, invalid_response}
            end;
        {response, nofin, 200, H} ->
            body(State, <<>>, H);
        {response, Fin, Status, H} when Status >= 400 ->
            Usage =
                case Fin of
                    fin ->
                        #{};
                    nofin ->
                        case body(State, <<>>, H) of
                            {ok, #{<<"usage">> := U}, _} when is_map(U) -> U;
                            _ -> #{}
                        end
                end,
            {error, Status, proplists:get_value(<<"retry-after">>, H), Usage};
        {error, timeout} ->
            {error, timeout};
        _ ->
            {error, invalid_response}
    end.

%% @doc
%% 返回距截止时间剩余的毫秒数，已超时则返回 0。
%% @end
remaining(Deadline) ->
    max(0, Deadline - erlang:monotonic_time(millisecond)).

%% @doc
%% 在剩余时间内等待连接上的下一个事件，超时返回 {error, timeout}。
%% @end
await({Conn, Ref, Deadline, _, _}) ->
    case remaining(Deadline) of
        0 -> {error, timeout};
        Ms -> gun:await(Conn, Ref, Ms)
    end.

%% @doc
%% 累积读取完整响应体，超过 8MB 即判为非法响应。
%% 返回 {ok, 解码后的映射, 响应头}，JSON 解析失败或超时返回对应的 {error, 原因}。
%% @end
body({Conn, Ref, _, _, _} = State, Acc, Headers) ->
    case await(State) of
        {data, Fin, Bytes} when byte_size(Acc) + byte_size(Bytes) =< 8388608 ->
            Bin = <<Acc/binary, Bytes/binary>>,
            case Fin of
                fin ->
                    try
                        {ok, json:decode(Bin), Headers}
                    catch
                        error:_ -> {error, invalid_response}
                    end;
                nofin ->
                    gun:update_flow(Conn, Ref, 1),
                    body(State, Bin, Headers)
            end;
        {error, timeout} ->
            {error, timeout};
        _ ->
            {error, invalid_response}
    end.

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% 从流式响应里拉取下一批事件，返回 {ok, 事件列表, 新状态}。
%% 响应已结束返回 {error, interrupted}，SSE 解析失败返回 {error, invalid_stream}。
%% 每批只拉取一个数据块，靠 gun:update_flow/3 形成背压。
%% @end
next({_, _, _, _, fin}) ->
    {error, interrupted};
next({Conn, Ref, Deadline, Buffer, nofin} = State) ->
    case await(State) of
        {data, Fin, Bytes} ->
            try gw_model_sse:feed(Buffer, Bytes) of
                {Events, Rest} ->
                    case Fin of
                        nofin -> gun:update_flow(Conn, Ref, 1);
                        fin -> ok
                    end,
                    {ok, Events, {Conn, Ref, Deadline, Rest, Fin}}
            catch
                _:_ -> {error, invalid_stream}
            end;
        {error, timeout} ->
            {error, timeout};
        _ ->
            {error, interrupted}
    end.
