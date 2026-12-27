-module(gw_admin_auth).
-export([login/2, session/1, logout/2, identity_config/0]).

-define(SESSION_SECONDS, 28800).

login(Login, Password) ->
    case {identity_config(), os:getenv("GW_EADM_SECRET_KEY")} of
        {{ok, Tenant, Schema}, Secret} when is_list(Secret), Secret =/= "" ->
            authenticate(Tenant, Schema, Login, Password, list_to_binary(Secret));
        _ -> {error, unavailable}
    end.

authenticate(Tenant, Schema, Login, Password, Secret) ->
    Sql = ["SELECT id, passwd, userstatus, deleted FROM ", Schema,
           ".eadm_user WHERE tenantid = $1 AND loginname = $2 LIMIT 2"],
    case gw_db:query(Sql, [Tenant, Login]) of
        {ok, _, [{Id, Stored, 0, false}]} ->
            case verify(Password, Stored, Secret) of
                true ->
                    case identity(Tenant, Schema, Id) of
                        {ok, User} -> create_session(Tenant, User);
                        Error -> Error
                    end;
                false -> {error, unauthenticated}
            end;
        {ok, _, _} -> {error, unauthenticated};
        _ -> {error, unavailable}
    end.

verify(Password, Stored, Secret) ->
    try base64:decode(Stored) of
        Digest when byte_size(Digest) =:= 32 ->
            crypto:hash_equals(crypto:hash(sha256, <<Secret/binary, Password/binary>>), Digest);
        _ -> false
    catch
        error:_ -> false
    end.

create_session(Tenant, #{id := Id} = User) ->
    Token = random_token(),
    CSRF = random_token(),
    Sql = "INSERT INTO gatewong.admin_sessions
           (token_digest, user_id, tenant_id, csrf_token, expires_at)
           VALUES ($1, $2, $3, $4, now() + $5::integer * interval '1 second')",
    case gw_db:query(Sql, [digest(Token), Id, Tenant, CSRF, ?SESSION_SECONDS]) of
        {ok, 1} -> {ok, Token, ?SESSION_SECONDS, User#{csrf_token => CSRF}};
        _ -> {error, unavailable}
    end.

session(Token) when is_binary(Token), byte_size(Token) =:= 43 ->
    case identity_config() of
        {ok, Tenant, Schema} -> load_session(Token, Tenant, Schema);
        _ -> {error, unavailable}
    end;
session(_) ->
    {error, unauthenticated}.

load_session(Token, Tenant, Schema) ->
    Sql = ["SELECT u.id, u.loginname, u.username, s.csrf_token, r.id
            FROM gatewong.admin_sessions s JOIN ", Schema, ".eadm_user u
              ON u.id = s.user_id AND u.tenantid = s.tenant_id",
            role_join(Schema),
           " WHERE s.token_digest = $1 AND s.tenant_id = $2 AND s.expires_at > now()
             AND u.userstatus = 0 AND NOT u.deleted"],
    case gw_db:query(Sql, [digest(Token), Tenant]) of
        {ok, _, []} -> {error, unauthenticated};
        {ok, _, [{Id, Login, Name, CSRF, _} | _] = Rows} ->
            user(Id, Login, Name, [Role || {_, _, _, _, Role} <- Rows], #{csrf_token => CSRF});
        _ -> {error, unavailable}
    end.

identity(Tenant, Schema, Id) ->
    Sql = ["SELECT u.id, u.loginname, u.username, r.id FROM ", Schema, ".eadm_user u",
           role_join(Schema),
           " WHERE u.id = $1 AND u.tenantid = $2 AND u.userstatus = 0 AND NOT u.deleted"],
    case gw_db:query(Sql, [Id, Tenant]) of
        {ok, _, []} -> {error, unauthenticated};
        {ok, _, [{Id, Login, Name, _} | _] = Rows} ->
            user(Id, Login, Name, [Role || {_, _, _, Role} <- Rows], #{});
        _ -> {error, unavailable}
    end.

role_join(Schema) ->
    [" LEFT JOIN ", Schema, ".eadm_userrole ur ON ur.userid = u.id AND NOT ur.deleted",
     " LEFT JOIN ", Schema, ".eadm_role r ON r.id = ur.roleid AND r.rolestatus = 0 AND NOT r.deleted"].

user(Id, Login, Name, Roles, Extra) ->
    case permission(Roles) of
        denied -> {error, forbidden};
        Level -> {ok, Extra#{id => Id, loginname => Login, username => Name, role => Level}}
    end.

permission(Roles) ->
    Admin = role_ids("GW_EADM_ADMIN_ROLES"),
    ReadOnly = role_ids("GW_EADM_READONLY_ROLES"),
    case {lists:any(fun(Role) -> lists:member(Role, Admin) end, Roles),
          lists:any(fun(Role) -> lists:member(Role, ReadOnly) end, Roles)} of
        {true, _} -> admin;
        {false, true} -> readonly;
        _ -> denied
    end.

role_ids(Key) ->
    [list_to_binary(Id) || Value <- string:split(os:getenv(Key, ""), ",", all),
                         Id <- [string:trim(Value)], length(Id) =:= 12].

identity_config() ->
    Tenant = os:getenv("GW_EADM_TENANT", ""),
    Schema = os:getenv("GW_EADM_SCHEMA", "public"),
    case {length(Tenant), re:run(Schema, "\\A[a-zA-Z_][a-zA-Z0-9_]{0,62}\\z", [{capture, none}])} of
        {12, match} -> {ok, list_to_binary(Tenant), [$", Schema, $"]};
        _ -> {error, unavailable}
    end.

logout(Token, CSRF) when is_binary(Token), byte_size(Token) =:= 43,
                         is_binary(CSRF), byte_size(CSRF) =:= 43 ->
    Sql = "DELETE FROM gatewong.admin_sessions
           WHERE token_digest = $1 AND csrf_token = $2 AND expires_at > now()",
    case gw_db:query(Sql, [digest(Token), CSRF]) of
        {ok, 1} -> ok;
        {ok, 0} -> {error, csrf};
        _ -> {error, unavailable}
    end;
logout(Token, _) when is_binary(Token), byte_size(Token) =:= 43 ->
    {error, csrf};
logout(_, _) ->
    {error, unauthenticated}.

random_token() ->
    base64:encode(crypto:strong_rand_bytes(32), #{mode => urlsafe, padding => false}).

digest(Token) ->
    crypto:hash(sha256, Token).
