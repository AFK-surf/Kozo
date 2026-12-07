%% A tiny GitHub stand-in for OAuth tests: the token endpoint and the user
%% API, over plain HTTP on loopback.  It records every request it served.
-module(kozo_github_mock).
-export([start/1, requests/1]).

%% start(Profile JSON binary) -> {BaseUrl, Mock}
start(UserJson) ->
    {ok, L} = gen_tcp:listen(0, [binary, {ip, {127, 0, 0, 1}}, {active, false},
                                 {packet, raw}, {reuseaddr, true}]),
    {ok, Port} = inet:port(L),
    Log = ets:new(kozo_github_mock, [public, bag]),
    Pid = spawn(fun() -> accept(L, UserJson, Log) end),
    ok = gen_tcp:controlling_process(L, Pid),
    {<<"http://127.0.0.1:", (integer_to_binary(Port))/binary>>, Log}.

requests(Log) -> [R || {req, R} <- ets:tab2list(Log)].

accept(L, UserJson, Log) ->
    case gen_tcp:accept(L) of
        {ok, S} ->
            Pid = spawn(fun() -> receive go -> serve(S, UserJson, Log) end end),
            ok = gen_tcp:controlling_process(S, Pid),
            Pid ! go,
            accept(L, UserJson, Log);
        {error, _} -> ok
    end.

serve(S, UserJson, Log) ->
    case read_request(S, <<>>) of
        {ok, Line, Headers, Body} ->
            [Method, Path | _] = binary:split(Line, <<" ">>, [global]),
            ets:insert(Log, {req, {Method, Path, Body}}),
            {Status, Json} = answer(Method, Path, Headers, Body, UserJson),
            ok = gen_tcp:send(S, [<<"HTTP/1.1 ">>, Status, <<"\r\ncontent-type: application/json\r\n">>,
                                  <<"content-length: ">>, integer_to_binary(byte_size(Json)),
                                  <<"\r\nconnection: close\r\n\r\n">>, Json]),
            gen_tcp:close(S);
        _ -> gen_tcp:close(S)
    end.

answer(<<"POST">>, <<"/login/oauth/access_token">>, _H, Body, _) ->
    case binary:match(Body, <<"code=good">>) of
        nomatch -> {<<"200 OK">>, <<"{\"error\":\"bad_verification_code\"}">>};
        _ -> {<<"200 OK">>, <<"{\"access_token\":\"gho_mock\",\"token_type\":\"bearer\"}">>}
    end;
answer(<<"GET">>, Path, H, _B, UserJson) ->
    case proplists:get_value(<<"authorization">>, H) of
        <<"Bearer gho_mock">> ->
            case Path of
                <<"/api/user">> -> {<<"200 OK">>, UserJson};
                <<"/api/user/emails">> ->
                    {<<"200 OK">>, <<"[{\"email\":\"other@example.com\",\"primary\":false,\"verified\":true},"
                                     "{\"email\":\"lin@example.com\",\"primary\":true,\"verified\":true}]">>};
                _ -> {<<"404 Not Found">>, <<"{}">>}
            end;
        _ -> {<<"401 Unauthorized">>, <<"{\"message\":\"Bad credentials\"}">>}
    end;
answer(_, _, _, _, _) -> {<<"404 Not Found">>, <<"{}">>}.

read_request(S, Acc) ->
    case binary:split(Acc, <<"\r\n\r\n">>) of
        [Head, Rest] ->
            [Line | HLines] = binary:split(Head, <<"\r\n">>, [global]),
            Headers = [begin
                           [K, V] = binary:split(HL, <<":">>),
                           {string:lowercase(K), string:trim(V)}
                       end || HL <- HLines, HL =/= <<>>],
            Len = binary_to_integer(proplists:get_value(<<"content-length">>, Headers, <<"0">>)),
            read_body(S, Line, Headers, Rest, Len);
        [_] ->
            case gen_tcp:recv(S, 0, 5000) of
                {ok, More} -> read_request(S, <<Acc/binary, More/binary>>);
                E -> E
            end
    end.

read_body(_S, Line, Headers, Body, Len) when byte_size(Body) >= Len ->
    {ok, Line, Headers, Body};
read_body(S, Line, Headers, Body, Len) ->
    case gen_tcp:recv(S, 0, 5000) of
        {ok, More} -> read_body(S, Line, Headers, <<Body/binary, More/binary>>, Len);
        E -> E
    end.
