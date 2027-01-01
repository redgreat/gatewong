%%%-------------------------------------------------------------------
%%% @author wangcw
%%% @copyright (C) 2024, REDGREAT
%%% @doc
%%%
%%% 管理台身份认证：登录、会话校验、登出，以及按角色划分管理权限。
%%%
%%% @end
%%% Created : 2026-12-27 15:28:21
%%%-------------------------------------------------------------------
-module(gw_admin_auth).
-author("wangcw").

%%%===================================================================
%%% 导出
%%%===================================================================
-export([login/2, session/1, logout/2, identity_config/0]).

%%%===================================================================
%%% 宏定义
%%%===================================================================
-define(SESSION_SECONDS, 28800).

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% 用登录名和密码换取会话令牌。
%% 返回 {ok, 令牌, 有效期秒数, 用户映射}；身份配置或密钥缺失时返回 {error, unavailable}。
%% @end
login(Login, Password) ->
    case {identity_config(), os:getenv("GW_EADM_SECRET_KEY")} of
        {{ok, Tenant, Schema}, Secret} when is_list(Secret), Secret =/= "" ->
            authenticate(Tenant, Schema, Login, Password, list_to_binary(Secret));
        _ ->
            {error, unavailable}
    end.

%%====================================================================
%% 内部函数
%%====================================================================

%% @doc
%% 查库比对登录名与密码摘要，成功后建立会话。
%% 只有用户状态为 0 且未删除的唯一一行才算凭证有效，其余情况一律回 {error, unauthenticated}。
%% @end
authenticate(Tenant, Schema, Login, Password, Secret) ->
    Sql = [
        "SELECT id, passwd, userstatus, deleted FROM ",
        Schema,
        ".eadm_user WHERE tenantid = $1 AND loginname = $2 LIMIT 2"
    ],
    case gw_db:query(admin, Sql, [Tenant, Login]) of
        {ok, _, [{Id, Stored, 0, false}]} ->
            case verify(Password, Stored, Secret) of
                true ->
                    case identity(Tenant, Schema, Id) of
                        {ok, User} -> create_session(Tenant, User);
                        Error -> Error
                    end;
                false ->
                    {error, unauthenticated}
            end;
        {ok, _, _} ->
            {error, unauthenticated};
        _ ->
            {error, unavailable}
    end.

%% @doc
%% 校验密码：把密钥与密码拼接后取 sha256，与库里 base64 编码的摘要做定长比较。
%% 摘要长度不是 32 字节或 base64 解码失败都视为不匹配。
%% @end
verify(Password, Stored, Secret) ->
    try base64:decode(Stored) of
        Digest when byte_size(Digest) =:= 32 ->
            crypto:hash_equals(crypto:hash(sha256, <<Secret/binary, Password/binary>>), Digest);
        _ ->
            false
    catch
        error:_ -> false
    end.

