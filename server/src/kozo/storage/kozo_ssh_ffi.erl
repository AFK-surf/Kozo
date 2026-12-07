%% OtpSsh (DESIGN.md D8-D11): SFTP storage over OTP :ssh/:ssh_sftp only, so
%% it never needs a remote shell (rsync.net works).
%%
%% Per workspace, one gen_server under the `kozo_ssh_sup` dynamic supervisor
%% owns a single SSH connection (keepalive, reconnect on next use) and lends
%% at most MaxChannels SFTP channels at a time; further callers queue.  The
%% SFTP requests themselves run in the caller's process.
%%
%% Connections authenticate with the configured private key only and
%% require the server's host key to match the pinned SHA256 fingerprint; a
%% mismatch reports both fingerprints.
-module(kozo_ssh_ffi).
-behaviour(gen_server).
-behaviour(ssh_client_key_api).

-export([ensure_started/0, start_sup_link/0, run/3, probe/1, stop_all/0, stats/1, disconnect/1]).
-export([list/2, stat/2, read_range/4, read_all/2, write_atomic/4, delete/2,
         mkdir_p/2]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).
-export([start_link/3]).
-export([add_host_key/4, is_host_key/5, user_key/2]).
-export([decode_private_key/1]).
-export([open_temp_write/3, temp_write/2, temp_commit/2, temp_abort/1]).

-include_lib("kernel/include/file.hrl").
-include_lib("public_key/include/public_key.hrl").

-define(SUP, kozo_ssh_sup).
-define(REG, kozo_ssh_registry).
-define(CONNECT_TIMEOUT, 15000).
-define(OP_TIMEOUT, 30000).
-define(IDLE_CLOSE, 300000).
-define(TMP, ".kozo-tmp-").
-define(READY, ".kozo-ready-").

%% Config (a map from the Gleam side):
%%   host, port, user, base_path, pinned (binary | undefined),
%%   private_key (a public_key private key record), max_channels,
%%   posix_rename (false forces the fallback path; for tests)

