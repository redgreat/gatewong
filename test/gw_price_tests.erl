%%%-------------------------------------------------------------------
%%% @author wangcw
%%% @copyright (C) 2024, REDGREAT
%%% @doc
%%%
%%% gw_price 与 gw_usage 的 eunit 用例：费率表校验、半偶舍入与用量归一化。
%%%
%%% @end
%%% Created : 2026-12-27 15:28:21
%%%-------------------------------------------------------------------
-module(gw_price_tests).
-author("wangcw").

-include_lib("eunit/include/eunit.hrl").

%%====================================================================
%% 测试用例
%%====================================================================

%% @doc
%% 费率表必须恰好铺满全天：合法返回 ok，时段重叠、留空隙、负价格与缺少日类型都返回 invalid。
%% @end
period_test() ->
    P = #{
        <<"day_type">> => <<"ALL">>,
        <<"start_min">> => 0,
        <<"end_min">> => 1440,
        <<"input_price">> => <<"10">>,
        <<"output_price">> => <<"0.001">>
    },
    ?assertEqual(ok, gw_price:validate([P])),
    ?assertEqual(invalid, gw_price:validate([P, P])),
    ?assertEqual(invalid, gw_price:validate([P#{<<"start_min">> => 1}])),
    ?assertEqual(invalid, gw_price:validate([P#{<<"input_price">> => <<"-1">>}])),
    ?assertEqual(invalid, gw_price:validate([P#{<<"day_type">> => <<"WORKDAY">>}])).

%% @doc
%% 单项金额按半偶舍入：0.005 与 0.005 两项各自舍入后，一项进位、一项舍去。
%% @end
rounding_test() ->
    U = #{<<"prompt_tokens">> => 1, <<"completion_tokens">> => 3},
    Rates = #{<<"input_price">> => <<"0.005">>, <<"output_price">> => <<"0.005">>},
    {<<"0.00000002">>, #{<<"input">> := <<"0.00000000">>, <<"output">> := <<"0.00000002">>}} =
        gw_price:calculate(U, Rates).

%% @doc
%% 用量归一化与计价联动：usage 覆盖式累加、usage_delta 增量累加、
%% 缓存读取令牌从输入中拆分计价，且缓存令牌超过输入时判定用量不自洽。
%% @end
usage_test() ->
    U = #{
        <<"prompt_tokens">> => 1200,
        <<"completion_tokens">> => 300,
        <<"prompt_tokens_details">> => #{<<"cached_tokens">> => 200}
    },
    Counts = gw_usage:observe(#{<<"usage">> => U}, #{}),
    ?assertEqual(Counts, gw_usage:observe(#{<<"usage">> => U}, Counts)),
    ?assertMatch(
        #{<<"prompt_tokens">> := 2400}, gw_usage:observe(#{<<"usage_delta">> => U}, Counts)
    ),
    Rates = #{<<"input_price">> => <<"10">>, <<"output_price">> => <<"30">>},
    ?assertMatch({<<"0.02100000">>, _}, gw_price:calculate(Counts, Rates)),
    ?assertMatch(
        {<<"0.01940000">>, _}, gw_price:calculate(Counts, Rates#{<<"cache_read_price">> => <<"2">>})
    ),
    ?assertNot(gw_usage:complete(Counts#{<<"cache_read_tokens">> => 1300})).
