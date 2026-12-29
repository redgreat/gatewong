%%%-------------------------------------------------------------------
%%% @author wangcw
%%% @copyright (C) 2024, REDGREAT
%%% @doc
%%%
%%% 配置目录：管理台全部读写操作的实现，含密钥、渠道、别名、费率与对账。
%%%
%%% @end
%%% Created : 2026-12-27 15:28:21
%%%-------------------------------------------------------------------
-module(gw_catalog).
-author("wangcw").

%%%===================================================================
%%% 导出
%%%===================================================================
-export([read/2, write/4, check_upstream/6]).

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% 执行一个只读查询动作，返回 {ok, 结果} 或 {error, 原因}。
%% @end
read(Action, Id) ->
    protect(fun() -> read_data(Action, Id) end).

%% @doc
%% 执行一个写入动作，返回 {ok, 结果} 或 {error, 原因}。
%% test_channel 走渠道探测，其余动作走 change/4 的目录变更。
%% @end
write(Action, Id, Data, Actor) ->
    protect(fun() ->
        case Action of
            test_channel -> probe(Id, Actor);
            _ -> change(Action, Id, Data, Actor)
        end
    end).

%%====================================================================
%% 内部函数
%%====================================================================

%% @doc
%% 统一包一层异常转换：正常返回 {ok, 结果}，抛出的 {catalog, 原因} 转成 {error, 原因}。
%% @end
protect(Fun) ->
    try
        {ok, Fun()}
    catch
        throw:{catalog, Reason} -> {error, Reason}
    end.

%% @doc
%% 只读查询分发，按动作返回对应的数据。
%% 各子句分别处理：用户搜索、密钥列表与详情、密钥限流与预算、费率策略与版本、
%% 后台任务、日报、对账、报表类动作、成本明细、供应商、渠道及其模型与引用、
%% 别名及其路由、修订与选路模拟；非法参数或对象不存在都会抛错。
%% @end
read_data(users, Query) when is_binary(Query), byte_size(Query) =< 200 ->
    {Tenant, Schema} = identity(),
    list(
        [
            "SELECT id, loginname, username FROM ",
            Schema,
            ".eadm_user\n"
            "           WHERE tenantid = $1 AND NOT deleted AND userstatus = 0\n"
            "           AND (strpos(lower(loginname),lower($2)) > 0 OR strpos(lower(username),lower($2)) > 0)\n"
            "           ORDER BY loginname, id LIMIT 30"
        ],
        [Tenant, Query]
    );
read_data(users, _) ->
    fail(invalid_payload);
read_data(keys, _) ->
    {Tenant, _} = identity(),
    list("SELECT * FROM gatewong.key_details WHERE tenant_id = $1 ORDER BY created_at DESC", [
        Tenant
    ]);
read_data(key, Id) ->
    {Tenant, _} = identity(),
    one(list("SELECT * FROM gatewong.key_details WHERE tenant_id = $1 AND id = $2", [Tenant, Id]));
read_data(limits, Id) ->
    read_data(key, Id),
    case list("SELECT rpm,tpm,concurrency FROM gatewong.key_limits WHERE key_id=$1", [Id]) of
        [] -> #{rpm => 0, tpm => 0, concurrency => 0};
        [Limits] -> Limits
    end;
read_data(budgets, Id) ->
    read_data(key, Id),
    list("SELECT * FROM gatewong.budget_status WHERE key_id=$1 ORDER BY currency", [Id]);
read_data(policies, _) ->
    list("SELECT * FROM gatewong.price_policies ORDER BY name", []);
read_data(versions, Id) ->
    list(
        "SELECT v.*, (SELECT jsonb_agg(p.rates || (to_jsonb(p) - 'rates' - 'version_id')\n"
        "          ORDER BY day_type,start_min) FROM gatewong.price_periods p WHERE p.version_id=v.id) periods\n"
        "          FROM gatewong.price_versions v WHERE v.policy_id=$1 ORDER BY version DESC",
        [Id]
    );
read_data(jobs, Status) ->
    {Tenant, _} = identity(),
    lists:member(Status, [null, <<"failed">>, <<"running">>, <<"queued">>, <<"done">>]) orelse
        fail(invalid_payload),
    list(
        "SELECT job_key,kind,channel_id,report_day,state,attempts,run_at,lease_until,last_error,finished_at\n"
        "          FROM gatewong.jobs WHERE tenant_id=$1 AND ($2::text IS NULL OR state=$2)\n"
        "          ORDER BY coalesce(finished_at,run_at) DESC,job_key LIMIT 100",
        [Tenant, Status]
    );
read_data(daily_reports, _) ->
    {Tenant, _} = identity(),
    list(
        "SELECT d.report_day,d.generated_at,d.summary,j.state AS job_state\n"
        "          FROM gatewong.daily_reports d JOIN gatewong.jobs j ON j.tenant_id=d.tenant_id\n"
        "          AND j.job_key='daily:'||to_char(d.report_day,'YYYY-MM-DD')\n"
        "          WHERE d.tenant_id=$1 ORDER BY d.report_day DESC LIMIT 31",
        [Tenant]
    );
read_data(reconciliation, _) ->
    {Tenant, _} = identity(),
    list(
        "SELECT * FROM gatewong.reconciliation WHERE tenant_id=$1\n"
        "          ORDER BY corrected_at DESC NULLS FIRST,started_at,request_id,seq LIMIT 200",
        [Tenant]
    );
read_data(Action, Query) when
    Action =:= request_count;
    Action =:= cost_count
->
    {Tenant, _} = identity(),
    {Sql, Params} = gw_reports:query(Action, Tenant, Query),
    one(list(Sql, Params));
read_data(trend, Query) ->
    {Tenant, _} = identity(),
    {Sql, Params} = gw_reports:query(trend, Tenant, Query),
    #{items => list(Sql, Params)};
read_data(Action, Query) when
    Action =:= overview;
    Action =:= requests;
    Action =:= cost_summary;
    Action =:= request_detail
->
    {Tenant, _} = identity(),
    {Sql, Params} = gw_reports:query(Action, Tenant, Query),
    one(list(Sql, Params));
read_data(costs, _) ->
    {Tenant, _} = identity(),
    list(
        "SELECT d.* FROM gatewong.reviewed_costs d JOIN gatewong.api_keys k ON k.id=d.key_id\n"
        "          WHERE k.tenant_id=$1 ORDER BY d.started_at DESC,d.seq,d.kind LIMIT 200",
        [Tenant]
    );
read_data(request_costs, Id) ->
    {Tenant, _} = identity(),
    list(
        "SELECT d.* FROM gatewong.reviewed_costs d JOIN gatewong.api_keys k ON k.id=d.key_id\n"
        "          WHERE request_id=$1 AND k.tenant_id=$2 ORDER BY seq,d.kind",
        [request_id(Id), Tenant]
    );
