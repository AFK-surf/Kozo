-module(kozo_redis_idle_test_ffi).
%% A transport that closes idle connections (as the Workers one does), over
%% the native one, telling the test process what happens to its connections.
-export([connect/1, send/2, close/1, classify/2, idle_ms/0, closes_when_idle/1,
         reconnects_only_on_demand/0]).

-define(IDLE, 400).

connect(S) -> notify(connect), kozo_redis_tcp:connect(S).
send(Sock, Data) -> kozo_redis_tcp:send(Sock, Data).
close(Sock) -> notify(close), kozo_redis_tcp:close(Sock).
classify(Sock, M) -> kozo_redis_tcp:classify(Sock, M).
idle_ms() -> ?IDLE.

notify(What) ->
    case whereis(kozo_redis_idle_test) of
        undefined -> ok;
        Pid -> Pid ! {transport, What}
    end.

settings(Port) -> {settings, <<"127.0.0.1">>, Port, false, none, none, 0}.

%% Connected and never used: open until idle_ms has passed since the
%% connection (not since some earlier time), then closed by a tick.
%% {OpenBeforeIdle, ClosedAfter}.
closes_when_idle(Port) ->
    register(kozo_redis_idle_test, self()),
    {ok, C} = kozo_redis_ffi:start(settings(Port), ?MODULE),
    receive {transport, connect} -> ok after 2000 -> error(no_connect) end,
    wait_connected(C, 100),
    Open = receive {transport, close} -> false after ?IDLE div 2 -> true end,
    Closed = receive {transport, close} -> true after 2500 -> false end,
    kozo_redis_ffi:stop(C),
    unregister(kozo_redis_idle_test),
    {Open, Closed}.

wait_connected(_C, 0) -> error(never_connected);
wait_connected(C, N) ->
    %% pipeline/2 answers `disconnected` until the helper handed the socket over;
    %% ask with no command at all: recall never touches the socket.
    case sys:get_state(C) of
        St when element(3, St) =/= undefined -> ok;
        _ -> timer:sleep(10), wait_connected(C, N - 1)
    end.

%% Redis unreachable: after the first failed attempt nothing connects again
%% by itself (no `connect` within 1.5 s), only a command after the backoff.
reconnects_only_on_demand() ->
    register(kozo_redis_idle_test, self()),
    {ok, C} = kozo_redis_ffi:start(settings(1), ?MODULE),
    receive {transport, connect} -> ok after 2000 -> error(no_connect) end,
    Quiet = receive {transport, connect} -> false after 1500 -> true end,
    _ = kozo_redis_ffi:pipeline(C, [[<<"PING">>]]),
    Again = receive {transport, connect} -> true after 1000 -> false end,
    kozo_redis_ffi:stop(C),
    unregister(kozo_redis_idle_test),
    {Quiet, Again}.
