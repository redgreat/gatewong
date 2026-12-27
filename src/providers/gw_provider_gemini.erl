%%%-------------------------------------------------------------------
%%% @author wangcw
%%% @copyright (C) 2024, REDGREAT
%%% @doc
%%%
%%% Gemini generateContent 适配器：模型走路径，system 轮次转 systemInstruction。
%%%
%%% @end
%%% Created : 2026-12-27 15:45:21
%%%-------------------------------------------------------------------
-module(gw_provider_gemini).
-author("wangcw").

%%%===================================================================
%%% 行为
%%%===================================================================
-behaviour(gw_provider).

%% Gemini generateContent。模型名放在路径里，system 轮次转成 `systemInstruction`，
%% 每个分片的 usageMetadata 都是累计值，因此以最后一个为准；带 finishReason 的分片结束流。

%%%===================================================================
%%% 导出
%%%===================================================================
-export([unsupported/1, encode/3, decode/2, event/2, request_id_header/0, version/0, auth/1]).

%%%===================================================================
%%% 宏定义
%%%===================================================================
-define(MAPPED, [
    <<"temperature">>, <<"top_p">>, <<"max_tokens">>, <<"max_completion_tokens">>, <<"stop">>
]).
-define(PASSTHROUGH, [<<"model">>, <<"messages">>, <<"stream">>, <<"stream_options">>]).

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% 返回该适配器对应的上游路径前缀，Gemini 为 v1beta。
%% @end
version() -> <<"v1beta">>.

%% @doc
%% 返回裸 GET 请求（渠道探测用）需要的凭证头。
%% @end
auth(Secret) ->
    [{<<"x-goog-api-key">>, Secret}].

%% @doc
%% 把网关的 Chat Completions 请求体换成 Gemini generateContent 形态，返回 {ok, 路径, 请求体, 请求头}。
%% 路径里带模型名，流式时改用 streamGenerateContent 并要求 SSE 输出；
%% 出现无法表达的字段时返回 {error, {unsupported_parameter, 字段列表}}。
%% @end
encode(Payload, Model, Secret) ->
    case unsupported(Payload) of
        [] ->
            {System, Contents} = split(maps:get(<<"messages">>, Payload), <<>>, []),
            Body0 = #{<<"contents">> => Contents},
            Body1 =
                case System of
                    <<>> ->
                        Body0;
                    _ ->
                        Body0#{
                            <<"systemInstruction">> => #{<<"parts">> => [#{<<"text">> => System}]}
                        }
                end,
            Config = config(Payload),
            Body =
                case maps:size(Config) of
                    0 -> Body1;
                    _ -> Body1#{<<"generationConfig">> => Config}
                end,
            Resource =
                case maps:get(<<"stream">>, Payload, false) of
                    true -> <<"models/", Model/binary, ":streamGenerateContent?alt=sse">>;
                    false -> <<"models/", Model/binary, ":generateContent">>
                end,
            {ok, Resource, Body, auth(Secret)};
        Unsupported ->
            {error, {unsupported_parameter, Unsupported}}
    end.

%%====================================================================
%% 内部函数
%%====================================================================

%% @doc
%% 把请求体里出现的生成参数换算成 Gemini 的 generationConfig 字段。
%% 只在原字段存在时才产出对应项，未出现的参数不会带默认值。
%% @end
config(Payload) ->
    maps:from_list([
        {Out, Convert(maps:get(In, Payload))}
     || {In, Out, Convert} <- [
            {<<"temperature">>, <<"temperature">>, fun identity/1},
            {<<"top_p">>, <<"topP">>, fun identity/1},
            {<<"max_tokens">>, <<"maxOutputTokens">>, fun identity/1},
            {<<"max_completion_tokens">>, <<"maxOutputTokens">>, fun identity/1},
            {<<"stop">>, <<"stopSequences">>, fun stop_sequences/1}
        ],
        maps:is_key(In, Payload)
    ]).

%% @doc
%% 原样返回参数值，用于同名直传的字段。
%% @end
identity(V) -> V.

%% @doc
%% 把 stop 参数归一化成字符串列表：单个字符串包成列表，列表原样返回，其它一律空列表。
%% @end
stop_sequences(S) when is_binary(S) -> [S];
stop_sequences(L) when is_list(L) -> L;
stop_sequences(_) -> [].

%% @doc
%% 把消息列表拆成合并后的 system 文本与 Gemini contents。
%% 三个字句分别处理：列表结束、system 或 developer 轮次（拼进 system）、普通轮次（转成 parts）。
%% @end
split([], System, Contents) ->
    {System, lists:reverse(Contents)};