read_data(providers, _) ->
    list("SELECT * FROM gatewong.providers ORDER BY name", []);
read_data(channels, _) ->
    list("SELECT * FROM gatewong.channel_details ORDER BY name, id", []);
read_data(channel, Id) ->
    one(list("SELECT * FROM gatewong.channel_details WHERE id = $1", [Id]));
read_data(models, Id) ->
    read_data(channel, Id),
    list("SELECT * FROM gatewong.channel_models WHERE channel_id = $1 ORDER BY upstream_model", [Id]);
read_data(references, Id) ->
    read_data(channel, Id),
    list(
        "SELECT DISTINCT alias_id, name, current_revision FROM gatewong.live_candidates\n"
        "          WHERE channel_id = $1 ORDER BY name",
        [Id]
    );
read_data(aliases, _) ->
    list("SELECT * FROM gatewong.aliases ORDER BY name", []);
read_data(alias, Id) ->
    one(list("SELECT * FROM gatewong.aliases WHERE id = $1", [Id]));
read_data(routes, Id) ->
    read_data(alias, Id),
    list(
        "SELECT * FROM gatewong.draft_candidates WHERE alias_id = $1\n"
        "          ORDER BY priority, channel_model_id",
        [Id]
    );
read_data(revisions, Id) ->
    read_data(alias, Id),
    list("SELECT * FROM gatewong.alias_revisions WHERE alias_id = $1 ORDER BY revision DESC", [Id]);
read_data(simulate, Id) ->
    read_data(alias, Id),
    Routes = list(
        "SELECT d.*,c.config_version FROM gatewong.draft_candidates d\n"
        "                   JOIN gatewong.channels c ON c.id=d.channel_id WHERE alias_id=$1",
        [Id]
    ),
    {Ready, Excluded} = lists:partition(
        fun(R) -> maps:get(<<"eligible">>, R) end,
        [simulation(R) || R <- Routes]
    ),
    gw_selector:order(Ready) ++ Excluded.

%% @doc
%% 给一条候选路由标注是否可用，不可用时写明排除原因。
%% 渠道未激活或未验证时原因为渠道状态，熔断打开时原因为 circuit_open。
%% @end
simulation(Route) ->
    case eligible(Route) of
        true ->
            case gw_breaker:available(Route) of
                true ->
                    Route#{<<"eligible">> => true};
                false ->
                    Route#{<<"eligible">> => false, <<"excluded_reason">> => <<"circuit_open">>}
            end;
        false ->
            Route#{
                <<"eligible">> => false,
                <<"excluded_reason">> => maps:get(<<"status">>, Route)
            }
    end.

%% @doc
%% 判断候选路由是否可用：渠道必须已激活且当前配置版本已通过验证。
%% @end
eligible(#{<<"status">> := <<"active">>, <<"verified">> := true}) -> true;
eligible(_) -> false.

%% @doc
%% 把查询结果包成 row_to_json 后逐行解码成映射列表。
%% @end
list(Sql, Params) ->
    Wrapped = ["SELECT row_to_json(item)::text FROM (", Sql, ") AS item"],
    [json:decode(Json) || {Json} <- rows(gw_db:query(admin, Wrapped, Params))].

%% @doc
%% 从结果里取唯一一行，结果为空时抛 not_found。
%% @end
one([Item]) -> Item;
one([]) -> fail(not_found).

%% @doc
%% 目录变更分发，按动作在事务里执行写入并写审计记录。
%% 各子句分别处理：新建与轮换、吊销密钥、设置密钥授权别名、设置渠道令牌上界、
%% 设置密钥限流与预算、新建费率策略与发布费率版本、绑定采购价或参考价策略、
%% 新建供应商、新建与编辑、启用、停用、删除渠道、新建模型、新建别名、
%% 替换路由、对账与导入对账单、发布与回滚别名、停用别名。
%% 参数不合法或对象状态不允许时抛错，由 protect/1 转成 {error, 原因}。
%% @end
change(new_key, _, Data, Actor) ->
    {Tenant, Schema} = identity(),
    Owner = field(<<"owner_id">>, Data, 12),
    Project = field(<<"project">>, Data, 100),
    Expiry = expiry(maps:get(<<"expires_at">>, Data, null)),
    {Token, Prefix, Digest} = credential(),
    Info = mutation(new_key, undefined, Actor, false, fun(Conn) ->
        validate_owner(Conn, Tenant, Schema, Owner),
        #{<<"id">> := Id} = row(
            Conn,
            "INSERT INTO gatewong.api_keys\n"
            "            (tenant_id, owner_id, project, prefix, digest, expires_at)\n"
            "            SELECT $1,$2,$3,$4,$5,$6::text::timestamptz\n"
            "            WHERE $6 IS NULL OR $6::text::timestamptz > now() RETURNING *",
            [Tenant, Owner, Project, Prefix, Digest, Expiry],
            invalid_expiry
        ),
        set_grants(Conn, Id, Data),
        key_info(Conn, Tenant, Id)
    end),
    Info#{<<"key">> => Token};
change(rotate_key, Id, _, Actor) ->
    {Tenant, Schema} = identity(),
    {Token, Prefix, Digest} = credential(),
    Info = mutation(rotate_key, Id, Actor, false, fun(Conn) ->
        Old = active_key(Conn, Tenant, Id),
        validate_owner(Conn, Tenant, Schema, maps:get(<<"owner_id">>, Old)),
        command(
            Conn,
            "UPDATE gatewong.api_keys SET prefix = $2, digest = $3 WHERE id = $1",
            [Id, Prefix, Digest]
        ),
        (key_info(Conn, Tenant, Id))#{<<"previous_prefix">> => maps:get(<<"prefix">>, Old)}
    end),
    Info#{<<"key">> => Token};
change(revoke_key, Id, _, Actor) ->
    {Tenant, _} = identity(),
    mutation(revoke_key, Id, Actor, false, fun(Conn) ->
        command(
            Conn,
            "UPDATE gatewong.api_keys SET revoked_at = coalesce(revoked_at, now())\n"
            "                       WHERE tenant_id = $1 AND id = $2",
            [Tenant, Id]
        ),
        key_info(Conn, Tenant, Id)
    end);
change(key_aliases, Id, Data, Actor) ->
    {Tenant, _} = identity(),
    mutation(key_aliases, Id, Actor, false, fun(Conn) ->
        Old = active_key(Conn, Tenant, Id),
        set_grants(Conn, Id, Data),
        (key_info(Conn, Tenant, Id))#{<<"previous_alias_ids">> => maps:get(<<"alias_ids">>, Old)}
    end);
