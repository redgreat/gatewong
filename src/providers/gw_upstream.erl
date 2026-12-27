%%%-------------------------------------------------------------------
%%% @author wangcw
%%% @copyright (C) 2024, REDGREAT
%%% @doc
%%%
%%% 上游连接：校验并规范化 base_url、按白名单解析地址、探测渠道可用性并加解密密钥。
%%%
%%% @end
%%% Created : 2026-12-27 15:28:21
%%%-------------------------------------------------------------------
-module(gw_upstream).
-author("wangcw").

%%%===================================================================
%%% 导出
%%%===================================================================
-export([base_url/1, probe/3, open/1, endpoint/2, endpoint/3, encrypt/2, decrypt/4]).

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% 校验并规范化渠道 base_url，返回 {ok, 规范化后的地址}。
%% 只允许 http 与 https、端口合法、主机与路径不含非法字符或目录穿越，
%% 且来源必须在白名单内；否则返回 {error, untrusted_upstream} 或 {error, invalid_base_url}。
%% @end
base_url(Url) when is_binary(Url), byte_size(Url) =< 512 ->
    try target(Url) of
        {Policy, Origin, _, _, _, Path} when Policy =/= denied ->
            {ok, <<Origin/binary, Path/binary>>};
        _ ->
            {error, untrusted_upstream}
    catch
        error:_ -> {error, invalid_base_url}
    end;
base_url(_) ->
    {error, invalid_base_url}.

%%====================================================================
%% 内部函数
%%====================================================================

%% @doc
%% 解析 URL 并逐项断言合法性，返回 {来源策略, Origin, 主机, 端口, Host 头, 去掉尾部斜杠的路径}。
%% 任何一项不合法都会让断言失败，由 base_url/1 统一转成 invalid_base_url。
%% @end
target(Url) ->
    #{scheme := Scheme, host := RawHost, path := Path} = Parts = uri_string:parse(Url),
    0 = map_size(maps:without([scheme, host, port, path], Parts)),
    Default =
        case Scheme of
            <<"https">> -> 443;
            <<"http">> -> 80
        end,
    Port = maps:get(port, Parts, Default),
    true = is_integer(Port) andalso Port > 0 andalso Port =< 65535,
    Host = string:lowercase(RawHost),
    true = valid_host(Host),
    match = re:run(Path, <<"\\A(?:/[A-Za-z0-9_.~-]+)*/?\\z">>, [{capture, none}]),
    false = lists:any(
        fun(S) -> S =:= <<".">> orelse S =:= <<"..">> end,
        binary:split(Path, <<"/">>, [global])
    ),
    Authority =
        case binary:match(Host, <<":">>) of
            nomatch -> Host;
            _ -> <<"[", Host/binary, "]">>
        end,
    HostHeader =
        case Port of
            Default -> Authority;
            _ -> <<Authority/binary, ":", (integer_to_binary(Port))/binary>>
        end,
    Origin = <<Scheme/binary, "://", HostHeader/binary>>,
    {policy(Origin, Scheme), Origin, Host, Port, HostHeader, string:trim(Path, trailing, "/")}.

%% @doc
%% 校验主机名：合法 IP 地址直接通过，否则要求是合规的域名形式。
%% @end
valid_host(Host) ->
    case inet:parse_address(binary_to_list(Host)) of
        {ok, _} -> true;
        _ -> re:run(Host, <<"\\A[a-z0-9](?:[a-z0-9.-]*[a-z0-9])?\\z">>, [{capture, none}]) =:= match
    end.

%% @doc
%% 判定来源策略：命中私有白名单为 private，命中 https 公共白名单为 public，否则 denied。
%% @end
policy(Origin, Scheme) ->
    case lists:member(Origin, origins("GW_PRIVATE_UPSTREAM_ORIGINS")) of
        true ->
            private;
        false ->
            case
                Scheme =:= <<"https">> andalso lists:member(Origin, origins("GW_UPSTREAM_ORIGINS"))
            of
                true -> public;
                false -> denied
            end
    end.

