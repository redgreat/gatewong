%%%-------------------------------------------------------------------
%%% @author wangcw
%%% @copyright (C) 2024, REDGREAT
%%% @doc
%%%
%%% gw_selector 与 gw_breaker 的 eunit 用例：加权选路分布与熔断状态迁移。
%%%
%%% @end
%%% Created : 2026-12-27 15:28:21
%%%-------------------------------------------------------------------
-module(gw_routing_tests).
-author("wangcw").

-include_lib("eunit/include/eunit.hrl").

%%====================================================================
%% 测试用例
%%====================================================================

%% @doc
%% 加权随机分布：固定随机种子后统计 1 万次排序，高权重候选出现在首位的比例应接近 70%。
%% @end
weighted_test() ->
    rand:seed(exsss, {42, 43, 44}),
    A = #{<<"priority">> => 0, <<"weight">> => 7},
    B = A#{<<"weight">> => 3},
    C = A#{<<"priority">> => 1},
    Orders = [gw_selector:order([C, B, A]) || _ <- lists:seq(1, 10000)],
    Hits = length([1 || [First, Second, Last] <- Orders, First =:= A, Second =:= B, Last =:= C]),
    ?assert(Hits > 6700 andalso Hits < 7300),
    ?assertEqual(10000 - Hits, length([1 || Order <- Orders, Order =:= [B, A, C]])).

%% @doc
%% 熔断状态迁移：失败与成功各半时达到阈值后熔断，冷却到期允许一次试探，
%% 试探成功后恢复放行；不同渠道与模型之间互不影响。
%% @end
breaker_test() ->
    {ok, Pid} = gw_breaker:start_link(),
    C = #{<<"channel_id">> => a, <<"channel_model_id">> => m, <<"config_version">> => 1},
    try
        lists:foreach(
            fun(N) ->
                {ok, Ticket} = gw_breaker:acquire(C),
                gw_breaker:report(
                    Ticket,
                    case N rem 2 of
                        0 -> failure;
                        1 -> success
                    end
                )
            end,
            lists:seq(1, 10)
        ),
        ?assertEqual(blocked, gw_breaker:acquire(C)),
        ?assertEqual(blocked, gw_breaker:acquire(C#{<<"channel_model_id">> => other})),
        B = C#{<<"channel_id">> => b, <<"channel_model_id">> => n},
        {ok, T} = gw_breaker:acquire(B),
        gw_breaker:report(T, {cooldown, 1}),
        timer:sleep(5),
        {ok, Probe} = gw_breaker:acquire(B),
        ?assertEqual(blocked, gw_breaker:acquire(B)),
        gw_breaker:report(Probe, success),
        ?assert(gw_breaker:available(B))
    after
        gen_server:stop(Pid)
    end.