change(token_bounds, Id, Data, Actor) ->
    Fields = [<<"input_token_bound">>, <<"output_token_bound">>],
    Bounds = maps:with(Fields, Data),
    validate_bounds(Bounds),
    mutation(token_bounds, Id, Actor, false, fun(Conn) ->
        Old = one(
            query_json(Conn, "SELECT capabilities FROM gatewong.channel_models WHERE id=$1", [Id])
        ),
        command(
            Conn,
            "UPDATE gatewong.channel_models SET capabilities =\n"
            "            (capabilities - 'input_token_bound' - 'output_token_bound') || $2::text::jsonb WHERE id=$1",
            [Id, json:encode(Bounds)]
        ),
        #{
            id => Id,
            previous => maps:with(Fields, maps:get(<<"capabilities">>, Old)),
            bounds => Bounds
        }
    end);
change(set_limits, Id, Data, Actor) ->
    {Tenant, _} = identity(),
    Values = [maps:get(Key, Data, invalid) || Key <- [<<"rpm">>, <<"tpm">>, <<"concurrency">>]],
    lists:all(fun(V) -> is_integer(V) andalso V >= 0 andalso V =< 2147483647 end, Values) orelse
        fail(invalid_limits),
    mutation(set_limits, Id, Actor, false, fun(Conn) ->
        active_key(Conn, Tenant, Id),
        row(
            Conn,
            "INSERT INTO gatewong.key_limits VALUES ($1,$2,$3,$4)\n"
            "            ON CONFLICT(key_id) DO UPDATE SET rpm=$2,tpm=$3,concurrency=$4 RETURNING *",
            [Id | Values]
        )
    end);
change(set_budget, Id, Data, Actor) ->
    {Tenant, _} = identity(),
    Currency = field(<<"currency">>, Data, 3),
    Mode = field(<<"mode">>, Data, 4),
    Ceiling = field(<<"ceiling">>, Data, 29),
    lists:member(Mode, [<<"hard">>, <<"soft">>, <<"off">>]) orelse fail(invalid_budget),
    re:run(Currency, <<"^[A-Z]{3}$">>, [{capture, none}]) =:= match orelse fail(invalid_currency),
    re:run(Ceiling, <<"^[0-9]{1,20}([.][0-9]{1,8})?$">>, [{capture, none}]) =:= match orelse
        fail(invalid_budget),
    mutation(set_budget, Id, Actor, false, fun(Conn) ->
        active_key(Conn, Tenant, Id),
        command(
            Conn,
            "INSERT INTO gatewong.budget_rules VALUES ($1,$2,$3,$4::text::numeric)\n"
            "            ON CONFLICT(key_id,currency) DO UPDATE SET mode=$3,ceiling=excluded.ceiling",
            [Id, Currency, Mode, Ceiling]
        ),
        one(
            query_json(
                Conn, "SELECT * FROM gatewong.budget_status WHERE key_id=$1 AND currency=$2", [
                    Id, Currency
                ]
            )
        )
    end);
change(new_policy, _, Data, Actor) ->
    Name = field(<<"name">>, Data, 100),
    mutation(new_policy, undefined, Actor, false, fun(Conn) ->
        row(Conn, "INSERT INTO gatewong.price_policies (name) VALUES ($1) RETURNING *", [Name])
    end);
change(publish_price, Id, Data, Actor) ->
    Periods = maps:get(<<"periods">>, Data, []),
    gw_price:validate(Periods) =:= ok orelse fail(invalid_periods),
    Currency = field(<<"currency">>, Data, 3),
    re:run(Currency, <<"^[A-Z]{3}$">>, [{capture, none}]) =:= match orelse fail(invalid_currency),
    Zone = text(maps:get(<<"timezone">>, Data, <<"Asia/Shanghai">>), 100),
    Effective = expiry(maps:get(<<"effective_at">>, Data, null)),
    mutation(publish_price, Id, Actor, false, fun(Conn) ->
        case rows(epgsql:equery(Conn, "SELECT 1 FROM pg_timezone_names WHERE name=$1", [Zone])) of
            [] -> fail(invalid_timezone);
            _ -> ok
        end,
        Info = row(
            Conn,
            "INSERT INTO gatewong.price_versions\n"
            "            (policy_id, version, effective_at, currency, timezone)\n"
            "            SELECT $1,coalesce(max(version),0)+1,coalesce($2::text::timestamptz,now()),$3,$4\n"
            "            FROM gatewong.price_versions WHERE policy_id=$1 RETURNING *",
            [Id, Effective, Currency, Zone]
        ),
        command(
            Conn,
            "INSERT INTO gatewong.price_periods\n"
            "            (version_id, day_type, start_min, end_min, rates)\n"
            "            SELECT $1,p->>'day_type',(p->>'start_min')::integer,(p->>'end_min')::integer,\n"
            "                   p - 'day_type' - 'start_min' - 'end_min'\n"
            "            FROM jsonb_array_elements($2::text::jsonb) p",
            [maps:get(<<"id">>, Info), json:encode(Periods)]
        ),
        Info#{<<"periods">> => Periods}
    end);
change(Action, Id, #{<<"policy_id">> := Policy}, Actor) when
    Action =:= purchase_policy; Action =:= reference_policy
->
    Table =
        case Action of
            purchase_policy -> "channel_models";
            reference_policy -> "aliases"
        end,
    Policy =:= null orelse text(Policy, 32),
    mutation(Action, Id, Actor, false, fun(Conn) ->
        Old = one(
            query_json(Conn, ["SELECT price_policy_id FROM gatewong.", Table, " WHERE id=$1"], [Id])
        ),
        command(Conn, ["UPDATE gatewong.", Table, " SET price_policy_id=$2 WHERE id=$1"], [
            Id, Policy
        ]),
        #{id => Id, policy_id => Policy, previous => Old}
    end);
change(Action, _, _, _) when Action =:= purchase_policy; Action =:= reference_policy ->
    fail(invalid_payload);
change(new_provider, _, Data, Actor) ->
    Name = field(<<"name">>, Data, 100),
    mutation(new_provider, undefined, Actor, false, fun(Conn) ->
        row(Conn, "INSERT INTO gatewong.providers (name) VALUES ($1) RETURNING *", [Name])
    end);
change(new_channel, _, Data, Actor) ->
    Protocol = validate_protocol(Data),
    Provider = field(<<"provider_id">>, Data, 64),
    Name = field(<<"name">>, Data, 100),
    Url = unwrap(gw_upstream:base_url(maps:get(<<"base_url">>, Data, undefined))),
    Billing = billing(maps:get(<<"billing_mode">>, Data, <<"metered">>)),
    mutation(new_channel, undefined, Actor, false, fun(Conn) ->
        #{<<"id">> := Id} = row(
            Conn,
            "INSERT INTO gatewong.channels (provider_id, name, protocol, base_url, billing_mode)\n"
            "            VALUES ($1,$2,$3,$4,$5) RETURNING id",
            [Provider, Name, Protocol, Url, Billing]
        ),
        {ok, Cipher, Nonce, KeyVersion} = seal(Id, Data),
        command(
            Conn,
            "UPDATE gatewong.channels SET secret_ciphertext = $2, secret_nonce = $3,\n"
            "            secret_key_version = $4 WHERE id = $1",
            [Id, Cipher, Nonce, KeyVersion]
        ),
        channel(Conn, Id)
    end);
