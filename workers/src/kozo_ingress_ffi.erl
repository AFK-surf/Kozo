%% The Workers host's side of the transport (kozo_workers/ingress): requests arrive through
%% beamc_wasm_ingress (`beamc:ingress/1`), each in a process of its own that owns its port;
%% when the client goes away the host ends the port with econnreset, which ends that process
%% (and with it an event stream's subscription).
-module(kozo_ingress_ffi).
-export([serve/1, request/1, read_chunk/1, reply/4, stream_reply/3, send/2, finish/1,
         fetch/5, say/1, set_version/1]).

-define(BODY_TIMEOUT, 60000).

%% The default listener with beamc's default acceptors; Handle(Request) answers each request.
serve(Handle) ->
    {ok, _} = beamc_wasm_ingress:serve("default", #{}, Handle),
    nil.

%% {Method, Url, Headers with lower-case names}
request(#{method := Method, url := Url, headers := Headers}) ->
    {Method, Url, [{string:lowercase(K), V} || {K, V} <- Headers]}.

%% {ok, {chunk, Data}} | {ok, done} | {error, nil}
read_chunk(Request) ->
    case beamc_wasm_ingress:read_chunk(Request, ?BODY_TIMEOUT) of
        {data, Data} -> {ok, {chunk, Data}};
        eof -> {ok, done};
        _ -> {error, nil}
    end.

reply(Request, Status, Headers, Body) ->
    result(beamc_wasm_ingress:reply(Request, Status, Headers, Body)).

stream_reply(Request, Status, Headers) ->
    result(beamc_wasm_ingress:stream_reply(Request, Status, Headers)).

send(Request, Data) ->
    result(beamc_wasm_ingress:send(Request, Data)).

finish(Request) ->
    result(beamc_wasm_ingress:finish(Request)).

result(ok) -> {ok, nil};
result(_) -> {error, nil}.

%% Outbound HTTP through the host's fetch (`beamc:http/1`): {ok, {Status, Headers, Body}}
%% or {error, Reason}.
fetch(Method, Url, Headers, Body, TimeoutMs) ->
    case beamc_wasm_http:request(Method, Url, Headers, Body, #{timeout => TimeoutMs}) of
        {ok, Status, RespHeaders, RespBody} -> {ok, {Status, RespHeaders, RespBody}};
        {error, Reason} -> {error, unicode:characters_to_binary(io_lib:format("~p", [Reason]))}
    end.

%% A line on the host's log (fd 1, through the default group leader).
say(Text) ->
    io:put_chars([Text, $\n]),
    nil.

%% kozo/version reads it (kozo_ffi:version/0): there is no application controller here.
set_version(Version) ->
    persistent_term:put(kozo_version, Version),
    nil.
