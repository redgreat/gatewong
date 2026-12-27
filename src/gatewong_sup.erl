-module(gatewong_sup).
-behaviour(supervisor).
-export([start_link/0, init/1]).

start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

init([]) ->
    Pool = poolboy:child_spec(gw_db_pool, [
        {name, {local, gw_db_pool}},
        {worker_module, gw_db},
        {size, 4},
        {max_overflow, 0}
    ]),
    Snapshot = #{id => gw_snapshot, start => {gw_snapshot, start_link, []}},
    Listener = #{id => gw_snapshot_listener, start => {gw_snapshot_listener, start_link, []}},
    Breaker = #{id => gw_breaker, start => {gw_breaker, start_link, []}},
    Jobs = #{id => gw_jobs, start => {gw_jobs, start_link, []}},
    {ok, {#{strategy => one_for_one}, [Pool, Snapshot, Listener] ++ gw_limiter:children() ++ [Breaker, Jobs, gw_http:child_spec()]}}.
