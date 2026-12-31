-module(gw_catalog_util).
-author("wangcw").

-export([
    eligible/1,
    active_key/3,
    alias/2,
    audit_id/2,
    billing/1,
    channel/2,
    command/3,
    credential/0,
    db_error/1,
    draft/2,
    expiry/1,
    fail/1,
    field/3,
    identity/0,
    key_info/3,
    list/2,
    mutation/5,
    one/1,
    one_check/1,
    optional/3,
    positive/2,
    query_json/3,
    request_id/1,
    require_change/4,
    row/3, row/4,
    rows/1,
    seal/2,
    set_grants/3,
    text/2,
    transaction/1,
    unwrap/1,
    validate_alias/1,
    validate_bounds/1,
    validate_owner/4,
    validate_protocol/1,
    validate_routes/1
]).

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
-spec db_error(term()) -> no_return().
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
%% 判断候选路由是否可用：渠道必须已激活且当前配置版本已通过验证。
%% @end
eligible(#{<<"status">> := <<"active">>, <<"verified">> := true}) -> true;
eligible(_) -> false.
