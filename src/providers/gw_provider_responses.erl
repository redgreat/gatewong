%%%-------------------------------------------------------------------
%%% @author wangcw
%%% @copyright (C) 2024, REDGREAT
%%% @doc
%%%
%%% OpenAI Responses 适配器：消息转 input 项，助手文本从 output 部分读回。
%%%
%%% @end
%%% Created : 2026-12-27 15:45:21
%%%-------------------------------------------------------------------
-module(gw_provider_responses).
-author("wangcw").

%%%===================================================================
%%% 行为
%%%===================================================================
-behaviour(gw_provider).

%% OpenAI Responses API。Chat 消息会转成 `input` 项，助手文本从 `output` 消息的部分里读回。
%% Responses API 无法表达的参数直接拒绝，而不是静默丢弃。

%%%===================================================================
%%% 导出
%%%===================================================================
-export([unsupported/1, encode/3, decode/2, event/2, request_id_header/0, version/0, auth/1]).

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% 返回该适配器对应的上游路径前缀，Responses API 为 v1。
%% @end
version() ->
    <<"v1">>.

%% @doc
%% 返回裸 GET 请求（渠道探测用）需要的凭证头。
%% @end
auth(Secret) ->
    [{<<"authorization">>, <<"Bearer ", Secret/binary>>}].

%%%===================================================================
%%% 宏定义
%%%===================================================================
-define(MAPPED, [<<"temperature">>, <<"top_p">>, <<"max_tokens">>, <<"max_completion_tokens">>]).
-define(PASSTHROUGH, [<<"model">>, <<"messages">>, <<"stream">>, <<"stream_options">>]).

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% 把网关的 Chat Completions 请求体换成 Responses API 形态，返回 {ok, 路径, 请求体, 请求头}。
%% 出现无法表达的字段时返回 {error, {unsupported_parameter, 字段列表}}。
%% @end
encode(Payload, Model, Secret) ->
    case unsupported(Payload) of
        [] ->
            Body = maps:fold(
                fun map/3,
                #{
                    <<"model">> => Model,
                    <<"input">> => [item(M) || M <- maps:get(<<"messages">>, Payload)],
                    <<"stream">> => maps:get(<<"stream">>, Payload, false)
                },
                Payload
            ),
            {ok, <<"responses">>, Body, auth(Secret)};
        Unsupported ->
            {error, {unsupported_parameter, Unsupported}}
    end.

%%====================================================================
%% 内部函数
%%====================================================================

%% @doc
%% 逐个字段把 Chat Completions 参数映射到 Responses 字段名。
%% 四个字句分别处理：max_tokens 与 max_completion_tokens 都改名为 max_output_tokens、
%% temperature 与 top_p 同名直传、其余字段忽略。
%% @end
map(<<"max_tokens">>, V, Acc) -> Acc#{<<"max_output_tokens">> => V};
map(<<"max_completion_tokens">>, V, Acc) -> Acc#{<<"max_output_tokens">> => V};
map(Key, V, Acc) when Key =:= <<"temperature">>; Key =:= <<"top_p">> -> Acc#{Key => V};
map(_, _, Acc) -> Acc.

%% @doc
%% 把一条 Chat 消息转成 Responses 的 input 项，内容按角色选择 output_text 或 input_text。
%% @end
item(#{<<"role">> := Role, <<"content">> := Text}) ->
    #{<<"role">> => Role, <<"content">> => [#{<<"type">> => part(Role), <<"text">> => Text}]}.

%% @doc
%% 按角色决定内容部分的类型：助手用 output_text，其余用 input_text。
%% @end
part(<<"assistant">>) -> <<"output_text">>;
part(_) -> <<"input_text">>.

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% 把 Responses API 的非流式响应还原成 Chat Completions 形状，返回 {ok, 映射}。
%% @end
decode(Body, Model) ->
    Usage = usage(maps:get(<<"usage">>, Body, #{})),
    {ok, #{
        <<"id">> => maps:get(<<"id">>, Body, <<>>),
        <<"object">> => <<"chat.completion">>,
        <<"created">> => erlang:system_time(second),
        <<"model">> => Model,
        <<"choices">> => [
            #{
                <<"index">> => 0,
                <<"message">> => #{
                    <<"role">> => <<"assistant">>,
                    <<"content">> => text(maps:get(<<"output">>, Body, []))
                },
                <<"finish_reason">> => finish(Body)
            }
        ],
        <<"usage">> => Usage
    }}.

%%====================================================================
%% 内部函数
%%====================================================================

%% @doc
%% 从 output 项里取出所有 output_text 部分的文本并拼接；结构不符时返回空二进制。
%% @end
text(Items) when is_list(Items) ->
    Parts = [
        C
     || #{<<"content">> := Cs} <- Items,
        is_list(Cs),
        C <- Cs,
        maps:get(<<"type">>, C, null) =:= <<"output_text">>
    ],
    iolist_to_binary([maps:get(<<"text">>, C, <<>>) || C <- Parts]);
text(_) ->
    <<>>.

%% @doc
%% 判断响应是否因输出上限被截断，是则映射成 length，否则为 stop。
%% @end
finish(#{<<"status">> := <<"incomplete">>}) -> <<"length">>;
finish(#{<<"incomplete_details">> := #{<<"reason">> := <<"max_output_tokens">>}}) -> <<"length">>;
finish(_) -> <<"stop">>.

%% @doc
%% 把 Responses API 的 input/output 令牌数换算成 Chat Completions 的 usage；不是映射时返回空映射。
%% @end
usage(U) when is_map(U) ->
    Counts = gw_usage:native(
        maps:get(<<"input_tokens">>, U, null),
        maps:get(<<"output_tokens">>, U, null),
        maps:get(<<"total_tokens">>, U, null)
    ),
    Cached =
        case maps:get(<<"input_tokens_details">>, U, null) of
            #{<<"cached_tokens">> := N} -> Counts#{<<"cache_read_tokens">> => N};
            _ -> Counts
        end,
    case maps:get(<<"output_tokens_details">>, U, null) of
        #{<<"reasoning_tokens">> := R} -> Cached#{<<"reasoning_tokens">> => R};
        _ -> Cached
    end;
usage(_) ->
    #{}.

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% 把单个 Responses SSE 事件转成 Chat Completions 事件。
%% 四个字句分别处理：output_text.delta 产出文本增量、completed 与 incomplete 结束流并带出用量、
%% 其余事件跳过。
%% @end
event(#{<<"type">> := <<"response.output_text.delta">>, <<"delta">> := Delta}, _Model) when
    is_binary(Delta)
->
    {ok, [
        #{
            <<"choices">> => [
                #{
                    <<"index">> => 0,
                    <<"delta">> => #{<<"content">> => Delta},
                    <<"finish_reason">> => null
                }
            ]
        }
    ]};
event(#{<<"type">> := <<"response.completed">>, <<"response">> := R}, _Model) ->
    {stop, [#{<<"choices">> => [], <<"usage">> => usage(maps:get(<<"usage">>, R, #{}))}]};
event(#{<<"type">> := <<"response.incomplete">>, <<"response">> := R}, _Model) ->
    {stop, [#{<<"choices">> => [], <<"usage">> => usage(maps:get(<<"usage">>, R, #{}))}]};
event(_, _) ->
    skip.

%% @doc
%% 返回携带厂商请求号的响应头名。
%% @end
request_id_header() ->
    <<"x-request-id">>.

%% @doc 返回无法转发的请求字段。
unsupported(Payload) -> maps:keys(maps:without(?PASSTHROUGH ++ ?MAPPED, Payload)).
