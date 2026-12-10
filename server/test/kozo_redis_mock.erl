-module(kozo_redis_mock).
%% A RESP2 server on loopback for the index tests: the commands Kozo sends,
%% with Redis semantics, plus the full-text search of one dialect:
%%
%%   upstash     SEARCH.CREATE / SEARCH.QUERY (JSON filters: $must, $should,
%%               $mustNot, $eq, bare values; KEYWORD and TEXT fields)
%%   redisearch  FT.CREATE / FT.SEARCH (@tag:{v}, @f:term, @f1|f2:term,
%%               backslash escapes)
%%   plain       neither (a Redis without search)
%%
%% The other dialect's commands are unknown, as on the real servers.  Faults
%% can be injected: `down` (connections closed and refused), `failing`
%% (every command answers an error), `stalled` (nothing is answered until
%% the fault clears), and, once each, `cut_before:<script>` (the connection
%% is closed when a script whose first line is <script>, or a command named
%% <script>, arrives, before it runs) and `cut_after:<script>` (it runs, and
%% the connection is closed before its answer); the fault is `none` again
%% once the cut happened.
-export([start/2, start/3, port/1, set_fault/2, fault/1, flush/1, commands/1, stop/1,
         keys/1]).

-record(db, {mode, password, strings = #{}, hashes = #{}, zsets = #{},
             sets = #{}, indexes = #{}, fault = none, log = [], conns = []}).

%% {ok, Mock} where Mock is {Port, DbPid, ListenerPid}.
start(Mode, Password) -> start(Mode, Password, 0).

%% On a given port (0: any free one).
start(Mode, Password, Port0) ->
    Db = spawn(fun() -> db_loop(#db{mode = binary_to_atom(Mode), password = Password}) end),
    {ok, L} = listen(Port0, 100),
    {ok, Port} = inet:port(L),
    Acceptor = spawn(fun() -> accept(L, Db) end),
    ok = gen_tcp:controlling_process(L, Acceptor),
    {Port, Db, Acceptor}.

%% A port just let go of (`stop/1` kills the process holding it, and the
%% socket closes after) may still be taken for a moment.
listen(Port, Tries) ->
    case gen_tcp:listen(Port, [binary, {active, false}, {reuseaddr, true},
                               {ip, {127, 0, 0, 1}}]) of
        {error, eaddrinuse} when Port =/= 0, Tries > 0 ->
            timer:sleep(20),
            listen(Port, Tries - 1);
        Other -> Other
    end.

port({Port, _, _}) -> Port.

%% none | down | failing | stalled | garbage | refuse:<text> (HSET of a key
%% holding <text> answers an error)
set_fault({_, Db, _}, <<"refuse:", Text/binary>>) -> call(Db, {fault, {refuse, Text}}), nil;
set_fault({_, Db, _}, <<"cut_before:", Script/binary>>) -> call(Db, {fault, {cut, before, Script}}), nil;
set_fault({_, Db, _}, <<"cut_after:", Script/binary>>) -> call(Db, {fault, {cut, 'after', Script}}), nil;
set_fault({_, Db, _}, Fault) -> call(Db, {fault, binary_to_atom(Fault)}), nil.

flush({_, Db, _}) -> call(Db, flush), nil.

%% The fault now, as `set_fault` names it (a cut that happened is `none`).
fault({_, Db, _}) ->
    case call(Db, fault) of
        {refuse, Text} -> <<"refuse:", Text/binary>>;
        {cut, When, Script} -> <<(atom_to_binary(When))/binary, ":", Script/binary>>;
        F -> atom_to_binary(F)
    end.

%% Every command name received so far, oldest first.
commands({_, Db, _}) -> call(Db, log).

keys({_, Db, _}) -> call(Db, keys).

stop({_, Db, Acceptor}) -> exit(Acceptor, kill), exit(Db, kill), nil.

call(Db, Msg) ->
    Ref = make_ref(),
    Db ! {Ref, self(), Msg},
    receive {Ref, Reply} -> Reply after 5000 -> error(mock_timeout) end.

accept(L, Db) ->
    case gen_tcp:accept(L) of
        {ok, S} ->
            case call(Db, fault) of
                down -> gen_tcp:close(S);
                _ ->
                    Pid = spawn(fun() -> receive go -> conn(S, Db, <<>>, false) end end),
                    ok = gen_tcp:controlling_process(S, Pid),
                    call(Db, {conn, Pid}),
                    Pid ! go
            end,
            accept(L, Db);
        {error, _} -> ok
    end.

conn(S, Db, Buf, Authed) ->
    case kozo_redis_ffi:parse(Buf) of
        {ok, {array, Args0}, Rest} ->
            Args = [B || {bulk, B} <- Args0],
            [Name | _] = Args,
            Upper = string:uppercase(Name),
            wait_unstalled(Db),
            Cut = case Upper of
                      <<"EVAL">> -> call(Db, {cut, hd(binary:split(lists:nth(2, Args), <<"\n">>))});
                      _ -> call(Db, {cut, Upper})
                  end,
            case Cut of
                before -> gen_tcp:close(S), exit(normal);
                _ -> ok
            end,
            {Reply, Authed1} =
                case {Upper, Authed, call(Db, password)} of
                    {<<"AUTH">>, _, Pw} -> auth(Args, Pw);
                    {_, false, Pw} when Pw =/= none ->
                        {{redis_error, <<"NOAUTH Authentication required.">>}, false};
                    _ -> {call(Db, {cmd, [Upper | tl(Args)]}), Authed}
                end,
            case {Cut, call(Db, fault)} of
                {'after', _} -> gen_tcp:close(S), exit(normal);
                {_, garbage} -> gen_tcp:send(S, <<"$x\r\n">>);
                _ -> gen_tcp:send(S, reply(Reply))
            end,
            conn(S, Db, Rest, Authed1);
        {more, _} ->
            case gen_tcp:recv(S, 0) of
                {ok, Data} -> conn(S, Db, <<Buf/binary, Data/binary>>, Authed);
                {error, _} -> ok
            end
    end.

%% `stalled`: commands wait unanswered, in order, until the fault clears.
wait_unstalled(Db) ->
    case call(Db, fault) of
        stalled -> timer:sleep(20), wait_unstalled(Db);
        _ -> ok
    end.

auth([_, Pw], {some, Pw}) -> {{simple, <<"OK">>}, true};
auth([_, _User, Pw], {some, Pw}) -> {{simple, <<"OK">>}, true};
auth(_, none) -> {{redis_error, <<"ERR AUTH <password> called without any password configured">>}, false};
auth(_, _) -> {{redis_error, <<"WRONGPASS invalid username-password pair">>}, false}.

reply({simple, B}) -> [<<"+">>, B, <<"\r\n">>];
reply({redis_error, B}) -> [<<"-">>, B, <<"\r\n">>];
reply({integer, I}) -> [<<":">>, integer_to_binary(I), <<"\r\n">>];
reply({bulk, B}) -> [<<"$">>, integer_to_binary(byte_size(B)), <<"\r\n">>, B, <<"\r\n">>];
reply(null) -> <<"$-1\r\n">>;
reply({array, L}) -> [<<"*">>, integer_to_binary(length(L)), <<"\r\n">> | [reply(X) || X <- L]].

%% --- the data --------------------------------------------------------------------

db_loop(Db) ->
    receive
        {Ref, From, Msg} ->
            {Reply, Db1} = handle(Msg, Db),
            From ! {Ref, Reply},
            db_loop(Db1)
    end.

handle(fault, Db) -> {Db#db.fault, Db};
%% A script arrives: whether the connection is cut around it (once).
handle({cut, Script}, Db = #db{fault = {cut, When, Script}}) -> {When, Db#db{fault = none}};
handle({cut, _}, Db) -> {none, Db};
handle(password, Db) -> {Db#db.password, Db};
handle({fault, F}, Db) ->
    case F of
        down -> [exit(P, kill) || P <- Db#db.conns];
        _ -> ok
    end,
    {ok, Db#db{fault = F, conns = case F of down -> []; _ -> Db#db.conns end}};
handle({conn, Pid}, Db) -> {ok, Db#db{conns = [Pid | Db#db.conns]}};
handle(flush, Db) -> {ok, flushed(Db)};
handle(log, Db) -> {lists:reverse(Db#db.log), Db};
handle(keys, Db) ->
    {lists:usort(maps:keys(Db#db.strings) ++ maps:keys(Db#db.hashes)
                 ++ maps:keys(Db#db.zsets) ++ maps:keys(Db#db.sets)), Db};
handle({cmd, [Name | _] = Cmd}, Db0) ->
    Db = Db0#db{log = [Name | Db0#db.log]},
    case Db#db.fault of
        failing -> {{redis_error, <<"ERR injected failure">>}, Db};
        {refuse, Text} when Name =:= <<"HSET">>; Name =:= <<"EVAL">> ->
            %% A document's hash written alone, or by a build's script.
            Key = case Cmd of
                      [<<"EVAL">>, Script, _, K | _] ->
                          case hd(binary:split(Script, <<"\n">>)) of
                              <<"-- kozo:reindex v1">> -> K;
                              _ -> <<>>
                          end;
                      [_, K | _] -> K
                  end,
            case Key =/= <<>> andalso binary:match(Key, Text) =/= nomatch of
                false -> run(Cmd, Db);
                true -> {{redis_error, <<"ERR value too large">>}, Db}
            end;
        _ -> run(Cmd, Db)
    end.

run(Cmd, Db) ->
    try command(Cmd, Db)
    catch _:Why:St ->
            io:format(standard_error, "mock: ~p ~p~n", [Why, St]),
            {{redis_error, <<"ERR syntax error">>}, Db}
    end.

flushed(Db) ->
    Db#db{strings = #{}, hashes = #{}, zsets = #{}, sets = #{}, indexes = #{}}.

ok() -> {simple, <<"OK">>}.

command([<<"PING">>], Db) -> {{simple, <<"PONG">>}, Db};
command([<<"SELECT">>, _], Db) -> {ok(), Db};
command([<<"FLUSHDB">> | _], Db) -> {ok(), flushed(Db)};
command([<<"GET">>, K], Db) ->
    {case maps:find(K, Db#db.strings) of {ok, V} -> {bulk, V}; error -> null end, Db};
command([<<"SET">>, K, V | Opts], Db) ->
    Exists = maps:is_key(K, Db#db.strings),
    Up = [string:uppercase(O) || O <- Opts],
    case {lists:member(<<"NX">>, Up) andalso Exists, lists:member(<<"XX">>, Up) andalso not Exists} of
        {false, false} -> {ok(), Db#db{strings = (Db#db.strings)#{K => V}}};
        _ -> {null, Db}
    end;
command([<<"EXPIRE">>, K, _], Db) -> {{integer, bool(exists(K, Db))}, Db};
command([<<"INCR">>, K], Db) ->
    N = binary_to_integer(maps:get(K, Db#db.strings, <<"0">>)) + 1,
    {{integer, N}, Db#db{strings = (Db#db.strings)#{K => integer_to_binary(N)}}};
command([<<"HGET">>, K, F], Db) ->
    {case maps:find(F, maps:get(K, Db#db.hashes, #{})) of {ok, V} -> {bulk, V}; error -> null end, Db};
command([<<"DEL">> | Ks], Db) ->
    N = length([K || K <- Ks, exists(K, Db)]),
    {{integer, N}, lists:foldl(fun del/2, Db, Ks)};
command([<<"HSET">>, K | FVs], Db) ->
    H0 = maps:get(K, Db#db.hashes, #{}),
    {H, New} = hset(FVs, H0, 0),
    {{integer, New}, Db#db{hashes = (Db#db.hashes)#{K => H}}};
command([<<"HDEL">>, K | Fs], Db) ->
    H0 = maps:get(K, Db#db.hashes, #{}),
    H = maps:without(Fs, H0),
    Hs = case map_size(H) of 0 -> maps:remove(K, Db#db.hashes); _ -> (Db#db.hashes)#{K => H} end,
    {{integer, map_size(H0) - map_size(H)}, Db#db{hashes = Hs}};
command([<<"SCARD">>, K], Db) -> {{integer, length(maps:get(K, Db#db.sets, []))}, Db};
command([<<"EVAL">>, Script, NumKeys | Rest], Db) ->
    {Keys, Args} = lists:split(binary_to_integer(NumKeys), Rest),
    [Name | _] = binary:split(Script, <<"\n">>),
    script(Name, Keys, Args, Db);
command([<<"HMGET">>, K | Fs], Db) ->
    H = maps:get(K, Db#db.hashes, #{}),
    {{array, [case maps:find(F, H) of {ok, V} -> {bulk, V}; error -> null end || F <- Fs]}, Db};
command([<<"HGETALL">>, K], Db) ->
    H = maps:get(K, Db#db.hashes, #{}),
    {{array, lists:append([[{bulk, F}, {bulk, V}] || {F, V} <- lists:sort(maps:to_list(H))])}, Db};
command([<<"ZADD">>, K | SMs], Db) ->
    Z0 = maps:get(K, Db#db.zsets, []),
    Ms = members(SMs),
    Z = lists:usort(Z0 ++ Ms),
    {{integer, length(Z) - length(Z0)}, Db#db{zsets = (Db#db.zsets)#{K => Z}}};
command([<<"ZREM">>, K | Ms], Db) ->
    Z0 = maps:get(K, Db#db.zsets, []),
    Z = Z0 -- Ms,
    Zs = case Z of [] -> maps:remove(K, Db#db.zsets); _ -> (Db#db.zsets)#{K => Z} end,
    {{integer, length(Z0) - length(Z)}, Db#db{zsets = Zs}};
command([<<"ZRANGEBYLEX">>, K, Min, Max | Rest], Db) ->
    Z = [M || M <- maps:get(K, Db#db.zsets, []), above(M, Min), below(M, Max)],
    Page = case Rest of
               [L, Off, Count] ->
                   <<"LIMIT">> = string:uppercase(L),
                   lists:sublist(lists:nthtail(min(binary_to_integer(Off), length(Z)), Z),
                                 binary_to_integer(Count));
               [] -> Z
           end,
    {{array, [{bulk, M} || M <- Page]}, Db};
command([<<"SADD">>, K | Ms], Db) ->
    S0 = maps:get(K, Db#db.sets, []),
    S = lists:usort(S0 ++ Ms),
    {{integer, length(S) - length(S0)}, Db#db{sets = (Db#db.sets)#{K => S}}};
command([<<"SREM">>, K | Ms], Db) ->
    S0 = maps:get(K, Db#db.sets, []),
    S = S0 -- Ms,
    Ss = case S of [] -> maps:remove(K, Db#db.sets); _ -> (Db#db.sets)#{K => S} end,
    {{integer, length(S0) - length(S)}, Db#db{sets = Ss}};
command([<<"SMEMBERS">>, K], Db) ->
    {{array, [{bulk, M} || M <- maps:get(K, Db#db.sets, [])]}, Db};
command([<<"SEARCH.CREATE">> | Args], Db = #db{mode = upstash}) -> create(upstash, Args, Db);
command([<<"SEARCH.QUERY">>, Name, Json | Opts], Db = #db{mode = upstash}) ->
    case maps:find(Name, Db#db.indexes) of
        error -> {null, Db};
        {ok, Ix} ->
            Filter = json:decode(Json),
            {Limit, Select} = upstash_opts(Opts, 10, all),
            Keys = lists:sublist([K || K <- indexed(Ix, Db), u_eval(Filter, field_fun(Ix, K, Db))], Limit),
            {{array, [{array, [{bulk, K}, {bulk, <<"1.0">>},
                               {array, [{array, [{bulk, F}, {bulk, V}]} || {F, V} <- selected(K, Select, Db)]}]}
                      || K <- Keys]}, Db}
    end;
command([<<"FT.CREATE">> | Args], Db = #db{mode = redisearch}) -> create(redisearch, Args, Db);
command([<<"FT.SEARCH">>, Name, Query | Opts], Db = #db{mode = redisearch}) ->
    case maps:find(Name, Db#db.indexes) of
        error -> {{redis_error, <<Name/binary, ": no such index">>}, Db};
        {ok, Ix} ->
            Clauses = ft_parse(Query),
            {Limit, Select} = ft_opts(Opts, 10, all),
            All = [K || K <- indexed(Ix, Db), ft_eval(Clauses, field_fun(Ix, K, Db))],
            {{array, [{integer, length(All)} |
                      lists:append([[{bulk, K}, {array, lists:append([[{bulk, F}, {bulk, V}] || {F, V} <- selected(K, Select, Db)])}]
                                    || K <- lists:sublist(All, Limit)])]}, Db}
    end;
command([Name | _], Db) ->
    {{redis_error, <<"ERR unknown command '", Name/binary, "', with args beginning with: ">>}, Db}.

%% The scripts Kozo sends, known by their first line, done as Lua would.
script(<<"-- kozo:assets v1">>, [DocKey, AllKey], [Prefix, Path, New], Db0) ->
    H = maps:get(DocKey, Db0#db.hashes, #{}),
    Old = words(maps:get(<<"assets">>, H, <<>>)),
    Db1 = lists:foldl(fun(Hash, D) -> element(2, command([<<"SREM">>, <<Prefix/binary, Hash/binary>>, Path], D)) end, Db0, Old),
    Db2 = lists:foldl(fun(Hash, D) ->
                              {_, D1} = command([<<"SADD">>, <<Prefix/binary, Hash/binary>>, Path], D),
                              element(2, command([<<"SADD">>, AllKey, Hash], D1))
                      end, Db1, words(New)),
    {_, Db3} = case New of
                   <<>> -> command([<<"HDEL">>, DocKey, <<"assets">>], Db2);
                   _ -> command([<<"HSET">>, DocKey, <<"assets">>, New], Db2)
               end,
    {{integer, 1}, Db3};
script(<<"-- kozo:unlock v1">>, [Lock], [Token], Db) ->
    case maps:find(Lock, Db#db.strings) of
        {ok, Token} -> command([<<"DEL">>, Lock], Db);
        _ -> {{integer, 0}, Db}
    end;
script(<<"-- kozo:invalidate v1">>, [Gen, State], [], Db0) ->
    {_, Db1} = command([<<"INCR">>, Gen], Db0),
    {_, Db2} = command([<<"DEL">>, State], Db1),
    {{integer, 1}, Db2};
script(<<"-- kozo:finish v2">>, [Lock, State, Reconciled, All, Cooldown, Gen], [Token, At, Ws, G0], Db0) ->
    case {maps:find(Lock, Db0#db.strings), maps:get(Gen, Db0#db.strings, <<"0">>)} of
        {{ok, Token}, G0} ->
            {_, Db1} = command([<<"SET">>, State, <<"ready">>], Db0),
            {_, Db2} = command([<<"SET">>, Reconciled, At], Db1),
            {_, Db3} = command([<<"SADD">>, All, Ws], Db2),
            {_, Db4} = command([<<"DEL">>, Cooldown], Db3),
            {_, Db5} = command([<<"DEL">>, Lock], Db4),
            {{integer, 1}, Db5};
        {{ok, Token}, _} -> {{integer, 2}, Db0};
        _ -> {{integer, 0}, Db0}
    end;
script(<<"-- kozo:reindex v1">>, [Doc, Docs, AllDocs, Assets], [Prefix, Path, Seen, New | Fields], Db0) ->
    case still(Doc, Seen, Db0) of
        false -> {{integer, 0}, Db0};
        true ->
            {_, Db1} = script(<<"-- kozo:assets v1">>, [Doc, Assets], [Prefix, Path, New], Db0),
            {_, Db2} = command([<<"HSET">>, Doc | Fields], Db1),
            {_, Db3} = command([<<"ZADD">>, Docs, <<"0">>, Path], Db2),
            {_, Db4} = command([<<"ZADD">>, AllDocs, <<"0">>, Path], Db3),
            {{integer, 1}, Db4}
    end;
script(<<"-- kozo:drop-if v1">>, [Doc, Docs, AllDocs], [Prefix, Path, Seen], Db0) ->
    case still(Doc, Seen, Db0) of
        false -> {{integer, 0}, Db0};
        true ->
            H = maps:get(Doc, Db0#db.hashes, #{}),
            Db1 = lists:foldl(fun(Hash, D) -> element(2, command([<<"SREM">>, <<Prefix/binary, Hash/binary>>, Path], D)) end,
                              Db0, words(maps:get(<<"assets">>, H, <<>>))),
            {_, Db2} = command([<<"DEL">>, Doc], Db1),
            {_, Db3} = command([<<"ZREM">>, Docs, Path], Db2),
            {_, Db4} = command([<<"ZREM">>, AllDocs, Path], Db3),
            {{integer, 1}, Db4}
    end;
script(<<"-- kozo:renew v1">>, [Lock], [Token, _Secs], Db) ->
    case maps:find(Lock, Db#db.strings) of
        {ok, Token} -> {{integer, 1}, Db};
        _ -> {{integer, 0}, Db}
    end;
script(Name, _, _, Db) ->
    {{redis_error, <<"ERR unknown script: ", Name/binary>>}, Db}.

%% Whether a document's hash still has the `stamp` a build saw (`<<>>`: none).
still(Doc, Seen, Db) ->
    Cur = maps:find(<<"stamp">>, maps:get(Doc, Db#db.hashes, #{})),
    case {Seen, Cur} of
        {<<>>, error} -> true;
        {<<>>, _} -> false;
        {_, {ok, Seen}} -> true;
        _ -> false
    end.

bool(true) -> 1;
bool(false) -> 0.

exists(K, Db) ->
    maps:is_key(K, Db#db.strings) orelse maps:is_key(K, Db#db.hashes)
        orelse maps:is_key(K, Db#db.zsets) orelse maps:is_key(K, Db#db.sets).

del(K, Db) ->
    Db#db{strings = maps:remove(K, Db#db.strings), hashes = maps:remove(K, Db#db.hashes),
          zsets = maps:remove(K, Db#db.zsets), sets = maps:remove(K, Db#db.sets)}.

hset([F, V | Rest], H, N) ->
    hset(Rest, H#{F => V}, N + case maps:is_key(F, H) of true -> 0; false -> 1 end);
hset([], H, N) -> {H, N}.

members([_Score, M | Rest]) -> [M | members(Rest)];
members([]) -> [].

above(_, <<"-">>) -> true;
above(M, <<"[", V/binary>>) -> M >= V;
above(M, <<"(", V/binary>>) -> M > V.

below(_, <<"+">>) -> true;
below(M, <<"[", V/binary>>) -> M =< V;
below(M, <<"(", V/binary>>) -> M < V.

%% --- full-text indexes ------------------------------------------------------------

create(Dialect, [Name, <<"ON">>, <<"HASH">>, <<"PREFIX">>, <<"1">>, Prefix | Rest], Db) ->
    {Opts, [<<"SCHEMA">> | Schema]} = lists:splitwith(fun(A) -> A =/= <<"SCHEMA">> end, Rest),
    Fields = schema(Schema, #{}),
    case maps:is_key(Name, Db#db.indexes) of
        true when Dialect =:= upstash ->
            case lists:member(<<"EXISTSOK">>, Opts) of
                true -> {{integer, 0}, Db};
                false -> {{redis_error, <<"ERR Index ", Name/binary, " already exists">>}, Db}
            end;
        true -> {{redis_error, <<"Index already exists">>}, Db};
        false ->
            Ix = #{prefix => Prefix, fields => Fields},
            Reply = case Dialect of upstash -> {integer, 1}; redisearch -> ok() end,
            {Reply, Db#db{indexes = (Db#db.indexes)#{Name => Ix}}}
    end.

schema([F, T | Rest], Acc) when T =:= <<"TEXT">>; T =:= <<"KEYWORD">>; T =:= <<"TAG">> ->
    {Mods, Rest1} = lists:splitwith(fun(A) -> lists:member(A, [<<"NOSTEM">>, <<"WEIGHT">>, <<"5">>, <<"NOTOKENIZE">>, <<"CASESENSITIVE">>]) end, Rest),
    _ = Mods,
    schema(Rest1, Acc#{F => T});
schema([], Acc) -> Acc.

indexed(#{prefix := P}, Db) ->
    lists:sort([K || K <- maps:keys(Db#db.hashes), binary:longest_common_prefix([K, P]) =:= byte_size(P)]).

%% A field's terms: KEYWORD/TAG whole, TEXT split on spaces, lower case.
field_fun(#{fields := Fields}, K, Db) ->
    H = maps:get(K, Db#db.hashes),
    fun(F) ->
        case {maps:find(F, Fields), maps:find(F, H)} of
            {error, _} -> error({unknown_field, F});
            {_, error} -> [];
            {{ok, <<"TEXT">>}, {ok, V}} -> words(V);
            {{ok, _}, {ok, V}} -> [V]
        end
    end.

words(V) -> [string:lowercase(W) || W <- binary:split(V, <<" ">>, [global, trim_all])].

selected(K, all, Db) -> lists:sort(maps:to_list(maps:get(K, Db#db.hashes)));
selected(K, Fields, Db) ->
    H = maps:get(K, Db#db.hashes),
    [{F, maps:get(F, H)} || F <- Fields, maps:is_key(F, H)].

upstash_opts([<<"LIMIT">>, N | Rest], _, S) -> upstash_opts(Rest, binary_to_integer(N), S);
upstash_opts([<<"SELECT">>, N | Rest], L, _) ->
    {Fs, Rest1} = lists:split(binary_to_integer(N), Rest),
    upstash_opts(Rest1, L, Fs);
upstash_opts([], L, S) -> {L, S}.

u_eval(Obj, Field) when is_map(Obj) ->
    lists:all(fun({K, V}) -> u_clause(K, V, Field) end, maps:to_list(Obj)).

u_clause(<<"$must">>, L, Field) when is_list(L) -> lists:all(fun(O) -> u_eval(O, Field) end, L);
u_clause(<<"$must">>, O, Field) -> u_eval(O, Field);
u_clause(<<"$should">>, L, Field) when is_list(L) -> lists:any(fun(O) -> u_eval(O, Field) end, L);
u_clause(<<"$should">>, O, Field) -> lists:any(fun(C) -> u_eval(maps:from_list([C]), Field) end, maps:to_list(O));
u_clause(<<"$mustNot">>, L, Field) when is_list(L) -> not lists:any(fun(O) -> u_eval(O, Field) end, L);
u_clause(<<"$", _/binary>> = Op, _, _) -> error({unknown_operator, Op});
u_clause(F, #{<<"$eq">> := V}, Field) -> term(V, Field(F));
u_clause(F, V, Field) when is_binary(V) -> term(V, Field(F)).

term(V, Terms) -> lists:member(string:lowercase(V), Terms) orelse lists:member(V, Terms).

ft_opts([<<"RETURN">>, N | Rest], L, _) ->
    {Fs, Rest1} = lists:split(binary_to_integer(N), Rest),
    ft_opts(Rest1, L, Fs);
ft_opts([<<"LIMIT">>, _Off, N | Rest], _, S) -> ft_opts(Rest, binary_to_integer(N), S);
ft_opts([], L, S) -> {L, S}.

%% The query as Kozo writes it: space-separated clauses, all required.
ft_parse(Q) ->
    [ft_clause(C) || C <- split_unescaped(Q, <<>>, [])].

split_unescaped(<<"\\", C/utf8, Rest/binary>>, Cur, Acc) -> split_unescaped(Rest, <<Cur/binary, "\\", C/utf8>>, Acc);
split_unescaped(<<" ", Rest/binary>>, <<>>, Acc) -> split_unescaped(Rest, <<>>, Acc);
split_unescaped(<<" ", Rest/binary>>, Cur, Acc) -> split_unescaped(Rest, <<>>, [Cur | Acc]);
split_unescaped(<<C/utf8, Rest/binary>>, Cur, Acc) -> split_unescaped(Rest, <<Cur/binary, C/utf8>>, Acc);
split_unescaped(<<>>, <<>>, Acc) -> lists:reverse(Acc);
split_unescaped(<<>>, Cur, Acc) -> lists:reverse([Cur | Acc]).

ft_clause(<<"@", Rest/binary>>) ->
    [Fields, Value] = binary:split(Rest, <<":">>),
    Names = binary:split(Fields, <<"|">>, [global]),
    case Value of
        <<"{", Tag/binary>> ->
            <<"}">> = binary:part(Tag, byte_size(Tag) - 1, 1),
            {tag, Names, unescape(binary:part(Tag, 0, byte_size(Tag) - 1))};
        _ -> {text, Names, bare(Value)}
    end;
ft_clause(Other) -> error({syntax, Other}).

%% A term must be a literal: an unescaped special character is a syntax error.
bare(V) ->
    Plain = unescape(V),
    case re:run(strip_escaped(V), "[^\\p{L}\\p{N}]", [unicode]) of
        nomatch -> Plain;
        _ -> error({syntax, V})
    end.

strip_escaped(<<"\\", _/utf8, Rest/binary>>) -> strip_escaped(Rest);
strip_escaped(<<C/utf8, Rest/binary>>) -> <<C/utf8, (strip_escaped(Rest))/binary>>;
strip_escaped(<<>>) -> <<>>.

unescape(<<"\\", C/utf8, Rest/binary>>) -> <<C/utf8, (unescape(Rest))/binary>>;
unescape(<<C/utf8, Rest/binary>>) -> <<C/utf8, (unescape(Rest))/binary>>;
unescape(<<>>) -> <<>>.

ft_eval(Clauses, Field) ->
    lists:all(fun({tag, [F], V}) -> Field(F) =:= [V];
                 ({text, Fs, V}) -> lists:any(fun(F) -> term(V, Field(F)) end, Fs)
              end, Clauses).
