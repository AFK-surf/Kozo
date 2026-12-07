#!/usr/bin/env escript
%% Collect what beamc compiles into the single-file `kozo` executable, from
%% `gleam export erlang-shipment`:
%%
%%   release.escript SHIPMENT_DIR OVERRIDE_DIR OUT_DIR
%%
%%   OUT_DIR/kozo_release.beam   every application's spec, in load and start order
%%   OUT_DIR/kozo_boot.beam      the entry (server/native/kozo_boot.erl)
%%   OUT_DIR/inputs.txt          the .beam files for beamc, kozo_boot's first (its
%%                               on_load must run before every other one)
%%   OUT_DIR/keep.txt            the modules beamc keeps when it tree-shakes
%%
%% A module in OVERRIDE_DIR/*.beam replaces the application's own (OTP's crypto and
%% asn1rt_nif built to find their static NIF, its standard_error registered before it
%% returns, the real kozo_web_assets).
%% Nothing is read from this release at run time: no .boot, .app or .beam file.
%%
%% KOZO_VERSION (vYYYY.M.N, optionally -suffix) is the version the executable reports;
%% without it, gleam.toml's.
-mode(compile).

main([Shipment, OverrideDir, Out]) ->
    code:add_pathsz(filelib:wildcard(filename:join(Shipment, "*/ebin"))),
    Apps = closure([kernel, stdlib, kozo], []),
    Specs = [spec(App) || App <- Apps],
    ok = filelib:ensure_path(Out),
    Overrides = maps:from_list(
        [{list_to_atom(filename:basename(F, ".beam")), F}
         || F <- filelib:wildcard(filename:join(OverrideDir, "*.beam"))]),
    [KernelSpec | Rest] = Specs,
    kernel = element(2, KernelSpec),
    ok = compile_forms(Out, [
        {attribute, 1, module, kozo_release},
        {attribute, 1, export, [{kernel, 0}, {applications, 0}, {start_order, 0}]},
        function(kernel, KernelSpec),
        function(applications, Rest),
        function(start_order, Apps)
    ]),
    Native = filename:join(filename:dirname(escript:script_name()), "native"),
    {ok, kozo_boot} = compile:file(filename:join(Native, "kozo_boot.erl"),
                                   [{outdir, Out}, report, warnings_as_errors]),
    %% stdlib's zstd needs a NIF beamrt does not have; nothing in kozo may use it.
    Modules = [M || {application, _, Keys} <- Specs, M <- proplists:get_value(modules, Keys),
                    M =/= zstd],
    Beams = [maps:get(M, Overrides, beam(M)) || M <- Modules],
    Preloaded = filelib:wildcard(filename:join(code:lib_dir(erts), "ebin/*.beam")),
    Inputs = [filename:join(Out, "kozo_boot.beam"), filename:join(Out, "kozo_release.beam")]
        ++ Preloaded ++ Beams,
    ok = file:write_file(filename:join(Out, "inputs.txt"), [[Input, $\n] || Input <- Inputs]),
    Keep = [kozo_boot, kozo_release | Modules],
    ok = file:write_file(filename:join(Out, "keep.txt"),
                         lists:join(",", [atom_to_list(M) || M <- Keep])),
    case [M || M <- maps:keys(Overrides), not lists:member(M, Modules)] of
        [] -> ok;
        Missing -> error({overrides_without_module, Missing})
    end,
    io:format("release: ~b applications, ~b modules, overrides ~p~n",
              [length(Apps), length(Modules), lists:sort(maps:keys(Overrides))]).

%% Every application App needs, dependencies before dependents: the load and start order.
closure([], Order) -> Order;
closure([App | Rest], Order) ->
    case lists:member(App, Order) of
        true -> closure(Rest, Order);
        false ->
            case application:load(App) of
                ok -> ok;
                {error, {already_loaded, App}} -> ok
            end,
            {ok, Deps} = application:get_key(App, applications),
            {ok, Included} = application:get_key(App, included_applications),
            closure(Rest, closure(Deps ++ Included, Order) ++ [App])
    end.

%% The spec exactly as the .app file has it (what systools puts in a boot script).
spec(App) ->
    {ok, [{application, App, Keys}]} =
        file:consult(filename:join(code:lib_dir(App), "ebin/" ++ atom_to_list(App) ++ ".app")),
    {application, App, version(App, Keys)}.

version(kozo, Keys) ->
    case os:getenv("KOZO_VERSION", "") of
        "" -> Keys;
        "v" ++ Vsn = Version ->
            case re:run(Vsn, "^[0-9]+\\.[0-9]+\\.[0-9]+(-[0-9A-Za-z.-]+)?$", [dollar_endonly]) of
                {match, _} -> lists:keystore(vsn, 1, Keys, {vsn, Vsn});
                nomatch -> error({bad_kozo_version, Version})
            end;
        Version -> error({bad_kozo_version, Version})
    end;
version(_, Keys) -> Keys.

beam(Module) ->
    case code:which(Module) of
        Path when is_list(Path) -> Path;
        Other -> error({no_beam, Module, Other})
    end.

function(Name, Value) ->
    {function, 1, Name, 0, [{clause, 1, [], [], [erl_parse:abstract(Value)]}]}.

compile_forms(Out, Forms) ->
    {ok, Module, Beam} = compile:forms(Forms, [binary, report, warnings_as_errors]),
    file:write_file(filename:join(Out, atom_to_list(Module) ++ ".beam"), Beam).
