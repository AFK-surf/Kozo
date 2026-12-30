%% The checks behind `kozo smoke`.  Each one asserts by matching, so any
%% deviation crashes the check's process and is reported with its stack.
-module(kozo_smoke).
-export([engine/0, timed/1, crypto/0, ssh_sftp/0, ssl/0, zlib/0, local_publication/0]).

%% ssh key callbacks: keys stay in memory, as the instance SSH key does.
-behaviour(ssh_server_key_api).
-behaviour(ssh_client_key_api).
-export([host_key/2, is_auth_key/3, user_key/2, is_host_key/5, add_host_key/4]).

-include_lib("public_key/include/public_key.hrl").

-define(TIMEOUT, 10000).
-define(LOOPBACK, {127, 0, 0, 1}).

%% What is executing this code: the operating system's own answer.
engine() ->
    case file:read_link("/proc/self/exe") of
        {ok, Exe} -> unicode:characters_to_binary(Exe);
        {error, _} -> <<"unknown (no /proc)">>
    end.

timed(Check) ->
    Start = erlang:monotonic_time(millisecond),
    {Pid, Ref} = spawn_monitor(fun() ->
        exit({checked,
              try Check()
              catch Class:Reason:Stack ->
                  {error, text("~tp:~tp~n~tp", [Class, Reason, Stack])}
              end})
    end),
    Outcome =
        receive
            {'DOWN', Ref, process, Pid, {checked, Result}} -> Result;
            {'DOWN', Ref, process, Pid, Reason} ->
                {error, text("killed: ~tp", [Reason])}
        after 3 * ?TIMEOUT ->
            Info = erlang:process_info(Pid, current_stacktrace),
            exit(Pid, kill),
            {error, text("timeout at ~tp", [Info])}
        end,
    {erlang:monotonic_time(millisecond) - Start, Outcome}.

