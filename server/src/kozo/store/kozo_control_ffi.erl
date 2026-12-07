%% The control plane's process-local helpers: per-entity locks serializing
%% read-modify-write cycles in this node, and an ETS table owned by a parked
%% process (the signing keyring) so it outlives its creator.
-module(kozo_control_ffi).
-export([new_cache/0, with_lock/2, is_alnum/1, read_text_file/1]).

new_cache() ->
    Self = self(),
    Ref = make_ref(),
    spawn(fun() ->
        T = ets:new(kozo_keyring, [public, set, {read_concurrency, true}]),
        Self ! {Ref, T},
        receive stop -> ok end
    end),
    receive {Ref, T} -> T end.

with_lock(Key, Fun) -> global:trans({{kozo_control, Key}, self()}, Fun, [node()], infinity).

is_alnum(B) -> lists:all(fun(C) -> (C >= $0 andalso C =< $9) orelse (C >= $A andalso C =< $Z)
                                    orelse (C >= $a andalso C =< $z) end, binary_to_list(B)).

read_text_file(Path) ->
    case file:read_file(Path) of
        {ok, B} -> {ok, B};
        {error, _} -> {error, nil}
    end.
