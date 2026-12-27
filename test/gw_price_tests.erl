-module(gw_price_tests).
-include_lib("eunit/include/eunit.hrl").

period_test() ->
    P = #{<<"day_type">> => <<"ALL">>, <<"start_min">> => 0, <<"end_min">> => 1440,
          <<"input_price">> => <<"10">>, <<"output_price">> => <<"0.001">>},
    ?assertEqual(ok, gw_price:validate([P])),
    ?assertEqual(invalid, gw_price:validate([P, P])),
    ?assertEqual(invalid, gw_price:validate([P#{<<"start_min">> => 1}])),
    ?assertEqual(invalid, gw_price:validate([P#{<<"input_price">> => <<"-1">>}])),
    ?assertEqual(invalid, gw_price:validate([P#{<<"day_type">> => <<"WORKDAY">>}])).

rounding_test() ->
    U = #{<<"prompt_tokens">> => 1, <<"completion_tokens">> => 3},
    Rates = #{<<"input_price">> => <<"0.005">>, <<"output_price">> => <<"0.005">>},
    {<<"0.00000002">>, #{<<"input">> := <<"0.00000000">>, <<"output">> := <<"0.00000002">>}} =
        gw_price:calculate(U, Rates).

usage_test() ->
    U = #{<<"prompt_tokens">> => 1200, <<"completion_tokens">> => 300,
          <<"prompt_tokens_details">> => #{<<"cached_tokens">> => 200}},
    Counts = gw_usage:observe(#{<<"usage">> => U}, #{}),
    ?assertEqual(Counts, gw_usage:observe(#{<<"usage">> => U}, Counts)),
    ?assertMatch(#{<<"prompt_tokens">> := 2400}, gw_usage:observe(#{<<"usage_delta">> => U}, Counts)),
    Rates = #{<<"input_price">> => <<"10">>, <<"output_price">> => <<"30">>},
    ?assertMatch({<<"0.02100000">>, _}, gw_price:calculate(Counts, Rates)),
    ?assertMatch({<<"0.01940000">>, _}, gw_price:calculate(Counts, Rates#{<<"cache_read_price">> => <<"2">>})),
    ?assertNot(gw_usage:complete(Counts#{<<"cache_read_tokens">> => 1300})).