%% What the product uses: SHA-256 (revs, hashes; one-shot and streamed),
%% SHA-1 (the index's keys), HMAC-SHA256 (tokens, SigV4) and random bytes.
crypto() ->
    {ok, _} = application:ensure_all_started(crypto),
    <<16#ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad:256>> =
        crypto:hash(sha256, <<"abc">>),
    <<16#a9993e364706816aba3e25717850c26c9cd0d89d:160>> = crypto:hash(sha, <<"abc">>),
    %% RFC 4231, test case 2.
    <<16#5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843:256>> =
        crypto:mac(hmac, sha256, <<"Jefe">>, <<"what do ya want for nothing?">>),
    Body = crypto:strong_rand_bytes(300000),
    {A, B} = split_binary(Body, 123456),
    Streamed = crypto:hash_final(crypto:hash_update(crypto:hash_update(crypto:hash_init(sha256), A), B)),
    Streamed = crypto:hash(sha256, Body),
    true = crypto:strong_rand_bytes(32) =/= crypto:strong_rand_bytes(32),
    [{_, _, OpenSsl}] = crypto:info_lib(),
    {ok, text("sha256 (one-shot, streamed), sha1, hmac-sha256 vectors, random bytes (~ts)", [OpenSsl])}.

ssh_sftp() ->
    %% The refused connections below are reported at info level.
    ok = logger:set_primary_config(level, warning),
    {ok, _} = application:ensure_all_started(ssh),
    Root = scratch_dir(),
    try ssh_sftp(Root) after file:del_dir_r(Root) end.

ssh_sftp(Root) ->
    [HostKey, UserKey, Stranger] =
        [public_key:generate_key({namedCurve, ed25519}) || _ <- [1, 2, 3]],
    {ok, Daemon} = ssh:daemon(?LOOPBACK, 0, [
        {key_cb, {?MODULE, [{host, HostKey}, {authorized, public(UserKey)}]}},
        {auth_methods, "publickey"},
        {subsystems, [ssh_sftpd:subsystem_spec([{root, Root}])]}
    ]),
    {ok, DaemonInfo} = ssh:daemon_info(Daemon),
    Port = proplists:get_value(port, DaemonInfo),
    Connect = fun(Key, PinnedHost) ->
        ssh:connect(?LOOPBACK, Port, [
            {key_cb, {?MODULE, [{user, Key}, {pinned, public(PinnedHost)}]}},
            {user, "kozo"},
            {auth_methods, "publickey"},
            {user_interaction, false},
            {silently_accept_hosts, false},
            {save_accepted_host, false}
        ], ?TIMEOUT)
    end,
    {error, _} = Connect(Stranger, HostKey),
    {error, _} = Connect(UserKey, Stranger),
    {ok, Conn} = Connect(UserKey, HostKey),
    {ok, Ch} = ssh_sftp:start_channel(Conn, [{timeout, ?TIMEOUT}]),
    %% Larger than one SFTP packet, so reads and writes are split.
    Body = crypto:strong_rand_bytes(300000),
    ok = ssh_sftp:make_dir(Ch, "/notes"),
    ok = ssh_sftp:write_file(Ch, "/notes/a.md.tmp", Body),
    {ok, Handle} = ssh_sftp:open(Ch, "/notes/a.md.tmp", [read, binary]),
    Slice = binary:part(Body, 123456, 1000),
    {ok, Slice} = ssh_sftp:pread(Ch, Handle, 123456, 1000),
    ok = ssh_sftp:close(Ch, Handle),
    ok = ssh_sftp:rename(Ch, "/notes/a.md.tmp", "/notes/a.md"),
    {ok, Body} = ssh_sftp:read_file(Ch, "/notes/a.md"),
    {ok, Body} = file:read_file(filename:join(Root, "notes/a.md")),
    {ok, Names} = ssh_sftp:list_dir(Ch, "/notes"),
    ["a.md"] = Names -- [".", ".."],
    ok = ssh_sftp:delete(Ch, "/notes/a.md"),
    {error, no_such_file} = ssh_sftp:read_file(Ch, "/notes/a.md"),
    ok = ssh_sftp:stop_channel(Ch),
    ok = ssh:close(Conn),
    ok = ssh:stop_daemon(Daemon),
    {ok, <<"ed25519 auth, host pinning, write/pread/rename/list/delete over ssh:daemon">>}.

local_publication() ->
    Root = scratch_dir(),
    try
        {ok, Dir} = kozo_localfs_ffi:open_root(unicode:characters_to_binary(Root)),
        {ok, nil} = kozo_localfs_ffi:publish(Dir, <<"head">>, absent, <<"first">>),
        {ok, {versioned, <<"first">>, Version}} = kozo_localfs_ffi:read_head(Dir, <<"head">>),
        {ok, nil} = kozo_localfs_ffi:publish(Dir, <<"head">>, {matching, Version}, <<"second">>),
        {error, precondition_failed} =
            kozo_localfs_ffi:publish(Dir, <<"head">>, {matching, Version}, <<"stale">>),
        {ok, {versioned, <<"second">>, _}} = kozo_localfs_ffi:read_head(Dir, <<"head">>),
        {ok, <<"static directory lock, synced rename, stale versions rejected">>}
    after
        file:del_dir_r(Root)
    end.

ssl() ->
    {ok, _} = application:ensure_all_started(ssl),
    ok = public_key:cacerts_load(),
    SystemCas = public_key:cacerts_get(),
    true = length(SystemCas) > 0,
    Cert = [{digest, sha256}, {key, {namedCurve, secp256r1}}],
    Chain = #{root => Cert, intermediates => [], peer => Cert},
    #{server_config := ServerConf, client_config := ClientConf} =
        public_key:pkix_test_data(#{server_chain => Chain, client_chain => Chain}),
    {ok, Listen} = ssl:listen(0, [
        {ip, ?LOOPBACK}, {active, false}, binary, {reuseaddr, true},
        {versions, ['tlsv1.3']}, {log_level, none} | ServerConf
    ]),
    {ok, {_, Port}} = ssl:sockname(Listen),
    spawn_link(fun() -> echo_server(Listen) end),
    Connect = fun(CaCerts) ->
        ssl:connect(?LOOPBACK, Port, [
            {verify, verify_peer}, {cacerts, CaCerts}, {active, false}, binary,
            {server_name_indication, disable}, {log_level, none}
        ], ?TIMEOUT)
    end,
    {error, {tls_alert, {unknown_ca, _}}} = Connect(SystemCas),
    {ok, Socket} = Connect(proplists:get_value(cacerts, ClientConf)),
    {ok, [{protocol, 'tlsv1.3'}]} = ssl:connection_information(Socket, [protocol]),
    ok = ssl:send(Socket, <<"ping">>),
    {ok, <<"ping">>} = ssl:recv(Socket, 4, ?TIMEOUT),
    ok = ssl:close(Socket),
    {ok, text("~b system CAs loaded, verified TLS 1.3 loopback, unknown CA rejected",
              [length(SystemCas)])}.

%% ZIP import's raw inflate (`safeInflate`, window -15) and export's `zip`.
zlib() ->
    Data = iolist_to_binary([[<<"# Paper and ink\n\n">>, crypto:strong_rand_bytes(4), <<"\n">>]
                             || _ <- lists:seq(1, 4000)]),
    Z = zlib:open(),
    ok = zlib:deflateInit(Z, default, deflated, -15, 8, default),
    Deflated = iolist_to_binary(zlib:deflate(Z, Data, finish)),
    ok = zlib:deflateEnd(Z),
    true = byte_size(Deflated) < byte_size(Data),
    ok = zlib:inflateInit(Z, -15),
    Data = inflate_all(Z, zlib:safeInflate(Z, Deflated), []),
    ok = zlib:close(Z),
    {ok, {_, Zip}} = zip:create("smoke.zip", [{"a.md", Data}], [memory]),
    {ok, [{"a.md", Data}]} = zip:unzip(Zip, [memory]),
    {ok, text("raw deflate ~b -> ~b B and safeInflate back, zip create/unzip in memory",
              [byte_size(Data), byte_size(Deflated)])}.

inflate_all(Z, {continue, Out}, Acc) -> inflate_all(Z, zlib:safeInflate(Z, []), [Acc, Out]);
inflate_all(_, {finished, Out}, Acc) -> iolist_to_binary([Acc, Out]).

echo_server(Listen) ->
    {ok, Accepted} = ssl:transport_accept(Listen, ?TIMEOUT),
    case ssl:handshake(Accepted, ?TIMEOUT) of
        {ok, Socket} ->
            {ok, Data} = ssl:recv(Socket, 4, ?TIMEOUT),
            ok = ssl:send(Socket, Data);
        {error, _} ->
            echo_server(Listen)
    end.

%% ssh_server_key_api

host_key('ssh-ed25519', Options) -> {ok, private(host, Options)};
host_key(_, _) -> {error, no_key}.

is_auth_key(Key, _User, Options) -> same_key(Key, private(authorized, Options)).

%% ssh_client_key_api

user_key('ssh-ed25519', Options) -> {ok, private(user, Options)};
user_key(_, _) -> {error, no_key}.

is_host_key(Key, _Host, _Port, _Algorithm, Options) ->
    same_key(Key, private(pinned, Options)).

add_host_key(_Host, _Port, _Key, _Options) -> {error, not_pinned}.

private(Name, Options) ->
    proplists:get_value(Name, proplists:get_value(key_cb_private, Options)).

public(#'ECPrivateKey'{publicKey = Point, parameters = Curve}) ->
    {#'ECPoint'{point = Point}, Curve}.

same_key({#'ECPoint'{point = P}, _}, {#'ECPoint'{point = P}, _}) -> true;
same_key(_, _) -> false.

scratch_dir() ->
    Name = "kozo-smoke-" ++ binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(8))),
    Tmp = os:getenv("TMPDIR", "/tmp"),
    Dir = filename:join(Tmp, Name),
    ok = file:make_dir(Dir),
    Dir.

text(Format, Args) ->
    unicode:characters_to_binary(io_lib:format(Format, Args)).
