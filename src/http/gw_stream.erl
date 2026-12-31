%%%-------------------------------------------------------------------
%%% @author wangcw
%%% @copyright (C) 2024, REDGREAT
%%% @doc
%%%
%%% SSE 流式响应：把上游事件翻译成 Chat Completions、累计用量并推送下游。
%%% 收尾动作由调用方传入的 Finish 回调完成，本模块只负责流的读写与翻译。
%%%
%%% @end
%%% Created : 2026-12-30 10:00:00
%%%-------------------------------------------------------------------
-module(gw_stream).
-author("wangcw").

%%%===================================================================
%%% 导出
%%%===================================================================
-export([run/4, observe/2]).

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% 拉取下一批流式事件并推送；拉取失败按流中断收尾。
%% @end
run(State, Call, Req, Finish) ->
    case gw_model_client:next(State) of
        {ok, Events, Next} -> emit(Events, Next, Call, Req, Finish);
        _ -> interrupted(Call, Req, Finish)
    end.

%% @doc
%% 把厂商事件翻译成 Chat Completions 后再走统一的流处理逻辑，
%% 这样用量统计与 [DONE] 结束标记对各协议保持一致。
%% @end
emit(Events, Next, Call, Req, Finish) ->
    {ok, Translated} = translate(Events, Call),
    emit_chat(Translated, Next, Call, Req, Finish).

%% @doc
%% 把一批厂商事件翻译成 Chat Completions 事件，返回 {ok, 事件列表}。
%% @end
translate(Events, Call) -> translate(Events, Call, []).

%% @doc
%% 逐个翻译事件。
%% 三个字句分别处理：列表结束、遇到 [DONE] 标记直接结束、以及调用适配器的 event/2
%% 按 skip、{ok, 事件}、{stop, 事件} 三种返回累积结果。
%% @end
translate([], _, Acc) ->
    {ok, Acc};
translate([done | _], _, Acc) ->
    {ok, Acc ++ [done]};
translate([Event | Rest], #{provider := Provider, model := Model} = Call, Acc) ->
    case Provider:event(Event, Model) of
        skip -> translate(Rest, Call, Acc);
        {ok, Chats} -> translate(Rest, Call, Acc ++ Chats);
        {stop, Chats} -> {ok, Acc ++ Chats ++ [done]}
    end.

%% @doc
%% 把翻译后的事件逐个写成 SSE 数据帧。
%% 五个字句分别处理：事件发完则继续拉取、遇到 [DONE] 则正常结束流、
%% 只有用量没有 choices 的事件补上空 choices、正常内容事件则记账并推送、
%% 其余无法识别的事件按流中断处理。
%% @end
emit_chat([], Next, Call, Req, Finish) ->
    run(Next, Call, Req, Finish);
emit_chat([done | _], _, Call, Req, Finish) ->
    case Finish(Call, completed) of
        ok -> cowboy_req:stream_body(<<"data: [DONE]\n\n">>, fin, Req);
        error -> stream_error(Req)
    end,
    Req;
emit_chat([Event | Rest], Next, Call, Req, Finish) when
    is_map(Event),
    not is_map_key(<<"choices">>, Event),
    not is_map_key(<<"error">>, Event),
    (is_map_key(<<"usage">>, Event) orelse is_map_key(<<"usage_delta">>, Event))
->
    emit_chat([Event#{<<"choices">> => []} | Rest], Next, Call, Req, Finish);
emit_chat([#{<<"choices">> := Choices} = Event | Rest], Next, Call, Req, Finish) when
    is_list(Choices)
->
    Updated = observe(Event, Call),
    %% 部分供应商分帧提供输入和输出，在末帧回传合并后的累计值。
    Frame =
        case Event of
            #{<<"usage">> := U} when is_map(U), map_size(U) > 0 ->
                Event#{<<"usage">> => maps:merge(U, maps:get(usage, Updated))};
            _ ->
                Event
        end,
    Data = json:encode(Frame#{<<"model">> => maps:get(name, Call)}),
    case Updated =/= Call of
        true -> maps:get(guard, Call) ! {progress, Updated};
        false -> ok
    end,
    try cowboy_req:stream_body([<<"data: ">>, Data, <<"\n\n">>], nofin, Req) of
        ok -> emit_chat(Rest, Next, Updated, Req, Finish)
    catch
        exit:_ ->
            Finish(Updated, interrupted),
            Req
    end;
emit_chat(_, _, Call, Req, Finish) ->
    interrupted(Call, Req, Finish).

%% @doc
%% 流被中途中断时收尾：记下中断原因、推送错误帧并结束响应。
%% @end
interrupted(Call, Req, Finish) ->
    Finish(Call#{reason => <<"stream_interrupted">>}, interrupted),
    stream_error(Req),
    Req.

%% @doc
%% 向客户端推送一个流中断的错误帧并结束流。
%% @end
stream_error(Req) ->
    cowboy_req:stream_body(<<"data: {\"error\":{\"code\":\"stream_interrupted\"}}\n\n">>, fin, Req).

%% @doc
%% 累积用量并记录首字节耗时。
%% 只有在还没记录过首字节且本帧确实带出非空文本时才写入 first，避免把纯用量帧算作首字节。
%% @end
observe(Body, Call) ->
    Counts = gw_usage:observe(Body, maps:get(usage, Call, #{})),
    Updated = Call#{usage => Counts},
    case {maps:is_key(first, Call), maps:get(<<"choices">>, Body)} of
        {false, [#{<<"delta">> := #{<<"content">> := Text}} | _]} when
            is_binary(Text), Text =/= <<>>
        ->
            Updated#{first => erlang:monotonic_time(millisecond) - maps:get(start, Call)};
        _ ->
            Updated
    end.