change(edit_channel, Id, Data, Actor) ->
    Protocol = optional(<<"protocol">>, Data, fun(_) -> validate_protocol(Data) end),
    Name = optional(<<"name">>, Data, fun(V) -> text(V, 100) end),
    Url = optional(<<"base_url">>, Data, fun(V) -> unwrap(gw_upstream:base_url(V)) end),
    Billing = optional(<<"billing_mode">>, Data, fun billing/1),
    {Cipher, Nonce, Version} =
        case maps:is_key(<<"secret">>, Data) of
            true ->
                {ok, C, N, V} = seal(Id, Data),
                {C, N, V};
            false ->
                {null, null, null}
        end,
    mutation(edit_channel, Id, Actor, true, fun(Conn) ->
        Old = channel(Conn, Id),
        Changed =
            Cipher =/= null orelse (Url =/= null andalso Url =/= maps:get(<<"base_url">>, Old)) orelse
                (maps:is_key(<<"protocol">>, Data) andalso
                    Protocol =/= maps:get(<<"protocol">>, Old, <<"openai_compatible">>)),
        command(
            Conn,
            "UPDATE gatewong.channels SET name = coalesce($2, name),\n"
            "            protocol = coalesce($9, protocol), base_url = coalesce($3, base_url), billing_mode = coalesce($4, billing_mode),\n"
            "            secret_ciphertext = coalesce($5, secret_ciphertext), secret_nonce = coalesce($6, secret_nonce),\n"
            "            secret_key_version = coalesce($7, secret_key_version),\n"
            "            config_version = config_version + CASE WHEN $8::boolean THEN 1 ELSE 0 END,\n"
            "            verified_version = CASE WHEN $8 THEN NULL ELSE verified_version END,\n"
            "            probe_until = CASE WHEN $8 THEN NULL ELSE probe_until END,\n"
            "            tested_at = CASE WHEN $8 THEN NULL ELSE tested_at END,\n"
            "            probe_error = CASE WHEN $8 THEN NULL ELSE probe_error END,\n"
            "            status = CASE WHEN $8 AND status = 'active' THEN 'pending' ELSE status END\n"
            "            WHERE id = $1",
            [Id, Name, Url, Billing, Cipher, Nonce, Version, Changed, Protocol]
        ),
        Result = (channel(Conn, Id))#{<<"previous">> => Old},
        %% Bind a rotation to its ciphertext in the audit only. Never return it to the client.
        Seal =
            case Cipher of
                null ->
                    null;
                _ ->
                    binary:encode_hex(
                        crypto:hash(sha256, [Cipher, Nonce, <<Version:32>>]), lowercase
                    )
            end,
        {audited, Result, Result#{<<"rotation_digest">> => Seal}}
    end);
change(activate_channel, Id, _, Actor) ->
    mutation(activate_channel, Id, Actor, true, fun(Conn) ->
        Old = channel(Conn, Id),
        require_change(
            Conn,
            "UPDATE gatewong.channels SET status = 'active', ever_activated = true\n"
            "            WHERE id = $1 AND verified_version = config_version",
            [Id],
            channel_not_verified
        ),
        (channel(Conn, Id))#{<<"previous_status">> => maps:get(<<"status">>, Old)}
    end);
change(disable_channel, Id, _, Actor) ->
    mutation(disable_channel, Id, Actor, true, fun(Conn) ->
        Old = channel(Conn, Id),
        Stranded = query_json(
            Conn,
            "SELECT DISTINCT a.name FROM gatewong.live_candidates a\n"
            "            WHERE a.channel_id = $1 AND a.available AND NOT EXISTS (\n"
            "                SELECT 1 FROM gatewong.live_candidates b\n"
            "                WHERE b.alias_id = a.alias_id AND b.channel_id <> $1 AND b.available)\n"
            "            ORDER BY a.name",
            [Id]
        ),
        case Stranded of
            [] -> ok;
            _ -> fail({channel_in_use, Stranded})
        end,
        command(
            Conn,
            "UPDATE gatewong.channels SET status = 'disabled', probe_until=NULL, probe_generation=probe_generation+1 WHERE id = $1",
            [Id]
        ),
        (channel(Conn, Id))#{<<"previous_status">> => maps:get(<<"status">>, Old)}
    end);
change(delete_channel, Id, _, Actor) ->
    mutation(delete_channel, Id, Actor, false, fun(Conn) ->
        Old = channel(Conn, Id),
        require_change(
            Conn,
            "DELETE FROM gatewong.channels WHERE id = $1\n"
            "            AND status = 'pending' AND NOT ever_activated AND NOT EXISTS (\n"
            "                SELECT 1 FROM gatewong.routes r JOIN gatewong.channel_models m ON m.id = r.channel_model_id\n"
            "                WHERE m.channel_id = $1)",
            [Id],
            channel_not_deletable
        ),
        #{<<"id">> => Id, <<"previous">> => Old, <<"deleted">> => true}
    end);
change(new_model, Channel, Data, Actor) ->
    Model = field(<<"upstream_model">>, Data, 200),
    Capabilities = maps:get(<<"capabilities">>, Data, #{}),
    is_map(Capabilities) orelse fail(invalid_payload),
    validate_bounds(Capabilities),
    mutation(new_model, undefined, Actor, false, fun(Conn) ->
        channel(Conn, Channel),
        row(
            Conn,
            "INSERT INTO gatewong.channel_models (channel_id,upstream_model,capabilities)\n"
            "            VALUES ($1,$2,$3::text::jsonb) RETURNING *",
            [Channel, Model, json:encode(Capabilities)]
        )
    end);
change(new_alias, _, Data, Actor) ->
    Name = field(<<"name">>, Data, 100),
    match = validate_alias(Name),
    mutation(new_alias, undefined, Actor, false, fun(Conn) ->
        row(Conn, "INSERT INTO gatewong.aliases (name) VALUES ($1) RETURNING *", [Name])
    end);
change(replace_routes, Id, Data, Actor) ->
    Routes = validate_routes(maps:get(<<"routes">>, Data, invalid)),
    mutation(replace_routes, Id, Actor, false, fun(Conn) ->
        alias(Conn, Id),
        Previous = draft(Conn, Id),
        command(Conn, "DELETE FROM gatewong.routes WHERE alias_id = $1", [Id]),
        command(
            Conn,
            "INSERT INTO gatewong.routes (alias_id,channel_model_id,priority,weight)\n"
            "            SELECT $1, channel_model_id, priority, weight FROM jsonb_to_recordset($2::text::jsonb)\n"
            "            AS route(channel_model_id text, priority integer, weight integer)",
            [Id, json:encode(Routes)]
        ),
        #{<<"id">> => Id, <<"routes">> => draft(Conn, Id), <<"previous_routes">> => Previous}
    end);
change(Action, Id, Data, Actor) when Action =:= reconcile; Action =:= statement ->
    reconcile(Action, Id, Data, Actor);
change(Action, Id, Data, Actor) when Action =:= publish_alias; Action =:= rollback_alias ->
    mutation(Action, Id, Actor, true, fun(Conn) ->
        Old = alias(Conn, Id),
        {Source, Candidates} =
            case Action of
                publish_alias ->
                    {null, [
                        maps:without([<<"alias_id">>, <<"status">>, <<"verified">>], R)
                     || R <- draft(Conn, Id), eligible(R)
                    ]};
                rollback_alias ->
                    Rev = positive(<<"revision">>, Data),
                    #{<<"candidates">> := Live} = one(
                        query_json(
                            Conn,
                            "SELECT ARRAY(SELECT item FROM jsonb_array_elements(v.candidates)\n"
                            "                         WITH ORDINALITY AS h(item,pos)\n"
                            "                         JOIN gatewong.channels c ON c.id=item->>'channel_id'\n"
                            "                         WHERE c.status='active' AND c.verified_version=c.config_version\n"
                            "                         ORDER BY pos) AS candidates\n"
                            "                     FROM gatewong.alias_revisions v WHERE alias_id=$1 AND revision=$2",
                            [Id, Rev]
                        )
                    ),
                    {Rev, Live}
            end,
        Candidates =/= [] orelse fail(no_eligible_routes),
        Revision =
            case maps:get(<<"current_revision">>, Old) of
                null -> 1;
                N -> N + 1
            end,
        New = row(
            Conn,
            "INSERT INTO gatewong.alias_revisions\n"
            "            (alias_id, revision, candidates, published_by, source_revision) VALUES ($1,$2,$3::text::jsonb,$4,$5) RETURNING *",
            [Id, Revision, json:encode(Candidates), Actor, Source]
        ),
        command(
            Conn,
            "UPDATE gatewong.aliases SET current_revision = $2, published = true WHERE id = $1",
            [Id, Revision]
        ),
        New#{<<"previous_revision">> => maps:get(<<"current_revision">>, Old)}
    end);
change(disable_alias, Id, _, Actor) ->
    mutation(disable_alias, Id, Actor, true, fun(Conn) ->
        Old = alias(Conn, Id),
        command(Conn, "UPDATE gatewong.aliases SET published = false WHERE id = $1", [Id]),
        (alias(Conn, Id))#{<<"previous_published">> => maps:get(<<"published">>, Old)}
    end).

%% @doc
%% 探测渠道：先在事务里推进探测世代并取出连接信息，再在锁外做网络探测，最后落定结果。
%% 探测期间配置版本或探测世代发生变化时抛 stale_probe。
%% @end
probe(Id, Actor) ->
    [{Url, Cipher, Nonce, KeyVersion, ConfigVersion, Generation, Protocol}] = transaction(fun(Conn) ->
        Sql =
            "UPDATE gatewong.channels SET probe_generation = probe_generation + 1 WHERE id = $1\n"
            "            RETURNING base_url, secret_ciphertext, secret_nonce, secret_key_version, config_version,\n"
            "                      probe_generation, protocol",
        one_check(rows(epgsql:equery(Conn, Sql, [Id])))
    end),
    Started = erlang:monotonic_time(millisecond),
    Failure = check_upstream(Id, Url, Cipher, Nonce, KeyVersion, Protocol),
    Latency = erlang:monotonic_time(millisecond) - Started,
    mutation(test_channel, Id, Actor, true, fun(Conn) ->
        require_change(
            Conn,
            "UPDATE gatewong.channels SET tested_at = now(), probe_error = $4, probe_until = NULL,\n"
            "            probe_generation = probe_generation + 1,\n"
            "            verified_version = CASE WHEN $4::text IS NULL THEN config_version ELSE NULL END,\n"
            "            status = CASE WHEN $4 IS NOT NULL AND status = 'active' THEN 'pending' ELSE status END\n"
            "            WHERE id = $1 AND config_version = $2 AND probe_generation = $3",
            [Id, ConfigVersion, Generation, Failure],
            stale_probe
        ),
        #{
            <<"id">> => Id,
            <<"ok">> => Failure =:= null,
            <<"latency_ms">> => Latency,
            <<"error">> =>
                case Failure of
                    null -> null;
                    _ -> Failure
                end,
            <<"channel">> => channel(Conn, Id)
        }
    end).

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% 探测一次上游可用性，返回 null（可用）或错误标识字符串。
%% 供后台巡检任务与渠道测试共用。
%% @end
check_upstream(Id, Url, Cipher, Nonce, KeyVersion, Protocol) ->
    probe_error(
        case gw_upstream:decrypt(Id, Cipher, Nonce, KeyVersion) of
            {ok, Secret} -> gw_upstream:probe(Url, Secret, Protocol);
            Error -> Error
        end
    ).

