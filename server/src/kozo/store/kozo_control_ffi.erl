%% The control plane's process-local helpers: per-entity locks serializing
%% read-modify-write cycles in this node.
-module(kozo_control_ffi).
-export([with_lock/2, is_alnum/1, read_text_file/1]).

with_lock(Key, Fun) -> kozo_lock:with_lock({kozo_control, Key}, Fun).

is_alnum(B) -> lists:all(fun(C) -> (C >= $0 andalso C =< $9) orelse (C >= $A andalso C =< $Z)
                                    orelse (C >= $a andalso C =< $z) end, binary_to_list(B)).

read_text_file(Path) ->
    case file:read_file(Path) of
        {ok, B} -> {ok, B};
        {error, _} -> {error, nil}
    end.