-record(st, {ws, cfg, hash, conn, conn_mon, idle = [], open = 0,
             lent = #{}, waiting = queue:new(), idle_timer}).

%% ================================================================ supervisor

ensure_started() ->
    case whereis(?SUP) of
        undefined ->
            case supervisor:start_link({local, ?SUP}, ?MODULE, sup) of
                {ok, Pid} -> unlink(Pid), nil;
                {error, {already_started, _}} -> nil
            end;
        _ -> nil
    end.

%% For the application's supervision tree.
start_sup_link() ->
    case supervisor:start_link({local, ?SUP}, ?MODULE, sup) of
        {error, {already_started, Pid}} -> {ok, Pid};
        Other -> Other
    end.

%% Close workspace Ws's connection, if any (deleted workspace, rotated key).
disconnect(Ws) ->
    case ets:whereis(?REG) =/= undefined andalso ets:lookup(?REG, Ws) of
        [{_, Pid, _} = Row] ->
            _ = supervisor:terminate_child(?SUP, Pid),
            ets:delete_object(?REG, Row);
        _ -> ok
    end,
    nil.

stop_all() ->
    [supervisor:terminate_child(?SUP, Pid)
     || {_, Pid, _, _} <- supervisor:which_children(?SUP)],
    nil.

%% init/1 serves both the supervisor (sup) and the connection processes.
init(sup) ->
    {ok, _} = application:ensure_all_started(ssh),
    ?REG = ets:new(?REG, [named_table, public, set, {read_concurrency, true}]),
    {ok, {#{strategy => simple_one_for_one, intensity => 100, period => 10},
          [#{id => conn, start => {?MODULE, start_link, []},
             restart => temporary, shutdown => 5000}]}};
init({conn, Ws, Cfg, Hash}) ->
    process_flag(trap_exit, true),
    case ets:insert_new(?REG, {Ws, self(), Hash}) of
        true -> {ok, #st{ws = Ws, cfg = Cfg, hash = Hash}};
        false -> ignore
    end.

start_link(Ws, Cfg, Hash) ->
    gen_server:start_link(?MODULE, {conn, Ws, Cfg, Hash}, []).

%% The connection process of workspace Ws for exactly this configuration:
%% a changed pin or key replaces the old process.
conn_for(Ws, Cfg) -> conn_for(Ws, Cfg, erlang:phash2(Cfg), 5).

conn_for(_Ws, _Cfg, _Hash, 0) -> {error, {connection_failed, <<"no connection process">>}};
conn_for(Ws, Cfg, Hash, Tries) ->
    case ets:lookup(?REG, Ws) of
        [{_, Pid, Hash}] ->
            case is_process_alive(Pid) of
                true -> {ok, Pid};
                false ->
                    ets:delete_object(?REG, {Ws, Pid, Hash}),
                    conn_for(Ws, Cfg, Hash, Tries - 1)
            end;
        [{_, Pid, Old}] ->
            _ = supervisor:terminate_child(?SUP, Pid),
            ets:delete_object(?REG, {Ws, Pid, Old}),
            conn_for(Ws, Cfg, Hash, Tries - 1);
        [] ->
            case supervisor:start_child(?SUP, [Ws, Cfg, Hash]) of
                {ok, Pid} when is_pid(Pid) -> {ok, Pid};
                _ -> conn_for(Ws, Cfg, Hash, Tries - 1)
            end
    end.

%% ================================================================ channel pool

%% Run Fun(Channel, BasePath) with a lent SFTP channel.
run(Ws, Cfg, Fun) ->
    case conn_for(Ws, Cfg) of
        {error, _} = E -> E;
        {ok, Pid} ->
            case checkout(Pid) of
                {ok, Ch} ->
                    try Fun(Ch, maps:get(base_path, Cfg)) of
                        Result ->
                            gen_server:cast(Pid, {checkin, self(), Ch, healthy(Result)}),
                            Result
                    catch Class:Reason:Stack ->
                        gen_server:cast(Pid, {checkin, self(), Ch, false}),
                        erlang:raise(Class, Reason, Stack)
                    end;
                {error, _} = E -> E;
                {'EXIT', {timeout, _}} -> {error, {connection_failed, <<"timed out waiting for an SFTP channel">>}};
                {'EXIT', Reason} -> {error, {connection_failed, text("~tp", [Reason])}}
            end
    end.

checkout(Pid) ->
    try gen_server:call(Pid, checkout, ?CONNECT_TIMEOUT + ?OP_TIMEOUT)
    catch exit:Reason -> {'EXIT', Reason}
    end.

%% {OpenChannels, Lent, Waiting, Connected} of workspace Ws, if running.
stats(Ws) ->
    case ets:whereis(?REG) =/= undefined andalso ets:lookup(?REG, Ws) of
        [{_, Pid, _}] -> {ok, gen_server:call(Pid, stats)};
        _ -> {error, nil}
    end.

healthy({error, {connection_failed, _}}) -> false;
healthy(_) -> true.

handle_call(stats, _From, St) ->
    {reply, {stats, St#st.open, map_size(St#st.lent), queue:len(St#st.waiting),
             St#st.conn =/= undefined}, St};
handle_call(checkout, {Caller, _} = From, St0) ->
    St = cancel_idle(St0),
    case St#st.idle of
        [Ch | Rest] ->
            {reply, {ok, Ch}, lend(Caller, Ch, St#st{idle = Rest})};
        [] when St#st.open < map_get(max_channels, St#st.cfg) ->
            case open_channel(St) of
                {ok, Ch, St1} -> {reply, {ok, Ch}, lend(Caller, Ch, St1)};
                {error, E, St1} -> {reply, {error, E}, maybe_idle(St1)}
            end;
        [] ->
            {noreply, St#st{waiting = queue:in(From, St#st.waiting)}}
    end.


handle_cast({checkin, Caller, Ch, Healthy}, St) ->
    case maps:take(Ch, St#st.lent) of
        {{Caller, Mon}, Lent} ->
            demonitor(Mon, [flush]),
            St1 = St#st{lent = Lent},
            case Healthy andalso is_process_alive(Ch) of
                true -> {noreply, give(Ch, St1)};
                false -> {noreply, replace(Ch, St1)}
            end;
        _ -> {noreply, St}
    end.

%% A borrower died holding a channel: its requests may be half done, so the
%% channel is closed rather than reused.
handle_info({'DOWN', Mon, process, _, _}, St) when Mon =:= St#st.conn_mon ->
    {noreply, disconnected(St)};
handle_info({'DOWN', _Mon, process, Caller, _}, St) ->
    case [Ch || {Ch, {C, _}} <- maps:to_list(St#st.lent), C =:= Caller] of
        [] -> {noreply, St};
        Chs ->
            {noreply, lists:foldl(fun(Ch, Acc) ->
                replace(Ch, Acc#st{lent = maps:remove(Ch, Acc#st.lent)})
            end, St, Chs)}
    end;
handle_info(idle_close, St) when map_size(St#st.lent) =:= 0 ->
    {noreply, close_conn(St)};
handle_info(idle_close, St) -> {noreply, St};
handle_info({'EXIT', Conn, _}, St) when Conn =:= St#st.conn ->
    {noreply, disconnected(St)};
handle_info(_, St) -> {noreply, St}.

terminate(_, St) ->
    close_conn(St),
    ets:delete_object(?REG, {St#st.ws, self(), St#st.hash}),
    ok.

lend(Caller, Ch, St) ->
    Mon = monitor(process, Caller),
    St#st{lent = maps:put(Ch, {Caller, Mon}, St#st.lent)}.

%% Hand a free channel to the next waiter, or park it.
give(Ch, St) ->
    case queue:out(St#st.waiting) of
        {{value, {Caller, _} = From}, Rest} ->
            gen_server:reply(From, {ok, Ch}),
            lend(Caller, Ch, St#st{waiting = Rest});
        {empty, _} ->
            maybe_idle(St#st{idle = [Ch | St#st.idle]})
    end.

%% Drop a channel and, if someone waits, open another in its place.
replace(Ch, St) ->
    quietly(fun() -> ssh_sftp:stop_channel(Ch) end),
    St1 = St#st{open = max(St#st.open - 1, 0)},
    case queue:out(St1#st.waiting) of
        {{value, {Caller, _} = From}, Rest} ->
            case open_channel(St1#st{waiting = Rest}) of
                {ok, New, St2} ->
                    gen_server:reply(From, {ok, New}),
                    lend(Caller, New, St2);
                {error, E, St2} ->
                    gen_server:reply(From, {error, E}),
                    St2
            end;
        {empty, _} -> maybe_idle(St1)
    end.

open_channel(St0) ->
    case ensure_conn(St0) of
        {ok, St} ->
            case ssh_sftp:start_channel(St#st.conn, [{timeout, ?OP_TIMEOUT}]) of
                {ok, Ch} -> {ok, Ch, St#st{open = St#st.open + 1}};
                {error, E} ->
                    {error, {connection_failed, text("cannot open SFTP channel: ~tp", [E])},
                     St}
            end;
        {error, E, St} -> {error, E, St}
    end.

ensure_conn(St) when St#st.conn =/= undefined -> {ok, St};
ensure_conn(St) ->
    Cfg = St#st.cfg,
    case maps:get(pinned, Cfg) of
        undefined ->
            {error, {connection_failed,
                     <<"the host key is not pinned yet: test the connection and pin its fingerprint">>},
             St};
        _ ->
            case connect(Cfg) of
                {ok, Conn, _} ->
                    Mon = monitor(process, Conn),
                    {ok, St#st{conn = Conn, conn_mon = Mon, idle = [], open = 0}};
                {error, E} -> {error, E, St}
            end
    end.

disconnected(St) ->
    %% Lent channels die with the connection; their borrowers see errors
    %% and check them in as unhealthy.
    St#st{conn = undefined, conn_mon = undefined, idle = [], open = map_size(St#st.lent)}.

close_conn(#st{conn = undefined} = St) -> St;
close_conn(St) ->
    demonitor(St#st.conn_mon, [flush]),
    quietly(fun() -> ssh:close(St#st.conn) end),
    St#st{conn = undefined, conn_mon = undefined, idle = [], open = map_size(St#st.lent)}.

maybe_idle(St0) when map_size(St0#st.lent) =:= 0, St0#st.conn =/= undefined ->
    St = cancel_idle(St0),
    St#st{idle_timer = erlang:send_after(?IDLE_CLOSE, self(), idle_close)};
maybe_idle(St) -> St.

cancel_idle(#st{idle_timer = undefined} = St) -> St;
cancel_idle(St) ->
    erlang:cancel_timer(St#st.idle_timer),
    St#st{idle_timer = undefined}.

%% ================================================================ connecting

%% Resolve once through the SSRF guard, connect to that address, check the
%% host key.  Returns {ok, Conn} or {error, StorageError}.
connect(Cfg) ->
    case resolve(Cfg) of
        {error, _} = E -> E;
        {ok, Ip} ->
            Ref = make_ref(),
            Pinned = maps:get(pinned, Cfg),
            Opts = [
                {user, unicode:characters_to_list(maps:get(user, Cfg))},
                {user_interaction, false},
                {silently_accept_hosts, false},
                {save_accepted_host, false},
                {auth_methods, "publickey"},
                {pref_public_key_algs, key_algs(maps:get(private_key, Cfg))},
                {connect_timeout, ?CONNECT_TIMEOUT},
                {alive, #{count_max => 3, interval => 15000}},
                {quiet_mode, true},
                {key_cb, {?MODULE, [{user_key, maps:get(private_key, Cfg)},
                                    {pinned, Pinned},
                                    {report_to, {self(), Ref}}]}}
            ],
            Result = ssh:connect(Ip, maps:get(port, Cfg), Opts, ?CONNECT_TIMEOUT),
            Seen = receive {kozo_host_key, Ref, Fp} -> Fp after 0 -> undefined end,
            flush_host_keys(Ref),
            case Result of
                {ok, Conn} -> {ok, Conn, Seen};
                {error, Reason} ->
                    case {Pinned, Seen} of
                        {P, S} when P =/= undefined, S =/= undefined, P =/= S ->
                            {error, {host_key_mismatch, P, S}};
                        _ ->
                            {error, {connection_failed, text("~ts:~b: ~tp",
                                [inet:ntoa(Ip), maps:get(port, Cfg), Reason])}}
                    end
            end
    end.

%% Resolve the host once and connect to that address.  The host is the
%% operator's own storage server (KOZO_STORAGE), so any address is fine.
resolve(Cfg) ->
    Host = maps:get(host, Cfg),
    H = unicode:characters_to_list(strip_brackets(Host)),
    case inet:parse_strict_address(H) of
        {ok, Ip} -> {ok, Ip};
        {error, _} ->
            case inet:getaddr(H, inet) of
                {ok, Ip} -> {ok, Ip};
                {error, _} ->
                    case inet:getaddr(H, inet6) of
                        {ok, Ip} -> {ok, Ip};
                        {error, E} ->
                            {error, {connection_failed, text("cannot resolve ~ts: ~tp", [Host, E])}}
                    end
            end
    end.

strip_brackets(<<"[", Rest/binary>>) ->
    case binary:split(Rest, <<"]">>) of
        [Inner, <<>>] -> Inner;
        _ -> <<"[", Rest/binary>>
    end;
strip_brackets(H) -> H.

flush_host_keys(Ref) ->
    receive {kozo_host_key, Ref, _} -> flush_host_keys(Ref) after 0 -> ok end.

%% One-shot connection test, outside the pool.  Unpinned: trust on first
%% use, i.e. accept and report the host key fingerprint.  Pinned: it must
%% match.  Then make sure the base directory exists.
probe(Cfg) ->
    {ok, _} = application:ensure_all_started(ssh),
    Cfg1 = case maps:get(pinned, Cfg) of undefined -> Cfg#{pinned => tofu}; _ -> Cfg end,
    case connect(Cfg1) of
        {ok, Conn, Fp} ->
            try
                case ssh_sftp:start_channel(Conn, [{timeout, ?OP_TIMEOUT}]) of
                    {ok, Ch} ->
                        R = mkdir_p(Ch, maps:get(base_path, Cfg), <<>>),
                        quietly(fun() -> ssh_sftp:stop_channel(Ch) end),
                        case R of
                            {ok, nil} -> {ok, Fp};
                            E -> E
                        end;
                    {error, E} ->
                        {error, {connection_failed, text("cannot open SFTP channel: ~tp", [E])}}
                end
            after
                quietly(fun() -> ssh:close(Conn) end)
            end;
        {error, _} = E -> E
    end.

%% ================================================================ key callbacks

user_key(Alg, Opts) ->
    Key = proplists:get_value(user_key, proplists:get_value(key_cb_private, Opts)),
    case lists:member(Alg, key_algs(Key)) of
        true -> {ok, Key};
        false -> {error, no_key}
    end.

%% The SSH public key algorithms a private key signs with.
key_algs(#'ECPrivateKey'{parameters = {namedCurve, ?'id-Ed25519'}}) -> ['ssh-ed25519'];
key_algs(#'ECPrivateKey'{parameters = {namedCurve, ?'id-Ed448'}}) -> ['ssh-ed448'];
key_algs(#'ECPrivateKey'{parameters = {namedCurve, ?'secp256r1'}}) -> ['ecdsa-sha2-nistp256'];
key_algs(#'ECPrivateKey'{parameters = {namedCurve, ?'secp384r1'}}) -> ['ecdsa-sha2-nistp384'];
key_algs(#'ECPrivateKey'{parameters = {namedCurve, ?'secp521r1'}}) -> ['ecdsa-sha2-nistp521'];
key_algs(#'RSAPrivateKey'{}) -> ['rsa-sha2-512', 'rsa-sha2-256'];
key_algs(_) -> [].


%% An unencrypted private key in OpenSSH (`BEGIN OPENSSH PRIVATE KEY`) or
%% PEM form, as `ssh-keygen` writes it.
decode_private_key(Text) ->
    Decoded =
        try ssh_file:decode(Text, openssh_key_v1) of
            [{Key, _} | _] -> {ok, Key};
            _ -> pem_key(Text)
        catch _:_ -> pem_key(Text)
        end,
    case Decoded of
        {ok, K} -> usable(K);
        {error, _} = E -> E
    end.

pem_key(Text) ->
    try
        [Entry | _] = public_key:pem_decode(Text),
        {ok, public_key:pem_entry_decode(Entry)}
    catch _:_ -> {error, <<"not an unencrypted OpenSSH or PEM private key">>}
    end.

usable(Key) ->
    case key_algs(Key) of
        [] -> {error, <<"unsupported private key type">>};
        _ -> {ok, Key}
    end.

is_host_key(Key, _Host, _Port, _Alg, Opts) ->
    Private = proplists:get_value(key_cb_private, Opts),
    Fp = list_to_binary(ssh:hostkey_fingerprint(sha256, Key)),
    {Pid, Ref} = proplists:get_value(report_to, Private),
    Pid ! {kozo_host_key, Ref, Fp},
    case proplists:get_value(pinned, Private) of
        tofu -> true;
        Fp -> true;
        _ -> false
    end.

add_host_key(_Host, _Port, _Key, _Opts) -> ok.

%% ================================================================ SFTP primitives
%% Each runs in the caller with a lent channel Ch; Base is the workspace's
%% base directory on the server, Rel a checked relative path.

full(Base, <<>>) -> chars(Base);
full(Base, Rel) ->
    case Base of
        <<>> -> chars(Rel);
        _ -> chars(<<(trim_slash(Base))/binary, "/", Rel/binary>>)
    end.

trim_slash(<<"/">>) -> <<"/">>;
trim_slash(B) ->
    case binary:last(B) of
        $/ -> trim_slash(binary:part(B, 0, byte_size(B) - 1));
        _ -> B
    end.

chars(B) -> unicode:characters_to_list(B).

split_rel(Rel) ->
    case string:split(Rel, "/", trailing) of
        [Leaf] -> {<<>>, Leaf};
        [Dir, Leaf] -> {Dir, Leaf}
    end.

sibling(Dir, Name) ->
    case Dir of
        <<>> -> Name;
        _ -> <<Dir/binary, "/", Name/binary>>
    end.

list(Ch, {Base, Rel}) ->
    Dir = full(Base, Rel),
    case ssh_sftp:opendir(Ch, Dir, ?OP_TIMEOUT) of
        {ok, H} ->
            Items = try read_dir(Ch, H, []) after ssh_sftp:close(Ch, H, ?OP_TIMEOUT) end,
            case Items of
                {error, E} -> {error, err(E)};
                {ok, Raw} ->
                    Names = [unicode:characters_to_binary(N) || {N, _} <- Raw],
                    recover_ready(Ch, Base, Rel, Names),
                    Entries = lists:filtermap(fun({N, Info}) ->
                        Name = unicode:characters_to_binary(N),
                        Child = sibling(Rel, Name),
                        case Name of
                            <<".">> -> false;
                            <<"..">> -> false;
                            <<".kozo-", _/binary>> -> false;
                            _ ->
                                case Info#file_info.type of
                                    symlink ->
                                        case stat(Ch, {Base, Child}) of
                                            {ok, {stat, S, M, D}} -> {true, {entry, Child, D, S, M}};
                                            _ -> false
                                        end;
                                    _ -> {true, entry(Child, Info)}
                                end
                        end
                    end, Raw),
                    %% A dangling write completed above shows up on relist.
                    {ok, lists:sort(Entries ++ recovered_entries(Ch, Base, Rel, Names, Entries))}
            end;
        {error, E} ->
            %% Some servers answer a missing directory with a bare failure.
            case ssh_sftp:read_file_info(Ch, Dir, ?OP_TIMEOUT) of
                {error, no_such_file} -> {error, not_found};
                {ok, #file_info{type = Type}} when Type =/= directory ->
                    {error, {io_error, <<"not a directory">>}};
                _ -> {error, err(E)}
            end
    end.

recovered_entries(Ch, Base, Rel, Names, Entries) ->
    Have = [P || {entry, P, _, _, _} <- Entries],
    lists:filtermap(fun(<<?READY, Leaf/binary>>) ->
                            Child = sibling(Rel, Leaf),
                            case lists:member(Child, Have) of
                                true -> false;
                                false ->
                                    case stat(Ch, {Base, Child}) of
                                        {ok, {stat, S, M, D}} -> {true, {entry, Child, D, S, M}};
                                        _ -> false
                                    end
                            end;
                       (_) -> false
                    end, Names).

read_dir(Ch, H, Acc) ->
    case ssh_sftp:readdir(Ch, H, ?OP_TIMEOUT) of
        {ok, Items} ->
            read_dir(Ch, H, [{N, to_info(A)} || {N, A} <- Items] ++ Acc);
        eof -> {ok, Acc};
        {error, _} = E -> E
    end.

%% readdir answers with raw SFTP attributes, other calls with #file_info{}.
to_info(#file_info{} = I) -> I;
to_info(A) -> ssh_sftp:attr_to_info(A).

entry(Path, #file_info{type = Type, size = Size, mtime = Mtime}) ->
    IsDir = Type =:= directory,
    {entry, Path, IsDir, size(IsDir, Size), ms(Mtime)}.

size(true, _) -> 0;
size(false, undefined) -> 0;
size(false, S) -> S.

ms(undefined) -> 0;
ms(Local) ->
    try erlang:localtime_to_universaltime(Local) of
        Utc -> (calendar:datetime_to_gregorian_seconds(Utc) - 62167219200) * 1000
    catch _:_ -> 0
    end.

stat(Ch, {Base, Rel}) ->
    with_recovery(Ch, Base, Rel, fun() ->
        case ssh_sftp:read_file_info(Ch, full(Base, Rel), ?OP_TIMEOUT) of
            {ok, #file_info{type = Type, size = Size, mtime = Mtime}} ->
                IsDir = Type =:= directory,
                {ok, {stat, size(IsDir, Size), ms(Mtime), IsDir}};
            {error, E} -> {error, err(E)}
        end
    end).

read_range(Ch, {Base, Rel}, Offset, Length) ->
    with_recovery(Ch, Base, Rel, fun() ->
        case ssh_sftp:open(Ch, full(Base, Rel), [read, binary], ?OP_TIMEOUT) of
            {ok, H} ->
                try read_n(Ch, H, Offset, Length, []) after ssh_sftp:close(Ch, H, ?OP_TIMEOUT) end;
            {error, E} -> {error, err(E)}
        end
    end).

%% Servers may answer a read with fewer bytes than asked: keep reading.
read_n(_Ch, _H, _Off, 0, Acc) -> {ok, iolist_to_binary(lists:reverse(Acc))};
read_n(Ch, H, Off, Len, Acc) ->
    case ssh_sftp:pread(Ch, H, Off, Len, ?OP_TIMEOUT) of
        {ok, Data} ->
            N = byte_size(Data),
            read_n(Ch, H, Off + N, Len - N, [Data | Acc]);
        eof -> {ok, iolist_to_binary(lists:reverse(Acc))};
        {error, E} -> {error, err(E)}
    end.

read_all(Ch, {Base, Rel}) ->
    with_recovery(Ch, Base, Rel, fun() ->
        case ssh_sftp:read_file(Ch, full(Base, Rel), ?OP_TIMEOUT) of
            {ok, Data} -> {ok, Data};
            {error, E} -> {error, err(E)}
        end
    end).

%% Write a temporary file, then rename it over the target.  OTP 29's
%% rename uses posix-rename@openssh.com when the server offers it: atomic
%% replace.  Servers without it refuse to rename over an existing file;
%% then: rename the temporary to a fixed `.kozo-ready-<name>`, delete the
%% target, rename `ready` to the target.  A crash between the last two
%% steps leaves only `ready`, which reads and lists complete.
write_atomic(Ch, {Base, Rel}, Data, Cfg) ->
    {Dir, _} = split_rel(Rel),
    Tmp = sibling(Dir, <<?TMP, (rand_hex())/binary>>),
    case ssh_sftp:write_file(Ch, full(Base, Tmp), Data, ?OP_TIMEOUT) of
        ok -> install(Ch, Base, Tmp, Rel, Cfg);
        {error, E} ->
            _ = ssh_sftp:delete(Ch, full(Base, Tmp), ?OP_TIMEOUT),
            {error, err(E)}
    end.

%% Move the complete temporary file Tmp onto Rel (same directory or not).
install(Ch, Base, Tmp, Rel, Cfg) ->
    {Dir, Leaf} = split_rel(Rel),
    Direct = case maps:get(posix_rename, Cfg) of
                 true -> ssh_sftp:rename(Ch, full(Base, Tmp), full(Base, Rel), ?OP_TIMEOUT);
                 false -> {error, forced_fallback}
             end,
    case Direct of
        ok -> {ok, nil};
        {error, _} ->
            case fallback_replace(Ch, Base, Dir, Leaf, Tmp, Rel, 20) of
                {ok, nil} -> {ok, nil};
                Error ->
                    _ = ssh_sftp:delete(Ch, full(Base, Tmp), ?OP_TIMEOUT),
                    Error
            end
    end.

%% ---------------------------------------------------------------- streamed writes
%% The handle holds one lent channel until commit or abort (the pool takes
%% it back if the opener dies); a janitor deletes the temporary file then.

open_temp_write(Ws, Cfg, Dir) ->
    case conn_for(Ws, Cfg) of
        {error, _} = E -> E;
        {ok, Pid} ->
            case checkout(Pid) of
                {ok, Ch} ->
                    Base = maps:get(base_path, Cfg),
                    Tmp = sibling(Dir, <<?TMP, "up-", (rand_hex())/binary>>),
                    Opened = case mkdir_p(Ch, Base, Dir) of
                        {ok, nil} ->
                            case ssh_sftp:open(Ch, full(Base, Tmp), [write, creat, trunc, binary], ?OP_TIMEOUT) of
                                {ok, H0} -> {ok, H0};
                                {error, E0} -> {error, err(E0)}
                            end;
                        Error -> Error
                    end,
                    case Opened of
                        {ok, H} ->
                            Owner = self(),
                            J = spawn(fun() -> janitor(Owner, Ws, Cfg, Tmp) end),
                            {ok, #{pool => Pid, ch => Ch, h => H, tmp => Tmp, cfg => Cfg,
                                   janitor => J}};
                        Error2 ->
                            gen_server:cast(Pid, {checkin, self(), Ch, healthy(Error2)}),
                            Error2
                    end;
                {error, _} = E -> E;
                {'EXIT', Reason} -> {error, {connection_failed, text("~tp", [Reason])}}
            end
    end.

janitor(Owner, Ws, Cfg, Tmp) ->
    Mon = monitor(process, Owner),
    receive
        done -> ok;
        {'DOWN', Mon, process, _, _} ->
            _ = run(Ws, Cfg, fun(Ch, Base) ->
                ssh_sftp:delete(Ch, full(Base, Tmp), ?OP_TIMEOUT), {ok, nil}
            end),
            ok
    end.

temp_write(#{ch := Ch, h := H}, Data) ->
    case ssh_sftp:write(Ch, H, Data, ?OP_TIMEOUT) of
        ok -> {ok, nil};
        {error, E} -> {error, err(E)}
    end.

temp_commit(#{pool := Pid, ch := Ch, h := H, tmp := Tmp, cfg := Cfg, janitor := J}, Rel) ->
    Base = maps:get(base_path, Cfg),
    Closed = ssh_sftp:close(Ch, H, ?OP_TIMEOUT),
    {Dir, _} = split_rel(Rel),
    Result = case Closed of
        ok ->
            case mkdir_p(Ch, Base, Dir) of
                {ok, nil} -> install(Ch, Base, Tmp, Rel, Cfg);
                Error -> Error
            end;
        {error, E} -> {error, err(E)}
    end,
    case Result of
        {ok, nil} -> ok;
        _ -> _ = ssh_sftp:delete(Ch, full(Base, Tmp), ?OP_TIMEOUT)
    end,
    J ! done,
    gen_server:cast(Pid, {checkin, self(), Ch, healthy(Result)}),
    Result.

temp_abort(#{pool := Pid, ch := Ch, h := H, tmp := Tmp, cfg := Cfg, janitor := J}) ->
    _ = ssh_sftp:close(Ch, H, ?OP_TIMEOUT),
    _ = ssh_sftp:delete(Ch, full(maps:get(base_path, Cfg), Tmp), ?OP_TIMEOUT),
    J ! done,
    gen_server:cast(Pid, {checkin, self(), Ch, true}),
    nil.

fallback_replace(_Ch, _Base, _Dir, _Leaf, _Tmp, _Rel, 0) ->
    {error, {io_error, <<"another write of this file did not finish">>}};
fallback_replace(Ch, Base, Dir, Leaf, Tmp, Rel, Tries) ->
    Ready = sibling(Dir, <<?READY, Leaf/binary>>),
    case ssh_sftp:rename(Ch, full(Base, Tmp), full(Base, Ready), ?OP_TIMEOUT) of
        ok ->
            case ssh_sftp:delete(Ch, full(Base, Rel), ?OP_TIMEOUT) of
                ok -> ok;
                {error, no_such_file} -> ok;
                {error, _} -> ok  % the rename below reports a real problem
            end,
            case ssh_sftp:rename(Ch, full(Base, Ready), full(Base, Rel), ?OP_TIMEOUT) of
                ok -> {ok, nil};
                {error, E} -> {error, err(E)}
            end;
        {error, _} ->
            %% A concurrent writer holds `ready`: wait for it to land.
            timer:sleep(25),
            fallback_replace(Ch, Base, Dir, Leaf, Tmp, Rel, Tries - 1)
    end.

%% On NotFound, complete a fallback write that a crash interrupted.
with_recovery(Ch, Base, Rel, Fun) ->
    case Fun() of
        {error, not_found} = NotFound when Rel =/= <<>> ->
            {Dir, Leaf} = split_rel(Rel),
            case complete_ready(Ch, Base, Dir, Leaf) of
                true -> Fun();
                false -> NotFound
            end;
        Other -> Other
    end.

recover_ready(Ch, Base, Rel, Names) ->
    [complete_ready(Ch, Base, Rel, Leaf)
     || <<?READY, Leaf/binary>> <- Names, not lists:member(Leaf, Names)],
    ok.

complete_ready(Ch, Base, Dir, Leaf) ->
    Ready = sibling(Dir, <<?READY, Leaf/binary>>),
    ssh_sftp:rename(Ch, full(Base, Ready), full(Base, sibling(Dir, Leaf)), ?OP_TIMEOUT) =:= ok.

delete(Ch, {Base, Rel}) ->
    {Dir, Leaf} = split_rel(Rel),
    %% A half-finished replacement must not bring the file back.
    _ = ssh_sftp:delete(Ch, full(Base, sibling(Dir, <<?READY, Leaf/binary>>)), ?OP_TIMEOUT),
    P = full(Base, Rel),
    case ssh_sftp:read_link_info(Ch, P, ?OP_TIMEOUT) of
        {ok, #file_info{type = directory}} ->
            case ssh_sftp:del_dir(Ch, P, ?OP_TIMEOUT) of
                ok -> {ok, nil};
                {error, E} -> {error, err(E)}
            end;
        {ok, _} ->
            case ssh_sftp:delete(Ch, P, ?OP_TIMEOUT) of
                ok -> {ok, nil};
                {error, E} -> {error, err(E)}
            end;
        {error, E} -> {error, err(E)}
    end.

mkdir_p(Ch, {Base, Rel}) -> mkdir_p(Ch, Base, Rel).

%% Create Base (it may be relative to the login directory) and then Rel.
mkdir_p(Ch, Base, Rel) ->
    Abs = case Base of <<"/", _/binary>> -> true; _ -> false end,
    BaseSegs = [S || S <- binary:split(Base, <<"/">>, [global]), S =/= <<>>],
    RelSegs = [S || S <- binary:split(Rel, <<"/">>, [global]), S =/= <<>>],
    Root = case Abs of true -> <<"/">>; false -> <<>> end,
    make_each(Ch, Root, BaseSegs ++ RelSegs).

make_each(_Ch, _Cur, []) -> {ok, nil};
make_each(Ch, Cur, [Seg | Rest]) ->
    Next = case Cur of
               <<>> -> Seg;
               <<"/">> -> <<"/", Seg/binary>>;
               _ -> <<Cur/binary, "/", Seg/binary>>
           end,
    P = chars(Next),
    case ssh_sftp:read_file_info(Ch, P, ?OP_TIMEOUT) of
        {ok, #file_info{type = directory}} -> make_each(Ch, Next, Rest);
        {ok, _} -> {error, already_exists};
        {error, _} ->
            case ssh_sftp:make_dir(Ch, P, ?OP_TIMEOUT) of
                ok -> make_each(Ch, Next, Rest);
                {error, E} ->
                    %% Lost a race with another mkdir: fine if it is a directory now.
                    case ssh_sftp:read_file_info(Ch, P, ?OP_TIMEOUT) of
                        {ok, #file_info{type = directory}} -> make_each(Ch, Next, Rest);
                        _ -> {error, err(E)}
                    end
            end
    end.

%% ================================================================ helpers

err(no_such_file) -> not_found;
err(no_such_path) -> not_found;
err(enoent) -> not_found;
err(permission_denied) -> permission_denied;
err(eacces) -> permission_denied;
err(file_already_exists) -> already_exists;
err(eexist) -> already_exists;
err(closed) -> {connection_failed, <<"connection closed">>};
err(timeout) -> {connection_failed, <<"timed out">>};
err(E) -> {io_error, text("~tp", [E])}.

rand_hex() -> binary:encode_hex(crypto:strong_rand_bytes(8), lowercase).

quietly(F) -> try F() catch _:_ -> ok end.

text(Format, Args) -> unicode:characters_to_binary(io_lib:format(Format, Args)).
