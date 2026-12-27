%%%-------------------------------------------------------------------
%%% @author wangcw
%%% @copyright (C) 2024, REDGREAT
%%% @doc
%%%
%%% 熔断器：按渠道与模型统计失败率，失败过多时临时拒绝放行并允许试探请求。
%%%
%%% @end
%%% Created : 2026-12-27 15:28:21
%%%-------------------------------------------------------------------
-module(gw_breaker).
-author("wangcw").

%%%===================================================================
%%% 行为
%%%===================================================================
-behaviour(gen_server).

%%%===================================================================
%%% 导出
%%%===================================================================
-export([start_link/0, acquire/1, report/2, available/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% 启动熔断器进程，并以 {local, ?MODULE} 注册进程名。
%% @end
start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%%====================================================================
%% gen_server 回调
%%====================================================================

%% @doc
%% 初始化空状态，并排定 60 秒后的第一次过期清理。
%% @end
init([]) ->
    erlang:send_after(60000, self(), prune),
    {ok, #{}}.

%%====================================================================
%% 内部函数
%%====================================================================

%% @doc
%% 把候选渠道映射成熔断统计用的两个键：渠道维度和模型维度，都带上配置版本。
%% @end
keys(#{
    <<"channel_id">> := Channel,
    <<"channel_model_id">> := Model,
    <<"config_version">> := Version
}) ->
    [{channel, Channel, Version}, {model, Model, Version}].

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% 查询该候选当前是否放行，返回 true 或 false。
%% @end
available(C) -> gen_server:call(?MODULE, {available, keys(C)}).

%% @doc
%% 申请一次试探额度，返回 blocked 或 {ok, 票据}。票据用于之后上报结果。
%% @end
acquire(C) -> gen_server:call(?MODULE, {acquire, keys(C)}).

%% @doc
%% 上报一次尝试的结果（success、failure 或 neutral），返回 ok。
%% @end
report(Ticket, Result) -> gen_server:call(?MODULE, {report, Ticket, Result}).

%%====================================================================
%% gen_server 回调
%%====================================================================

%% @doc
%% 同步调用分发，三个子句分别处理：
%%   available —— 直接回答是否放行；
%%   acquire —— 放行时占用试探额度并监视调用方，调用方退出即视为失败；
%%   report —— 撤销监视并按结果更新各维度的统计窗口。
%% @end
handle_call({available, Keys}, _, State) ->
    {reply, allowed(Keys, State, now_ms()), State};
handle_call({acquire, Keys}, {Pid, _}, State) ->
    Now = now_ms(),
    case allowed(Keys, State, Now) of
        false ->
            {reply, blocked, State};
        true ->
            Probes = [K || K <- Keys, is_integer(maps:get(K, State, []))],
            Ref =
                case Probes of
                    [] -> undefined;
                    _ -> monitor(process, Pid)
                end,
            Reserved = lists:foldl(fun(K, S) -> S#{K => Ref} end, State, Probes),
            {reply, {ok, {Keys, Ref}}, Reserved}
    end;
handle_call({report, {Keys, Ref}, Result}, _, State) ->
    case Ref of
        undefined -> ok;
        _ -> demonitor(Ref, [flush])
    end,
    Now = now_ms(),
    Next = lists:foldl(
        fun(K, S) ->
            S#{K => update(maps:get(K, S, []), Ref, Result, Now)}
        end,
        State,
        Keys
    ),
    {reply, ok, Next}.

%% @doc
%% 异步消息分发，三个子句分别处理：
%%   prune —— 每分钟清掉超过 60 秒没有更新的统计项；
%%   DOWN —— 持探针的进程消失，把对应维度标记为当前时刻以便重新试探；
%%   其它 —— 原样保留状态。
%% @end
handle_info(prune, State) ->
    Cutoff = now_ms() - 60000,
    Live = maps:filter(
        fun
            (_, []) -> false;
            (_, [{Last, _, _} | _]) -> Last > Cutoff;
            (_, _) -> true
        end,
        State
    ),
    erlang:send_after(60000, self(), prune),
    {noreply, Live};
handle_info({'DOWN', Ref, process, _, _}, State) ->
    {noreply,
        maps:map(
            fun
                (_, V) when V =:= Ref -> now_ms();
                (_, V) -> V
            end,
            State
        )};
handle_info(_, State) ->
    {noreply, State}.

%% @doc
%% 本模块不处理异步消息，原样保留状态。
%% @end
handle_cast(_, State) -> {noreply, State}.

%%====================================================================
%% 内部函数
%%====================================================================

%% @doc
%% 返回当前单调时钟毫秒数，用于所有时间比较。
%% @end
now_ms() -> erlang:monotonic_time(millisecond).

%% @doc
%% 判断所有维度是否都放行：渠道处于冷却期则直接拒绝，
%% 任一维度仍是未超时的时间戳（说明已有探针在途）也拒绝。
%% @end
allowed([{channel, Id, Version} | _] = Keys, State, Now) ->
    not gw_snapshot:cooling(Id, Version) andalso
        lists:all(
            fun(K) ->
                V = maps:get(K, State, []),
                is_list(V) orelse (is_integer(V) andalso V =< Now)
            end,
            Keys
        ).

% 已关闭世代的迟来结果不得释放别的请求的探针。
%% @doc
%% 按上报结果更新单个维度的状态，返回新的状态值。
%% 状态可能是：历史桶列表、表示探针在途的引用、或表示冷却截止时间的整数。
%% 九个字句分别处理：过期世代的结果、冷却中的重复上报、已有冷却时间、
%% 探针在途时的三种结果、无历史时的 neutral，以及把结果并入历史桶并判断是否触发熔断。
%% @end
update(V, Ref, _, _) when is_reference(V), V =/= Ref -> V;
update(V, _, {cooldown, Ms}, Now) when is_integer(V) -> max(V, Now + Ms);
update(V, _, _, _) when is_integer(V) -> V;
update(_, _, {cooldown, Ms}, Now) ->
    Now + Ms;
update(Ref, Ref, failure, Now) ->
    Now + 30000;
update(Ref, Ref, neutral, Now) ->
    Now;
update(Ref, Ref, success, _) ->
    [];
update(History, _, neutral, _) ->
    History;
update(History, _, Result, Now) ->
    % 每个渠道与模型每秒最多保留一个统计桶。
    Second = Now - ((Now rem 1000 + 1000) rem 1000),
    Failed =
        case Result of
            failure -> 1;
            success -> 0
        end,
    Recent =
        case History of
            [{Second, N, F} | Rest] ->
                [{Second, N + 1, F + Failed} | Rest];
            _ ->
                [
                    {Second, 1, Failed}
                    | lists:takewhile(fun({T, _, _}) -> T > Second - 60000 end, History)
                ]
        end,
    {Count, Failures} = lists:foldl(
        fun({_, Total, Errors}, {C, E}) ->
            {C + Total, E + Errors}
        end,
        {0, 0},
        Recent
    ),
    case Count >= 10 andalso 2 * Failures >= Count of
        true -> Now + 30000;
        false -> Recent
    end.
