-module(gw_usage).
-export([observe/2, complete/1]).

observe(#{<<"usage">> := U}, Previous) when is_map(U), map_size(U) > 0 ->
    normalize(U, Previous);
observe(#{<<"usage_delta">> := Delta}, Previous) when is_map(Delta) ->
    maps:merge_with(fun(_, A, B) -> A + B end, Previous, normalize(Delta, #{}));
observe(_, Previous) -> Previous.

normalize(U, Previous) ->
    Input = details(U, <<"prompt_tokens_details">>),
    Output = details(U, <<"completion_tokens_details">>),
    Values = [{<<"prompt_tokens">>, maps:get(<<"prompt_tokens">>, U, maps:get(<<"input_tokens">>, U, null))},
              {<<"completion_tokens">>, maps:get(<<"completion_tokens">>, U, maps:get(<<"output_tokens">>, U, null))},
              {<<"total_tokens">>, maps:get(<<"total_tokens">>, U, null)},
              {<<"cache_read_tokens">>, maps:get(<<"cached_tokens">>, Input, maps:get(<<"cache_read_tokens">>, U, null))},
              {<<"cache_write_tokens">>, maps:get(<<"cache_write_tokens">>, Input, maps:get(<<"cache_write_tokens">>, U, null))},
              {<<"reasoning_tokens">>, maps:get(<<"reasoning_tokens">>, Output, maps:get(<<"reasoning_tokens">>, U, null))}],
    maps:merge(Previous, maps:from_list([{K,V} || {K,V} <- Values, is_integer(V), V >= 0])).

details(U, Key) ->
    case maps:get(Key, U, null) of M when is_map(M) -> M; _ -> #{} end.

complete(#{<<"prompt_tokens">> := I, <<"completion_tokens">> := O} = U) ->
    I =< 1000000000000 andalso O =< 1000000000000 andalso
    maps:get(<<"cache_read_tokens">>, U, 0) + maps:get(<<"cache_write_tokens">>, U, 0) =< I andalso
    maps:get(<<"reasoning_tokens">>, U, 0) =< O andalso maps:get(<<"total_tokens">>, U, I+O) =:= I+O;
complete(_) -> false.
