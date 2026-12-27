%%%-------------------------------------------------------------------
%%% @author wangcw
%%% @copyright (C) 2024, REDGREAT
%%% @doc
%%%
%%% Anthropic Messages 适配器：system 轮次上提为顶层字段，响应与流式事件转回 Chat Completions。
%%%
%%% @end
%%% Created : 2026-12-27 15:45:21
%%%-------------------------------------------------------------------
-module(gw_provider_anthropic).
-author("wangcw").

%%%===================================================================
%%% 行为
%%%===================================================================
-behaviour(gw_provider).

%% Anthropic Messages API。system 与 developer 轮次会合并成顶层的 `system` 字段，
%% 且 Anthropic 强制要求 max_tokens，因此调用方没给时按文档默认值补齐，避免上游报错。

%%%===================================================================
%%% 导出
%%%===================================================================
-export([unsupported/1, encode/3, decode/2, event/2, request_id_header/0, version/0, auth/1]).

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% 返回该适配器对应的上游路径前缀，Anthropic Messages 为 v1。
%% @end
version() ->
    <<"v1">>.

%% @doc
%% 返回裸 GET 请求（渠道探测用）需要的凭证头，含 x-api-key 与 API 版本号。
%% @end
auth(Secret) ->
    [{<<"x-api-key">>, Secret}, {<<"anthropic-version">>, <<"2023-06-01">>}].

%%%===================================================================
%%% 宏定义
%%%===================================================================
-define(DEFAULT_MAX_TOKENS, 4096).
-define(MAPPED, [
    <<"temperature">>, <<"top_p">>, <<"max_tokens">>, <<"max_completion_tokens">>, <<"stop">>
]).
-define(PASSTHROUGH, [<<"model">>, <<"messages">>, <<"stream">>, <<"stream_options">>]).

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% 把网关的 Chat Completions 请求体换成 Anthropic Messages 形态，返回 {ok, 路径, 请求体, 请求头}。
%% 出现无法表达的字段时返回 {error, {unsupported_parameter, 字段列表}}，而不是静默丢弃。
%% @end
encode(Payload, Model, Secret) ->
    case unsupported(Payload) of
        [] ->
            {System, Messages} = split(maps:get(<<"messages">>, Payload), <<>>, []),
            Body = maps:fold(
                fun map/3,
                #{
                    <<"model">> => Model,
                    <<"max_tokens">> => maps:get(
                        <<"max_tokens">>,
                        Payload,
                        maps:get(<<"max_completion_tokens">>, Payload, ?DEFAULT_MAX_TOKENS)
                    ),
                    <<"messages">> => Messages,
                    <<"stream">> => maps:get(<<"stream">>, Payload, false)
                },
                Payload
            ),
            WithSystem =
                case System of
                    <<>> -> Body;
                    _ -> Body#{<<"system">> => System}
                end,
            {ok, <<"messages">>, WithSystem, auth(Secret)};
        Unsupported ->
            {error, {unsupported_parameter, Unsupported}}
    end.

%%====================================================================
%% 内部函数
%%====================================================================

%% @doc
%% 逐个字段把 Chat Completions 参数映射到 Anthropic 字段名。
%% 四个字句分别处理：max_tokens 已单独处理故丢弃、stop 改名为 stop_sequences、
%% temperature 与 top_p 同名直传、其余字段忽略。
%% @end
map(<<"max_tokens">>, _, Acc) -> Acc;
map(<<"max_completion_tokens">>, _, Acc) -> Acc;
map(<<"stop">>, V, Acc) -> Acc#{<<"stop_sequences">> => stop_sequences(V)};
map(Key, V, Acc) when Key =:= <<"temperature">>; Key =:= <<"top_p">> -> Acc#{Key => V};
map(_, _, Acc) -> Acc.

%% @doc
%% 把消息列表拆成合并后的 system 文本与其余消息。
%% 三个字句分别处理：列表结束、system 或 developer 轮次（拼进 system）、普通轮次（原样保留）。
%% @end
split([], System, Messages) ->
    {System, lists:reverse(Messages)};
