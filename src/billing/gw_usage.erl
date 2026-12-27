%%%-------------------------------------------------------------------
%%% @author wangcw
%%% @copyright (C) 2024, REDGREAT
%%% @doc
%%%
%%% 用量归一化：把各家上游的 usage 字段统一成网关内部的令牌口径并校验自洽性。
%%%
%%% @end
%%% Created : 2026-12-27 15:28:21
%%%-------------------------------------------------------------------
-module(gw_usage).
-author("wangcw").

%%%===================================================================
%%% 导出
%%%===================================================================
-export([observe/2, complete/1]).

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% 从一条上游事件里提取用量并累加到已有用量上。
%% 三个子句分别处理：完整的 usage 映射（整体覆盖）、增量的 usage_delta 映射（逐字段相加）、
%% 以及没有用量信息（原样返回 Previous）。
%% @end
observe(#{<<"usage">> := U}, Previous) when is_map(U), map_size(U) > 0 ->
    normalize(U, Previous);
observe(#{<<"usage_delta">> := Delta}, Previous) when is_map(Delta) ->
    maps:merge_with(fun(_, A, B) -> A + B end, Previous, normalize(Delta, #{}));
observe(_, Previous) ->
    Previous.

%%====================================================================
%% 内部函数
%%====================================================================

%% @doc
%% 把上游 usage 里各异的字段名（prompt/completion 与 input/output）归一化成内部口径，
%% 与 Previous 合并；只保留非负整数，缺失或为 null 的字段直接丢弃。
%% @end
normalize(U, Previous) ->
    Input = details(U, <<"prompt_tokens_details">>),
    Output = details(U, <<"completion_tokens_details">>),
    Values = [
        {<<"prompt_tokens">>,
            maps:get(<<"prompt_tokens">>, U, maps:get(<<"input_tokens">>, U, null))},
        {<<"completion_tokens">>,
            maps:get(<<"completion_tokens">>, U, maps:get(<<"output_tokens">>, U, null))},
        {<<"total_tokens">>, maps:get(<<"total_tokens">>, U, null)},
        {<<"cache_read_tokens">>,
            maps:get(<<"cached_tokens">>, Input, maps:get(<<"cache_read_tokens">>, U, null))},
        {<<"cache_write_tokens">>,
            maps:get(<<"cache_write_tokens">>, Input, maps:get(<<"cache_write_tokens">>, U, null))},
        {<<"reasoning_tokens">>,
            maps:get(<<"reasoning_tokens">>, Output, maps:get(<<"reasoning_tokens">>, U, null))}
    ],
    maps:merge(Previous, maps:from_list([{K, V} || {K, V} <- Values, is_integer(V), V >= 0])).

%% @doc
%% 取出嵌套的令牌明细映射，字段缺失或不是映射时返回空映射。
%% @end
details(U, Key) ->
    case maps:get(Key, U, null) of
        M when is_map(M) -> M;
        _ -> #{}
    end.

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% 校验用量是否自洽，作为记账前的最后一道防线。
%% 要求输入输出都不超过 1 万亿、缓存与推理令牌不超过对应基数、total 等于输入加输出。
%% @end
complete(#{<<"prompt_tokens">> := I, <<"completion_tokens">> := O} = U) ->
    I =< 1000000000000 andalso O =< 1000000000000 andalso
        maps:get(<<"cache_read_tokens">>, U, 0) + maps:get(<<"cache_write_tokens">>, U, 0) =< I andalso
        maps:get(<<"reasoning_tokens">>, U, 0) =< O andalso
        maps:get(<<"total_tokens">>, U, I + O) =:= I + O;
complete(_) ->
    false.
