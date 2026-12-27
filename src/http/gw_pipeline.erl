%%%-------------------------------------------------------------------
%%% @author wangcw
%%% @copyright (C) 2024, REDGREAT
%%% @doc
%%%
%%% 每请求流水线：鉴权、选路、限流、转发上游、翻译协议并记账，网关的主干。
%%%
%%% @end
%%% Created : 2026-12-27 15:28:21
%%%-------------------------------------------------------------------
-module(gw_pipeline).
-author("wangcw").

%%%===================================================================
%%% 导出
%%%===================================================================
-export([init/2]).

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% Cowboy 回调：只接受 POST，其余方法回 405 并带上 allow 头。
%% @end
init(Req, State) ->
    Response =
        case cowboy_req:method(Req) of
            <<"POST">> ->
                authenticate(Req);
            _ ->
                failure(
                    405,
                    method_not_allowed,
                    cowboy_req:set_resp_header(<<"allow">>, <<"POST">>, Req)
                )
        end,
    {ok, Response, State}.

%%====================================================================
%% 内部函数
%%====================================================================

%% @doc
%% 用访问密钥鉴权，拿到该密钥的授权模型清单后进入读体阶段。
%% 密钥无效或没有任何授权模型回 401，查库失败回 503。
%% @end
authenticate(Req) ->
    case gw_key_auth:lookup_request(Req) of
        {ok, _, [_ | _] = Grants} -> read(Req, Grants);
        {ok, _, []} -> unauthorized(Req);
        invalid -> unauthorized(Req);
        _ -> failure(503, unavailable, Req)
    end.

%% @doc
%% 回 401 并带上 WWW-Authenticate 头，提示客户端使用 Bearer 凭证。
%% @end
unauthorized(Req) ->
    failure(
        401, invalid_api_key, cowboy_req:set_resp_header(<<"www-authenticate">>, <<"Bearer">>, Req)
    ).