%% @doc
%% 生成随机会话令牌与 CSRF 令牌并写入 admin_sessions 表。
%% 返回 {ok, 令牌, 有效期秒数, 带 csrf_token 的用户映射}。
%% @end
create_session(Tenant, #{id := Id} = User) ->
    Token = random_token(),
    CSRF = random_token(),
    Sql =
        "INSERT INTO gatewong.admin_sessions\n"
        "           (token_digest, user_id, tenant_id, csrf_token, expires_at)\n"
        "           VALUES ($1, $2, $3, $4, now() + $5::integer * interval '1 second')",
    case gw_db:query(admin, Sql, [digest(Token), Id, Tenant, CSRF, ?SESSION_SECONDS]) of
        {ok, 1} -> {ok, Token, ?SESSION_SECONDS, User#{csrf_token => CSRF}};
        _ -> {error, unavailable}
    end.

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% 校验会话令牌。
%% 令牌必须是 43 位二进制；查到的用户信息见 load_session/3。
%% @end
session(Token) when is_binary(Token), byte_size(Token) =:= 43 ->
    case identity_config() of
        {ok, Tenant, Schema} -> load_session(Token, Tenant, Schema);
        _ -> {error, unavailable}
    end;
session(_) ->
    {error, unauthenticated}.

%%====================================================================
%% 内部函数
%%====================================================================

%% @doc
%% 按令牌摘要查出未过期会话及其用户、角色，返回用户映射。
%% 查不到会话返回 {error, unauthenticated}，查库失败返回 {error, unavailable}。
%% @end
load_session(Token, Tenant, Schema) ->
    Sql = [
        "SELECT u.id, u.loginname, u.username, s.csrf_token, r.id\n"
        "            FROM gatewong.admin_sessions s JOIN ",
        Schema,
        ".eadm_user u\n"
        "              ON u.id = s.user_id AND u.tenantid = s.tenant_id",
        role_join(Schema),
        " WHERE s.token_digest = $1 AND s.tenant_id = $2 AND s.expires_at > now()\n"
        "             AND u.userstatus = 0 AND NOT u.deleted"
    ],
    case gw_db:query(admin, Sql, [digest(Token), Tenant]) of
        {ok, _, []} ->
            {error, unauthenticated};
        {ok, _, [{Id, Login, Name, CSRF, _} | _] = Rows} ->
            user(Id, Login, Name, [Role || {_, _, _, _, Role} <- Rows], #{csrf_token => CSRF});
        _ ->
            {error, unavailable}
    end.

%% @doc
%% 按用户 ID 查出用户及其角色，用于登录后建立会话。
%% 返回用户映射，用户不存在时返回 {error, unauthenticated}。
%% @end
identity(Tenant, Schema, Id) ->
    Sql = [
        "SELECT u.id, u.loginname, u.username, r.id FROM ",
        Schema,
        ".eadm_user u",
        role_join(Schema),
        " WHERE u.id = $1 AND u.tenantid = $2 AND u.userstatus = 0 AND NOT u.deleted"
    ],
    case gw_db:query(admin, Sql, [Id, Tenant]) of
        {ok, _, []} ->
            {error, unauthenticated};
        {ok, _, [{Id, Login, Name, _} | _] = Rows} ->
            user(Id, Login, Name, [Role || {_, _, _, Role} <- Rows], #{});
        _ ->
            {error, unavailable}
    end.

%% @doc
%% 生成角色表的两段 LEFT JOIN 片段，把用户角色拼进主查询。
%% 参数 Schema 是已加引号的 schema 名。
%% @end
role_join(Schema) ->
    [
        " LEFT JOIN ",
        Schema,
        ".eadm_userrole ur ON ur.userid = u.id AND NOT ur.deleted",
        " LEFT JOIN ",
        Schema,
        ".eadm_role r ON r.id = ur.roleid AND r.rolestatus = 0 AND NOT r.deleted"
    ].

%% @doc
%% 把查到的用户字段与角色等级组装成用户映射。
%% 角色不在任何允许清单内时返回 {error, forbidden}。
%% @end
user(Id, Login, Name, Roles, Extra) ->
    case permission(Roles) of
        denied -> {error, forbidden};
        Level -> {ok, Extra#{id => Id, loginname => Login, username => Name, role => Level}}
    end.

%% @doc
%% 按角色 ID 判定权限等级：命中管理清单为 admin，命中只读清单为 readonly，否则 denied。
%% @end
permission(Roles) ->
    Admin = role_ids("GW_EADM_ADMIN_ROLES"),
    ReadOnly = role_ids("GW_EADM_READONLY_ROLES"),
    case
        {
            lists:any(fun(Role) -> lists:member(Role, Admin) end, Roles),
            lists:any(fun(Role) -> lists:member(Role, ReadOnly) end, Roles)
        }
    of
        {true, _} -> admin;
        {false, true} -> readonly;
        _ -> denied
    end.

%% @doc
%% 从逗号分隔的环境变量里解析出角色 ID 列表，只保留长度恰好 12 位的项。
%% @end
role_ids(Key) ->
    [
        list_to_binary(Id)
     || Value <- string:split(os:getenv(Key, ""), ",", all),
        Id <- [string:trim(Value)],
        length(Id) =:= 12
    ].

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% 读取身份配置：租户 ID 必须是 12 位，schema 名必须是合法标识符。
%% 返回 {ok, 租户, 带引号的 schema 片段}，配置不合法时返回 {error, unavailable}。
%% @end
identity_config() ->
    Tenant = os:getenv("GW_EADM_TENANT", ""),
    Schema = os:getenv("GW_EADM_SCHEMA", "public"),
    case {length(Tenant), re:run(Schema, "\\A[a-zA-Z_][a-zA-Z0-9_]{0,62}\\z", [{capture, none}])} of
        {12, match} -> {ok, list_to_binary(Tenant), [$", Schema, $"]};
        _ -> {error, unavailable}
    end.

%% @doc
%% 登出：按令牌摘要与 CSRF 令牌删除会话。
%% 三个子句分别处理：CSRF 匹配则删除成功、令牌合法但 CSRF 不符返回 {error, csrf}、
%% 令牌形状不合法返回 {error, unauthenticated}。
%% @end
logout(Token, CSRF) when
    is_binary(Token),
    byte_size(Token) =:= 43,
    is_binary(CSRF),
    byte_size(CSRF) =:= 43
->
    Sql =
        "WITH removed AS (DELETE FROM gatewong.admin_sessions"
        " WHERE token_digest=$1 AND csrf_token=$2 AND expires_at>now() RETURNING 1)"
        " SELECT EXISTS(SELECT FROM removed), EXISTS(SELECT FROM gatewong.admin_sessions"
        " WHERE token_digest=$1 AND expires_at>now())",
    case gw_db:query(admin, Sql, [digest(Token), CSRF]) of
        {ok, _, [{true, _}]} -> ok;
        {ok, _, [{false, true}]} -> {error, csrf};
        {ok, _, [{false, false}]} -> {error, unauthenticated};
        _ -> {error, unavailable}
    end;
logout(Token, _) when is_binary(Token), byte_size(Token) =:= 43 ->
    {error, csrf};
logout(_, _) ->
    {error, unauthenticated}.

%%====================================================================
%% 内部函数
%%====================================================================

%% @doc
%% 生成 32 字节随机数并编码成 43 位 URL 安全令牌。
%% @end
random_token() ->
    base64:encode(crypto:strong_rand_bytes(32), #{mode => urlsafe, padding => false}).

%% @doc
%% 计算令牌的 sha256 摘要，库里只存摘要不存原文。
%% @end
digest(Token) ->
    crypto:hash(sha256, Token).