%%====================================================================
%% 内部函数
%%====================================================================

%% @doc
%% 把探测结果归一化成存储用的错误标识：成功为 null，HTTP 失败带状态码，其它取原因原子名。
%% @end
probe_error(ok) -> null;
probe_error({error, {http_status, Status}}) -> <<"http_", (integer_to_binary(Status))/binary>>;
probe_error({error, Reason}) -> atom_to_binary(Reason).

%% @doc
%% 在事务里执行一次目录变更：先锁住配置快照行，再运行写入函数、写审计记录，
%% 需要时刷新目录快照。
%% 目录变更与快照发布靠这把锁串行化；探测的网络 I/O 不在这把锁内。
%% @end
mutation(Action, Id, Actor, Refresh, Fun) ->
    transaction(fun(Conn) ->
        % 用配置快照行锁把目录变更与快照发布串行化；探测的网络 I/O 在这把锁之外。
        [{_}] = rows(
            epgsql:equery(
                Conn, "SELECT version FROM gatewong.snapshot WHERE singleton FOR UPDATE", []
            )
        ),
        {Result, Details} =
            case Fun(Conn) of
                {audited, Public, Audit} -> {Public, Audit};
                Value -> {Value, Value}
            end,
        command(
            Conn,
            "INSERT INTO gatewong.admin_audit (actor_id,action,object_id,details)\n"
            "            VALUES ($1,$2,$3,$4::text::jsonb)",
            [Actor, atom_to_binary(Action), audit_id(Id, Result), json:encode(Details)]
        ),
        case Refresh of
            true -> rows(epgsql:equery(Conn, "SELECT gatewong.refresh_catalog()", []));
            false -> ok
        end,
        Result
    end).