%% @doc
%% 读取并校验 JSON 请求体，通过后进入选路。
%% 内容类型不是 application/json 回 415，请求体超过 1MB 回 413，JSON 不合法回 400。
%% @end
read(Req, Grants) ->
    Type =
        try
            cowboy_req:parse_header(<<"content-type">>, Req)
        catch
            exit:_ -> undefined
        end,
    case Type of
        {<<"application">>, <<"json">>, _} ->
            case cowboy_req:read_body(Req, #{length => 1048576, period => 10000}) of
                {ok, Body, Req1} when byte_size(Body) =< 1048576 ->
                    case decode(Body) of
                        {ok, Payload} -> route(Req1, Grants, Payload);
                        invalid -> failure(400, invalid_request, Req1)
                    end;
                {_, _, Req1} ->
                    failure(413, body_too_large, Req1)
            end;
        _ ->
            failure(415, unsupported_media_type, Req)
    end.

%% @doc
%% 校验请求体字段并归一化，返回 {ok, 请求体} 或 invalid。
%% 用 match 断言模型名、消息列表、stream 类型、最大令牌数与未知字段，
%% 任何一项不合法都会抛错并统一转成 invalid。
%% @end
decode(Body) ->
    try
        #{<<"model">> := Name, <<"messages">> := [_ | _] = Messages} = P = json:decode(Body),
        true = is_binary(Name) andalso byte_size(Name) > 0,
        true = is_boolean(maps:get(<<"stream">>, P, false)),
        case maps:values(maps:with([<<"max_tokens">>, <<"max_completion_tokens">>], P)) of
            [] -> ok;
            [N] when is_integer(N), N > 0, N =< 1000000000 -> ok
        end,
        true = lists:all(fun message/1, Messages),
        Fields = [
            <<"model">>,
            <<"messages">>,
            <<"stream">>,
            <<"temperature">>,
            <<"top_p">>,
            <<"max_tokens">>,
            <<"max_completion_tokens">>,
            <<"stop">>,
            <<"seed">>,
            <<"frequency_penalty">>,
            <<"presence_penalty">>,
            <<"stream_options">>
        ],
        0 = map_size(maps:without(Fields, P)),
        {ok, stream_usage(P)}
    catch
        error:_ -> invalid
    end.

%% @doc
%% 流式请求默认打开 include_usage，让上游在流末带回用量；非流式请求原样返回。
%% @end
stream_usage(#{<<"stream">> := true} = Payload) ->
    Options = maps:get(<<"stream_options">>, Payload, #{}),
    true = is_map(Options),
    Payload#{<<"stream_options">> => maps:merge(#{<<"include_usage">> => true}, Options)};
stream_usage(Payload) ->
    Payload.

%% @doc
%% 校验单条消息：内容必须是字符串，角色必须在允许集合内，且没有多余字段。
%% @end
message(#{<<"role">> := Role, <<"content">> := Content} = M) ->
    is_binary(Content) andalso
        lists:member(Role, [<<"system">>, <<"developer">>, <<"assistant">>, <<"user">>]) andalso
        map_size(maps:without([<<"role">>, <<"content">>, <<"name">>], M)) =:= 0;
message(_) ->
    false.

%% @doc
%% 按请求的模型名在授权清单里找到对应别名，再从配置快照里取出候选渠道并进入限流。
%% 模型未授权回 403，快照不可用回 503，别名下没有支持该能力的候选回 400，
%% 所有候选熔断都打开时回 503。
%% @end
route(Req, Grants, #{<<"model">> := Name} = Payload) ->
    case lists:keyfind(Name, 1, Grants) of
        false ->
            failure(403, model_not_allowed, Req);
        {_, _, Key, Owner, Alias, Revision} ->
            case gw_snapshot:current() of
                {ok, _, #{
                    <<"aliases">> := #{
                        Name := #{
                            <<"id">> := Alias,
                            <<"revision">> := Revision,
                            <<"candidates">> := Candidates
                        }
                    }
                }} ->
                    Stream = maps:get(<<"stream">>, Payload, false),
                    case [C || C <- Candidates, supports(C, Stream)] of
                        [] ->
                            failure(400, unsupported_capability, Req);
                        Eligible ->
                            Compatible = [C || C <- Eligible, accepts(C, Payload)],
                            case Compatible =/= [] andalso acquire(gw_selector:order(Compatible)) of
                                false ->
                                    failure(400, unsupported_parameter, Req);
                                none ->
                                    failure(503, circuits_open, Req);
                                {Candidate, Ticket, Rest} ->
                                    Call = #{
                                        name => Name,
                                        seq => 1,
                                        ticket => Ticket,
                                        start => erlang:monotonic_time(millisecond)
                                    },
                                    limit(
                                        Req,
                                        Call,
                                        [Key, Owner, Alias, Revision],
                                        Candidate,
                                        Rest,
                                        Payload
                                    )
                            end
                    end;
                _ ->
                    failure(503, unavailable, Req)
            end
    end.

%% @doc
%% 判断候选是否支持本次请求：必须支持对话，流式请求还要求支持流式输出。
%% @end
supports(#{<<"capabilities">> := Caps}, Stream) ->
    maps:get(<<"chat">>, Caps, true) =:= true andalso
        (not Stream orelse maps:get(<<"stream">>, Caps, true) =:= true).

accepts(Candidate, Payload) ->
    Provider = gw_provider:module(maps:get(<<"protocol">>, Candidate, <<"openai_compatible">>)),
    Provider:unsupported(Payload) =:= [].

%% @doc
%% 按给定顺序尝试获取熔断试探额度，返回 {候选, 票据, 剩余候选} 或 none。
%% @end
acquire([]) ->
    none;
acquire([Candidate | Rest]) ->
    case gw_breaker:acquire(Candidate) of
        blocked -> acquire(Rest);
        {ok, Ticket} -> {Candidate, Ticket, Rest}
    end.

%% @doc
%% 按密钥的限流配置申请配额，通过后进入准入阶段。
%% 限流拒绝时回 429 并把熔断试探标记为中性，查库失败回 503。
%% @end
limit(Req, Call, [Key | _] = Params, Candidate, Rest, Payload) ->
    Bounds = gw_budget:bounds(Candidate, Payload),
    Estimate = estimate(Bounds),
    case
        gw_db:query("SELECT rpm,tpm,concurrency FROM gatewong.key_limits WHERE key_id=$1", [Key])
    of
        {ok, _, Rows} ->
            Limits =
                case Rows of
                    [] -> {0, 0, 0};
                    [L] -> L
                end,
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

%% @doc
%% 把令牌上界换算成限流预占用的估算值，至少为 1。
%% @end
estimate({I, O}) ->
    max(1, lists:sum([N || N <- [I, O], is_integer(N)])).

%% @doc
%% 准入：在同一个事务里建请求与首次尝试、冻结价格并预扣预算，然后启动守护进程并转发上游。
%% 准入失败时释放限流预占、把熔断试探标记为中性，并映射成对应的状态码。
%% @end
admit(Req, Call, Params, Candidate, Rest, Payload) ->
    #{
        <<"channel_model_id">> := ModelId,
        <<"channel_id">> := Channel,
        <<"config_version">> := Version
    } = Candidate,
    Sql =
        "WITH target AS (\n"
        "        SELECT c.* FROM gatewong.channels c WHERE c.id=$6 AND c.config_version=$7\n"
        "        AND c.status='active' AND c.verified_version=c.config_version\n"
        "        AND EXISTS (SELECT 1 FROM gatewong.live_candidates l WHERE l.alias_id=$3\n"
        "          AND l.current_revision=$4 AND l.candidate->>'channel_model_id'=$5 AND l.available)\n"
        "        AND EXISTS (SELECT 1 FROM gatewong.key_aliases WHERE key_id=$1 AND alias_id=$3)\n"
        "    ), req AS (\n"
        "        INSERT INTO gatewong.requests(key_id,owner_id,alias_id,revision,frozen_prices)\n"
        "        SELECT $1,$2,$3,$4,(\n"
        "            SELECT jsonb_object_agg(m.id,jsonb_build_object('mode',l.candidate->>'billing_mode',\n"
        "                   'price',gatewong.price_at(m.price_policy_id,now())))\n"
        "            FROM gatewong.live_candidates l JOIN gatewong.channel_models m\n"
        "              ON m.id=l.candidate->>'channel_model_id'\n"
        "            WHERE l.alias_id=$3 AND l.current_revision=$4 AND l.available)\n"
        "        FROM target RETURNING id\n"
        "    ), attempt AS (\n"
        "        INSERT INTO gatewong.attempts(request_id,seq,channel_model_id,config_version,\n"
        "                                      billing_mode,purchase_price,reference_price)\n"
        "        SELECT req.id,1,$5,$7,t.billing_mode,gatewong.price_at(m.price_policy_id,now()),\n"
        "               gatewong.price_at(a.price_policy_id,now())\n"
        "        FROM req CROSS JOIN target t JOIN gatewong.channel_models m ON m.channel_id=t.id\n"
        "        JOIN gatewong.aliases a ON a.id=$3 WHERE m.id=$5\n"
        "    ) SELECT req.id,t.base_url,t.secret_ciphertext,t.secret_nonce,t.secret_key_version\n"
        "       FROM req CROSS JOIN target t",
    Admission = gw_db:transaction(fun(Conn) ->
        {ok, _, [{Id, Url, Cipher, Nonce, KeyVersion}]} =
            epgsql:equery(Conn, Sql, Params ++ [ModelId, Channel, Version]),
        gw_budget:reserve(Conn, Id, 1, maps:get(bounds, Call)),
        {ok, {Id, {Url, Cipher, Nonce, KeyVersion}}}
    end),
    case Admission of
        {ok, {Id, Target}} ->
            Owner = self(),
            Guard = spawn(fun() -> watch(monitor(process, Owner), Call, undefined) end),
            attempt(
                cowboy_req:set_resp_header(<<"x-request-id">>, integer_to_binary(Id), Req),
                Call#{id => Id, guard => Guard},
                Candidate,
                Rest,
                Target,
                Payload
            );
        Error ->
            gw_limiter:release(maps:get(lease, Call), cancel),
            gw_breaker:report(maps:get(ticket, Call), neutral),
            admission_error(Error, Req)
    end.

%% @doc
%% 把准入阶段的失败原因映射成 HTTP 状态码：令牌超限与预算耗尽回 429，
%% 预算无上界回 400，无价格策略与其它情况回 503。
%% @end
admission_error(tpm, Req) -> failure(429, tpm, Req);
admission_error({rollback, budget_exhausted}, Req) -> failure(429, budget_exhausted, Req);
admission_error({rollback, budget_unbounded}, Req) -> failure(400, budget_unbounded, Req);
admission_error({rollback, budget_unpriced}, Req) -> failure(503, budget_unpriced, Req);
admission_error(_, Req) -> failure(503, unavailable, Req).

%% @doc
%% 发起一次上游尝试：解密渠道密钥、编码请求、转发并按结果决定重试还是收尾。
%% 五个分支分别处理：参数无法表达（放弃）、429（按 retry-after 冷却后重试）、
%% 连接失败（重试）、其它 4xx/5xx（按状态决定凭证失效或中性并收尾）、凭证错误（收尾）。
%% @end
attempt(Req, Call, Candidate, Rest, {Url, Cipher, Nonce, KeyVersion}, Payload) ->
    Channel = maps:get(<<"channel_id">>, Candidate),
    Model = maps:get(<<"upstream_model">>, Candidate),
    Provider = gw_provider:module(maps:get(<<"protocol">>, Candidate, <<"openai_compatible">>)),
    Tracked = Call#{provider => Provider, model => Model},
    Deadline = maps:get(start, Tracked) + 120000,
    Result =
        case gw_upstream:decrypt(Channel, Cipher, Nonce, KeyVersion) of
            {ok, Secret} ->
                forward(Req, Tracked, Url, Secret, Payload, Deadline);
            _ ->
                {error, credentials}
        end,
    case Result of
        {error, unsupported_parameter, _} ->
            abandon(Req, Tracked#{reason => <<"unsupported_parameter">>});
        {error, 429, RetryAfter, Usage} ->
            Updated = Tracked#{
                reason => <<"http_429">>, usage => gw_usage:observe(#{<<"usage">> => Usage}, #{})
            },
            retry(Req, Updated, Rest, Payload, 429, cooldown(RetryAfter), Deadline);
        {error, connection_failed} ->
            retry(
                Req,
                Tracked#{reason => <<"connection_failed">>},
                Rest,
                Payload,
                502,
                failure,
                Deadline
            );
        {error, Code, _, Usage} ->
            Outcome =
                case Code of
                    401 -> credentials;
                    403 -> credentials;
                    N when N < 500 -> neutral;
                    _ -> failure
                end,
            Updated = Tracked#{
                reason => <<"http_", (integer_to_binary(Code))/binary>>,
                usage => gw_usage:observe(#{<<"usage">> => Usage}, #{})
            },
            reject(
                Req,
                Updated,
                case Code of
                    400 -> 400;
                    _ -> 502
                end,
                Outcome
            );
        {error, credentials} ->
            reject(Req, Tracked#{reason => <<"credentials">>}, 503, credentials);
        Response ->
            Response
    end.

%% @doc
%% 编码请求并转发到上游，把结果交给 respond/3 处理。
%% 连接与 Gun 连接都由本函数持有，转发结束或异常时确保关闭连接。
%% @end
forward(Req, Call, Url, Secret, Payload, Deadline) ->
    Provider = maps:get(provider, Call),
    %% 仅为本次尝试注入预留上限，换线仍从原始请求重新计算。
    Effective =
        case maps:get(bounds, Call) of
            {_, N} when is_integer(N), not is_map_key(<<"max_completion_tokens">>, Payload) ->
                Payload#{<<"max_tokens">> => N};
            _ ->
                Payload
        end,
    case Provider:encode(Effective, maps:get(model, Call), Secret) of
        {ok, Resource, Body, Auth} ->
            case gw_upstream:open(Url) of
                {ok, Conn, Host, Base} ->
                    maps:get(guard, Call) ! {connection, Conn},
                    try
                        Path = gw_upstream:endpoint(Base, Provider:version(), Resource),
                        case
                            gw_model_client:chat(
                                Conn,
                                Host,
                                Path,
                                Auth,
                                Body,
                                maps:get(<<"stream">>, Payload, false),
                                Deadline
                            )
                        of
                            {error, connection_failed} = Error -> Error;
                            {error, _, _, _} = Error -> Error;
                            Result -> respond(Result, Call, Req)
                        end
                    after
                        gun:close(Conn)
                    end;
                _ ->
                    {error, connection_failed}
            end;
        {error, {unsupported_parameter, _} = Reason} ->
            {error, unsupported_parameter, Reason};
        {error, _} ->
            {error, invalid_response}
    end.

%% @doc
%% 把 retry-after 的值换算成冷却时长。
%% 两个字句分别处理：缺失时按普通失败处理、秒数或 HTTP 日期则换算成毫秒；
%% 无法解析或已经过期都按普通失败处理。
%% @end
cooldown(undefined) ->
    failure;
cooldown(Value) ->
    try
        Ms =
            case string:to_integer(Value) of
                {Seconds, <<>>} when Seconds >= 0 -> Seconds * 1000;
                _ ->
                    Date = cow_date:parse_date(Value),
                    (calendar:datetime_to_gregorian_seconds(Date) -
                        calendar:datetime_to_gregorian_seconds(calendar:universal_time())) * 1000
            end,
        case Ms > 0 of
            true -> {cooldown, Ms};
            false -> failure
        end
    catch
        error:_ -> failure
    end.

%% @doc
%% 换下一个候选重试：上报本次结果、通知守护进程进度，并在截止时间前获取新候选的熔断额度。
%% 重试时重新预占限流额度并把序号推进到 2，由守护进程在事务里切换账本。
%% 没有候选或已超时时直接以给定状态码收尾。
%% @end
retry(Req, Call, Rest, Payload, Status, Outcome, Deadline) ->
    gw_breaker:report(maps:get(ticket, Call), Outcome),
    maps:get(guard, Call) ! {progress, Call},
    case Rest =/= [] andalso erlang:monotonic_time(millisecond) < Deadline andalso acquire(Rest) of
        {Candidate, Ticket, _} ->
            Prev = gw_limiter:tokens(maps:get(usage, Call, #{})),
            Next = (maps:without([reason, usage, first], Call))#{
                seq => 2,
                ticket => Ticket,
                previous_tokens => Prev,
                bounds => gw_budget:bounds(Candidate, Payload)
            },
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
        _ ->
            failed(Status, maps:remove(ticket, Call), Req)
    end.

%% @doc
%% 收尾一次失败的尝试。
%% 两个字句分别处理：凭证被拒时记日志并对渠道施加 30 秒冷却、其余情况按结果上报熔断后收尾。
%% @end
reject(Req, Call, Status, credentials) ->
    logger:warning("Upstream credentials rejected for request ~p", [maps:get(id, Call)]),
    reject(Req, Call, Status, {cooldown, 30000});
reject(Req, Call, Status, Outcome) ->
    gw_breaker:report(maps:get(ticket, Call), Outcome),
    failed(Status, maps:remove(ticket, Call), Req).

%% @doc
%% 处理上游返回：非流式结果解码后直接回复，流式结果转入 SSE 推送。
%% 四个字句分别处理：正常响应体、流式响应、超时（504）、以及无法识别的响应（502）。
%% @end
respond({ok, Body, Headers}, #{provider := Provider} = Call, Req) ->
    Tracked = Call#{
        upstream_request_id => proplists:get_value(Provider:request_id_header(), Headers)
    },
    case Provider:decode(Body, maps:get(model, Tracked)) of
        {ok, #{<<"choices">> := Choices} = Chat} when is_list(Choices) ->
            case finish(observe(Chat, Tracked), completed) of
                ok -> reply(200, Chat#{<<"model">> => maps:get(name, Tracked)}, Req);
                error -> failure(503, unavailable, Req)
            end;
        _ ->
            failed(502, Tracked#{reason => <<"invalid_response">>}, Req)
    end;
respond({stream, State, Headers}, #{provider := Provider} = Call, Req) ->
    H = #{
        <<"content-type">> => <<"text/event-stream">>,
        <<"cache-control">> => <<"no-store">>,
        <<"x-accel-buffering">> => <<"no">>
    },
    StreamReq = cowboy_req:stream_reply(200, H, Req),
    stream(
        State,
        Call#{upstream_request_id => proplists:get_value(Provider:request_id_header(), Headers)},
        StreamReq
    );
respond({error, timeout}, Call, Req) ->
    failed(504, Call#{reason => <<"timeout">>}, Req);
respond(_, Call, Req) ->
    failed(502, Call#{reason => <<"invalid_response">>}, Req).

%% @doc
%% 拉取下一批流式事件并推送；拉取失败按流中断收尾。
%% @end
stream(State, Call, Req) ->
    case gw_model_client:next(State) of
        {ok, Events, Next} -> emit(Events, Next, Call, Req);
        _ -> interrupted(Call, Req)
    end.

%% @doc
%% 把厂商事件翻译成 Chat Completions 后再走统一的流处理逻辑，
%% 这样用量统计与 [DONE] 结束标记对各协议保持一致。
%% @end
emit(Events, Next, Call, Req) ->
    case translate(Events, Call) of
        {ok, Translated} -> emit_chat(Translated, Next, Call, Req);
        error -> interrupted(Call, Req)
    end.

%% @doc
%% 把一批厂商事件翻译成 Chat Completions 事件，返回 {ok, 事件列表}。
%% @end
translate(Events, Call) -> translate(Events, Call, []).

%% @doc
%% 逐个翻译事件。
%% 三个字句分别处理：列表结束、遇到 [DONE] 标记直接结束、以及调用适配器的 event/2
%% 按 skip、{ok, 事件}、{stop, 事件} 三种返回累积结果。
%% @end
translate([], _, Acc) ->
    {ok, Acc};
translate([done | _], _, Acc) ->
    {ok, Acc ++ [done]};
translate([Event | Rest], #{provider := Provider, model := Model} = Call, Acc) ->
    case Provider:event(Event, Model) of
        skip -> translate(Rest, Call, Acc);
        {ok, Chats} -> translate(Rest, Call, Acc ++ Chats);
        {stop, Chats} -> {ok, Acc ++ Chats ++ [done]}
    end.

%% @doc
%% 把翻译后的事件逐个写成 SSE 数据帧。
%% 五个字句分别处理：事件发完则继续拉取、遇到 [DONE] 则正常结束流、
%% 只有用量没有 choices 的事件补上空 choices、正常内容事件则记账并推送、
%% 其余无法识别的事件按流中断处理。
%% @end
emit_chat([], Next, Call, Req) ->
    stream(Next, Call, Req);
emit_chat([done | _], _, Call, Req) ->
    case finish(Call, completed) of
        ok -> cowboy_req:stream_body(<<"data: [DONE]\n\n">>, fin, Req);
        error -> stream_error(Req)
    end,
    Req;
emit_chat([Event | Rest], Next, Call, Req) when
    is_map(Event),
    not is_map_key(<<"choices">>, Event),
    not is_map_key(<<"error">>, Event),
    (is_map_key(<<"usage">>, Event) orelse is_map_key(<<"usage_delta">>, Event))
->
    emit_chat([Event#{<<"choices">> => []} | Rest], Next, Call, Req);
emit_chat([#{<<"choices">> := Choices} = Event | Rest], Next, Call, Req) when is_list(Choices) ->
    Updated = observe(Event, Call),
    %% 部分供应商分帧提供输入和输出，在末帧回传合并后的累计值。
    Frame =
        case Event of
            #{<<"usage">> := U} when is_map(U), map_size(U) > 0 ->
                Event#{<<"usage">> => maps:merge(U, maps:get(usage, Updated))};
            _ ->
                Event
        end,
    Data = json:encode(Frame#{<<"model">> => maps:get(name, Call)}),
    case Updated =/= Call of
        true -> maps:get(guard, Call) ! {progress, Updated};
        false -> ok
    end,
    try cowboy_req:stream_body([<<"data: ">>, Data, <<"\n\n">>], nofin, Req) of
        ok -> emit_chat(Rest, Next, Updated, Req)
    catch
        exit:_ ->
            finish(Updated, interrupted),
            Req
    end;
emit_chat(_, _, Call, Req) ->
    interrupted(Call, Req).

%% @doc
%% 流被中途中断时收尾：记下中断原因、推送错误帧并结束响应。
%% @end
interrupted(Call, Req) ->
    finish(Call#{reason => <<"stream_interrupted">>}, interrupted),
    stream_error(Req),
    Req.

%% @doc
%% 向客户端推送一个流中断的错误帧并结束流。
%% @end
stream_error(Req) ->
    cowboy_req:stream_body(<<"data: {\"error\":{\"code\":\"stream_interrupted\"}}\n\n">>, fin, Req).

%% @doc
%% 累积用量并记录首字节耗时。
%% 只有在还没记录过首字节且本帧确实带出非空文本时才写入 first，避免把纯用量帧算作首字节。
%% @end
observe(Body, Call) ->
    Counts = gw_usage:observe(Body, maps:get(usage, Call, #{})),
    Updated = Call#{usage => Counts},
    case {maps:is_key(first, Call), maps:get(<<"choices">>, Body)} of
        {false, [#{<<"delta">> := #{<<"content">> := Text}} | _]} when
            is_binary(Text), Text =/= <<>>
        ->
            Updated#{first => erlang:monotonic_time(millisecond) - maps:get(start, Call)};
        _ ->
            Updated
    end.

%% Cowboy 可能在等待 Gun 期间就终止请求，因此需要一个独立进程负责收尾。
%% @doc
%% 守护进程：跟踪 HTTP 属主与上游连接，在属主消失或请求结束时收尾。
%% 五个字句分别处理：切换候选（在事务里换绑下一次尝试）、登记上游连接、更新进度、
%% 正常结束、以及属主进程退出（关闭连接并按中断落定账本）。
%% @end
watch(Monitor, Call, Conn) ->
    receive
        % 即使 HTTP 属主已经消失，也要让监视器活过切换提交。
        {switch, Owner, Ref, Candidate, Next} ->
            case switch(Call, Next, Candidate) of
                {ok, Target} ->
                    Owner ! {Ref, {ok, Target}},
                    watch(Monitor, Next, undefined);
                Error ->
                    Owner ! {Ref, {error, Error}},
                    watch(Monitor, Call, undefined)
            end;
        {connection, Pid} ->
            watch(Monitor, Call, Pid);
        {progress, Updated} ->
            watch(Monitor, Updated, Conn);
        finished ->
            ok;
        {'DOWN', Monitor, process, _, _} ->
            case Conn of
                undefined -> ok;
                _ -> catch gun:close(Conn)
            end,
            persist(Call, interrupted)
    end.

%% @doc
%% 在守护进程里切换到下一个候选：先按实际用量调整限流预占，再在事务里换绑账本。
%% @end
switch(Call, Next, Candidate) ->
    Previous = maps:get(previous_tokens, Next),
    Used =
        case Previous of
            unknown -> 0;
            _ -> Previous
        end,
    Bounds = maps:get(bounds, Next),
    case gw_limiter:resize(maps:get(lease, Call), maps:get(tpm, Call), Used + estimate(Bounds)) of
        ok -> gw_ledger:switch(Call#{bounds => Bounds}, Candidate);
        Error -> Error
    end.

%% @doc
%% 结束一次请求：按最终状态上报熔断、落定账本，并通知守护进程退出。
%% 返回落定结果（ok 或 error）。
%% @end
finish(Call, Status) ->
    case maps:find(ticket, Call) of
        {ok, Ticket} ->
            Outcome =
                case Status of
                    completed -> success;
                    _ -> failure
                end,
            gw_breaker:report(Ticket, Outcome);
        error ->
            ok
    end,
    Result = persist(Call, Status),
    maps:get(guard, Call) ! finished,
    Result.

%% @doc
%% 落定账本并释放限流预占：把本次与上次尝试的实际令牌数合并后结算。
%% @end
persist(Call, Status) ->
    Result = settle_retry(Call, Status, [100, 300, 900]),
    Previous = maps:get(previous_tokens, Call, 0),
    Actual =
        case gw_limiter:tokens(maps:get(usage, Call, #{})) of
            unknown -> unknown;
            N when is_integer(Previous) -> N + Previous;
            N -> N
        end,
    gw_limiter:release(maps:get(lease, Call), Actual),
    Result.

%% @doc
%% 只重试幂等的数据库写入，按给定延迟逐次退避；绝不重试上游响应。
%% @end
settle_retry(Call, Status, Delays) ->
    case {gw_ledger:settle(Call, Status), Delays} of
        {error, [Wait | Rest]} ->
            timer:sleep(Wait),
            settle_retry(Call, Status, Rest);
        {Result, _} ->
            Result
    end.

%% @doc
%% 以上游错误收尾：落定账本后回 502。
%% @end
failed(Status, Call, Req) ->
    finish(Call, failed),
    failure(Status, upstream_error, Req).

%% @doc
%% 调用方要求了上游协议无法表达的参数时放弃本次请求。
%% 这不是渠道的过错，因此熔断试探按中性上报，不计入渠道失败。
%% @end
abandon(Req, Call) ->
    case maps:find(ticket, Call) of
        {ok, Ticket} -> gw_breaker:report(Ticket, neutral);
        error -> ok
    end,
    persist(Call, failed),
    maps:get(guard, Call) ! finished,
    failure(400, unsupported_parameter, Req).

%% @doc
%% 以统一的错误体回复，错误体同时带 message、type 与 code。
%% @end
failure(Status, Code, Req) ->
    reply(Status, #{error => #{message => atom_to_binary(Code), type => Code, code => Code}}, Req).

%% @doc
%% 以 JSON 回复并禁用缓存。
%% @end
reply(Status, Body, Req) ->
    cowboy_req:reply(
        Status,
        #{
            <<"content-type">> => <<"application/json">>,
            <<"cache-control">> => <<"no-store">>
        },
        json:encode(Body),
        Req
    ).
