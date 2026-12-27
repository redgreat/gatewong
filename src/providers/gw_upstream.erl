-module(gw_upstream).
-export([base_url/1, probe/3, open/1, endpoint/2, endpoint/3, encrypt/2, decrypt/4]).

base_url(Url) when is_binary(Url), byte_size(Url) =< 512 ->
    try target(Url) of
        {Policy, Origin, _, _, _, Path} when Policy =/= denied ->
            {ok, <<Origin/binary, Path/binary>>};
        _ -> {error, untrusted_upstream}
    catch
        error:_ -> {error, invalid_base_url}
    end;
base_url(_) ->
    {error, invalid_base_url}.

target(Url) ->
    #{scheme := Scheme, host := RawHost, path := Path} = Parts = uri_string:parse(Url),
    0 = map_size(maps:without([scheme, host, port, path], Parts)),
    Default = case Scheme of <<"https">> -> 443; <<"http">> -> 80 end,
    Port = maps:get(port, Parts, Default),
    true = is_integer(Port) andalso Port > 0 andalso Port =< 65535,
    Host = string:lowercase(RawHost),
    true = valid_host(Host),
    match = re:run(Path, <<"\\A(?:/[A-Za-z0-9_.~-]+)*/?\\z">>, [{capture, none}]),
    false = lists:any(fun(S) -> S =:= <<".">> orelse S =:= <<"..">> end,
                      binary:split(Path, <<"/">>, [global])),
    Authority = case binary:match(Host, <<":">>) of
        nomatch -> Host;
        _ -> <<"[", Host/binary, "]">>
    end,
    HostHeader = case Port of
        Default -> Authority;
        _ -> <<Authority/binary, ":", (integer_to_binary(Port))/binary>>
    end,
    Origin = <<Scheme/binary, "://", HostHeader/binary>>,
    {policy(Origin, Scheme), Origin, Host, Port, HostHeader, string:trim(Path, trailing, "/")}.

valid_host(Host) ->
    case inet:parse_address(binary_to_list(Host)) of
        {ok, _} -> true;
        _ -> re:run(Host, <<"\\A[a-z0-9](?:[a-z0-9.-]*[a-z0-9])?\\z">>, [{capture, none}]) =:= match
    end.

policy(Origin, Scheme) ->
    case lists:member(Origin, origins("GW_PRIVATE_UPSTREAM_ORIGINS")) of
        true -> private;
        false ->
            case Scheme =:= <<"https">> andalso lists:member(Origin, origins("GW_UPSTREAM_ORIGINS")) of
                true -> public;
                false -> denied
            end
    end.

origins(Key) ->
    [list_to_binary(string:trim(Value)) || Value <- string:split(os:getenv(Key, ""), ",", all)].

probe(Url, Secret, Protocol) ->
    Provider = gw_provider:module(Protocol),
    {Pid, Monitor} = spawn_monitor(fun() ->
        Result = try request(Url, Secret, Provider) catch _:_ -> {error, connection_failed} end,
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

request(Url, Secret, Provider) ->
    case open(Url) of
        {ok, Connection, HostHeader, Path} ->
            try get_models(Connection, HostHeader, Path, Secret, Provider)
            after gun:close(Connection)
            end;
        Error -> Error
    end.

open(Url) ->
    {Policy, Origin, Host, Port, HostHeader, Path} = target(Url),
    case address(Host, Policy) of
        {ok, IP} ->
            Options = transport(Origin, Host),
            case gun:open(IP, Port, Options#{protocols => [http], retry => 0, connect_timeout => 2500}) of
                {ok, Connection} ->
                    {ok, Connection, HostHeader, Path};
                _ -> {error, connection_failed}
            end;
        Error -> Error
    end.

address(_Host, denied) ->
    {error, untrusted_upstream};
address(Host, Policy) ->
    Text = binary_to_list(Host),
    Addresses = case inet:parse_address(Text) of
        {ok, IP} -> [IP];
        _ -> lookup(Text, inet) ++ lookup(Text, inet6)
    end,
    case [IP || IP <- Addresses, Policy =:= private orelse public_ip(IP)] of
        [Selected | _] -> {ok, Selected};
        [] -> {error, address_unavailable}
    end.

lookup(Host, Family) ->
    case inet:getaddrs(Host, Family) of
        {ok, Addresses} -> Addresses;
        _ -> []
    end.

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

transport(<<"http://", _/binary>>, _Host) ->
    #{transport => tcp};
transport(<<"https://", _/binary>>, Host) ->
    #{transport => tls, tls_opts => [
        {verify, verify_peer}, {cacerts, public_key:cacerts_get()},
        {server_name_indication, binary_to_list(Host)},
        {customize_hostname_check, [{match_fun, public_key:pkix_verify_hostname_match_fun(https)}]}
    ]}.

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
        _ -> {error, connection_failed}
    end.

encrypt(Id, Secret) when is_binary(Secret), byte_size(Secret) > 0, byte_size(Secret) =< 4096 ->
    case re:run(Secret, <<"\\A[!-~]+\\z">>, [{capture, none}]) of
        match -> encrypt_secret(Id, Secret);
        nomatch -> {error, invalid_secret}
    end;
encrypt(_, _) ->
    {error, invalid_secret}.

encrypt_secret(Id, Secret) ->
    case string:to_integer(os:getenv("GW_CHANNEL_KEY_VERSION", "1")) of
        {Version, ""} when Version > 0, Version =< 2147483647 ->
            case key(Version) of
                {ok, Key} ->
                    Nonce = crypto:strong_rand_bytes(12),
                    {Cipher, Tag} = crypto:crypto_one_time_aead(aes_256_gcm, Key, Nonce, Secret, Id, 16, true),
                    {ok, <<Tag/binary, Cipher/binary>>, Nonce, Version};
                Error -> Error
            end;
        _ -> {error, encryption_unavailable}
    end.

decrypt(Id, <<Tag:16/binary, Cipher/binary>>, Nonce, Version) ->
    case key(Version) of
        {ok, Key} ->
            case crypto:crypto_one_time_aead(aes_256_gcm, Key, Nonce, Cipher, Id, Tag, false) of
                error -> {error, encryption_unavailable};
                Secret -> {ok, Secret}
            end;
        Error -> Error
    end.

key(Version) ->
    try
        Keys = json:decode(list_to_binary(os:getenv("GW_CHANNEL_KEYS", "{}"))),
        Key = base64:decode(maps:get(integer_to_binary(Version), Keys)),
        32 = byte_size(Key),
        {ok, Key}
    catch
        error:_ -> {error, encryption_unavailable}
    end.

endpoint(Base, Resource) ->
    endpoint(Base, <<"v1">>, Resource).

%% A base_url may already carry the API version; do not double it.
endpoint(Base, Version, Resource) ->
    case filename:basename(Base) =:= Version of
        true -> <<Base/binary, "/", Resource/binary>>;
        false -> <<Base/binary, "/", Version/binary, "/", Resource/binary>>
    end.
