-module(kozo_redis_ffi).
%% A RESP2 client for the optional index (`kozo/index/redis`) and the relay
%% of live events (`kozo/events/relay`): one connection per client, plain TCP
%% or TLS, owned by one process.  Commands are pipelined on it: RESP answers
%% in order, so a queue matches replies to callers.
%%
%% The connection is the transport's, a module of five functions, called in
%% the client's process, which owns the connection and gets its data as
%% messages: `connect(Settings)` (`{ok, Sock}` connected and past the
%% handshake, `pending` when a `{connect_result, {ok, Sock} | Error}` message
%% will say, or an error), `send(Sock, IoData)`, `close(Sock)`,
%% `classify(Sock, Message)` (`{data, Bin}`, `closed` or `ignore`) and
%% `idle_ms()`: `infinity`, or how long a connection with nothing to do
%% stays open; it is then closed, and made again by the next command (where
%% an open connection costs, as one keeps a Durable Object from being
%% evicted).  The handshake is `handshake/3`'s.  Native: `kozo_redis_tcp`
%% (OTP `gen_tcp`/`ssl`, connecting in a helper process, never idle);
%% Workers: `kozo_redis_wasm` (`beamc_wasm_tcp`, connecting in the client's
%% process).
%%
%% Redis is never on the critical path of a write: the connection is made by
%% a helper process (3 s timeout) while callers are answered `disconnected`
%% at once; sends time out after 5 s (`send_timeout_close`), a command waiting
%% more than 5 s for its answer closes the connection, which is then made
%% again with backoff.  Index updates sent without waiting (`send/3`) that
%% cannot be delivered mark their workspace dirty; once connected again, its
%% `gen` is incremented and its `state` key deleted, so the workspace is
%% rebuilt from the storage (the only source of truth) on its next use.
%%
%% The handle is the connection process, linked to the process that started
%% it: a crash of the client (a bug: an unreachable, dropped or garbled
%% connection is not one) takes the instance down, to be restarted, as a crash
%% anywhere else does.  Its status never shows the settings (the
%% password), commands or replies (document text).
-behaviour(gen_server).

-export([start/1, start/2, pipeline/2, send/3, fire/2, recall/2, remember/3, stop/1]).
-export([encode/1, parse/1, handshake/3]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2,
         format_status/1]).

-define(CONNECT_TIMEOUT, 3000).
-define(COMMAND_TIMEOUT, 5000).
-define(MAX_BACKOFF, 5000).
-define(WARN_EVERY, 60000).

%% Settings: {settings, Host, Port, Tls, User, Password, Db} as the Gleam type
%% `redis.Settings` (User and Password are `none` or `{some, Bin}`).
start(Settings) -> start(Settings, kozo_redis_tcp).