%% @doc
%% 从逗号分隔的环境变量里解析出白名单来源列表。
%% @end
origins(Key) ->
    [list_to_binary(string:trim(Value)) || Value <- string:split(os:getenv(Key, ""), ",", all)].

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% 探测渠道可用性：另起进程发起一次 GET，返回 ok 或 {error, 原因}。
%% 子进程崩溃按 connection_failed 处理，超过 5 秒则强杀并返回 {error, timeout}。
%% @end
probe(Url, Secret, Protocol) ->
    Provider = gw_provider:module(Protocol),
    {Pid, Monitor} = spawn_monitor(fun() ->
        Result =
            try
                request(Url, Secret, Provider)
            catch
                _:_ -> {error, connection_failed}
            end,
        exit({probe_result, Result})
    end),
    receive
        {'DOWN', Monitor, process, Pid, {probe_result, Result}} -> Result;
        {'DOWN', Monitor, process, Pid, _} -> {error, connection_failed}
    after 5000 ->
        exit(Pid, kill),
        demonitor(Monitor, [flush]),
        {error, timeout}
    end.

%%====================================================================
%% 内部函数
%%====================================================================

%% @doc
%% 打开连接、发一次 GET 再关闭连接，返回探测结果。
%% @end
request(Url, Secret, Provider) ->
    case open(Url) of
        {ok, Connection, HostHeader, Path} ->
            try
                get_models(Connection, HostHeader, Path, Secret, Provider)
            after
                gun:close(Connection)
            end;
        Error ->
            Error
    end.

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% 按白名单解析出实际连接地址并建立 Gun 连接，返回 {ok, 连接, Host 头, 路径}。
%% 来源被拒绝返回 {error, untrusted_upstream}，解析不到地址返回 {error, address_unavailable}。
%% @end
open(Url) ->
    {Policy, Origin, Host, Port, HostHeader, Path} = target(Url),
    case address(Host, Policy) of
        {ok, IP} ->
            Options = transport(Origin, Host),
            case
                gun:open(IP, Port, Options#{
                    protocols => [http], retry => 0, connect_timeout => 2500
                })
            of
                {ok, Connection} ->
                    {ok, Connection, HostHeader, Path};
                _ ->
                    {error, connection_failed}
            end;
        Error ->
            Error
    end.

%%====================================================================
%% 内部函数
%%====================================================================

%% @doc
%% 把主机解析成可连接的 IP。来源被拒绝时直接报错；
%% 公共来源只接受公网地址，私有来源则允许内网地址。
%% @end
address(_Host, denied) ->
    {error, untrusted_upstream};
address(Host, Policy) ->
    Text = binary_to_list(Host),
    Addresses =
        case inet:parse_address(Text) of
            {ok, IP} -> [IP];
            _ -> lookup(Text, inet) ++ lookup(Text, inet6)
        end,
    case [IP || IP <- Addresses, Policy =:= private orelse public_ip(IP)] of
        [Selected | _] -> {ok, Selected};
        [] -> {error, address_unavailable}
    end.

%% @doc
%% 按地址族解析主机，失败时返回空列表。
%% @end
lookup(Host, Family) ->
    case inet:getaddrs(Host, Family) of
        {ok, Addresses} -> Addresses;
        _ -> []
    end.

%% @doc
%% 判断地址是否为可对外连接的公网地址，用于阻止 SSRF。
%% 两个字句分别处理 IPv4 与 IPv6：排除回环、私有网段、链路本地、
%% 运营商级 NAT、文档与测试网段等特殊用途地址。
%% @end
public_ip({A, B, C, _}) ->
    A > 0 andalso A < 224 andalso A =/= 10 andalso A =/= 127 andalso
        not (A =:= 100 andalso B >= 64 andalso B =< 127) andalso
        not (A =:= 169 andalso B =:= 254) andalso
        not (A =:= 172 andalso B >= 16 andalso B =< 31) andalso
        not (A =:= 192 andalso lists:member(B, [0, 88, 168])) andalso
        not (A =:= 198 andalso (B =:= 18 orelse B =:= 19 orelse (B =:= 51 andalso C =:= 100))) andalso
        not (A =:= 203 andalso B =:= 0 andalso C =:= 113);
public_ip({First, Second, _, _, _, _, _, _}) ->
    First >= 16#2001 andalso First =< 16#3fff andalso First =/= 16#2002 andalso
        not (First =:= 16#2001 andalso (Second < 16#200 orelse Second =:= 16#db8)).

%% @doc
%% 按 URL 协议选择传输层：http 走明文 TCP，https 走 TLS 并强制校验证书与主机名。
%% @end
transport(<<"http://", _/binary>>, _Host) ->
    #{transport => tcp};
transport(<<"https://", _/binary>>, Host) ->
    #{
        transport => tls,
        tls_opts => [
            {verify, verify_peer},
            {cacerts, public_key:cacerts_get()},
            {server_name_indication, binary_to_list(Host)},
            {customize_hostname_check, [
                {match_fun, public_key:pkix_verify_hostname_match_fun(https)}
            ]}
        ]
    }.

