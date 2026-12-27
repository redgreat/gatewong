%%%-------------------------------------------------------------------
%%% @author wangcw
%%% @copyright (C) 2024, REDGREAT
%%% @doc
%%%
%%% 各协议适配器的 eunit 用例：请求编码、响应解码与流式事件翻译。
%%%
%%% @end
%%% Created : 2026-12-27 15:45:21
%%%-------------------------------------------------------------------
-module(gw_provider_tests).
-author("wangcw").

-include_lib("eunit/include/eunit.hrl").

%%====================================================================
%% 测试用例
%%====================================================================

%% @doc
%% 协议标识符到适配器模块的映射，未知协议抛 unsupported_protocol。
%% @end
dispatch_test() ->
    ?assertEqual(gw_provider_openai, gw_provider:module(<<"openai_compatible">>)),
    ?assertEqual(gw_provider_responses, gw_provider:module(<<"openai_responses">>)),
    ?assertEqual(gw_provider_anthropic, gw_provider:module(<<"anthropic_messages">>)),
    ?assertEqual(gw_provider_gemini, gw_provider:module(<<"gemini">>)),
    ?assertException(error, unsupported_protocol, gw_provider:module(<<"nope">>)).

%% @doc
%% OpenAI 适配器是恒等映射：编码只替换模型名，解码与事件翻译原样返回。
%% @end
openai_test() ->
    User = #{<<"role">> => <<"user">>, <<"content">> => <<"hi">>},
    Payload = #{
        <<"model">> => <<"alias">>,
        <<"stream">> => false,
        <<"messages">> => [User],
        <<"stream_options">> => #{<<"include_usage">> => true}
    },
    ?assertEqual(
        {ok, <<"chat/completions">>, Payload#{<<"model">> => <<"gpt-5">>}, [
            {<<"authorization">>, <<"Bearer sk">>}
        ]},
        gw_provider_openai:encode(Payload, <<"gpt-5">>, <<"sk">>)
    ),
    ?assertEqual({ok, Payload}, gw_provider_openai:decode(Payload, <<"gpt-5">>)),
    ?assertEqual(
        {ok, [#{<<"choices">> => []}]},
        gw_provider_openai:event(#{<<"choices">> => []}, <<"gpt-5">>)
    ),
    ?assertEqual(<<"v1">>, gw_provider_openai:version()).

%% @doc
%% Responses 编码：消息转成 input 项，max_tokens 改名，无法表达的字段被拒绝。
%% @end
responses_encode_test() ->
    System = #{<<"role">> => <<"system">>, <<"content">> => <<"be nice">>},
    User = #{<<"role">> => <<"user">>, <<"content">> => <<"hi">>},
    Payload = #{
        <<"model">> => <<"alias">>,
        <<"stream">> => false,
        <<"max_tokens">> => 100,
        <<"messages">> => [System, User]
    },
    {ok, <<"responses">>, Body, Auth} = gw_provider_responses:encode(
        Payload, <<"gpt-5">>, <<"sk">>
    ),
    SystemPart = #{<<"type">> => <<"input_text">>, <<"text">> => <<"be nice">>},
    UserPart = #{<<"type">> => <<"input_text">>, <<"text">> => <<"hi">>},
    ?assertEqual(
        #{
            <<"model">> => <<"gpt-5">>,
            <<"stream">> => false,
            <<"max_output_tokens">> => 100,
            <<"input">> => [
                #{<<"role">> => <<"system">>, <<"content">> => [SystemPart]},
                #{<<"role">> => <<"user">>, <<"content">> => [UserPart]}
            ]
        },
        Body
    ),
    ?assertEqual([{<<"authorization">>, <<"Bearer sk">>}], Auth),
    ?assertMatch(
        {error, {unsupported_parameter, _}},
        gw_provider_responses:encode(#{<<"messages">> => [], <<"seed">> => 1}, <<"m">>, <<"k">>)
    ).

%% @doc
%% Responses 解码：拼接 output_text 部分，用量换算成 Chat Completions 口径，
%% 状态为 incomplete 时 finish_reason 映射成 length。
%% @end
responses_decode_test() ->
    Part = #{<<"type">> => <<"output_text">>, <<"text">> => <<"he">>},
    Part2 = #{<<"type">> => <<"output_text">>, <<"text">> => <<"llo">>},
    Message = #{<<"type">> => <<"message">>, <<"content">> => [Part, Part2]},
    Body = #{
        <<"id">> => <<"resp_1">>,
        <<"status">> => <<"completed">>,
        <<"output">> => [Message],
        <<"usage">> => #{<<"input_tokens">> => 5, <<"output_tokens">> => 2, <<"total_tokens">> => 7}
    },
    {ok, Chat} = gw_provider_responses:decode(Body, <<"gpt-5">>),
    ?assertMatch(
        #{
            <<"choices">> := [
                #{
                    <<"message">> := #{
                        <<"role">> := <<"assistant">>,
                        <<"content">> := <<"hello">>
                    },
                    <<"finish_reason">> := <<"stop">>
                }
            ],
            <<"usage">> := #{
                <<"prompt_tokens">> := 5,
                <<"completion_tokens">> := 2,
                <<"total_tokens">> := 7
            }
        },
        Chat
    ),
    {ok, Short} = gw_provider_responses:decode(
        Body#{<<"status">> => <<"incomplete">>}, <<"gpt-5">>
    ),
    ?assertMatch(#{<<"choices">> := [#{<<"finish_reason">> := <<"length">>}]}, Short).

%% @doc
%% Responses 事件：文本增量转成 choices 增量，completed 结束流并带出用量，其它事件跳过。
%% @end
responses_event_test() ->
    ?assertEqual(
        {ok, [
            #{
                <<"choices">> => [
                    #{
                        <<"index">> => 0,
                        <<"delta">> => #{<<"content">> => <<"he">>},
                        <<"finish_reason">> => null
                    }
                ]
            }
        ]},
        gw_provider_responses:event(
            #{
                <<"type">> => <<"response.output_text.delta">>,
                <<"delta">> => <<"he">>
            },
            <<"gpt-5">>
        )
    ),
    Completed = #{
        <<"type">> => <<"response.completed">>,
        <<"response">> => #{<<"usage">> => #{<<"input_tokens">> => 1, <<"output_tokens">> => 1}}
    },
    ?assertMatch(
        {stop, [#{<<"usage">> := #{<<"prompt_tokens">> := 1, <<"completion_tokens">> := 1}}]},
        gw_provider_responses:event(Completed, <<"gpt-5">>)
    ),
    ?assertEqual(
        skip, gw_provider_responses:event(#{<<"type">> => <<"response.created">>}, <<"gpt-5">>)
    ).

%% @doc
%% Anthropic 编码：system 轮次上提为顶层字段，stop 改名，缺省 max_tokens 补默认值，
%% 无法表达的字段被拒绝。
%% @end
anthropic_encode_test() ->
    System = #{<<"role">> => <<"system">>, <<"content">> => <<"be nice">>},
    User = #{<<"role">> => <<"user">>, <<"content">> => <<"hi">>},
    Payload = #{<<"stream">> => true, <<"stop">> => <<"END">>, <<"messages">> => [System, User]},
    {ok, <<"messages">>, Body, Auth} = gw_provider_anthropic:encode(Payload, <<"claude">>, <<"k">>),
    ?assertEqual(
        #{
            <<"model">> => <<"claude">>,
            <<"max_tokens">> => 4096,
            <<"stream">> => true,
            <<"system">> => <<"be nice">>,
            <<"stop_sequences">> => [<<"END">>],
            <<"messages">> => [User]
        },
        Body
    ),
    ?assertEqual([{<<"x-api-key">>, <<"k">>}, {<<"anthropic-version">>, <<"2023-06-01">>}], Auth),
    ?assertMatch(
        {error, {unsupported_parameter, _}},
        gw_provider_anthropic:encode(
            #{<<"messages">> => [], <<"frequency_penalty">> => 1}, <<"m">>, <<"k">>
        )
    ).

%% @doc
%% Anthropic 解码：拼接 text 块，stop_reason 为 max_tokens 时映射成 length，用量字段换算。
%% @end
anthropic_decode_test() ->
    Text = #{<<"type">> => <<"text">>, <<"text">> => <<"yo">>},
    Body = #{
        <<"id">> => <<"msg_1">>,
        <<"stop_reason">> => <<"max_tokens">>,
        <<"content">> => [Text],
        <<"usage">> => #{<<"input_tokens">> => 3, <<"output_tokens">> => 4}
    },
    {ok, Chat} = gw_provider_anthropic:decode(Body, <<"claude">>),
    ?assertMatch(
        #{
            <<"choices">> := [
                #{
                    <<"message">> := #{<<"content">> := <<"yo">>},
                    <<"finish_reason">> := <<"length">>
                }
            ],
            <<"usage">> := #{
                <<"prompt_tokens">> := 3,
                <<"completion_tokens">> := 4,
                <<"total_tokens">> := 7
            }
        },
        Chat
    ).