split([#{<<"role">> := Role, <<"content">> := Text} | Rest], System, Contents) when
    Role =:= <<"system">>; Role =:= <<"developer">>
->
    split(Rest, join(System, Text), Contents);
split([#{<<"role">> := Role, <<"content">> := Text} | Rest], System, Contents) ->
    split(Rest, System, [
        #{<<"role">> => gemini_role(Role), <<"parts">> => [#{<<"text">> => Text}]} | Contents
    ]).

%% @doc
%% 把 OpenAI 的角色名换成 Gemini 的角色名：assistant 对应 model，其余都是 user。
%% @end
gemini_role(<<"assistant">>) -> <<"model">>;
gemini_role(_) -> <<"user">>.

%% @doc
%% 把多段 system 文本用空行拼接；第一段直接作为起点。
%% @end
join(<<>>, Text) -> Text;
join(System, Text) -> <<System/binary, "\n\n", Text/binary>>.

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% 把 Gemini 非流式响应还原成 Chat Completions 形状，返回 {ok, 映射}。
%% 文本取自第一个候选，用量取自 usageMetadata。
%% @end
decode(Body, Model) ->
    {ok, #{
        <<"id">> => maps:get(<<"responseId">>, Body, <<>>),
        <<"object">> => <<"chat.completion">>,
        <<"created">> => erlang:system_time(second),
        <<"model">> => Model,
        <<"choices">> => [
            #{
                <<"index">> => 0,
                <<"message">> => #{
                    <<"role">> => <<"assistant">>,
                    <<"content">> => candidate_text(Body)
                },
                <<"finish_reason">> => finish(Body)
            }
        ],
        <<"usage">> => usage(maps:get(<<"usageMetadata">>, Body, #{}))
    }}.

%%====================================================================
%% 内部函数
%%====================================================================

%% @doc
%% 取出第一个候选的文本；没有候选时返回空二进制。
%% @end
candidate_text(#{<<"candidates">> := [C | _]}) -> text(maps:get(<<"content">>, C, #{}));
candidate_text(_) -> <<>>.

%% @doc
%% 拼接一个内容里所有 parts 的文本；结构不符时返回空二进制。
%% @end
text(#{<<"parts">> := Parts}) when is_list(Parts) ->
    iolist_to_binary([maps:get(<<"text">>, P, <<>>) || P <- Parts]);
text(_) ->
    <<>>.

%% @doc
%% 取出第一个候选的 finishReason 并映射成 finish_reason；没有候选时按 stop 处理。
%% @end
finish(#{<<"candidates">> := [C | _]}) -> reason(maps:get(<<"finishReason">>, C, null));
finish(_) -> <<"stop">>.

%% @doc
%% 把 Gemini 的 finishReason 映射成 OpenAI 的 finish_reason，未识别的一律视为 stop。
%% @end
reason(<<"STOP">>) -> <<"stop">>;
reason(<<"MAX_TOKENS">>) -> <<"length">>;
reason(_) -> <<"stop">>.

%% @doc
%% 把 Gemini 的令牌计数字段换算成 Chat Completions 的 usage；不是映射时返回空映射。
%% @end
usage(U) when is_map(U) ->
    Thoughts = maps:get(<<"thoughtsTokenCount">>, U, 0),
    Output =
        case maps:get(<<"candidatesTokenCount">>, U, null) of
            O when is_integer(O), O >= 0, is_integer(Thoughts), Thoughts >= 0 -> O + Thoughts;
            _ -> null
        end,
    Counts = gw_usage:native(
        maps:get(<<"promptTokenCount">>, U, null), Output, maps:get(<<"totalTokenCount">>, U, null)
    ),
    Extra = #{
        <<"cache_read_tokens">> => maps:get(<<"cachedContentTokenCount">>, U, null),
        <<"reasoning_tokens">> => maps:get(<<"thoughtsTokenCount">>, U, null)
    },
    maps:merge(Counts, maps:filter(fun(_, V) -> is_integer(V) andalso V >= 0 end, Extra));
usage(_) ->
    #{}.

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% 把单个 Gemini SSE 分片转成 Chat Completions 事件。
%% 三个字句分别处理：带候选的分片（产出文本增量与累计用量，有 finishReason 则结束流）、
%% 只带用量的分片、其余分片跳过。
%% @end
event(#{<<"candidates">> := [C | _]} = Event, _Model) ->
    Events = [
        E
     || E <- [
            delta(text(maps:get(<<"content">>, C, #{}))),
            usage_event(maps:get(<<"usageMetadata">>, Event, #{}))
        ],
        E =/= skip
    ],
    case maps:get(<<"finishReason">>, C, null) of
        null -> {ok, Events};
        _ -> {stop, Events}
    end;
event(#{<<"usageMetadata">> := U}, _Model) ->
    {ok, [usage_event(U)]};
event(_, _) ->
    skip.

%%====================================================================
%% 内部函数
%%====================================================================

%% @doc
%% 把一段文本包成 Chat Completions 的增量事件；文本为空时返回 skip。
%% @end
delta(<<>>) ->
    skip;
delta(Text) ->
    #{
        <<"choices">> => [
            #{
                <<"index">> => 0,
                <<"delta">> => #{<<"content">> => Text},
                <<"finish_reason">> => null
            }
        ]
    }.

%% @doc
%% 把 Gemini 的用量映射包成用量事件；用量为空时返回 skip。
%% @end
usage_event(U) when is_map(U), map_size(U) > 0 -> #{<<"usage">> => usage(U)};
usage_event(_) -> skip.

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% 返回携带厂商请求号的响应头名。
%% @end
request_id_header() ->
    <<"x-goog-request-id">>.

%% @doc 返回无法转发的请求字段。
unsupported(Payload) -> maps:keys(maps:without(?PASSTHROUGH ++ ?MAPPED, Payload)).
