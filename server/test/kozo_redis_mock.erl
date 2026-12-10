-module(kozo_redis_mock).
%% A RESP2 proxy on loopback for the index tests, in front of the real Redis
%% that KOZO_TEST_REDIS_URL names: every command runs there (its Lua
%% scripts, its full-text search); the proxy only adds what a test needs
%% around it.  That Redis must be one for tests alone: `flush` deletes every
%% `kozo:*` key in its database 0 and the search index `kozo_docs_v1`.
%%
%%   - its own password (AUTH answered here), so a client another test left
%%     behind cannot talk to this test's proxy, even on the same port;
%%   - SELECT answered here: everything runs in database 0, where Redis keeps
%%     its search indexes;
%%   - mode `plain`: FT.* and SEARCH.* are unknown commands (a Redis without
%%     search);
%%   - faults: `down` (connections closed and refused), `failing` (every
%%     command answers an error), `stalled` (nothing is answered until the
%%     fault clears), `garbage` (a reply that is not RESP), `refuse:<text>`
%%     (an HSET of a key holding <text>, or a build's `kozo:reindex` of one,
%%     answers an error), and, once, `cut_after:<name>` (a script whose first
%%     line is <name>, or a command named <name>, runs, and the connection
%%     is closed before its answer; the fault is `none` again once the cut
%%     happened);
%%   - the names of the commands received.
-export([start/2, port/1, set_fault/2, fault/1, flush/1, commands/1, stop/1,
         keys/1]).

-record(st, {mode, password, fault = none, log = [], conns = []}).

