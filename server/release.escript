#!/usr/bin/env escript
%% Assemble an OTP release directory from `gleam export erlang-shipment`:
%%
%%   release.escript SHIPMENT_DIR OUT_DIR
%%
%%   OUT_DIR/lib/<app>-<vsn>/{ebin,priv}   every application kozo transitively needs
%%   OUT_DIR/erts/bin                      ERTS helper programs (name lookup, port spawning)
%%   OUT_DIR/releases/kozo.boot            embedded-mode boot script starting them all
%%
%% No Erlang VM is copied: the code runs from the executable beamc links.
main([Shipment, Out]) ->
    code:add_pathsz(filelib:wildcard(filename:join(Shipment, "*/ebin"))),
    Apps = closure([kernel, stdlib, kozo], []),
    Lib = filename:join(Out, "lib"),
    Dirs = [copy_app(App, Lib) || App <- Apps],
    ErtsBin = filename:join(Out, "erts/bin"),
    ok = filelib:ensure_path(ErtsBin),
    [copy_file(filename:join(os:getenv("BINDIR"), Program), filename:join(ErtsBin, Program))
     || Program <- ["erl_child_setup", "inet_gethost"]],
    Releases = filename:join(Out, "releases"),
    ok = filelib:ensure_path(Releases),
    Name = filename:join(Releases, "kozo"),
    Rel = {release, {"kozo", vsn(kozo)}, {erts, erlang:system_info(version)},
           [{App, vsn(App)} || App <- Apps]},
    ok = file:write_file(Name ++ ".rel", io_lib:format("~p.~n", [Rel])),
    {ok, _, []} = systools:make_script(Name, [
        silent, no_warn_sasl, no_module_tests,
        {path, [filename:join(D, "ebin") || D <- Dirs]}
    ]),
    ok = drop_zstd(Name).

%% GAP in beamc v2026.12.7: stdlib's `zstd` is backed by a NIF that stock OTP links into
%% beam.smp itself and beamrt does not have, so its on_load fails and takes the kernel
%% application down. Leave it out of the boot script, as beamc's own release test does.
%% Nothing in the release may use it; smoke-beamc.sh runs without it.
drop_zstd(Name) ->
    {ok, [{script, Id, Commands}]} = file:consult(Name ++ ".script"),
    Kept = [case Command of
                {primLoad, Modules} -> {primLoad, lists:delete(zstd, Modules)};
                _ -> Command
            end || Command <- Commands],
    file:write_file(Name ++ ".boot", term_to_binary({script, Id, Kept})).

closure([], Seen) -> lists:reverse(Seen);
closure([App | Rest], Seen) ->
    case lists:member(App, Seen) of
        true -> closure(Rest, Seen);
        false ->
            case application:load(App) of
                ok -> ok;
                {error, {already_loaded, App}} -> ok
            end,
            {ok, Deps} = application:get_key(App, applications),
            {ok, Included} = application:get_key(App, included_applications),
            closure(Rest ++ Deps ++ Included, [App | Seen])
    end.

vsn(App) ->
    {ok, Vsn} = application:get_key(App, vsn),
    Vsn.

copy_app(App, Lib) ->
    Source = code:lib_dir(App),
    Target = filename:join(Lib, atom_to_list(App) ++ "-" ++ vsn(App)),
    [copy_tree(filename:join(Source, Sub), filename:join(Target, Sub))
     || Sub <- ["ebin", "priv"], filelib:is_dir(filename:join(Source, Sub))],
    Target.

copy_tree(Source, Target) ->
    ok = filelib:ensure_path(Target),
    {ok, Names} = file:list_dir(Source),
    lists:foreach(
        fun(Name) ->
            From = filename:join(Source, Name),
            To = filename:join(Target, Name),
            case filelib:is_dir(From) of
                true -> copy_tree(From, To);
                false -> copy_file(From, To)
            end
        end, Names).

copy_file(From, To) ->
    {ok, _} = file:copy(From, To),
    {ok, Info} = file:read_file_info(From),
    ok = file:change_mode(To, element(8, Info)).