%% @doc
%% 取审计记录里的对象 ID：新建对象时用结果里的 id，其余动作沿用路径上的 Id。
%% @end
audit_id(undefined, #{<<"id">> := Id}) -> Id;
audit_id(Id, _) -> Id.

%% @doc
%% 执行事务并把失败原因转成统一的错误：目录错误原样抛出，其它回滚或不可用都转成 unavailable。
%% @end
transaction(Fun) ->
    case gw_db:transaction(admin, Fun) of
        {rollback, {catalog, Reason}} -> fail(Reason);
        {rollback, _} -> fail(unavailable);
        unavailable -> fail(unavailable);
        Result -> Result
    end.

%% @doc
%% 读取单个渠道的详情行，不存在时抛 not_found。
%% @end
channel(Conn, Id) ->
    one(query_json(Conn, "SELECT * FROM gatewong.channel_details WHERE id = $1", [Id])).

%% @doc
%% 读取单个别名的详情行，不存在时抛 not_found。
%% @end
alias(Conn, Id) ->
    one(query_json(Conn, "SELECT * FROM gatewong.aliases WHERE id = $1", [Id])).

%% @doc
%% 读取别名当前的草稿路由，按优先级与模型排序。
%% @end
draft(Conn, Id) ->
    query_json(
        Conn,
        "SELECT * FROM gatewong.draft_candidates WHERE alias_id = $1\n"
        "                      ORDER BY priority, channel_model_id",
        [Id]
    ).

%% @doc
%% 在给定连接上执行查询并逐行解码成映射列表。
%% @end
query_json(Conn, Sql, Params) ->
    [
        json:decode(Json)
     || {Json} <- rows(
            epgsql:equery(
                Conn,
                ["SELECT row_to_json(item)::text FROM (", Sql, ") AS item"],
                Params
            )
        )
    ].

%% @doc
%% 执行必须返回恰好一行的语句并解码成映射，返回零行或多行都视为异常。
%% @end
row(Conn, Sql, Params) ->
    Cte = ["WITH item AS (", Sql, ") SELECT row_to_json(item)::text FROM item"],
    [{Json}] = rows(epgsql:equery(Conn, Cte, Params)),
    json:decode(Json).

%% @doc
%% 执行可能返回零行的语句：有一行时解码返回，零行时抛 Conflict 指定的错误。
%% @end
row(Conn, Sql, Params, Conflict) ->
    Cte = ["WITH item AS (", Sql, ") SELECT row_to_json(item)::text FROM item"],
    case rows(epgsql:equery(Conn, Cte, Params)) of
        [{Json}] -> json:decode(Json);
        [] -> fail(Conflict)
    end.

%% @doc
%% 从 epgsql 返回值里取出结果行。
%% 三个子句分别处理：简单查询、参数化查询、以及出错时转成统一错误。
%% @end
rows({ok, _Columns, Rows}) -> Rows;
rows({ok, _Count, _Columns, Rows}) -> Rows;
rows(Error) -> db_error(Error).

%% @doc
%% 要求查询结果恰好一行：零行抛 not_found，一行原样返回。
%% @end
one_check([]) -> fail(not_found);
one_check([_] = Rows) -> Rows.

%% @doc
%% 执行不返回结果集的语句，返回受影响行数；出错时转成统一错误。
%% @end
command(Conn, Sql, Params) ->
    case epgsql:equery(Conn, Sql, Params) of
        {ok, Count} -> Count;
        Error -> db_error(Error)
    end.

%% @doc
%% 执行更新或删除并要求恰好影响一行，影响零行时抛 Conflict 指定的错误。
%% @end
require_change(Conn, Sql, Params, Conflict) ->
    case command(Conn, Sql, Params) of
        1 -> ok;
        0 -> fail(Conflict)
    end.

%% @doc
%% 把数据库错误码映射成统一错误：唯一约束冲突为 duplicate，外键冲突为 invalid_reference，
%% 其余一律为 unavailable。
%% @end
db_error({error, {error, _, <<"23505">>, _, _, _}}) -> fail(duplicate);
db_error({error, {error, _, <<"23503">>, _, _, _}}) -> fail(invalid_reference);
db_error(_) -> fail(unavailable).

%% @doc
%% 取出必填字段并按长度上限校验，缺失或非法时抛 invalid_payload。
%% @end
field(Key, Data, Limit) -> text(maps:get(Key, Data, undefined), Limit).

%% @doc
%% 校验字符串：必须是非空二进制、不超过长度上限且不含 NUL 字节，否则抛 invalid_payload。
%% @end
text(Value, Limit) when is_binary(Value), byte_size(Value) > 0, byte_size(Value) =< Limit ->
    case binary:match(Value, <<0>>) of
        nomatch -> Value;
        _ -> fail(invalid_payload)
    end;
text(_, _) ->
    fail(invalid_payload).

%% @doc
%% 可选字段处理：字段存在时交给 Validate 校验，缺失时返回 null。
%% @end
optional(Key, Data, Validate) ->
    case maps:find(Key, Data) of
        {ok, Value} -> Validate(Value);
        error -> null
    end.

%% @doc
%% 校验协议字段，默认 openai_compatible；不在支持列表内时抛 unsupported_protocol。
%% @end
validate_protocol(Data) ->
    Protocol = maps:get(<<"protocol">>, Data, <<"openai_compatible">>),
    true = lists:member(Protocol, gw_provider:protocols()) orelse fail(unsupported_protocol),
    Protocol.

%% @doc
%% 校验计费模式，只接受 metered 与 subscription，其它抛 invalid_payload。
%% @end
billing(<<"metered">>) -> <<"metered">>;
billing(<<"subscription">>) -> <<"subscription">>;
billing(_) -> fail(invalid_payload).

%% @doc
%% 加密渠道密钥，失败时把原因转成统一错误。
%% @end
seal(Id, Data) ->
    case gw_upstream:encrypt(Id, maps:get(<<"secret">>, Data, undefined)) of
        {error, Reason} -> fail(Reason);
        Value -> Value
    end.

%% @doc
%% 校验别名命名规则：字母数字开头，其后可为字母数字、点、下划线或连字符。
%% @end
validate_alias(Name) ->
    case re:run(Name, <<"\\A[A-Za-z0-9][A-Za-z0-9_.-]*\\z">>, [{capture, none}]) of
        match -> match;
        _ -> fail(invalid_payload)
    end.

%% @doc
%% 校验路由列表：最多 100 条，每条含渠道模型 ID、非负优先级与正权重。
%% @end
validate_routes(Routes) when is_list(Routes), length(Routes) =< 100 ->
    lists:map(
        fun
            (#{<<"channel_model_id">> := Id, <<"priority">> := P, <<"weight">> := W}) when
                is_integer(P), P >= 0, P =< 2147483647, is_integer(W), W > 0, W =< 2147483647
            ->
                #{channel_model_id => text(Id, 64), priority => P, weight => W};
            (_) ->
                fail(invalid_payload)
        end,
        Routes
    );
validate_routes(_) ->
    fail(invalid_payload).

%% @doc
%% 解开 {ok, 值} / {error, 原因} 的返回值，出错时转成统一错误。
%% @end
unwrap({ok, Value}) -> Value;
unwrap({error, Reason}) -> fail(Reason).

%% @doc
%% 抛出目录错误，由 protect/1 统一转成 {error, 原因}。
%% @end
fail(Reason) -> throw({catalog, Reason}).

%% @doc
%% 读取身份配置，返回 {租户, schema}；配置不可用时抛 unavailable。
%% @end
identity() ->
    case gw_admin_auth:identity_config() of
        {ok, Tenant, Schema} -> {Tenant, Schema};
        _ -> fail(unavailable)
    end.

%% @doc
%% 生成新的访问密钥，返回 {完整令牌, 用于展示的 11 位前缀, sha256 摘要}。
%% @end
credential() ->
    Random = base64:encode(crypto:strong_rand_bytes(32), #{mode => urlsafe, padding => false}),
    Token = <<"gw_", Random/binary>>,
    {Token, binary:part(Token, 0, 11), crypto:hash(sha256, Token)}.

%% @doc
%% 归一化时间字段：null 原样返回，RFC3339 字符串解析后重新格式化为 UTC。
%% 三个子句分别处理：null、合法字符串、以及非法输入。
%% @end
expiry(null) ->
    null;
expiry(Value) when is_binary(Value), byte_size(Value) =< 40 ->
    try
        Seconds = calendar:rfc3339_to_system_time(binary_to_list(Value)),
        list_to_binary(calendar:system_time_to_rfc3339(Seconds, [{offset, "Z"}]))
    catch
        error:_ -> fail(invalid_expiry)
    end;
expiry(_) ->
    fail(invalid_expiry).

%% @doc
%% 校验密钥归属人：必须是该租户下未删除且状态正常的用户，否则抛 invalid_owner。
%% @end
validate_owner(Conn, Tenant, Schema, Owner) ->
    Sql = [
        "SELECT id FROM ",
        Schema,
        ".eadm_user WHERE tenantid = $1 AND id = $2\n"
        "            AND userstatus = 0 AND NOT deleted"
    ],
    case rows(epgsql:equery(Conn, Sql, [Tenant, Owner])) of
        [{Owner}] -> ok;
        _ -> fail(invalid_owner)
    end.

%% @doc
%% 读取密钥详情行，不存在时抛 not_found。
%% @end
key_info(Conn, Tenant, Id) ->
    one(
        query_json(
            Conn,
            "SELECT * FROM gatewong.key_details WHERE tenant_id = $1 AND id = $2",
            [Tenant, Id]
        )
    ).

%% @doc
%% 读取密钥详情并要求它处于激活状态，否则抛 inactive_key。
%% @end
active_key(Conn, Tenant, Id) ->
    case key_info(Conn, Tenant, Id) of
        #{<<"active">> := true} = Key -> Key;
        _ -> fail(inactive_key)
    end.

%% @doc
%% 替换密钥的授权别名集合：先清空再按已发布且有当前修订的别名重建，
%% 数量不符说明存在无效别名。两个字句分别处理合法列表与非法输入。
%% @end
set_grants(Conn, Id, #{<<"alias_ids">> := Grants}) when is_list(Grants), length(Grants) =< 100 ->
    Ids = lists:usort([text(Alias, 32) || Alias <- Grants]),
    command(Conn, "DELETE FROM gatewong.key_aliases WHERE key_id = $1", [Id]),
    Count = command(
        Conn,
        "INSERT INTO gatewong.key_aliases (key_id, alias_id)\n"
        "        SELECT $1, id FROM gatewong.aliases WHERE published AND current_revision IS NOT NULL\n"
        "        AND id IN (SELECT jsonb_array_elements_text($2::text::jsonb))",
        [Id, json:encode(Ids)]
    ),
    Count =:= length(Ids) orelse fail(invalid_alias);
set_grants(_, _, _) ->
    fail(invalid_payload).

%% @doc
%% 校验令牌上界：出现的每个上界都必须是 1 到 10 亿之间的整数，否则抛 invalid_bounds。
%% @end
validate_bounds(Caps) ->
    Bounds = maps:with([<<"input_token_bound">>, <<"output_token_bound">>], Caps),
    lists:all(
        fun(N) -> is_integer(N) andalso N > 0 andalso N =< 1000000000 end,
        maps:values(Bounds)
    ) orelse fail(invalid_bounds).

%% @doc
%% 取出必须为正整数的字段，缺失或越界时抛 invalid_payload。
%% @end
positive(Key, Data) ->
    case maps:get(Key, Data, null) of
        N when is_integer(N), N > 0, N =< 2147483647 -> N;
        _ -> fail(invalid_payload)
    end.

%% @doc
%% 把请求 ID 转成正整数。
%% 两个字句分别处理：二进制转整数、以及非二进制输入，非法时都抛 invalid_payload。
%% @end
request_id(Value) when is_binary(Value) ->
    try binary_to_integer(Value) of
        N when N > 0 -> N;
        _ -> fail(invalid_payload)
    catch
        error:badarg -> fail(invalid_payload)
    end;
request_id(_) ->
    fail(invalid_payload).

%% @doc
%% 对账与导入对账单：锁定尝试行后按动作写入对账单或更正记录，并重算预算。
%% 已在同一金额与凭证上重复提交时直接返回现有结果，金额或币种不一致则抛 correction_conflict。
%% @end
reconcile(Action, Id, Data, Actor) ->
    {Tenant, _} = identity(),
    Request = request_id(Id),
    Seq = positive(<<"seq">>, Data),
    Currency = field(<<"currency">>, Data, 3),
    Amount = field(<<"amount">>, Data, 29),
    Evidence = field(<<"evidence">>, Data, 100),
    lists:foreach(
        fun({Value, Pattern}) ->
            re:run(Value, Pattern, [{capture, none}]) =:= match orelse fail(invalid_payload)
        end,
        [
            {Currency, "^[A-Z]{3}$"},
            {Amount, "^[0-9]{1,20}([.][0-9]{1,8})?$"},
            {Evidence, "^[a-zA-Z0-9_./:-]+$"}
        ]
    ),
    transaction(fun(Conn) ->
        % 与 gw_ledger 用同一把锁；等待后在新语句里重新读取案件。
        Params = [Request, Seq, Tenant],
        one_check(
            rows(
                epgsql:equery(
                    Conn,
                    "SELECT a.seq FROM gatewong.attempts a\n"
                    "            JOIN gatewong.requests r ON r.id=a.request_id JOIN gatewong.api_keys k ON k.id=r.key_id\n"
                    "            WHERE a.request_id=$1 AND a.seq=$2 AND k.tenant_id=$3 FOR UPDATE OF a",
                    Params
                )
            )
        ),
        Read = fun() ->
            one(
                query_json(
                    Conn,
                    "SELECT * FROM gatewong.reconciliation\n"
                    "            WHERE request_id=$1 AND seq=$2 AND tenant_id=$3",
                    Params
                )
            )
        end,
        Case = Read(),
        case {Action, maps:get(<<"confirmed_amount">>, Case)} of
            {statement, _} ->
                import_line(
                    Conn,
                    Request,
                    Seq,
                    field(<<"channel_id">>, Data, 32),
                    Currency,
                    Amount,
                    Evidence,
                    Actor,
                    Case
                );
            {reconcile, null} ->
                pending_line(Conn, Request, Seq, Currency, Amount, Evidence),
                Expected = maps:get(<<"currency">>, Case),
                (Expected =:= null orelse Expected =:= Currency) orelse fail(invalid_currency),
                command(
                    Conn,
                    "INSERT INTO gatewong.corrections\n"
                    "                    (request_id,seq,currency,amount,evidence,actor_id) VALUES ($1,$2,$3,$4::text::numeric,$5,$6)",
                    [Request, Seq, Currency, Amount, Evidence, Actor]
                ),
                gw_budget:correct(Conn, Request, Seq),
                close_orphan(Conn, Request, Seq),
                Result = Read(),
                command(
                    Conn,
                    "INSERT INTO gatewong.admin_audit(actor_id,action,object_id,details)\n"
                    "                    VALUES ($1,'reconcile',$2,$3::text::jsonb)",
                    [Actor, Request, json:encode(Result)]
                ),
                Result;
            _ ->
                case
                    rows(
                        epgsql:equery(
                            Conn,
                            "SELECT 1 FROM gatewong.corrections WHERE\n"
                            "                    request_id=$1 AND seq=$2 AND currency=$3 AND amount=$4::text::numeric AND evidence=$5",
                            [Request, Seq, Currency, Amount, Evidence]
                        )
                    )
                of
                    [_] -> Case;
                    [] -> fail(correction_conflict)
                end
        end
    end).

%% @doc
%% 把仍在运行的孤儿尝试标记为中断，并补一条无价的采购成本记录。
%% 只关闭没有更新尝试的请求。
%% @end
close_orphan(Conn, Id, Seq) ->
    case
        command(
            Conn,
            "UPDATE gatewong.attempts SET status='interrupted',finished_at=now(),\n"
            "            failure_reason='orphaned' WHERE request_id=$1 AND seq=$2 AND finished_at IS NULL",
            [Id, Seq]
        )
    of
        0 ->
            ok;
        1 ->
            command(
                Conn,
                "INSERT INTO gatewong.cost_entries(request_id,seq,kind,status,currency,version_id)\n"
                "                SELECT request_id,seq,'purchase','NO_USAGE',purchase_price->>'currency',purchase_price->>'version_id'\n"
                "                FROM gatewong.attempts WHERE request_id=$1 AND seq=$2 ON CONFLICT DO NOTHING",
                [Id, Seq]
            ),
            command(
                Conn,
                "UPDATE gatewong.requests SET status='interrupted' WHERE id=$1 AND status='running'\n"
                "                AND NOT EXISTS (SELECT 1 FROM gatewong.attempts WHERE request_id=$1 AND seq>$2)",
                [Id, Seq]
            )
    end.

%% @doc
%% 校验对账单明细与本次提交的币种、金额、凭证一致；不一致时抛 correction_conflict。
%% @end
pending_line(Conn, Id, Seq, Currency, Amount, Evidence) ->
    case
        rows(
            epgsql:equery(
                Conn,
                "SELECT currency=$3 AND amount=$4::text::numeric AND evidence=$5\n"
                "        FROM gatewong.statement_lines WHERE request_id=$1 AND seq=$2",
                [Id, Seq, Currency, Amount, Evidence]
            )
        )
    of
        [{false}] -> fail(correction_conflict);
        Other -> Other
    end.

%% @doc
%% 导入一条对账单：校验渠道模型归属与币种后，写入对账单明细并记审计。
%% 已存在完全一致的明细时直接返回结果，金额已确认则抛 correction_conflict。
%% @end
import_line(Conn, Id, Seq, Channel, Currency, Amount, Evidence, Actor, Case) ->
    #{<<"channel_model_id">> := Model, <<"currency">> := Expected} = Case,
    one_check(
        rows(
            epgsql:equery(
                Conn,
                "SELECT 1 FROM gatewong.channel_models WHERE id=$1 AND channel_id=$2",
                [Model, Channel]
            )
        )
    ),
    (Expected =:= null orelse Expected =:= Currency) orelse fail(invalid_currency),
    Result = #{request_id => Id, seq => Seq, channel_id => Channel, evidence => Evidence},
    case pending_line(Conn, Id, Seq, Currency, Amount, Evidence) of
        [{true}] ->
            Result;
        [] ->
            maps:get(<<"confirmed_amount">>, Case) =:= null orelse fail(correction_conflict),
            command(
                Conn,
                "INSERT INTO gatewong.statement_lines\n"
                "                (request_id,seq,channel_id,currency,amount,evidence,actor_id)\n"
                "                VALUES ($1,$2,$3,$4,$5::text::numeric,$6,$7)",
                [Id, Seq, Channel, Currency, Amount, Evidence, Actor]
            ),
            command(
                Conn,
                "INSERT INTO gatewong.admin_audit(actor_id,action,object_id,details)\n"
                "                VALUES ($1,'import_statement',$2,$3::text::jsonb)",
                [Actor, Id, json:encode(Result)]
            ),
            Result
    end.
