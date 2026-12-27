%%%-------------------------------------------------------------------
%%% @author wangcw
%%% @copyright (C) 2024, REDGREAT
%%% @doc
%%%
%%% 协议适配器行为定义：约束各上游适配器必须实现的编解码与流式事件接口。
%%%
%%% @end
%%% Created : 2026-12-27 15:45:21
%%%-------------------------------------------------------------------
-module(gw_provider).
-author("wangcw").

%% 协议适配器负责在网关对外的 Chat Completions 契约与各上游的原生线格式之间转换。
%% 流水线只接触 Chat Completions，因此选路、计费与用量统计都与协议无关。
%%
%% encode/3 返回一次尝试所需的厂商路径、请求体与请求头。
%% decode/2 把非流式厂商响应还原成 Chat Completions。
%% event/2 把一个解析后的 SSE 事件转成零个或多个 Chat Completions 事件；
%%   {stop, Events} 表示厂商已示意流结束。
%% request_id_header/0 返回携带厂商请求号的响应头名。

%%%===================================================================
%%% 回调
%%%===================================================================

%% @doc
%% 把网关的 Chat Completions 请求体换成上游形态，返回 {ok, 路径, 请求体, 请求头}。
%% 参数依次是请求体、渠道配置的厂商模型名与该渠道的密钥。
%% @end
-callback encode(Payload :: map(), Model :: binary(), Secret :: binary()) ->
    {ok, Path :: binary(), Body :: map(), Headers :: [{binary(), binary()}]}
    | {error, term()}.

%% @doc
%% 把上游的非流式响应体还原成 Chat Completions，返回 {ok, 映射} 或 {error, 原因}。
%% @end
-callback decode(Body :: map(), Model :: binary()) -> {ok, map()} | {error, term()}.

%% @doc
%% 把一个解析后的 SSE 事件转成零个或多个 Chat Completions 事件。
%% 返回 skip、{ok, 事件列表} 或 {stop, 事件列表}，后者表示上游已示意流结束。
%% @end
-callback event(Event :: map(), Model :: binary()) ->
    skip | {ok, [map()]} | {stop, [map()]}.

%% @doc
%% 返回携带厂商请求号的响应头名。
%% @end
-callback request_id_header() -> binary().

%% @doc
%% 返回该适配器对应的上游路径前缀，例如 v1 或 v1beta。
%% @end
-callback version() -> binary().

%% @doc 在申请预算前排除无法表达请求参数的渠道。
-callback unsupported(map()) -> [binary()].

%% @doc
%% 返回裸 GET 请求（渠道探测用）需要的凭证头。
%% @end
-callback auth(Secret :: binary()) -> [{binary(), binary()}].

%%%===================================================================
%%% 导出
%%%===================================================================
-export([module/1, protocols/0]).

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% 返回网关支持的全部协议标识符列表。
%% @end
protocols() ->
    [<<"openai_compatible">>, <<"openai_responses">>, <<"anthropic_messages">>, <<"gemini">>].

%% @doc
%% 把协议标识符映射到对应的适配器模块；不支持的协议抛 unsupported_protocol。
%% @end
module(Protocol) when is_binary(Protocol) ->
    case Protocol of
        <<"openai_compatible">> -> gw_provider_openai;
        <<"openai_responses">> -> gw_provider_responses;
        <<"anthropic_messages">> -> gw_provider_anthropic;
        <<"gemini">> -> gw_provider_gemini;
        _ -> error(unsupported_protocol)
    end.