%% The same over another transport (the Workers build's).
start(Settings, Transport) ->
    case gen_server:start_link(?MODULE, {Settings, Transport}, []) of
        {ok, Pid} -> {ok, Pid};
        _ -> {error, <<"cannot start the Redis client">>}
    end.

stop(Client) ->
    try gen_server:stop(Client) catch _:_ -> ok end,
    nil.

%% Run commands, in order, on the connection: {ok, [Reply]} or {error, Why}.
pipeline(_Client, []) -> {ok, []};
pipeline(Client, Cmds) ->
    try gen_server:call(Client, {cmds, Cmds}, ?COMMAND_TIMEOUT + 1000)
    catch
        exit:{timeout, _} -> {error, <<"timeout">>};
        exit:_ -> {error, <<"the Redis client is down">>}
    end.

%% Send commands without waiting for them; a failure marks Ws dirty.
send(_Client, _Ws, []) -> nil;
send(Client, Ws, Cmds) -> gen_server:cast(Client, {send, Ws, Cmds}), nil.

%% Send commands without waiting; nothing is marked when they are lost.
fire(_Client, []) -> nil;
fire(Client, Cmds) -> gen_server:cast(Client, {send, none, Cmds}), nil.

%% A value the client keeps for its owner (the detected search dialect).
recall(Client, Key) ->
    try gen_server:call(Client, {recall, Key}, 1000) of
        {ok, V} -> {ok, V};
        error -> {error, nil}
    catch exit:_ -> {error, nil}
    end.

remember(Client, Key, Value) -> gen_server:cast(Client, {remember, Key, Value}), nil.

%% --- the connection process ----------------------------------------------------

-record(st, {settings, sock = undefined, transport, buf = <<>>, need = 0,
             pending = queue:new(), dirty = #{}, backoff = 100,
             connecting = false, memo = #{}, warned = 0, down = false,
             %% Closed for having nothing to do; `used`: the last send or data.
             idle = false, used = 0, retry_at = 0,
             %% A `tick` is due: only while there is a connection to watch.
             ticking = false}).

init({Settings, Transport}) ->
    process_flag(trap_exit, true),
    self() ! connect,
    {ok, #st{settings = Settings, transport = Transport}}.

%% No password, command or document text in crash reports or `sys` output.
format_status(Status) ->
    maps:map(fun(state, St) -> redact(St);
                (message, _) -> redacted;
                (log, _) -> redacted;
                (_, V) -> V
             end, Status).

redact(#st{sock = Sock, dirty = D}) ->
    #{connected => Sock =/= undefined, dirty => map_size(D)};
redact(_) -> redacted.

handle_call(Call = {cmds, _}, From, St = #st{sock = undefined, idle = true}) ->
    case wake(St) of
        St1 = #st{sock = undefined} -> {reply, {error, <<"disconnected">>}, St1};
        St1 -> handle_call(Call, From, St1)
    end;
handle_call({cmds, _}, _From, St = #st{sock = undefined}) ->
    {reply, {error, <<"disconnected">>}, St};
handle_call({cmds, Cmds}, From, St) ->
    {noreply, enqueue({call, From}, Cmds, St)};
handle_call({recall, Key}, _From, St = #st{memo = M}) ->
    {reply, maps:find(Key, M), St}.

handle_cast(Cast = {send, Ws, _}, St = #st{sock = undefined, idle = true}) ->
    case wake(St) of
        St1 = #st{sock = undefined, dirty = D} when Ws =/= none ->
            {noreply, St1#st{dirty = D#{Ws => true}}};
        St1 = #st{sock = undefined} -> {noreply, St1};
        St1 -> handle_cast(Cast, St1)
    end;
handle_cast({send, none, _}, St = #st{sock = undefined}) ->
    {noreply, St};
handle_cast({send, Ws, _}, St = #st{sock = undefined, dirty = D}) ->
    {noreply, St#st{dirty = D#{Ws => true}}};
handle_cast({send, Ws, Cmds}, St) ->
    {noreply, enqueue({cast, Ws}, Cmds, St)};
handle_cast({remember, Key, Value}, St = #st{memo = M}) ->
    {noreply, St#st{memo = M#{Key => Value}}}.

enqueue(Who, Cmds, St = #st{sock = Sock, transport = T, pending = P}) ->
    N = length(Cmds),
    case try T:send(Sock, [encode(C) || C <- Cmds]) catch _:_ -> error end of
        ok ->
            Now = erlang:monotonic_time(millisecond),
            St#st{pending = queue:in({Who, N, [], Now}, P), used = Now};
        _ ->
            lost(fail(Who, <<"closed">>, St))
    end.

handle_info(connect, St = #st{sock = undefined, connecting = false, settings = S,
                              transport = T}) ->
    case try T:connect(S) catch C:R -> {error, {C, R}} end of
        pending -> {noreply, St#st{connecting = true}};
        Result -> handle_info({connect_result, Result}, St#st{connecting = true})
    end;
handle_info(connect, St) ->
    {noreply, St};
handle_info({connect_result, {ok, Sock}}, St = #st{dirty = D}) ->
    case St#st.down of
        true -> io:format(standard_error, "kozo: the Redis index is reachable again~n", []);
        false -> ok
    end,
    St1 = St#st{sock = Sock, buf = <<>>, need = 0,
                connecting = false, backoff = 100, dirty = #{}, down = false,
                used = erlang:monotonic_time(millisecond)},
    %% Whatever could not be sent while we were away is rebuilt.
    {noreply, ticking(invalidate(maps:keys(D), St1))};
handle_info({connect_result, Why}, St) ->
    {noreply, retry(Why, St)};
handle_info(tick, St0 = #st{pending = P, sock = Sock}) ->
    St = St0#st{ticking = false},
    Now = erlang:monotonic_time(millisecond),
    St1 = case queue:peek(P) of
              {value, {_, _, _, At}} when Now - At > ?COMMAND_TIMEOUT -> lost(St);
              _ when Sock =/= undefined, map_size(St#st.dirty) > 0 ->
                  invalidate(maps:keys(St#st.dirty), St#st{dirty = #{}});
              empty -> idle(Now, St);
              _ -> St
          end,
    {noreply, ticking(St1)};
handle_info({'EXIT', _, _}, St) ->
    {noreply, St};
handle_info(_, St = #st{sock = undefined}) ->
    {noreply, St};
handle_info(Message, St = #st{sock = Sock, transport = T}) ->
    case T:classify(Sock, Message) of
        {data, Data} -> {noreply, received(Data, St)};
        closed -> {noreply, lost(St)};
        ignore -> {noreply, St}
    end.

received(Data, St0 = #st{buf = Buf, need = Need}) ->
    St = St0#st{used = erlang:monotonic_time(millisecond)},
    Buf1 = <<Buf/binary, Data/binary>>,
    case byte_size(Buf1) < Need of
        true -> St#st{buf = Buf1};
        false ->
            %% A reply we cannot read is a broken connection, never a crash.
            try drain(St#st{buf = Buf1, need = 0})
            catch _:_ -> lost(St#st{buf = <<>>})
            end
    end.

terminate(_, #st{sock = undefined}) -> ok;
terminate(_, #st{sock = Sock, transport = T}) -> close(T, Sock).

close(T, Sock) ->
    try T:close(Sock) catch _:_ -> ok end,
    ok.

%% The next `tick`, while there is a connection: it watches replies that do
%% not come, updates lost while away and idleness, none of which exists
%% without one (pending commands and dirty marks wait for the next
%% connection).  No timer is left otherwise: on Workers a timer that waits in
%% the VM keeps the Durable Object from being evicted, as an open socket does.
ticking(St = #st{sock = undefined}) -> St;
ticking(St = #st{ticking = true}) -> St;
ticking(St) ->
    erlang:send_after(1000, self(), tick),
    St#st{ticking = true}.

%% A connection with nothing to do for the transport's `idle_ms`: closed,
%% without connecting again until a command comes (`wake/1`).
idle(_Now, St = #st{sock = undefined}) -> St;
idle(Now, St = #st{sock = Sock, transport = T, used = Used}) ->
    case T:idle_ms() of
        Ms when is_integer(Ms), Now - Used >= Ms ->
            close(T, Sock),
            St#st{sock = undefined, buf = <<>>, need = 0, idle = true};
        _ -> St
    end.

%% A command for a connection closed for idleness, or lost: connect now (the
%% Workers transport connects in this process), unless the backoff after a
%% failed attempt has not passed: the command then fails at once, as while
%% any connection is being made.
wake(St = #st{retry_at = At}) ->
    case erlang:monotonic_time(millisecond) >= At of
        true ->
            {noreply, St1} = handle_info(connect, St#st{idle = false}),
            St1;
        false -> St
    end.

%% A failed connection attempt: try again later, and say so now and then
%% (never the URL or the password).
retry(Why, St = #st{backoff = B, warned = Last}) ->
    St0 = later(St),
    Now = erlang:monotonic_time(millisecond),
    Warned = case Last =:= 0 orelse Now - Last >= ?WARN_EVERY of
                 true ->
                     io:format(standard_error,
                               "kozo: the Redis index is unreachable (~ts); "
                               "writes go on, search answers 503 until it is back~n",
                               [reason(Why)]),
                     Now;
                 false -> Last
             end,
    St0#st{connecting = false, backoff = min(B * 2, ?MAX_BACKOFF), warned = Warned,
           down = true}.

%% Connect again: after the backoff, or, with a transport whose connections
%% close when idle (Workers), at the next command (`wake/1`): nothing there
%% connects in the background, which would keep the object from ever being
%% evicted while Redis is away.
later(St = #st{transport = T, backoff = B}) ->
    case T:idle_ms() of
        infinity ->
            erlang:send_after(B, self(), connect),
            St;
        _ -> St#st{idle = true, retry_at = erlang:monotonic_time(millisecond) + B}
    end.

reason({error, {redis_error, Text}}) -> Text;
reason({error, {tls_alert, {Alert, _}}}) -> io_lib:format("TLS ~p", [Alert]);
reason({error, Atom}) when is_atom(Atom) -> atom_to_list(Atom);
reason({error, Text}) when is_binary(Text) -> Text;
reason({error, {C, _}}) when is_atom(C) -> atom_to_list(C);
%% A host driver's refusal (Workers): its reason and message.
reason({error, {R, M}}) when is_binary(R), is_binary(M) -> [R, ": ", M];
reason(_) -> "connection failed".

%% Delete the `state` of workspaces whose updates were lost, after counting
%% it in their `gen`: a build that began before does not mark them `ready`
%% (`kozo:finish`).  One script, so both happen or neither (a Redis out of
%% memory refuses the `INCR` and may still take the `DEL`); refused, the
%% workspace stays dirty and is tried again a tick later.
-define(INVALIDATE, <<"-- kozo:invalidate v1\nredis.call('INCR', KEYS[1])\nredis.call('DEL', KEYS[2])\nreturn 1">>).
invalidate([], St) -> St;
invalidate([W | Rest], St = #st{sock = undefined, dirty = D}) ->
    invalidate(Rest, St#st{dirty = D#{W => true}});
invalidate([W | Rest], St) when is_binary(W) ->
    %% Marked dirty again if even this fails.
    invalidate(Rest, enqueue({cast, W}, [[<<"EVAL">>, ?INVALIDATE, <<"2">>,
                                          <<"kozo:idx:v1:", W/binary, ":gen">>,
                                          <<"kozo:idx:v1:", W/binary, ":state">>]], St));
invalidate([_ | Rest], St) -> invalidate(Rest, St).

%% The connection is gone: everyone waiting hears so, and we connect again.
lost(St = #st{sock = Sock, transport = T, pending = P}) ->
    case Sock of
        undefined -> ok;
        _ -> close(T, Sock)
    end,
    St1 = lists:foldl(fun({Who, _, _, _}, Acc) -> fail(Who, <<"closed">>, Acc) end,
                      St#st{sock = undefined, pending = queue:new(),
                            buf = <<>>, need = 0},
                      queue:to_list(P)),
    case St1#st.connecting of
        true -> St1;
        false -> later(St1)
    end.

fail({call, From}, Why, St) -> gen_server:reply(From, {error, Why}), St;
fail({cast, none}, _Why, St) -> St;
fail({cast, Ws}, _Why, St = #st{dirty = D}) -> St#st{dirty = D#{Ws => true}}.

%% Hand every complete reply to the caller at the head of the queue.
drain(St = #st{buf = Buf, pending = P}) ->
    case parse(Buf) of
        {more, Need} -> St#st{need = Need};
        {ok, Reply, Rest} ->
            case queue:out(P) of
                {empty, _} -> lost(St);
                {{value, {Who, N, Acc, At}}, P1} ->
                    Acc1 = [Reply | Acc],
                    St1 = case length(Acc1) of
                              N -> finish(Who, lists:reverse(Acc1), St#st{pending = P1});
                              _ -> St#st{pending = queue:in_r({Who, N, Acc1, At}, P1)}
                          end,
                    drain(St1#st{buf = Rest})
            end
    end.

finish({call, From}, Replies, St) -> gen_server:reply(From, {ok, Replies}), St;
finish({cast, none}, _Replies, St) -> St;
finish({cast, Ws}, Replies, St = #st{dirty = D}) ->
    case lists:any(fun({redis_error, _}) -> true; (_) -> false end, Replies) of
        true -> St#st{dirty = D#{Ws => true}};
        false -> St
    end.

%% --- connecting (in the transport's helper process) ------------------------------

%% The commands a new connection starts with.
hello({settings, _Host, _Port, _Tls, User, Password, Db}) ->
    auth(User, Password) ++ select(Db).

auth(none, none) -> [];
auth(none, {some, P}) -> [[<<"AUTH">>, P]];
auth({some, U}, {some, P}) -> [[<<"AUTH">>, U, P]];
auth({some, _}, none) -> [].

select(0) -> [];
select(Db) -> [[<<"SELECT">>, integer_to_binary(Db)]].

%% Sends the handshake of Settings with Send(IoData) and reads its replies
%% with Recv(Timeout) -> {ok, Bin} | Error: ok, or the error (a refusal
%% included).  Nothing is sent after it before the owner has the socket.
handshake(Settings, Send, Recv) ->
    case hello(Settings) of
        [] -> ok;
        Cmds ->
            case Send([encode(C) || C <- Cmds]) of
                ok -> await(Recv, length(Cmds), <<>>);
                E -> E
            end
    end.

await(_Recv, 0, _Buf) -> ok;
await(Recv, N, Buf) ->
    case parse(Buf) of
        {ok, {redis_error, Why}, _} -> {error, Why};
        {ok, _, Rest} -> await(Recv, N - 1, Rest);
        {more, _} ->
            case Recv(?CONNECT_TIMEOUT) of
                {ok, Data} -> await(Recv, N, <<Buf/binary, Data/binary>>);
                E -> E
            end
    end.

%% --- RESP2 ---------------------------------------------------------------------

encode(Args) ->
    [<<"*">>, integer_to_binary(length(Args)), <<"\r\n">>
     | [bulk(A) || A <- Args]].

bulk(A) when is_integer(A) -> bulk(integer_to_binary(A));
bulk(A) when is_binary(A) ->
    [<<"$">>, integer_to_binary(byte_size(A)), <<"\r\n">>, A, <<"\r\n">>].

%% One reply from the front of Bin: {ok, Reply, Rest}, or {more, Need} where
%% Need is a size the buffer must at least reach before the reply can be
%% complete.  Replies are the Gleam type `redis.Reply`.
parse(Bin) -> parse(Bin, 0).

parse(Bin, Base) ->
    case Bin of
        <<>> -> {more, Base + 1};
        <<Type, Rest/binary>> ->
            case line(Rest) of
                more -> {more, Base + byte_size(Bin) + 1};
                {Line, After} ->
                    Used = byte_size(Bin) - byte_size(After),
                    value(Type, Line, After, Base + Used)
            end
    end.

line(Bin) ->
    case binary:match(Bin, <<"\r\n">>) of
        nomatch -> more;
        {At, 2} -> {binary:part(Bin, 0, At), binary:part(Bin, At + 2, byte_size(Bin) - At - 2)}
    end.

value($+, Line, After, _) -> {ok, {simple, Line}, After};
value($-, Line, After, _) -> {ok, {redis_error, Line}, After};
value($:, Line, After, _) -> {ok, {integer, binary_to_integer(Line)}, After};
value($$, Line, After, Base) ->
    case binary_to_integer(Line) of
        -1 -> {ok, null, After};
        Len when byte_size(After) >= Len + 2 ->
            <<Data:Len/binary, "\r\n", Rest/binary>> = After,
            {ok, {bulk, Data}, Rest};
        Len -> {more, Base + Len + 2}
    end;
value($*, Line, After, Base) ->
    case binary_to_integer(Line) of
        -1 -> {ok, null, After};
        N when N >= 0 -> elements(N, After, Base, [])
    end;
value(_, Line, After, _) -> {ok, {redis_error, <<"unexpected reply: ", Line/binary>>}, After}.

elements(0, Rest, _Base, Acc) -> {ok, {array, lists:reverse(Acc)}, Rest};
elements(N, Bin, Base, Acc) ->
    case parse(Bin, Base) of
        {ok, V, Rest} ->
            elements(N - 1, Rest, Base + byte_size(Bin) - byte_size(Rest), [V | Acc]);
        More -> More
    end.
