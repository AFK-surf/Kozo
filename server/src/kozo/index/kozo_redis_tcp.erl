-module(kozo_redis_tcp).
%% The native transport of the Redis client (`kozo_redis_ffi`): OTP `gen_tcp`,
%% or `ssl` with the operating system's CAs, SNI and the host name checked.
%% It connects in a helper process (3 s at most), so the client never waits
%% for a connection: the helper does the handshake, hands the socket to the
%% client, tells it with `{connect_result, Result}` and only then makes the
%% socket active, so its data and its close come to a client that knows it.
-export([connect/1, send/2, close/1, classify/2, idle_ms/0]).

-define(CONNECT_TIMEOUT, 3000).
-define(SEND_TIMEOUT, 5000).

connect(Settings) ->
    Owner = self(),
    spawn_link(fun() ->
                       case try open(Settings, Owner) catch C:R -> {error, {C, R}} end of
                           {ok, {T, Sock}} ->
                               Owner ! {connect_result, {ok, {T, Sock}}},
                               %% A socket closed meanwhile: the client's next send
                               %% finds it so and connects again.
                               _ = setopts(T, Sock, [{active, true}]),
                               ok;
                           Error ->
                               Owner ! {connect_result, Error}
                       end
               end),
    pending.

send({T, Sock}, Data) -> T:send(Sock, Data).

%% A connection stays open: nothing here costs while it waits.
idle_ms() -> infinity.

close({T, Sock}) ->
    try T:close(Sock) catch _:_ -> ok end,
    ok.

classify({_, Sock}, {Tag, Sock, Data}) when Tag =:= tcp; Tag =:= ssl -> {data, Data};
classify({_, Sock}, {Tag, Sock}) when Tag =:= tcp_closed; Tag =:= ssl_closed -> closed;
classify({_, Sock}, {Tag, Sock, _}) when Tag =:= tcp_error; Tag =:= ssl_error -> closed;
classify(_, _) -> ignore.

open(Settings = {settings, Host, Port, Tls, _User, _Password, _Db}, Owner) ->
    H = binary_to_list(Host),
    Base = [binary, {active, false}, {packet, raw}, {nodelay, true}, {keepalive, true},
            {send_timeout, ?SEND_TIMEOUT}, {send_timeout_close, true}],
    Opened = case Tls of
                 true ->
                     _ = application:ensure_all_started(ssl),
                     case ssl:connect(H, Port, Base ++ tls_options(H), ?CONNECT_TIMEOUT) of
                         {ok, S} -> {ok, ssl, S};
                         E -> E
                     end;
                 false ->
                     case gen_tcp:connect(H, Port, Base, ?CONNECT_TIMEOUT) of
                         {ok, S} -> {ok, gen_tcp, S};
                         E -> E
                     end
             end,
    case Opened of
        {ok, T, Sock} ->
            Handshake = kozo_redis_ffi:handshake(Settings,
                                                 fun(Data) -> T:send(Sock, Data) end,
                                                 fun(Timeout) -> T:recv(Sock, 0, Timeout) end),
            Handed = case Handshake of
                         ok -> T:controlling_process(Sock, Owner);
                         Err -> Err
                     end,
            case Handed of
                ok -> {ok, {T, Sock}};
                Err2 ->
                    T:close(Sock),
                    Err2
            end;
        {error, Why} -> {error, Why}
    end.

tls_options(Host) ->
    [{verify, verify_peer},
     {cacerts, public_key:cacerts_get()},
     {server_name_indication, Host},
     {depth, 10},
     {customize_hostname_check,
      [{match_fun, public_key:pkix_verify_hostname_match_fun(https)}]}].

setopts(gen_tcp, Sock, Opts) -> inet:setopts(Sock, Opts);
setopts(ssl, Sock, Opts) -> ssl:setopts(Sock, Opts).
