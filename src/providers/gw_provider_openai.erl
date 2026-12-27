%%%-------------------------------------------------------------------
%%% @author wangcw
%%% @copyright (C) 2024, REDGREAT
%%% @doc
%%%
%%% OpenAI Chat Completions 适配器：网关自身契约即上游线格式，编解码均为恒等映射。
%%%
%%% @end
%%% Created : 2026-12-27 15:45:21
%%%-------------------------------------------------------------------
-module(gw_provider_openai).
-author("wangcw").

%%%===================================================================
%%% 行为
%%%===================================================================
-behaviour(gw_provider).

%% Chat Completions 就是网关自身的契约，因此这个适配器是恒等映射：
%% 请求体已经带有厂商模型名与调用方的 stream_options，响应也无需改写。

%%%===================================================================
%%% 导出
%%%===================================================================
-export([unsupported/1, encode/3, decode/2, event/2, request_id_header/0, version/0, auth/1]).

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% 返回该适配器对应的上游路径前缀，OpenAI 兼容接口为 v1。
%% @end
version() ->
    <<"v1">>.

%% @doc
%% 返回裸 GET 请求（渠道探测用）需要的凭证头。
%% @end
auth(Secret) ->
    [{<<"authorization">>, <<"Bearer ", Secret/binary>>}].

%% @doc
%% 把网关的 Chat Completions 请求体换成上游形态，返回 {ok, 路径, 请求体, 请求头}。
%% 这里只需替换成渠道配置的厂商模型名。
%% @end
encode(Payload, Model, Secret) ->
    {ok, <<"chat/completions">>, Payload#{<<"model">> => Model}, auth(Secret)}.

%% @doc
%% 把非流式响应体还原成 Chat Completions 形状；本适配器无需改写，原样返回。
%% @end
decode(Body, _Model) ->
    {ok, Body}.

%% @doc
%% 把单个 SSE 事件转成零个或多个 Chat Completions 事件；本适配器一一对应。
%% @end
event(Event, _Model) ->
    {ok, [Event]}.

%% @doc
%% 返回携带厂商请求号的响应头名。
%% @end
request_id_header() ->
    <<"x-request-id">>.

%% @doc Chat 参数由入口统一校验。
unsupported(_) -> [].
