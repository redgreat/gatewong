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

-import(gw_catalog_util, [
    transaction/1, one_check/1, rows/1, mutation/5, require_change/4, channel/2
]).

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% 执行一个只读查询动作，返回 {ok, 结果} 或 {error, 原因}。
%% @end
read(Action, Id) ->
    protect(fun() -> gw_catalog_read:handle(Action, Id) end).

%% @doc
%% 执行一个写入动作，返回 {ok, 结果} 或 {error, 原因}。
%% test_channel 走渠道探测，其余动作走 gw_catalog_write 的目录变更。
%% @end
write(Action, Id, Data, Actor) ->
    protect(fun() ->
        case Action of
            test_channel -> probe(Id, Actor);
            _ -> gw_catalog_write:handle(Action, Id, Data, Actor)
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
