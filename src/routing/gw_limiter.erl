%%%-------------------------------------------------------------------
%%% @author wangcw
%%% @copyright (C) 2024, REDGREAT
%%% @doc
%%%
%%% 限流：按密钥分片统计 RPM、TPM 与并发数，支持按估算值预占和按实际值结算。
%%%
%%% @end
%%% Created : 2026-12-27 15:28:21
%%%-------------------------------------------------------------------
-module(gw_limiter).
-author("wangcw").

%%%===================================================================
%%% 行为
%%%===================================================================
-behaviour(gen_server).

%%%===================================================================
%%% 导出
%%%===================================================================
-export([children/0, start_link/1, acquire/3, resize/3, release/2, tokens/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

%%%===================================================================
%%% 宏定义
%%%===================================================================
-define(SHARDS, {gw_limit_0, gw_limit_1, gw_limit_2, gw_limit_3}).

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% 返回四个限流分片的子进程规范，供顶层监督者一次性拉起。
%% @end
children() ->
    [#{id => Name, start => {?MODULE, start_link, [Name]}} || Name <- tuple_to_list(?SHARDS)].

%% @doc
%% 启动一个限流分片进程，并以传入的名字注册。
%% @end
start_link(Name) -> gen_server:start_link({local, Name}, ?MODULE, [], []).

%% @doc
%% 申请一次配额。按 Key 的哈希选分片，返回 {ok, 票据} 或 rpm、tpm、concurrency 等拒绝原因。
%% Limits 是 {RPM, TPM, 最大并发}，Estimate 是本次预计消耗的令牌数。
%% @end
acquire(Key, Limits, Estimate) ->
    Shard = element(1 + erlang:phash2(Key, tuple_size(?SHARDS)), ?SHARDS),
    gen_server:call(Shard, {acquire, Key, Limits, Estimate}).

%% @doc
%% 按实际令牌数调整已预占的额度，返回 ok 或 expired（票据已失效）。
%% @end
resize({Shard, Ref}, TPM, Estimate) ->
    gen_server:call(Shard, {resize, Ref, TPM, Estimate}).

%% @doc
%% 释放票据并按实际用量结算，返回 ok。Actual 为 cancel、unknown 或具体令牌数。
%% @end
release({Shard, Ref}, Actual) -> gen_server:call(Shard, {release, Ref, Actual}).

%% @doc
%% 从用量映射里取出本次消耗的令牌数，字段缺失时返回 unknown。
%% @end
tokens(#{<<"prompt_tokens">> := Input, <<"completion_tokens">> := Output}) -> Input + Output;
tokens(#{<<"total_tokens">> := Total}) -> Total;
tokens(_) -> unknown.

%%====================================================================
%% gen_server 回调
%%====================================================================

%% @doc
%% 建一张私有 ETS 表存放计数，并排定 60 秒后的第一次清理。
%% @end
init([]) ->
    erlang:send_after(60000, self(), prune),
    {ok, ets:new(?MODULE, [private])}.

%% @doc
%% 同步调用分发，三个子句分别处理：
%%   acquire —— 校验 RPM、TPM 与并发后预占额度并监视持有者；
%%   resize —— 调整在途请求的令牌预占，超限时回 tpm；
%%   release —— 结算并释放票据。
%% @end
handle_call({acquire, Key, {RPM, TPM, Max}, Estimate}, {Owner, _}, Tab) ->
    Now = erlang:monotonic_time(millisecond),
    {Starts, Usage, Leases} = current(Tab, Key, Now),
    Used = lists:sum([N || {_, N} <- Usage]) + lists:sum(maps:values(Leases)),
    case check(RPM, TPM, Max, length(Starts), Used + Estimate, map_size(Leases)) of
        ok ->
            Ref = monitor(process, Owner),
            ets:insert(Tab, [
                {Key, [{Now, Ref} | Starts], Usage, Leases#{Ref => Estimate}}, {Ref, Key}
            ]),
            {reply, {ok, {self(), Ref}}, Tab};
        Error ->
            {reply, Error, Tab}
    end;
handle_call({resize, Ref, TPM, Estimate}, _, Tab) ->
    case ets:lookup(Tab, Ref) of
        [] ->
            {reply, expired, Tab};
        [{Ref, Key}] ->
            {Starts, Usage, Leases} = current(Tab, Key, erlang:monotonic_time(millisecond)),
            Updated = Leases#{Ref := Estimate},
            Total = lists:sum([N || {_, N} <- Usage]) + lists:sum(maps:values(Updated)),
            case check(0, TPM, 0, 0, Total, 0) of
                ok ->
                    ets:insert(Tab, {Key, Starts, Usage, Updated}),
                    {reply, ok, Tab};
                Error ->
                    {reply, Error, Tab}
            end
    end;
handle_call({release, Ref, Actual}, _, Tab) ->
    finish(Tab, Ref, Actual),
    {reply, ok, Tab}.

%%====================================================================
%% 内部函数
%%====================================================================

%% @doc
%% 依次检查请求数、令牌数与并发数，超限返回对应原因，全部通过返回 ok。
%% 传入 0 表示该项不限制。
%% @end
check(RPM, _, _, Count, _, _) when RPM > 0, Count >= RPM -> rpm;
check(_, TPM, _, _, Total, _) when TPM > 0, Total > TPM -> tpm;
check(_, _, Max, _, _, Active) when Max > 0, Active >= Max -> concurrency;
check(_, _, _, _, _, _) -> ok.

%% @doc
%% 取出该 Key 最近 60 秒内的请求起点、已结算用量与在途预占。
%% 请求起点与已结算用量各自独立过期，长流式请求的在途预占不会因此被提前释放。
%% @end
current(Tab, Key, Now) ->
    case ets:lookup(Tab, Key) of
        [] ->
            {[], [], #{}};
        [{_, Starts, Usage, Leases}] ->
            Recent = fun({Time, _}) -> Time > Now - 60000 end,
            {lists:takewhile(Recent, Starts), lists:takewhile(Recent, Usage), Leases}
    end.

%% @doc
%% 结算并释放票据：撤销监视，把实际用量记入已结算窗口，cancel 则连请求起点一起撤销。
%% @end
finish(Tab, Ref, Actual) ->
    case ets:take(Tab, Ref) of
        [] ->
            ok;
        [{Ref, Key}] ->
            demonitor(Ref, [flush]),
            Now = erlang:monotonic_time(millisecond),
            {Starts, Usage, Leases} = current(Tab, Key, Now),
            {Estimate, Remaining} = maps:take(Ref, Leases),
            {NewStarts, NewUsage} =
                case Actual of
                    cancel -> {lists:keydelete(Ref, 2, Starts), Usage};
                    unknown -> {Starts, [{Now, Estimate} | Usage]};
                    N -> {Starts, [{Now, N} | Usage]}
                end,
            ets:insert(Tab, {Key, NewStarts, NewUsage, Remaining})
    end.

%%====================================================================
%% gen_server 回调
%%====================================================================

%% @doc
%% 异步消息分发，两个子句分别处理：
%%   DOWN —— 持有者进程消失，按 unknown 结算并把用量补记为预估值；
%%   prune —— 每分钟清掉既无请求起点也无在途预占的空条目。
%% @end
handle_info({'DOWN', Ref, process, _, _}, Tab) ->
    finish(Tab, Ref, unknown),
    {noreply, Tab};
handle_info(prune, Tab) ->
    Now = erlang:monotonic_time(millisecond),
    lists:foreach(
        fun({Key, _, _, _}) ->
            case current(Tab, Key, Now) of
                {[], [], Leases} when map_size(Leases) =:= 0 -> ets:delete(Tab, Key);
                _ -> ok
            end
        end,
        ets:match_object(Tab, {'_', '_', '_', '_'})
    ),
    erlang:send_after(60000, self(), prune),
    {noreply, Tab}.

%% @doc
%% 本模块不处理异步消息，原样保留状态。
%% @end
handle_cast(_, Tab) -> {noreply, Tab}.
