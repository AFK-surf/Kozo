-module(kozo_redis_ffi).
%% A RESP2 client for the optional index (`kozo/index/redis`): one connection
%% per instance, plain TCP or TLS (OTP `ssl`, the operating system's CAs,
%% SNI and host name checked), owned by one process.  Commands are pipelined
%% on it: RESP answers in order, so a queue matches replies to callers.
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

-export([start/1, pipeline/2, send/3, recall/2, remember/3, stop/1]).
-export([encode/1, parse/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2,
         format_status/1]).

-define(CONNECT_TIMEOUT, 3000).
-define(COMMAND_TIMEOUT, 5000).
-define(MAX_BACKOFF, 5000).
-define(WARN_EVERY, 60000).

%% Settings: {settings, Host, Port, Tls, User, Password, Db} as the Gleam type
%% `redis.Settings` (User and Password are `none` or `{some, Bin}`).
start(Settings) ->
    case gen_server:start_link(?MODULE, Settings, []) of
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
             connecting = false, memo = #{}, warned = 0, down = false}).

init(Settings) ->
    process_flag(trap_exit, true),
    self() ! connect,
    erlang:send_after(1000, self(), tick),
    {ok, #st{settings = Settings}}.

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

handle_call({cmds, _}, _From, St = #st{sock = undefined}) ->
    {reply, {error, <<"disconnected">>}, St};
handle_call({cmds, Cmds}, From, St) ->
    {noreply, enqueue({call, From}, Cmds, St)};
handle_call({recall, Key}, _From, St = #st{memo = M}) ->
    {reply, maps:find(Key, M), St}.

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
            Entry = {Who, N, [], erlang:monotonic_time(millisecond)},
            St#st{pending = queue:in(Entry, P)};
        _ ->
            lost(fail(Who, <<"closed">>, St))
    end.

handle_info(connect, St = #st{sock = undefined, connecting = false, settings = S}) ->
    Parent = self(),
    spawn_link(fun() ->
                       Result = try connect(S, Parent)
                                catch C:R -> {error, {C, R}}
                                end,
                       Parent ! {connect_result, Result}
               end),
    {noreply, St#st{connecting = true}};
handle_info(connect, St) ->
    {noreply, St};
handle_info({connect_result, {ok, T, Sock}}, St = #st{dirty = D}) ->
    case try setopts(T, Sock, [{active, true}]) catch C:E -> {error, {C, E}} end of
        ok ->
            case St#st.down of
                true -> io:format(standard_error, "kozo: the Redis index is reachable again~n", []);
                false -> ok
            end,
            St1 = St#st{sock = Sock, transport = T, buf = <<>>, need = 0,
                        connecting = false, backoff = 100, dirty = #{}, down = false},
            %% Whatever could not be sent while we were away is rebuilt.
            {noreply, invalidate(maps:keys(D), St1)};
        Why ->
            close(T, Sock),
            {noreply, retry(Why, St)}
    end;
handle_info({connect_result, Why}, St) ->
    {noreply, retry(Why, St)};
handle_info({Tag, Sock, Data}, St = #st{sock = Sock, buf = Buf, need = Need})
  when Tag =:= tcp; Tag =:= ssl ->
    Buf1 = <<Buf/binary, Data/binary>>,
    case byte_size(Buf1) < Need of
        true -> {noreply, St#st{buf = Buf1}};
        false ->
            %% A reply we cannot read is a broken connection, never a crash.
            try drain(St#st{buf = Buf1, need = 0}) of
                St1 -> {noreply, St1}
            catch _:_ -> {noreply, lost(St#st{buf = <<>>})}
            end
    end;
handle_info({Tag, Sock}, St = #st{sock = Sock})
  when Tag =:= tcp_closed; Tag =:= ssl_closed ->
    {noreply, lost(St)};
handle_info({Tag, Sock, _Reason}, St = #st{sock = Sock})
  when Tag =:= tcp_error; Tag =:= ssl_error ->
    {noreply, lost(St)};
handle_info(tick, St = #st{pending = P, sock = Sock}) ->
    erlang:send_after(1000, self(), tick),
    Now = erlang:monotonic_time(millisecond),
    St1 = case queue:peek(P) of
              {value, {_, _, _, At}} when Now - At > ?COMMAND_TIMEOUT -> lost(St);
              _ when Sock =/= undefined, map_size(St#st.dirty) > 0 ->
                  invalidate(maps:keys(St#st.dirty), St#st{dirty = #{}});
              _ -> St
          end,
    {noreply, St1};
handle_info({'EXIT', _, _}, St) ->
    {noreply, St};
handle_info(_, St) ->
    {noreply, St}.

terminate(_, #st{sock = undefined}) -> ok;
terminate(_, #st{sock = Sock, transport = T}) -> close(T, Sock).

close(T, Sock) ->
    try T:close(Sock) catch _:_ -> ok end,
    ok.

%% A failed connection attempt: try again later, and say so now and then
%% (never the URL or the password).
retry(Why, St = #st{backoff = B, warned = Last}) ->
    erlang:send_after(B, self(), connect),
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
    St#st{connecting = false, backoff = min(B * 2, ?MAX_BACKOFF), warned = Warned,
          down = true}.

reason({error, {redis_error, Text}}) -> Text;
reason({error, {tls_alert, {Alert, _}}}) -> io_lib:format("TLS ~p", [Alert]);
reason({error, Atom}) when is_atom(Atom) -> atom_to_list(Atom);
reason({error, Text}) when is_binary(Text) -> Text;
reason({error, {C, _}}) when is_atom(C) -> atom_to_list(C);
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
        true -> ok;
        false -> erlang:send_after(St1#st.backoff, self(), connect)
    end,
    St1.

fail({call, From}, Why, St) -> gen_server:reply(From, {error, Why}), St;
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
finish({cast, Ws}, Replies, St = #st{dirty = D}) ->
    case lists:any(fun({redis_error, _}) -> true; (_) -> false end, Replies) of
        true -> St#st{dirty = D#{Ws => true}};
        false -> St
    end.

%% --- connecting (in a helper process) --------------------------------------------

connect({settings, Host, Port, Tls, User, Password, Db}, Owner) ->
    H = binary_to_list(Host),
    Base = [binary, {active, false}, {packet, raw}, {nodelay, true}, {keepalive, true},
            {send_timeout, ?COMMAND_TIMEOUT}, {send_timeout_close, true}],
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
            Hello = auth(User, Password) ++ select(Db),
            case handshake(T, Sock, Hello) of
                ok ->
                    case T:controlling_process(Sock, Owner) of
                        ok -> {ok, T, Sock};
                        Err -> T:close(Sock), Err
                    end;
                Err ->
                    T:close(Sock),
                    Err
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

auth(none, none) -> [];
auth(none, {some, P}) -> [[<<"AUTH">>, P]];
auth({some, U}, {some, P}) -> [[<<"AUTH">>, U, P]];
auth({some, _}, none) -> [].

select(0) -> [];
select(Db) -> [[<<"SELECT">>, integer_to_binary(Db)]].

handshake(_T, _Sock, []) -> ok;
handshake(T, Sock, Cmds) ->
    case T:send(Sock, [encode(C) || C <- Cmds]) of
        ok -> await(T, Sock, length(Cmds), <<>>);
        E -> E
    end.

await(_T, _Sock, 0, _Buf) -> ok;
await(T, Sock, N, Buf) ->
    case parse(Buf) of
        {ok, {redis_error, Why}, _} -> {error, Why};
        {ok, _, Rest} -> await(T, Sock, N - 1, Rest);
        {more, _} ->
            case T:recv(Sock, 0, ?CONNECT_TIMEOUT) of
                {ok, Data} -> await(T, Sock, N, <<Buf/binary, Data/binary>>);
                E -> E
            end
    end.

setopts(gen_tcp, Sock, Opts) -> inet:setopts(Sock, Opts);
setopts(ssl, Sock, Opts) -> ssl:setopts(Sock, Opts).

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
