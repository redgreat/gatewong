-module(gw_pipeline).
-export([init/2]).

init(Req, State) ->
    Id = binary:encode_hex(crypto:strong_rand_bytes(16), lowercase),
    Req1 = cowboy_req:set_resp_header(<<"x-request-id">>, Id, Req),
    Response = case cowboy_req:method(Req) of
        <<"POST">> -> authenticate(Req1, Id);
        _ -> failure(405, method_not_allowed, cowboy_req:set_resp_header(<<"allow">>, <<"POST">>, Req1))
    end,
    {ok, Response, State}.

authenticate(Req, Id) ->
    case gw_key_auth:lookup_request(Req) of
        {ok, _, [_|_] = Grants} -> read(Req, Id, Grants);
        {ok, _, []} -> unauthorized(Req);
        invalid -> unauthorized(Req);
        _ -> failure(503, unavailable, Req)
    end.

unauthorized(Req) ->
    failure(401, invalid_api_key, cowboy_req:set_resp_header(<<"www-authenticate">>, <<"Bearer">>, Req)).

read(Req, Id, Grants) ->
    Type = try cowboy_req:parse_header(<<"content-type">>, Req) catch exit:_ -> undefined end,
    case Type of
        {<<"application">>, <<"json">>, _} ->
            case cowboy_req:read_body(Req, #{length => 1048576, period => 10000}) of
                {ok, Body, Req1} when byte_size(Body) =< 1048576 ->
                    case decode(Body) of
                        {ok, Payload} -> route(Req1, Id, Grants, Payload);
                        invalid -> failure(400, invalid_request, Req1)
                    end;
                {_, _, Req1} -> failure(413, body_too_large, Req1)
            end;
        _ -> failure(415, unsupported_media_type, Req)
    end.

decode(Body) ->
    try
        #{<<"model">> := Name, <<"messages">> := [_|_] = Messages} = P = json:decode(Body),
        true = is_binary(Name) andalso byte_size(Name) > 0,
        true = is_boolean(maps:get(<<"stream">>, P, false)),
        case maps:values(maps:with([<<"max_tokens">>, <<"max_completion_tokens">>], P)) of
            [] -> ok;
            [N] when is_integer(N), N > 0, N =< 1000000000 -> ok
        end,
        true = lists:all(fun message/1, Messages),
        Fields = [<<"model">>, <<"messages">>, <<"stream">>, <<"temperature">>, <<"top_p">>,
                  <<"max_tokens">>, <<"max_completion_tokens">>, <<"stop">>, <<"seed">>,
                  <<"frequency_penalty">>, <<"presence_penalty">>, <<"stream_options">>],
        0 = map_size(maps:without(Fields, P)),
        {ok, stream_usage(P)}
    catch error:_ -> invalid end.

stream_usage(#{<<"stream">> := true} = Payload) ->
    Options = maps:get(<<"stream_options">>, Payload, #{}),
    true = is_map(Options),
    Payload#{<<"stream_options">> => maps:merge(#{<<"include_usage">> => true}, Options)};
stream_usage(Payload) -> Payload.

message(#{<<"role">> := Role, <<"content">> := Content} = M) ->
    is_binary(Content) andalso lists:member(Role, [<<"system">>, <<"developer">>, <<"assistant">>, <<"user">>])
        andalso map_size(maps:without([<<"role">>, <<"content">>, <<"name">>], M)) =:= 0;
message(_) -> false.

route(Req, Id, Grants, #{<<"model">> := Name} = Payload) ->
    case lists:keyfind(Name, 1, Grants) of
        false -> failure(403, model_not_allowed, Req);
        {_, _, Key, Owner, Alias, Revision} ->
            case gw_snapshot:current() of
                {ok, _, #{<<"aliases">> := #{Name := #{<<"id">> := Alias, <<"revision">> := Revision,
                                                    <<"candidates">> := Candidates}}}} ->
                    Stream = maps:get(<<"stream">>, Payload, false),
                    case [C || C <- Candidates, supports(C, Stream)] of
                        [] -> failure(400, unsupported_capability, Req);
                        Eligible ->
                            case acquire(gw_selector:order(Eligible)) of
                                none -> failure(503, circuits_open, Req);
                                {Candidate, Ticket, Rest} ->
                                    Call = #{id => Id, name => Name, seq => 1, ticket => Ticket,
                                             start => erlang:monotonic_time(millisecond)},
                                    limit(Req, Call, [Id, Key, Owner, Alias, Revision], Candidate, Rest, Payload)
                            end
                    end;
                _ -> failure(503, unavailable, Req)
            end
    end.

supports(#{<<"capabilities">> := Caps}, Stream) ->
    maps:get(<<"chat">>, Caps, true) =:= true andalso
        (not Stream orelse maps:get(<<"stream">>, Caps, true) =:= true).

acquire([]) -> none;
acquire([Candidate | Rest]) ->
    case gw_breaker:acquire(Candidate) of
        blocked -> acquire(Rest);
        {ok, Ticket} -> {Candidate, Ticket, Rest}
    end.

limit(Req, Call, [_, Key | _] = Params, Candidate, Rest, Payload) ->
    Bounds = gw_budget:bounds(Candidate, Payload),
    Estimate = estimate(Bounds),
    case gw_db:query("SELECT rpm,tpm,concurrency FROM gatewong.key_limits WHERE key_id=$1", [Key]) of
        {ok, _, Rows} ->
            Limits = case Rows of [] -> {0,0,0}; [L] -> L end,
            case gw_limiter:acquire(Key, Limits, Estimate) of
                {ok, Lease} ->
                    Tracked = Call#{lease => Lease, bounds => Bounds, tpm => element(2, Limits)},
                    admit(Req, Tracked, Params, Candidate, Rest, Payload);
                Reason ->
                    gw_breaker:report(maps:get(ticket, Call), neutral),
                    failure(429, Reason, Req)
            end;
        _ ->
            gw_breaker:report(maps:get(ticket, Call), neutral),
            failure(503, unavailable, Req)
    end.

estimate({I, O}) ->
    max(1, lists:sum([N || N <- [I,O], is_integer(N)])).

admit(Req, Call, Params, Candidate, Rest, Payload) ->
    #{<<"channel_model_id">> := ModelId, <<"channel_id">> := Channel,
      <<"config_version">> := Version} = Candidate,
    Sql = "WITH target AS (
        SELECT c.* FROM gatewong.channels c WHERE c.id=$7 AND c.config_version=$8
        AND c.status='active' AND c.verified_version=c.config_version
        AND EXISTS (SELECT 1 FROM gatewong.live_candidates l WHERE l.alias_id=$4
          AND l.current_revision=$5 AND l.candidate->>'channel_model_id'=$6 AND l.available)
        AND EXISTS (SELECT 1 FROM gatewong.key_aliases WHERE key_id=$2 AND alias_id=$4)
    ), req AS (
        INSERT INTO gatewong.requests(id,key_id,owner_id,alias_id,revision,frozen_prices)
        SELECT $1,$2,$3,$4,$5,(
            SELECT jsonb_object_agg(m.id,jsonb_build_object('mode',l.candidate->>'billing_mode',
                   'price',gatewong.price_at(m.price_policy_id,now())))
            FROM gatewong.live_candidates l JOIN gatewong.channel_models m
              ON m.id=l.candidate->>'channel_model_id'
            WHERE l.alias_id=$4 AND l.current_revision=$5 AND l.available)
        FROM target RETURNING id
    ), attempt AS (
        INSERT INTO gatewong.attempts(request_id,seq,channel_model_id,config_version,
                                      billing_mode,purchase_price,reference_price)
        SELECT req.id,1,$6,$8,t.billing_mode,gatewong.price_at(m.price_policy_id,now()),
               gatewong.price_at(a.price_policy_id,now())
        FROM req CROSS JOIN target t JOIN gatewong.channel_models m ON m.channel_id=t.id
        JOIN gatewong.aliases a ON a.id=$4 WHERE m.id=$6
    ) SELECT base_url,secret_ciphertext,secret_nonce,secret_key_version FROM target",
    Admission = gw_db:transaction(fun(Conn) ->
        {ok, _, [Row]} = epgsql:equery(Conn, Sql, Params ++ [ModelId, Channel, Version]),
        gw_budget:reserve(Conn, maps:get(id, Call), 1, maps:get(bounds, Call)),
        {ok, Row}
    end),
    case Admission of
        {ok, Target} ->
            Owner = self(),
            Guard = spawn(fun() -> watch(monitor(process, Owner), Call, undefined) end),
            attempt(Req, Call#{guard => Guard}, Candidate, Rest, Target, Payload);
        Error ->
            gw_limiter:release(maps:get(lease, Call), cancel),
            gw_breaker:report(maps:get(ticket, Call), neutral),
            admission_error(Error, Req)
    end.

admission_error(tpm, Req) -> failure(429, tpm, Req);
admission_error({rollback, budget_exhausted}, Req) -> failure(429, budget_exhausted, Req);
admission_error({rollback, budget_unbounded}, Req) -> failure(400, budget_unbounded, Req);
admission_error({rollback, budget_unpriced}, Req) -> failure(503, budget_unpriced, Req);
admission_error(_, Req) -> failure(503, unavailable, Req).

attempt(Req, Call, Candidate, Rest, {Url, Cipher, Nonce, KeyVersion}, Payload) ->
    Channel = maps:get(<<"channel_id">>, Candidate),
    Model = maps:get(<<"upstream_model">>, Candidate),
    Provider = gw_provider:module(maps:get(<<"protocol">>, Candidate, <<"openai_compatible">>)),
    Tracked = Call#{provider => Provider, model => Model},
    Deadline = maps:get(start, Tracked) + 120000,
    Result = case gw_upstream:decrypt(Channel, Cipher, Nonce, KeyVersion) of
        {ok, Secret} ->
            forward(Req, Tracked, Url, Secret, Payload, Deadline);
        _ -> {error, credentials}
    end,
    case Result of
        {error, unsupported_parameter, _} ->
            abandon(Req, Tracked#{reason => <<"unsupported_parameter">>});
        {error, 429, RetryAfter, Usage} ->
            Updated = Tracked#{reason => <<"http_429">>, usage => gw_usage:observe(#{<<"usage">> => Usage}, #{})},
            retry(Req, Updated, Rest, Payload, 429, cooldown(RetryAfter), Deadline);
        {error, connection_failed} ->
            retry(Req, Tracked#{reason => <<"connection_failed">>}, Rest, Payload, 502, failure, Deadline);
        {error, Code, _, Usage} ->
            Outcome = case Code of
                401 -> credentials;
                403 -> credentials;
                N when N < 500 -> neutral;
                _ -> failure
            end,
            Updated = Tracked#{reason => <<"http_", (integer_to_binary(Code))/binary>>,
                            usage => gw_usage:observe(#{<<"usage">> => Usage}, #{})},
            reject(Req, Updated, case Code of 400 -> 400; _ -> 502 end, Outcome);
        {error, credentials} -> reject(Req, Tracked#{reason => <<"credentials">>}, 503, credentials);
        Response -> Response
    end.

forward(Req, Call, Url, Secret, Payload, Deadline) ->
    Provider = maps:get(provider, Call),
    case Provider:encode(Payload, maps:get(model, Call), Secret) of
        {ok, Resource, Body, Auth} ->
            case gw_upstream:open(Url) of
                {ok, Conn, Host, Base} ->
                    maps:get(guard, Call) ! {connection, Conn},
                    try
                        Path = gw_upstream:endpoint(Base, Provider:version(), Resource),
                        case gw_model_client:chat(Conn, Host, Path, Auth, Body,
                                                  maps:get(<<"stream">>, Payload, false), Deadline) of
                            {error, connection_failed} = Error -> Error;
                            {error, _, _, _} = Error -> Error;
                            Result -> respond(Result, Call, Req)
                        end
                    after gun:close(Conn) end;
                _ -> {error, connection_failed}
            end;
        {error, {unsupported_parameter, _} = Reason} -> {error, unsupported_parameter, Reason};
        {error, _} -> {error, invalid_response}
    end.

cooldown(undefined) -> failure;
cooldown(Value) ->
    try
        Ms = case string:to_integer(Value) of
            {Seconds, <<>>} when Seconds >= 0 -> Seconds * 1000;
            _ ->
                Date = cow_date:parse_date(Value),
                (calendar:datetime_to_gregorian_seconds(Date) -
                 calendar:datetime_to_gregorian_seconds(calendar:universal_time())) * 1000
        end,
        case Ms > 0 of true -> {cooldown, Ms}; false -> failure end
    catch error:_ -> failure end.

retry(Req, Call, Rest, Payload, Status, Outcome, Deadline) ->
    gw_breaker:report(maps:get(ticket, Call), Outcome),
    maps:get(guard, Call) ! {progress, Call},
    case Rest =/= [] andalso erlang:monotonic_time(millisecond) < Deadline andalso acquire(Rest) of
        {Candidate, Ticket, _} ->
            Prev = gw_limiter:tokens(maps:get(usage, Call, #{})),
            Next = (maps:without([reason, usage, first], Call))#{seq => 2, ticket => Ticket,
                previous_tokens => Prev, bounds => gw_budget:bounds(Candidate, Payload)},
            Guard = maps:get(guard, Call),
            Monitor = monitor(process, Guard),
            Guard ! {switch, self(), Monitor, Candidate, Next},
            receive
                {Monitor, {ok, Target}} ->
                    demonitor(Monitor, [flush]),
                    attempt(Req, Next, Candidate, [], Target, Payload);
                {'DOWN', Monitor, process, Guard, _} ->
                    gw_breaker:report(Ticket, neutral),
                    failed(503, maps:remove(ticket, Call), Req);
                {Monitor, {error, Error}} ->
                    demonitor(Monitor, [flush]),
                    gw_breaker:report(Ticket, neutral),
                    finish(maps:remove(ticket, Call), failed),
                    admission_error(Error, Req)
            end;
        _ -> failed(Status, maps:remove(ticket, Call), Req)
    end.

reject(Req, Call, Status, credentials) ->
    logger:warning("Upstream credentials rejected for request ~s", [maps:get(id, Call)]),
    reject(Req, Call, Status, {cooldown, 30000});
reject(Req, Call, Status, Outcome) ->
    gw_breaker:report(maps:get(ticket, Call), Outcome),
    failed(Status, maps:remove(ticket, Call), Req).

respond({ok, Body, Headers}, #{provider := Provider} = Call, Req) ->
    Tracked = Call#{upstream_request_id => proplists:get_value(Provider:request_id_header(), Headers)},
    case Provider:decode(Body, maps:get(model, Tracked)) of
        {ok, #{<<"choices">> := Choices} = Chat} when is_list(Choices) ->
            case finish(observe(Chat, Tracked), completed) of
                ok -> reply(200, Chat#{<<"model">> => maps:get(name, Tracked)}, Req);
                error -> failure(503, unavailable, Req)
            end;
        _ -> failed(502, Tracked#{reason => <<"invalid_response">>}, Req)
    end;
respond({stream, State, Headers}, #{provider := Provider} = Call, Req) ->
    H = #{<<"content-type">> => <<"text/event-stream">>, <<"cache-control">> => <<"no-store">>,
          <<"x-accel-buffering">> => <<"no">>},
    StreamReq = cowboy_req:stream_reply(200, H, Req),
    stream(State, Call#{upstream_request_id => proplists:get_value(Provider:request_id_header(), Headers)}, StreamReq);
respond({error, timeout}, Call, Req) -> failed(504, Call#{reason => <<"timeout">>}, Req);
respond(_, Call, Req) -> failed(502, Call#{reason => <<"invalid_response">>}, Req).

stream(State, Call, Req) ->
    case gw_model_client:next(State) of
        {ok, Events, Next} -> emit(Events, Next, Call, Req);
        _ -> interrupted(Call, Req)
    end.

%% Vendor events are translated to Chat Completions before the shared stream
%% logic runs, so usage accounting and the [DONE] terminator stay identical.
emit(Events, Next, Call, Req) ->
    case translate(Events, Call) of
        {ok, Translated} -> emit_chat(Translated, Next, Call, Req);
        error -> interrupted(Call, Req)
    end.

translate(Events, Call) -> translate(Events, Call, []).

translate([], _, Acc) -> {ok, Acc};
translate([done | _], _, Acc) -> {ok, Acc ++ [done]};
translate([Event | Rest], #{provider := Provider, model := Model} = Call, Acc) ->
    case Provider:event(Event, Model) of
        skip -> translate(Rest, Call, Acc);
        {ok, Chats} -> translate(Rest, Call, Acc ++ Chats);
        {stop, Chats} -> {ok, Acc ++ Chats ++ [done]}
    end.

emit_chat([], Next, Call, Req) -> stream(Next, Call, Req);
emit_chat([done | _], _, Call, Req) ->
    case finish(Call, completed) of
        ok -> cowboy_req:stream_body(<<"data: [DONE]\n\n">>, fin, Req);
        error -> stream_error(Req)
    end,
    Req;
emit_chat([Event | Rest], Next, Call, Req) when is_map(Event), not is_map_key(<<"choices">>, Event),
        not is_map_key(<<"error">>, Event),
        (is_map_key(<<"usage">>, Event) orelse is_map_key(<<"usage_delta">>, Event)) ->
    emit_chat([Event#{<<"choices">> => []} | Rest], Next, Call, Req);
emit_chat([#{<<"choices">> := Choices} = Event | Rest], Next, Call, Req) when is_list(Choices) ->
    Data = json:encode(Event#{<<"model">> => maps:get(name, Call)}),
    Updated = observe(Event, Call),
    case Updated =/= Call of
        true -> maps:get(guard, Call) ! {progress, Updated};
        false -> ok
    end,
    try cowboy_req:stream_body([<<"data: ">>, Data, <<"\n\n">>], nofin, Req) of
        ok -> emit_chat(Rest, Next, Updated, Req)
    catch exit:_ -> finish(Updated, interrupted), Req end;
emit_chat(_, _, Call, Req) -> interrupted(Call, Req).

interrupted(Call, Req) ->
    finish(Call#{reason => <<"stream_interrupted">>}, interrupted),
    stream_error(Req),
    Req.

stream_error(Req) ->
    cowboy_req:stream_body(<<"data: {\"error\":{\"code\":\"stream_interrupted\"}}\n\n">>, fin, Req).

observe(Body, Call) ->
    Counts = gw_usage:observe(Body, maps:get(usage, Call, #{})),
    Updated = Call#{usage => Counts},
    case {maps:is_key(first, Call), maps:get(<<"choices">>, Body)} of
        {false, [#{<<"delta">> := #{<<"content">> := Text}} | _]} when is_binary(Text), Text =/= <<>> ->
            Updated#{first => erlang:monotonic_time(millisecond) - maps:get(start, Call)};
        _ -> Updated
    end.

%% Cowboy can terminate a request while it is waiting on Gun.
watch(Monitor, Call, Conn) ->
    receive
        % Keep the monitor alive across commit even if the HTTP owner disappears.
        {switch, Owner, Ref, Candidate, Next} ->
            case switch(Call, Next, Candidate) of
                {ok, Target} ->
                    Owner ! {Ref, {ok, Target}},
                    watch(Monitor, Next, undefined);
                Error ->
                    Owner ! {Ref, {error, Error}},
                    watch(Monitor, Call, undefined)
            end;
        {connection, Pid} -> watch(Monitor, Call, Pid);
        {progress, Updated} -> watch(Monitor, Updated, Conn);
        finished -> ok;
        {'DOWN', Monitor, process, _, _} ->
            case Conn of undefined -> ok; _ -> catch gun:close(Conn) end,
            persist(Call, interrupted)
    end.

switch(Call, Next, Candidate) ->
    Previous = maps:get(previous_tokens, Next),
    Used = case Previous of unknown -> 0; _ -> Previous end,
    Bounds = maps:get(bounds, Next),
    case gw_limiter:resize(maps:get(lease, Call), maps:get(tpm, Call), Used + estimate(Bounds)) of
        ok -> gw_ledger:switch(Call#{bounds => Bounds}, Candidate);
        Error -> Error
    end.

finish(Call, Status) ->
    case maps:find(ticket, Call) of
        {ok, Ticket} ->
            Outcome = case Status of completed -> success; _ -> failure end,
            gw_breaker:report(Ticket, Outcome);
        error -> ok
    end,
    Result = persist(Call, Status),
    maps:get(guard, Call) ! finished,
    Result.

persist(Call, Status) ->
    Result = settle_retry(Call, Status, [100,300,900]),
    Previous = maps:get(previous_tokens, Call, 0),
    Actual = case gw_limiter:tokens(maps:get(usage, Call, #{})) of
        unknown -> unknown;
        N when is_integer(Previous) -> N + Previous;
        N -> N
    end,
    gw_limiter:release(maps:get(lease, Call), Actual),
    Result.

%% Retry only the idempotent database write. Never retry the upstream response.
settle_retry(Call, Status, Delays) ->
    case {gw_ledger:settle(Call,Status),Delays} of
        {error,[Wait|Rest]} -> timer:sleep(Wait), settle_retry(Call,Status,Rest);
        {Result,_} -> Result
    end.

failed(Status, Call, Req) ->
    finish(Call, failed),
    failure(Status, upstream_error, Req).

%% The caller asked for a parameter the upstream protocol cannot express. That is
%% not the channel's fault, so it must not feed the breaker.
abandon(Req, Call) ->
    case maps:find(ticket, Call) of
        {ok, Ticket} -> gw_breaker:report(Ticket, neutral);
        error -> ok
    end,
    persist(Call, failed),
    maps:get(guard, Call) ! finished,
    failure(400, unsupported_parameter, Req).

failure(Status, Code, Req) ->
    reply(Status, #{error => #{message => atom_to_binary(Code), type => Code, code => Code}}, Req).

reply(Status, Body, Req) ->
    cowboy_req:reply(Status, #{<<"content-type">> => <<"application/json">>,
                              <<"cache-control">> => <<"no-store">>}, json:encode(Body), Req).