split([#{<<"role">> := Role, <<"content">> := Text} | Rest], System, Messages) when
    Role =:= <<"system">>; Role =:= <<"developer">>
->
    split(Rest, join(System, Text), Messages);
split([#{<<"role">> := Role, <<"content">> := Text} | Rest], System, Messages) ->
    split(Rest, System, [#{<<"role">> => Role, <<"content">> => Text} | Messages]).

%% @doc
%% 把多段 system 文本用空行拼接；第一段直接作为起点。
%% @end
join(<<>>, Text) -> Text;
join(System, Text) -> <<System/binary, "\n\n", Text/binary>>.

%% @doc
%% 把 stop 参数归一化成字符串列表：单个字符串包成列表，列表原样返回，其它一律空列表。
%% @end
stop_sequences(S) when is_binary(S) -> [S];
stop_sequences(L) when is_list(L) -> L;
stop_sequences(_) -> [].

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% 把 Anthropic 非流式响应还原成 Chat Completions 形状，返回 {ok, 映射}。
%% 文本块按顺序拼接，stop_reason 映射成 finish_reason。
%% @end
decode(Body, Model) ->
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
                    <<"content">> => text(maps:get(<<"content">>, Body, []))
                },
                <<"finish_reason">> => finish(maps:get(<<"stop_reason">>, Body, null))
            }
        ],
        <<"usage">> => usage(maps:get(<<"usage">>, Body, #{}))
    }}.

%%====================================================================
%% 内部函数
%%====================================================================

%% @doc
%% 从内容块列表里取出所有 text 块的文本并拼接；不是列表时返回空二进制。
%% @end
text(Blocks) when is_list(Blocks) ->
    iolist_to_binary([maps:get(<<"text">>, B, <<>>) || #{<<"type">> := <<"text">>} = B <- Blocks]);
text(_) ->
    <<>>.

%% @doc
%% 把 Anthropic 的 stop_reason 映射成 OpenAI 的 finish_reason，未识别的一律视为 stop。
%% @end
finish(<<"end_turn">>) -> <<"stop">>;
finish(<<"max_tokens">>) -> <<"length">>;
finish(<<"stop_sequence">>) -> <<"stop">>;
finish(_) -> <<"stop">>.

%% @doc
%% 把 Anthropic 的 input/output 令牌数换算成 Chat Completions 的 usage 字段；不是映射时返回空映射。
%% @end
usage(U) when is_map(U) ->
    Read = maps:get(<<"cache_read_input_tokens">>, U, 0),
    Write = maps:get(<<"cache_creation_input_tokens">>, U, 0),
    Input =
        case maps:get(<<"input_tokens">>, U, null) of
            I when
                is_integer(I), I >= 0, is_integer(Read), Read >= 0, is_integer(Write), Write >= 0
            ->
                I + Read + Write;
            _ ->
                null
        end,
    Counts = gw_usage:native(Input, maps:get(<<"output_tokens">>, U, null), null),
    case maps:is_key(<<"input_tokens">>, U) andalso (Read =/= 0 orelse Write =/= 0) of
        true -> Counts#{<<"cache_read_tokens">> => Read, <<"cache_write_tokens">> => Write};
        false -> Counts
    end;
usage(_) ->
    #{}.

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% 把单个 Anthropic SSE 事件转成 Chat Completions 事件。
%% 五个字句分别处理：message_start 带出用量、content_block_delta 产出文本增量、
%% message_delta 带出最终用量、message_stop 结束流、其余事件跳过。
%% @end
event(#{<<"type">> := <<"message_start">>, <<"message">> := M}, _Model) ->
    {ok, [#{<<"usage">> => usage(maps:get(<<"usage">>, M, #{}))}]};
event(
    #{
        <<"type">> := <<"content_block_delta">>,
        <<"delta">> := #{
            <<"type">> := <<"text_delta">>,
            <<"text">> := Text
        }
    },
    _Model
) ->
    {ok, [
        #{
            <<"choices">> => [
                #{
                    <<"index">> => 0,
                    <<"delta">> => #{<<"content">> => Text},
                    <<"finish_reason">> => null
                }
            ]
        }
    ]};
event(#{<<"type">> := <<"message_delta">>, <<"usage">> := U}, _Model) ->
    {ok, [#{<<"usage">> => usage(U)}]};
event(#{<<"type">> := <<"message_stop">>}, _Model) ->
    {stop, []};
event(_, _) ->
    skip.

%% @doc
%% 返回携带厂商请求号的响应头名。
%% @end
request_id_header() ->
    <<"request-id">>.

%% @doc 返回无法转发的请求字段。
unsupported(Payload) -> maps:keys(maps:without(?PASSTHROUGH ++ ?MAPPED, Payload)).
