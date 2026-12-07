%% An in-process OTP ssh:daemon with ssh_sftpd for OtpSsh tests, and
%% client keys in OpenSSH format.
-module(kozo_ssh_test_ffi).
-behaviour(ssh_server_key_api).
-export([start/2, stop/1, authorize/2, keypair/0, spawn_holder/1]).
-export([host_key/2, is_auth_key/3]).

-include_lib("public_key/include/public_key.hrl").

%% start(Root, AuthorizedPublicKeyBytes) -> {Daemon, Port, HostFingerprint}
start(Root, Pub) ->
    {ok, _} = application:ensure_all_started(ssh),
    ok = logger:set_application_level(ssh, error),
    %% Refused handshakes are what some tests provoke; OTP ssh reports each
    %% disconnect as a notice.
    ok = logger:set_primary_config(level, warning),
    HostKey = public_key:generate_key({namedCurve, ed25519}),
    Tab = ets:new(kozo_test_sshd, [public, set]),
    ets:insert(Tab, [{{auth, Pub}, true}]),
    {ok, Daemon} = ssh:daemon({127, 0, 0, 1}, 0, [
        {key_cb, {?MODULE, [{host, HostKey}, {tab, Tab}]}},
        {auth_methods, "publickey"},
        {subsystems, [ssh_sftpd:subsystem_spec([{root, unicode:characters_to_list(Root)}])]}
    ]),
    {ok, Info} = ssh:daemon_info(Daemon),
    Port = proplists:get_value(port, Info),
    #'ECPrivateKey'{publicKey = P, parameters = Params} = HostKey,
    Fp = list_to_binary(ssh:hostkey_fingerprint(sha256, {#'ECPoint'{point = P}, Params})),
    {{Daemon, Tab}, Port, Fp}.

stop({Daemon, _}) -> ssh:stop_daemon(Daemon), nil.

authorize({_, Tab}, Pub) -> ets:insert(Tab, {{auth, Pub}, true}), nil.

%% {OpenSSH private key text, raw public key}: what `ssh-keygen -t ed25519`
%% writes (openssh-key-v1, unencrypted).
keypair() ->
    #'ECPrivateKey'{privateKey = Seed, publicKey = Pub} =
        public_key:generate_key({namedCurve, ed25519}),
    S = fun(B) -> <<(byte_size(B)):32, B/binary>> end,
    PubBlob = <<(S(<<"ssh-ed25519">>))/binary, (S(Pub))/binary>>,
    Check = crypto:strong_rand_bytes(4),
    Priv0 = <<Check/binary, Check/binary, (S(<<"ssh-ed25519">>))/binary, (S(Pub))/binary,
              (S(<<Seed/binary, Pub/binary>>))/binary, (S(<<"lin@example.com">>))/binary>>,
    Pad = list_to_binary(lists:seq(1, (8 - byte_size(Priv0) rem 8) rem 8)),
    Priv = <<Priv0/binary, Pad/binary>>,
    Body = <<"openssh-key-v1", 0, (S(<<"none">>))/binary, (S(<<"none">>))/binary,
             (S(<<>>))/binary, 1:32, (S(PubBlob))/binary, (S(Priv))/binary>>,
    B64 = base64:encode(Body),
    Lines = [binary:part(B64, I, min(70, byte_size(B64) - I))
             || I <- lists:seq(0, byte_size(B64) - 1, 70)],
    Text = iolist_to_binary(["-----BEGIN OPENSSH PRIVATE KEY-----\n",
                             [[L, "\n"] || L <- Lines],
                             "-----END OPENSSH PRIVATE KEY-----\n"]),
    {Text, Pub}.

%% Run F in a new process; returns nil at once.
spawn_holder(F) -> spawn(fun() -> F() end), nil.

host_key('ssh-ed25519', Opts) ->
    {ok, proplists:get_value(host, proplists:get_value(key_cb_private, Opts))};
host_key(_, _) -> {error, no_key}.

is_auth_key({#'ECPoint'{point = P}, _}, _User, Opts) ->
    Tab = proplists:get_value(tab, proplists:get_value(key_cb_private, Opts)),
    ets:lookup(Tab, {auth, P}) =/= [];
is_auth_key(_, _, _) -> false.