%% {Port, StatePid, AcceptorPid, Upstream}.
start(Mode, Password) ->
    Up = upstream(),
    St = spawn(fun() -> loop(#st{mode = binary_to_atom(Mode), password = Password}) end),
    {ok, L} = gen_tcp:listen(0, [binary, {active, false}, {reuseaddr, true},
                                 {ip, {127, 0, 0, 1}}]),
    {ok, Port} = inet:port(L),
    Acceptor = spawn(fun() -> accept(L, St, Up) end),
    ok = gen_tcp:controlling_process(L, Acceptor),
    {Port, St, Acceptor, Up}.

port({Port, _, _, _}) -> Port.

set_fault({_, St, _, _}, <<"refuse:", Text/binary>>) -> call(St, {fault, {refuse, Text}}), nil;
set_fault({_, St, _, _}, <<"cut_after:", Name/binary>>) -> call(St, {fault, {cut_after, Name}}), nil;
set_fault({_, St, _, _}, Fault) -> call(St, {fault, binary_to_atom(Fault)}), nil.

%% The fault now, as `set_fault` names it (a cut that happened is `none`).
fault({_, St, _, _}) ->
    case call(St, fault) of
        {refuse, Text} -> <<"refuse:", Text/binary>>;
        {cut_after, Name} -> <<"cut_after:", Name/binary>>;
        F -> atom_to_binary(F)
    end.

%% Every command name received so far, oldest first.
commands({_, St, _, _}) -> call(St, log).

%% Kozo's state gone, as after a FLUSHDB, and nothing else: every `kozo:*`
%% key and the search index.
flush(Mock = {_, _, _, Up}) ->
    _ = direct(Up, [<<"FT.DROPINDEX">>, <<"kozo_docs_v1">>]),
    [{integer, _} = direct(Up, [<<"DEL">> | Ks]) || Ks <- chunks(keys(Mock), 500)],
    nil.

keys({_, _, _, Up}) ->
    {array, Ks} = direct(Up, [<<"KEYS">>, <<"kozo:*">>]),
    lists:usort([K || {bulk, K} <- Ks]).

chunks([], _) -> [];
chunks(L, N) when length(L) =< N -> [L];
chunks(L, N) -> {A, B} = lists:split(N, L), [A | chunks(B, N)].

stop({_, St, Acceptor, _}) -> call(St, {fault, down}), exit(Acceptor, kill), exit(St, kill), nil.

call(St, Msg) ->
    Ref = make_ref(),
    St ! {Ref, self(), Msg},
    receive {Ref, Reply} -> Reply after 5000 -> error(mock_timeout) end.

loop(St) ->
    receive
        {Ref, From, Msg} ->
            {Reply, St1} = handle(Msg, St),
            From ! {Ref, Reply},
            loop(St1)
    end.

handle(fault, St) -> {St#st.fault, St};
handle(mode, St) -> {St#st.mode, St};
handle(password, St) -> {St#st.password, St};
handle(log, St) -> {lists:reverse(St#st.log), St};
handle({log, Name}, St) -> {ok, St#st{log = [Name | St#st.log]}};
handle({conn, Pid}, St) -> {ok, St#st{conns = [Pid | St#st.conns]}};
handle({fault, down}, St) ->
    [exit(P, kill) || P <- St#st.conns],
    {ok, St#st{fault = down, conns = []}};
handle({fault, F}, St) -> {ok, St#st{fault = F}};
%% A command or script arrives: whether the connection is cut after it (once).
handle({cut, Name}, St = #st{fault = {cut_after, Name}}) -> {true, St#st{fault = none}};
handle({cut, _}, St) -> {false, St}.

%% --- the real Redis ---------------------------------------------------------------

%% {Host, Port, Password | none} of KOZO_TEST_REDIS_URL.
upstream() ->
    Url = case os:getenv("KOZO_TEST_REDIS_URL") of
              false -> error(no_kozo_test_redis_url);
              U -> U
          end,
    #{host := Host} = Parsed = uri_string:parse(Url),
    Pw = case maps:get(userinfo, Parsed, "") of
             "" -> none;
             Info -> list_to_binary(lists:last(string:split(Info, ":")))
         end,
    {Host, maps:get(port, Parsed, 6379), Pw}.

connect({Host, Port, Pw}) ->
    {ok, S} = gen_tcp:connect(Host, Port, [binary, {active, false}], 3000),
    case Pw of
        none -> {S, <<>>};
        _ ->
            ok = gen_tcp:send(S, encode([<<"AUTH">>, Pw])),
            {{simple, <<"OK">>}, _, Rest} = recv(S, <<>>),
            {S, Rest}
    end.

%% One command on a connection of its own.
direct(Up, Cmd) ->
    {S, Buf} = connect(Up),
    ok = gen_tcp:send(S, encode(Cmd)),
    {Reply, _, _} = recv(S, Buf),
    gen_tcp:close(S),
    Reply.

%% {Reply, its bytes, the rest}.
recv(S, Buf) ->
    case kozo_redis_ffi:parse(Buf) of
        {ok, Reply, Rest} -> {Reply, binary:part(Buf, 0, byte_size(Buf) - byte_size(Rest)), Rest};
        {more, _} ->
            {ok, Data} = gen_tcp:recv(S, 0),
            recv(S, <<Buf/binary, Data/binary>>)
    end.

encode(Args) ->
    [<<"*">>, integer_to_binary(length(Args)), <<"\r\n">>
     | [[<<"$">>, integer_to_binary(byte_size(A)), <<"\r\n">>, A, <<"\r\n">>] || A <- Args]].

%% --- the proxy ---------------------------------------------------------------------

accept(L, St, Up) ->
    case gen_tcp:accept(L) of
        {ok, S} ->
            case call(St, fault) of
                down -> gen_tcp:close(S);
                _ ->
                    Pid = spawn(fun() -> receive go -> conn(S, St, connect(Up), <<>>, false) end end),
                    ok = gen_tcp:controlling_process(S, Pid),
                    call(St, {conn, Pid}),
                    Pid ! go
            end,
            accept(L, St, Up);
        {error, _} -> ok
    end.

conn(S, St, Up = {U, UBuf}, Buf, Authed) ->
    case kozo_redis_ffi:parse(Buf) of
        {ok, {array, Args0}, Rest} ->
            Args = [B || {bulk, B} <- Args0],
            Name = string:uppercase(hd(Args)),
            call(St, {log, Name}),
            wait_unstalled(St),
            Cut = case Name of
                      <<"EVAL">> -> call(St, {cut, first_line(lists:nth(2, Args))});
                      _ -> call(St, {cut, Name})
                  end,
            Raw = binary:part(Buf, 0, byte_size(Buf) - byte_size(Rest)),
            Pw = call(St, password),
            {Reply, Up1, Authed1} =
                case {Name, Authed, Pw} of
                    {<<"AUTH">>, _, _} -> auth(tl(Args), Pw, Up);
                    {_, false, {some, _}} ->
                        {err(<<"NOAUTH Authentication required.">>), Up, false};
                    {<<"SELECT">>, _, _} -> {<<"+OK\r\n">>, Up, Authed};
                    _ ->
                        case local(Name, Args, St) of
                            {reply, R} -> {R, Up, Authed};
                            forward ->
                                ok = gen_tcp:send(U, Raw),
                                {_, Bytes, URest} = recv(U, UBuf),
                                {Bytes, {U, URest}, Authed}
                        end
                end,
            case {Cut, call(St, fault)} of
                {true, _} -> gen_tcp:close(S), exit(normal);
                {_, garbage} -> gen_tcp:send(S, <<"$x\r\n">>);
                _ -> gen_tcp:send(S, Reply)
            end,
            conn(S, St, Up1, Rest, Authed1);
        {more, _} ->
            case gen_tcp:recv(S, 0) of
                {ok, Data} -> conn(S, St, Up, <<Buf/binary, Data/binary>>, Authed);
                {error, _} -> ok
            end
    end.

%% What the proxy answers itself instead of the real Redis.
local(Name, Args, St) ->
    case {call(St, fault), call(St, mode), Name} of
        {failing, _, _} -> {reply, err(<<"ERR injected failure">>)};
        {{refuse, Text}, _, _} when Name =:= <<"HSET">>; Name =:= <<"EVAL">> ->
            %% A document's hash written alone, or by a build's script.
            Key = case Args of
                      [_, Script, _, K | _] when Name =:= <<"EVAL">> ->
                          case first_line(Script) of
                              <<"-- kozo:reindex v1">> -> K;
                              _ -> <<>>
                          end;
                      [_, K | _] -> K
                  end,
            case Key =/= <<>> andalso binary:match(Key, Text) =/= nomatch of
                true -> {reply, err(<<"ERR value too large">>)};
                false -> forward
            end;
        {_, plain, <<"FT.", _/binary>>} -> {reply, unknown(Name)};
        {_, plain, <<"SEARCH.", _/binary>>} -> {reply, unknown(Name)};
        _ -> forward
    end.

first_line(Script) -> hd(binary:split(Script, <<"\n">>)).

%% `stalled`: commands wait unanswered, in order, until the fault clears.
wait_unstalled(St) ->
    case call(St, fault) of
        stalled -> timer:sleep(20), wait_unstalled(St);
        _ -> ok
    end.

auth([Pw], {some, Pw}, Up) -> {<<"+OK\r\n">>, Up, true};
auth([_User, Pw], {some, Pw}, Up) -> {<<"+OK\r\n">>, Up, true};
auth(_, none, Up) -> {err(<<"ERR AUTH <password> called without any password configured">>), Up, false};
auth(_, _, Up) -> {err(<<"WRONGPASS invalid username-password pair">>), Up, false}.

err(Text) -> [<<"-">>, Text, <<"\r\n">>].

unknown(Name) -> err(<<"ERR unknown command '", Name/binary, "', with args beginning with: ">>).