%% @doc
%% 向渠道的 models 端点发一次 GET，按 HTTP 状态判断渠道是否可用。
%% 返回 ok、{error, {http_status, 状态码}} 或 {error, connection_failed}。
%% @end
get_models(Connection, Host, Base, Secret, Provider) ->
    case gun:await_up(Connection, 3500) of
        {ok, _} ->
            Path = endpoint(Base, Provider:version(), <<"models">>),
            Ref = gun:get(Connection, Path, [{<<"host">>, Host} | Provider:auth(Secret)]),
            case gun:await(Connection, Ref, 3500) of
                {response, _, 200, _} -> ok;
                {response, _, Status, _} -> {error, {http_status, Status}};
                _ -> {error, connection_failed}
            end;
        _ ->
            {error, connection_failed}
    end.

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% 用 AES-256-GCM 加密渠道密钥，返回 {ok, 密文, 随机数, 密钥版本}。
%% 密钥必须是非空可打印 ASCII；密钥版本或密钥材料缺失时返回 {error, 原因}。
%% @end
encrypt(Id, Secret) when is_binary(Secret), byte_size(Secret) > 0, byte_size(Secret) =< 4096 ->
    case re:run(Secret, <<"\\A[!-~]+\\z">>, [{capture, none}]) of
        match -> encrypt_secret(Id, Secret);
        nomatch -> {error, invalid_secret}
    end;
encrypt(_, _) ->
    {error, invalid_secret}.

%%====================================================================
%% 内部函数
%%====================================================================

%% @doc
%% 读取密钥版本与密钥材料后执行 AEAD 加密，认证标签前置在密文前。
%% Id 作为附加认证数据参与校验，防止密文被挪用到别的渠道。
%% @end
encrypt_secret(Id, Secret) ->
    case string:to_integer(os:getenv("GW_CHANNEL_KEY_VERSION", "1")) of
        {Version, ""} when Version > 0, Version =< 2147483647 ->
            case key(Version) of
                {ok, Key} ->
                    Nonce = crypto:strong_rand_bytes(12),
                    {Cipher, Tag} = crypto:crypto_one_time_aead(
                        aes_256_gcm, Key, Nonce, Secret, Id, 16, true
                    ),
                    {ok, <<Tag/binary, Cipher/binary>>, Nonce, Version};
                Error ->
                    Error
            end;
        _ ->
            {error, encryption_unavailable}
    end.

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% 解密渠道密钥，返回 {ok, 明文} 或 {error, encryption_unavailable}。
%% 密文的前 16 字节是认证标签，Id 必须与加密时一致才能通过校验。
%% @end
decrypt(Id, <<Tag:16/binary, Cipher/binary>>, Nonce, Version) ->
    case key(Version) of
        {ok, Key} ->
            case crypto:crypto_one_time_aead(aes_256_gcm, Key, Nonce, Cipher, Id, Tag, false) of
                error -> {error, encryption_unavailable};
                Secret -> {ok, Secret}
            end;
        Error ->
            Error
    end.

%%====================================================================
%% 内部函数
%%====================================================================

%% @doc
%% 从 GW_CHANNEL_KEYS 环境变量里取出指定版本的密钥并解码成 32 字节。
%% 版本不存在或长度不符都返回 {error, encryption_unavailable}。
%% @end
key(Version) ->
    try
        Keys = json:decode(list_to_binary(os:getenv("GW_CHANNEL_KEYS", "{}"))),
        Key = base64:decode(maps:get(integer_to_binary(Version), Keys)),
        32 = byte_size(Key),
        {ok, Key}
    catch
        error:_ -> {error, encryption_unavailable}
    end.

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% 按默认版本前缀 v1 拼接资源路径。
%% @end
endpoint(Base, Resource) ->
    endpoint(Base, <<"v1">>, Resource).

%% @doc
%% 拼接上游资源路径；base_url 已经带版本前缀时不再重复添加。
%% @end
endpoint(Base, Version, Resource) ->
    case filename:basename(Base) =:= Version of
        true -> <<Base/binary, "/", Resource/binary>>;
        false -> <<Base/binary, "/", Version/binary, "/", Resource/binary>>
    end.
