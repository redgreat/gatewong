-module(gw_price).
-export([validate/1, calculate/2, upper_bound/3]).

validate(Periods) when is_list(Periods), Periods =/= [] ->
    try
        Groups = lists:foldl(fun validate_period/2, #{}, Periods),
        true = maps:is_key(<<"ALL">>, Groups) orelse
               (maps:is_key(<<"WORKDAY">>, Groups) andalso maps:is_key(<<"WEEKEND">>, Groups)),
        maps:foreach(fun(_, Ranges) ->
            1440 = lists:foldl(fun({Start, End}, Start) -> End end, 0, lists:sort(Ranges))
        end, Groups),
        ok
    catch error:_ -> invalid end;
validate(_) -> invalid.

validate_period(#{<<"day_type">> := Day, <<"start_min">> := Start, <<"end_min">> := End,
                  <<"input_price">> := _, <<"output_price">> := _} = P, Groups) ->
    true = lists:member(Day, [<<"ALL">>, <<"WORKDAY">>, <<"WEEKEND">>]),
    true = is_integer(Start) andalso is_integer(End) andalso Start < End,
    Rates = maps:without([<<"day_type">>, <<"start_min">>, <<"end_min">>], P),
    maps:foreach(fun(Key, Value) ->
        true = lists:member(Key, [<<"input_price">>, <<"output_price">>, <<"cache_read_price">>,
                                  <<"cache_write_price">>, <<"reasoning_price">>]),
        units(Value)
    end, Rates),
    Groups#{Day => [{Start, End} | maps:get(Day, Groups, [])]}.

units(Value) when is_binary(Value) ->
    match = re:run(Value, <<"\\A[0-9]{1,12}(?:[.][0-9]{1,8})?\\z">>, [{capture, none}]),
    [Whole | Tail] = binary:split(Value, <<".">>),
    Fraction = iolist_to_binary([Tail, <<"00000000">>]),
    binary_to_integer(Whole) * 100000000 + binary_to_integer(binary:part(Fraction, 0, 8)).

calculate(Usage, Rates) ->
    Input = maps:get(<<"prompt_tokens">>, Usage),
    Output = maps:get(<<"completion_tokens">>, Usage),
    {I1, Items1} = split(Input, Usage, Rates, <<"cache_read">>, #{}),
    {I2, Items2} = split(I1, Usage, Rates, <<"cache_write">>, Items1),
    {O, Items3} = split(Output, Usage, Rates, <<"reasoning">>, Items2),
    Items = Items3#{<<"input">> => charge(I2, maps:get(<<"input_price">>, Rates)),
                     <<"output">> => charge(O, maps:get(<<"output_price">>, Rates))},
    {decimal(lists:sum(maps:values(Items))), maps:map(fun(_, N) -> decimal(N) end, Items)}.

split(Total, Usage, Rates, Name, Items) ->
    case maps:find(<<Name/binary, "_price">>, Rates) of
        error -> {Total, Items};
        {ok, Price} ->
            Count = maps:get(<<Name/binary, "_tokens">>, Usage, 0),
            {Total - Count, Items#{Name => charge(Count, Price)}}
    end.

charge(Count, Price) ->
    Product = Count * units(Price),
    Q = Product div 1000000,
    case Product rem 1000000 of
        R when R > 500000 -> Q + 1;
        500000 when Q rem 2 =:= 1 -> Q + 1;
        _ -> Q
    end.

decimal(N) ->
    iolist_to_binary(io_lib:format("~B.~8..0B", [N div 100000000, N rem 100000000])).

upper_bound(Input, Output, Rates) ->
    InputKeys = [<<"input_price">>, <<"cache_read_price">>, <<"cache_write_price">>],
    OutputKeys = [<<"output_price">>, <<"reasoning_price">>],
    decimal(bound(Input, InputKeys, Rates) + bound(Output, OutputKeys, Rates)).

bound(Count, Keys, Rates) ->
    Prices = [units(V) || {_, V} <- maps:to_list(maps:with(Keys, Rates))],
    % Each separately rounded component can contribute half a fixed-point unit.
    Product = Count * lists:max(Prices),
    Extra = length([P || P <- Prices, P rem 1000000 =/= 0]) * 500000,
    (Product + Extra) div 1000000.
