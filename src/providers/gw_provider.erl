-module(gw_provider).

%% Protocol adapters translate between the gateway's public Chat Completions
%% contract and each upstream's native wire format. The pipeline only ever sees
%% Chat Completions, so routing, billing and usage stay protocol-independent.
%%
%% encode/3 returns the vendor path, body and headers for one attempt.
%% decode/2 turns a non-streaming vendor body back into Chat Completions.
%% event/2 turns one parsed SSE event into zero or more Chat Completions events;
%%   {stop, Events} means the vendor signalled the end of the stream.
%% request_id_header/0 names the header carrying the vendor's request number.

-callback encode(Payload :: map(), Model :: binary(), Secret :: binary()) ->
    {ok, Path :: binary(), Body :: map(), Headers :: [{binary(), binary()}]}
    | {error, term()}.
-callback decode(Body :: map(), Model :: binary()) -> {ok, map()} | {error, term()}.
-callback event(Event :: map(), Model :: binary()) ->
    skip | {ok, [map()]} | {stop, [map()]}.
-callback request_id_header() -> binary().
-callback version() -> binary().
%% Credential headers for a bare GET, used by the channel probe.
-callback auth(Secret :: binary()) -> [{binary(), binary()}].

-export([module/1, protocols/0]).

protocols() ->
    [<<"openai_compatible">>, <<"openai_responses">>, <<"anthropic_messages">>, <<"gemini">>].

module(Protocol) when is_binary(Protocol) ->
    case Protocol of
        <<"openai_compatible">> -> gw_provider_openai;
        <<"openai_responses">> -> gw_provider_responses;
        <<"anthropic_messages">> -> gw_provider_anthropic;
        <<"gemini">> -> gw_provider_gemini;
        _ -> error(unsupported_protocol)
    end.
