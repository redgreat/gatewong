-module(gw_db).
-behaviour(gen_server).
-export([start_link/1, snapshot/0, query/2, transaction/1, connect/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

start_link(_Args) ->
    gen_server:start_link(?MODULE, [], []).

snapshot() ->
    case run({simple, "SELECT version, config,
          (SELECT coalesce(json_object_agg(id,config_version),'{}'::json) FROM gatewong.channels
           WHERE status='active' AND probe_until>now()) FROM gatewong.snapshot WHERE singleton"}) of
        {ok, _, [{Version, Config, Cooling}]} ->
            {ok, binary_to_integer(Version), json:decode(Config), json:decode(Cooling)};
        _ -> unavailable
    end.

query(Sql, Params) ->
    run({extended, Sql, Params}).

transaction(Fun) ->
    run({transaction, Fun}).

run(Query) ->
    try poolboy:checkout(gw_db_pool, false, 1000) of
        full -> unavailable;
        Worker ->
            try gen_server:call(Worker, Query, 3000) of
                Result ->
                    poolboy:checkin(gw_db_pool, Worker),
                    Result
            catch
                exit:_ ->
                    exit(Worker, kill),
                    unavailable
            end
    catch
        exit:_ -> unavailable
    end.

init([]) ->
    process_flag(trap_exit, true),
    {ok, undefined}.

handle_call(Query, _From, Connection) ->
    case ensure_connection(Connection) of
        {ok, Conn} -> {reply, execute(Query, Conn), Conn};
        unavailable -> {reply, unavailable, undefined}
    end.

execute({simple, Sql}, Conn) ->
    epgsql:squery(Conn, Sql);
execute({extended, Sql, Params}, Conn) ->
    epgsql:equery(Conn, Sql, Params);
execute({transaction, Fun}, Conn) ->
    epgsql:with_transaction(Conn, Fun, [{reraise, false}, {ensure_committed, true}]).

handle_cast(_Message, State) ->
    {noreply, State}.

handle_info({'EXIT', Connection, _Reason}, Connection) ->
    {noreply, undefined};
handle_info(_Message, State) ->
    {noreply, State}.

ensure_connection(Connection) when is_pid(Connection) ->
    {ok, Connection};
ensure_connection(undefined) ->
    connect([]).

connect(ExtraOptions) ->
    case connection_options() of
        {ok, Host, Options} ->
            {ok, Conn} = epgsql_sock:start_link(),
            case epgsql:connect(Conn, Host, os:getenv("PGUSER", "gatewong"),
                    os:getenv("PGPASSWORD", ""), Options ++ ExtraOptions) of
                {ok, Conn} -> {ok, Conn};
                {error, _} ->
                    epgsql:close(Conn),
                    unavailable
            end;
        unavailable -> unavailable
    end.

connection_options() ->
    case {os:getenv("PGHOST"), string:to_integer(os:getenv("PGPORT", "5432")), tls_options(os:getenv("PGHOST"))} of
        {Host, {Port, ""}, {ok, TLS}} when is_list(Host), Port > 0, Port =< 65535 ->
            {Address, ConnectPort} = address(Host, Port),
            {ok, Address, [{port, ConnectPort}, {database, os:getenv("PGDATABASE", "gatewong")},
                            {timeout, 1500}, {codecs, []} | TLS]};
        _ -> unavailable
    end.

address([$/ | _] = Directory, Port) ->
    Socket = filename:join(Directory, ".s.PGSQL." ++ integer_to_list(Port)),
    {{local, Socket}, 0};
address(Host, Port) ->
    {Host, Port}.

tls_options(Host) ->
    case {os:getenv("PGSSLMODE", "verify-full"), os:getenv("PGSSLROOTCERT")} of
        {"verify-full", CA} when is_list(Host), Host =/= "", is_list(CA), CA =/= "" ->
            {ok, [{ssl, required}, {ssl_opts, [{verify, verify_peer},
                {server_name_indication, Host}, {cacertfile, CA}]}]};
        {"disable", _} ->
            {ok, [{ssl, false}]};
        _ -> unavailable
    end.
