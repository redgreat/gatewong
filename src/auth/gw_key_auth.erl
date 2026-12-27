%%%-------------------------------------------------------------------
%%% @author wangcw
%%% @copyright (C) 2024, REDGREAT
%%% @doc
%%%
%%% 访问密钥鉴权：从 Authorization 头取出 gw_ 前缀的密钥，查库换取可用模型清单。
%%%
%%% @end
%%% Created : 2026-12-27 15:28:21
%%%-------------------------------------------------------------------
-module(gw_key_auth).
-author("wangcw").

%%%===================================================================
%%% 导出
%%%===================================================================
-export([lookup_request/1]).

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% 从 Cowboy 请求里解析 Authorization 头并鉴权。
%% 头缺失或格式非法时按无效凭证处理，返回 invalid。
%% @end
lookup_request(Req) ->
    Auth =
        try
            cowboy_req:parse_header(<<"authorization">>, Req)
        catch
            exit:_ -> undefined
        end,
    lookup(Auth).

%%====================================================================
%% 内部函数
%%====================================================================

%% @doc
%% 校验 bearer 令牌的形状：必须是 gw_ 前缀加 43 位 URL 安全字符。
%% 形状合法时算出 sha256 摘要去查库，否则直接返回 invalid。
%% @end
lookup({bearer, <<"gw_", Random:43/binary>> = Token}) ->
    case re:run(Random, <<"[^A-Za-z0-9_-]">>, [{capture, none}]) of
        nomatch -> authorized_models(crypto:hash(sha256, Token));
        match -> invalid
    end;
lookup(_) ->
    invalid.

%% @doc
%% 按密钥摘要查出该密钥被授予的别名清单。
%% 返回 {ok, 列名, 行列表}；身份配置缺失时返回 unavailable。
%% @end
authorized_models(Digest) ->
    case gw_admin_auth:identity_config() of
        {ok, Tenant, Schema} ->
            % 外层连接用于区分「授权集合为空」和「凭证无效」两种情况。
            Sql = [
                "SELECT allowed.name, allowed.created, k.id, k.owner_id, allowed.id, allowed.current_revision FROM gatewong.api_keys k JOIN ",
                Schema,
                ".eadm_user u ON u.id = k.owner_id AND u.tenantid = k.tenant_id\n"
                "                    LEFT JOIN LATERAL (\n"
                "                        SELECT a.name, a.id, a.current_revision, floor(extract(epoch FROM rev.published_at))::bigint AS created\n"
                "                        FROM gatewong.key_aliases ka JOIN gatewong.aliases a ON a.id = ka.alias_id\n"
                "                        JOIN gatewong.alias_revisions rev ON rev.alias_id = a.id AND rev.revision = a.current_revision\n"
                "                        WHERE ka.key_id = k.id AND a.published AND EXISTS (\n"
                "                            SELECT 1 FROM gatewong.live_candidates l WHERE l.alias_id = a.id AND l.available)\n"
                "                    ) allowed ON true\n"
                "                    WHERE k.digest = $1 AND k.tenant_id = $2 AND k.revoked_at IS NULL\n"
                "                    AND (k.expires_at IS NULL OR k.expires_at > now())\n"
                "                    AND NOT u.deleted AND u.userstatus = 0 ORDER BY allowed.name"
            ],
            gw_db:query(Sql, [Digest, Tenant]);
        _ ->
            unavailable
    end.