%% @doc
%% Anthropic 事件：起始带用量、文本增量、结束带最终用量、message_stop 结束流、未知事件跳过。
%% @end
anthropic_event_test() ->
    Start = #{
        <<"type">> => <<"message_start">>,
        <<"message">> => #{<<"usage">> => #{<<"input_tokens">> => 2}}
    },
    ?assertMatch(
        {ok, [#{<<"usage">> := #{<<"prompt_tokens">> := 2}}]},
        gw_provider_anthropic:event(Start, <<"m">>)
    ),
    Delta = #{
        <<"type">> => <<"content_block_delta">>,
        <<"delta">> => #{<<"type">> => <<"text_delta">>, <<"text">> => <<"he">>}
    },
    ?assertMatch(
        {ok, [#{<<"choices">> := [#{<<"delta">> := #{<<"content">> := <<"he">>}}]}]},
        gw_provider_anthropic:event(Delta, <<"m">>)
    ),
    End = #{<<"type">> => <<"message_delta">>, <<"usage">> => #{<<"output_tokens">> => 9}},
    ?assertMatch(
        {ok, [#{<<"usage">> := #{<<"completion_tokens">> := 9}}]},
        gw_provider_anthropic:event(End, <<"m">>)
    ),
    ?assertEqual(
        {stop, []}, gw_provider_anthropic:event(#{<<"type">> => <<"message_stop">>}, <<"m">>)
    ),
    ?assertEqual(skip, gw_provider_anthropic:event(#{<<"type">> => <<"ping">>}, <<"m">>)).

%% @doc
%% Gemini 编码：模型进路径、system 转 systemInstruction、assistant 转 model 角色、
%% 生成参数转 generationConfig，无法表达的字段被拒绝。
%% @end
gemini_encode_test() ->
    System = #{<<"role">> => <<"system">>, <<"content">> => <<"be nice">>},
    Assistant = #{<<"role">> => <<"assistant">>, <<"content">> => <<"yo">>},
    User = #{<<"role">> => <<"user">>, <<"content">> => <<"hi">>},
    Payload = #{
        <<"stream">> => true,
        <<"temperature">> => 0.5,
        <<"max_tokens">> => 10,
        <<"messages">> => [System, Assistant, User]
    },
    {ok, <<"models/gemini-2.0:streamGenerateContent?alt=sse">>, Body, Auth} =
        gw_provider_gemini:encode(Payload, <<"gemini-2.0">>, <<"k">>),
    ?assertEqual(
        #{<<"temperature">> => 0.5, <<"maxOutputTokens">> => 10},
        maps:get(<<"generationConfig">>, Body)
    ),
    SystemPart = #{<<"text">> => <<"be nice">>},
    ?assertEqual(#{<<"parts">> => [SystemPart]}, maps:get(<<"systemInstruction">>, Body)),
    ModelPart = #{<<"text">> => <<"yo">>},
    ModelTurn = #{<<"role">> => <<"model">>, <<"parts">> => [ModelPart]},
    ?assertEqual([ModelTurn], [
        C
     || #{<<"role">> := <<"model">>} = C <- maps:get(<<"contents">>, Body)
    ]),
    ?assertEqual([{<<"x-goog-api-key">>, <<"k">>}], Auth),
    ?assertEqual(<<"v1beta">>, gw_provider_gemini:version()),
    ?assertMatch(
        {error, {unsupported_parameter, _}},
        gw_provider_gemini:encode(#{<<"messages">> => [], <<"seed">> => 1}, <<"m">>, <<"k">>)
    ).

%% @doc
%% Gemini 解码：取第一个候选的 parts 文本，finishReason 映射成 finish_reason，用量字段换算。
%% @end
gemini_decode_test() ->
    Part = #{<<"text">> => <<"yo">>},
    Candidate = #{
        <<"finishReason">> => <<"MAX_TOKENS">>, <<"content">> => #{<<"parts">> => [Part]}
    },
    Body = #{
        <<"responseId">> => <<"r1">>,
        <<"candidates">> => [Candidate],
        <<"usageMetadata">> => #{
            <<"promptTokenCount">> => 3,
            <<"candidatesTokenCount">> => 4,
            <<"totalTokenCount">> => 7
        }
    },
    {ok, Chat} = gw_provider_gemini:decode(Body, <<"gemini-2.0">>),
    ?assertMatch(
        #{
            <<"choices">> := [
                #{
                    <<"message">> := #{<<"content">> := <<"yo">>},
                    <<"finish_reason">> := <<"length">>
                }
            ],
            <<"usage">> := #{
                <<"prompt_tokens">> := 3,
                <<"completion_tokens">> := 4,
                <<"total_tokens">> := 7
            }
        },
        Chat
    ).

%% @doc
%% Gemini 事件：普通分片产出事件、带 finishReason 的分片结束流、无候选的分片跳过。
%% @end
gemini_event_test() ->
    Part = #{<<"text">> => <<"he">>},
    Chunk = #{
        <<"candidates">> => [#{<<"content">> => #{<<"parts">> => [Part]}}],
        <<"usageMetadata">> => #{<<"promptTokenCount">> => 1, <<"candidatesTokenCount">> => 1}
    },
    ?assertMatch({ok, [_ | _]}, gw_provider_gemini:event(Chunk, <<"m">>)),
    Bang = #{<<"text">> => <<"!">>},
    Done = Chunk#{
        <<"candidates">> => [
            #{
                <<"finishReason">> => <<"STOP">>,
                <<"content">> => #{<<"parts">> => [Bang]}
            }
        ]
    },
    ?assertMatch({stop, [_ | _]}, gw_provider_gemini:event(Done, <<"m">>)),
    ?assertEqual(skip, gw_provider_gemini:event(#{<<"candidates">> => []}, <<"m">>)).

%% @doc 缺失不能作为真实零值通过计费校验。
native_missing_usage_test() ->
    lists:foreach(
        fun(Provider) ->
            {ok, Chat} = Provider:decode(#{}, <<"m">>),
            ?assertEqual(#{}, gw_usage:observe(Chat, #{}))
        end,
        [gw_provider_anthropic, gw_provider_responses, gw_provider_gemini]
    ),
    ?assert(gw_usage:complete(gw_usage:native(0, 0, 0))),
    ?assertNot(gw_usage:complete(gw_usage:native(0, null, null))).

%% @doc 分帧用量为累计值，重复尾帧不累加，输入含缓存读写。
anthropic_cumulative_usage_test() ->
    Start = #{
        <<"type">> => <<"message_start">>,
        <<"message">> => #{
            <<"usage">> => #{
                <<"input_tokens">> => 3,
                <<"output_tokens">> => 1,
                <<"cache_read_input_tokens">> => 4,
                <<"cache_creation_input_tokens">> => 2
            }
        }
    },
    End = #{<<"type">> => <<"message_delta">>, <<"usage">> => #{<<"output_tokens">> => 7}},
    U = lists:foldl(
        fun(Event, Prev) ->
            {ok, [Frame]} = gw_provider_anthropic:event(Event, <<"m">>),
            gw_usage:observe(Frame, Prev)
        end,
        #{},
        [Start, End, End]
    ),
    ?assertMatch(
        #{
            <<"prompt_tokens">> := 9,
            <<"completion_tokens">> := 7,
            <<"total_tokens">> := 16,
            <<"cache_read_tokens">> := 4,
            <<"cache_write_tokens">> := 2
        },
        U
    ),
    ?assert(gw_usage:complete(U)),
    ?assert(
        gw_usage:complete(gw_usage:observe(#{<<"usage_delta">> => #{<<"output_tokens">> => 1}}, U))
    ).
