#!/usr/bin/env escript
-mode(compile).
main([]) ->
    io:setopts([binary,{encoding,latin1}]),
    loop().

loop() ->
    case io:get_line("") of
        eof -> ok;
        {error,_} -> ok;
        Line ->
            Reply = try dispatch(json:decode(Line))
                    catch _:_ -> error_reply(null,-32700,<<"Invalid request">>) end,
            case Reply of
                skip -> ok;
                _ -> io:put_chars([json:encode(Reply),10])
            end,
            loop()
    end.

error_reply(Id,Code,Message) ->
    #{jsonrpc => <<"2.0">>, id => Id, error => #{code => Code,message => Message}}.

dispatch(#{<<"id">> := Id, <<"method">> := Method} = Msg) ->
    case handle(Method,maps:get(<<"params">>,Msg,#{})) of
        unknown -> error_reply(Id,-32601,<<"Unknown method">>);
        invalid -> error_reply(Id,-32602,<<"Expected eadm_schema with no arguments">>);
        Result -> #{jsonrpc => <<"2.0">>,id => Id,result => Result}
    end;
dispatch(_) -> skip.

handle(<<"initialize">>,Params) ->
    Version = maps:get(<<"protocolVersion">>,Params,<<>>),
    Supported = [<<"2025-11-25">>,<<"2025-06-18">>,<<"2025-03-26">>,<<"2024-11-05">>],
    #{protocolVersion => case lists:member(Version,Supported) of true -> Version; false -> hd(Supported) end,
      capabilities => #{tools => #{}},
      serverInfo => #{name => <<"gatewong-eadm">>,version => <<"0.1.0">>}};
handle(<<"ping">>,_) -> #{};
handle(<<"tools/list">>,_) ->
    #{tools => [#{name => <<"eadm_schema">>,
      description => <<"Inspect eadm identity columns and SELECT privileges only. No user data.">>,
      inputSchema => #{type => <<"object">>,properties => #{},additionalProperties => false}}]};
handle(<<"tools/call">>,#{<<"name">> := <<"eadm_schema">>} = P) ->
    case maps:get(<<"arguments">>,P,#{}) of
        A when map_size(A) =:= 0 ->
            {Failed,Text} = try inspect_db() catch _:_ -> {true,<<"Cannot start psql">>} end,
            #{isError => Failed,content => [#{type => <<"text">>,text => Text}]};
        _ -> invalid
    end;
handle(<<"tools/call">>,_) -> invalid;
handle(_,_) -> unknown.

inspect_db() ->
    Sql = "SELECT table_schema,table_name,column_name,data_type,"
          "pg_catalog.has_column_privilege(format('%I.%I',table_schema,table_name),column_name,'SELECT') "
          "FROM information_schema.columns WHERE table_name IN "
          "('eadm_user','eadm_userrole','eadm_role','vi_userpermission') "
          "ORDER BY table_schema,table_name,ordinal_position LIMIT 200",
    Port = open_port({spawn_executable,os:find_executable("psql")},
        [binary,exit_status,stderr_to_stdout,
         {env,[{"PGCONNECT_TIMEOUT","4"},{"PGOPTIONS","-c default_transaction_read_only=on -c statement_timeout=4000 -c search_path=pg_catalog"}]},
         {args,["-XwAt","-v","ON_ERROR_STOP=1","-c",Sql]}]),
    collect(Port,<<>>).

collect(Port,Acc) ->
    receive
        {Port,{data,B}} when byte_size(Acc)+byte_size(B) =< 65536 ->
            collect(Port,<<Acc/binary,B/binary>>);
        {Port,{data,_}} -> port_close(Port), {true,<<"Output too large">>};
        {Port,{exit_status,0}} when Acc =:= <<>> -> {true,<<"No visible eadm columns">>};
        {Port,{exit_status,0}} -> {false,Acc};
        {Port,{exit_status,_}} -> {true,<<"Check PG connection, TLS, pgpass and metadata privileges">>}
    after 10000 -> port_close(Port), {true,<<"Timeout">>}
    end.
