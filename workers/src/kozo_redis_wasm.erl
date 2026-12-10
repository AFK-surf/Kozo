-module(kozo_redis_wasm).
%% The Workers transport of the Redis client (`kozo_redis_ffi`): TCP or TLS
%% through the host's `beamc:tcp/1` driver (`beamc_wasm_tcp`, `workersTcp`).
%% The connection's state is in the process dictionary of the process that
%% connects, so the client's own process connects (3 s at most) and owns it;
%% from then on the host pushes data within the receive window and the client
%% takes it as messages (`classify/2`, `beamc_wasm_tcp:message/2`).
%% An idle connection is closed after 30 s: an open one keeps the Durable
%% Object from being evicted.
-export([connect/1, send/2, close/1, classify/2, idle_ms/0]).

-define(CONNECT_TIMEOUT, 3000).
-define(SEND_TIMEOUT, 5000).
-define(IDLE_MS, 30000).

connect(Settings = {settings, Host, Port, Tls, _User, _Password, _Db}) ->
    Mode = case Tls of true -> on; false -> off end,
    case beamc_wasm_tcp:connect(Host, Port, #{tls => Mode, timeout => ?CONNECT_TIMEOUT}) of
        {ok, Sock} ->
            Recv = fun(Timeout) ->
                           case beamc_wasm_tcp:recv(Sock, Timeout) of
                               {ok, Data} -> {ok, Data};
                               {error, Why} -> {error, Why};
                               Other -> {error, Other}
                           end
                   end,
            case kozo_redis_ffi:handshake(Settings, fun(Data) -> send(Sock, Data) end, Recv) of
                ok -> {ok, Sock};
                Error ->
                    close(Sock),
                    Error
            end;
        {error, Why} -> {error, Why}
    end.

send(Sock, Data) ->
    case beamc_wasm_tcp:send(Sock, Data, ?SEND_TIMEOUT) of
        ok -> ok;
        timeout -> {error, timeout};
        Error -> Error
    end.

close(Sock) -> beamc_wasm_tcp:close(Sock).

idle_ms() -> ?IDLE_MS.

%% One message of the client's mailbox (`beamc_wasm_tcp:message/2` takes the
%% data, grants the host credit for more and keeps the send credit).
classify(Sock, Message) ->
    case beamc_wasm_tcp:message(Sock, Message) of
        {ok, Data} -> {data, Data};
        ignore -> ignore;
        unknown -> ignore;
        _ -> closed
    end.
