%% Entry of the single-file `kozo` executable (`beamc --entry kozo_boot:main/1`).
%%
%% It does what OTP's init does with a boot script, from the application specs
%% compiled into `kozo_release` instead of files: no `.boot`, `.app`, `.beam`, NIF
%% library or ERTS helper program is read or started from the file system.
%%
%%   on_load (before every other on_load function: this is the first module
%%   given to beamc)   logger, application_controller with kernel, load every
%%                     application, so crypto's on_load finds its application
%%   main/1            start every application in dependency order, resolve
%%                     names in Erlang (no inet_gethost), SIGTERM stops with
%%                     status 0, run `kozo:main/0`
-module(kozo_boot).
-export([main/1]).
-on_load(load/0).

-behaviour(gen_event).
-export([init/1, handle_event/2, handle_call/2, handle_info/2]).

load() ->
    case whereis(application_controller) of
        undefined ->
            %% init's boot sequence: the loader (code_server asks it for its path),
            %% then the kernel processes of a boot script.
            {ok, _} = erl_prim_loader:start(),
            no_native_resolver(),
            {ok, _} = logger_server:start_link(),
            {ok, _} = application_controller:start(kernel_spec()),
            lists:foreach(fun(Spec) -> ok = application:load(Spec) end,
                          kozo_release:applications());
        _ ->
            ok
    end.

%% Log to stderr, so stdout carries only what a command prints (`kozo version`,
%% `kozo ssh-fingerprint`) and the audit lines. This handler is up only once kernel has
%% started: a report before that goes to stdout, so nothing may crash while it starts.
%% That is why standard_error is replaced (scripts/build-static-nifs.sh): OTP's own lets
%% the user driver start before its name is registered, and crash.
kernel_spec() ->
    {application, kernel, Keys} = kozo_release:kernel(),
    Env = proplists:get_value(env, Keys, []),
    Logger = {logger, [{handler, default, logger_std_h,
                        #{config => #{type => standard_error}}}]},
    {application, kernel, lists:keystore(env, 1, Keys, {env, [Logger | Env]})}.

main(_Argv) ->
    lists:foreach(fun(App) -> ok = application:start_boot(App, permanent) end,
                  kozo_release:start_order()),
    %% /etc/hosts, then DNS from /etc/resolv.conf (both read by inet_config at
    %% kernel start); `native` would spawn the inet_gethost helper program.
    ok = inet_db:set_lookup([file, dns]),
    ok = gen_event:swap_handler(erl_signal_server, {erl_signal_handler, []}, {?MODULE, []}),
    ok = os:set_signal(sigterm, handle),
    kozo:main().

%% Names are resolved in Erlang (/etc/hosts, then DNS): there is no inet_gethost helper
%% program. inet_config still asks the `native` resolver for the host's own name while
%% the kernel starts, before main/1 can switch the lookup; this stand-in answers that
%% (and anything else asking it) "no such name" instead of a crash report.
no_native_resolver() ->
    Pid = spawn(fun Loop() ->
                    receive
                        {Handle, _Request} -> Handle ! {Handle, {error, nxdomain}}
                    end,
                    Loop()
                end),
    true = register(inet_gethost_native, Pid),
    ok.

%% erl_signal_server handler: SIGTERM stops the instance (its only state is its
%% storage, written atomically) with status 0, as `init:stop/0` would.
init(_) -> {ok, []}.

handle_event(sigterm, State) ->
    erlang:halt(0),
    {ok, State};
handle_event(_Signal, State) ->
    {ok, State}.

handle_call(_Request, State) -> {ok, ok, State}.

handle_info(_Message, State) -> {ok, State}.
