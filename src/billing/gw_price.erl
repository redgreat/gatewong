%%%-------------------------------------------------------------------
%%% @author wangcw
%%% @copyright (C) 2024, REDGREAT
%%% @doc
%%%
%%% 计价：校验分时段费率表，把令牌用量折算成整数定点金额并给出上界估计。
%%%
%%% @end
%%% Created : 2026-12-27 15:28:21
%%%-------------------------------------------------------------------
-module(gw_price).
-author("wangcw").

%%%===================================================================
%%% 导出
%%%===================================================================
-export([validate/1, calculate/2, upper_bound/3]).

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% 校验费率表是否覆盖全天且时段不重叠。
%% 要求每个日类型（ALL，或 WORKDAY 与 WEEKEND 同时存在）的时段首尾相接铺满 1440 分钟，
%% 且各价格字段是合法定点数；合法返回 ok，否则返回 invalid。
%% @end
validate(Periods) when is_list(Periods), Periods =/= [] ->
    try
        Groups = lists:foldl(fun validate_period/2, #{}, Periods),
        true =
            maps:is_key(<<"ALL">>, Groups) orelse
                (maps:is_key(<<"WORKDAY">>, Groups) andalso maps:is_key(<<"WEEKEND">>, Groups)),
        maps:foreach(
            fun(_, Ranges) ->
                1440 = lists:foldl(fun({Start, End}, Start) -> End end, 0, lists:sort(Ranges))
            end,
            Groups
        ),
        ok
    catch
        error:_ -> invalid
    end;
validate(_) ->
    invalid.

%%====================================================================
%% 内部函数
%%====================================================================

%% @doc
%% 校验单个时段条目并把它并入分组结果。
%% 用 match 断言字段合法，任何不合法都会抛错并由 validate/1 统一转成 invalid。
%% @end
validate_period(
    #{
        <<"day_type">> := Day,
        <<"start_min">> := Start,
        <<"end_min">> := End,
        <<"input_price">> := _,
        <<"output_price">> := _
    } = P,
    Groups
) ->
    true = lists:member(Day, [<<"ALL">>, <<"WORKDAY">>, <<"WEEKEND">>]),
    true = is_integer(Start) andalso is_integer(End) andalso Start < End,
    Rates = maps:without([<<"day_type">>, <<"start_min">>, <<"end_min">>], P),
    maps:foreach(
        fun(Key, Value) ->
            true = lists:member(Key, [
                <<"input_price">>,
                <<"output_price">>,
                <<"cache_read_price">>,
                <<"cache_write_price">>,
                <<"reasoning_price">>
            ]),
            units(Value)
        end,
        Rates
    ),
    Groups#{Day => [{Start, End} | maps:get(Day, Groups, [])]}.

%% @doc
%% 把 "1.23456789" 形式的十进制价格字符串解析成 8 位小数的定点整数。
%% 整数部分最多 12 位，小数部分最多 8 位。
%% @end
units(Value) when is_binary(Value) ->
    match = re:run(Value, <<"\\A[0-9]{1,12}(?:[.][0-9]{1,8})?\\z">>, [{capture, none}]),
    [Whole | Tail] = binary:split(Value, <<".">>),
    Fraction = iolist_to_binary([Tail, <<"00000000">>]),
    binary_to_integer(Whole) * 100000000 + binary_to_integer(binary:part(Fraction, 0, 8)).

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% 按用量与费率计算金额，返回 {总金额, 分项金额映射}。
%% 金额是 8 位小数的定点整数字符串，分项包括 input、output、cache_read、cache_write、reasoning。
%% @end
calculate(Usage, Rates) ->
    Input = maps:get(<<"prompt_tokens">>, Usage),
    Output = maps:get(<<"completion_tokens">>, Usage),
    {I1, Items1} = split(Input, Usage, Rates, <<"cache_read">>, #{}),
    {I2, Items2} = split(I1, Usage, Rates, <<"cache_write">>, Items1),
    {O, Items3} = split(Output, Usage, Rates, <<"reasoning">>, Items2),
    Items = Items3#{
        <<"input">> => charge(I2, maps:get(<<"input_price">>, Rates)),
        <<"output">> => charge(O, maps:get(<<"output_price">>, Rates))
    },
    {decimal(lists:sum(maps:values(Items))), maps:map(fun(_, N) -> decimal(N) end, Items)}.

%%====================================================================
%% 内部函数
%%====================================================================

%% @doc
%% 从用量里扣掉某类缓存或推理令牌，并把这部分的金额记入分项映射。
%% 费率表里没有对应价格时原样返回，不产生分项。
%% @end
split(Total, Usage, Rates, Name, Items) ->
    case maps:find(<<Name/binary, "_price">>, Rates) of
        error ->
            {Total, Items};
        {ok, Price} ->
            Count = maps:get(<<Name/binary, "_tokens">>, Usage, 0),
            {Total - Count, Items#{Name => charge(Count, Price)}}
    end.

%% @doc
%% 计算单项金额：令牌数乘以定点单价后按半偶舍入取整，避免正负偏差累积。
%% @end
charge(Count, Price) ->
    Product = Count * units(Price),
    Q = Product div 1000000,
    case Product rem 1000000 of
        R when R > 500000 -> Q + 1;
        500000 when Q rem 2 =:= 1 -> Q + 1;
        _ -> Q
    end.

%% @doc
%% 把定点整数格式化成 8 位小数的十进制字符串。
%% @end
decimal(N) ->
    iolist_to_binary(io_lib:format("~B.~8..0B", [N div 100000000, N rem 100000000])).

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% 计算计价上界：按各分项的最高单价估算，并计入逐项舍入可能带来的偏差。
%% 用于预算预扣，保证实际扣费不会超过这个值。
%% @end
upper_bound(Input, Output, Rates) ->
    InputKeys = [<<"input_price">>, <<"cache_read_price">>, <<"cache_write_price">>],
    OutputKeys = [<<"output_price">>, <<"reasoning_price">>],
    decimal(bound(Input, InputKeys, Rates) + bound(Output, OutputKeys, Rates)).

%%====================================================================
%% 内部函数
%%====================================================================

%% @doc
%% 按给定价格字段里最高的单价估算金额上界。
%% 每个可能产生舍入的分项最多贡献半个定点单位，因此额外加上这部分余量。
%% @end
bound(Count, Keys, Rates) ->
    Prices = [units(V) || {_, V} <- maps:to_list(maps:with(Keys, Rates))],
    % 每个单独舍入的分项最多可能带来半个定点单位的偏差。
    Product = Count * lists:max(Prices),
    Extra = length([P || P <- Prices, P rem 1000000 =/= 0]) * 500000,
    (Product + Extra) div 1000000.
