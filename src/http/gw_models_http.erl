-module(gw_models_http).
-export([init/2]).

init(Req, State) ->
    Response = case cowboy_req:method(Req) of
        <<"GET">> -> models(Req);
        _ -> reply(405, #{error => #{message => <<"Method not allowed">>}},
                   cowboy_req:set_resp_header(<<"allow">>, <<"GET">>, Req))
    end,
    {ok, Response, State}.

models(Req) ->
    case gw_key_auth:lookup_request(Req) of
        {ok, _, []} -> unauthorized(Req);
        {ok, _, Rows} ->
            Data = [#{id => Name, object => <<"model">>, created => Created, owned_by => <<"gatewong">>}
                    || {Name, Created, _, _, _, _} <- Rows, Name =/= null],
            reply(200, #{object => <<"list">>, data => Data}, Req);
        invalid -> unauthorized(Req);
        _ -> reply(503, #{error => #{message => <<"Service unavailable">>, type => server_error}}, Req)
    end.

unauthorized(Req) ->
    reply(401, #{error => #{message => <<"Invalid API key">>, type => authentication_error,
                            code => invalid_api_key}},
          cowboy_req:set_resp_header(<<"www-authenticate">>, <<"Bearer">>, Req)).

reply(Status, Body, Req) ->
    cowboy_req:reply(Status, #{<<"content-type">> => <<"application/json">>,
                              <<"cache-control">> => <<"no-store">>}, json:encode(Body), Req).
