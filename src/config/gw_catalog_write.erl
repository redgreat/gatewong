%%-------------------------------------------------------------------
%% @author wangcw
%% @copyright (C) 2024, REDGREAT
%% @doc
%%
%% 配置目录的写入与对账：密钥、费率、渠道、别名等变更，以及对账与账单导入。
%%
%% @end
%% Created : 2026-12-30 10:00:00
%%-------------------------------------------------------------------
-module(gw_catalog_write).
-author("wangcw").

-export([handle/4]).

-import(gw_catalog_util, [
    mutation/5,
    audit_id/2,
    transaction/1,
    channel/2,
    alias/2,
    draft/2,
    query_json/3,
    row/3, row/4,
    rows/1,
    one_check/1,
    command/3,
    require_change/4,
    db_error/1,
    field/3,
    text/2,
    optional/3,
    validate_protocol/1,
    billing/1,
    seal/2,
    validate_alias/1,
    validate_routes/1,
    unwrap/1,
    fail/1,
    identity/0,
    credential/0,
    expiry/1,
    validate_owner/4,
    key_info/3,
    active_key/3,
    set_grants/3,
    validate_bounds/1,
    positive/2,
    request_id/1,
    list/2,
    one/1,
    eligible/1
]).

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% 写入入口：按动作分发到具体变更子句。
%% @end
handle(Action, Id, Data, Actor) ->
    change(Action, Id, Data, Actor).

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
    Billing = optional(<<"billing_mode">>, Data, fun(Value) -> billing(Value) end),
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
