-module(kozo_signing_ffi).
-export([new_known/0, remember/3, lookup/2, may_reload/1]).

-define(RELOAD_EVERY_MS, 5000).

new_known() ->
    T = kozo_control_ffi:new_cache(),
    ets:insert(T, {reloaded_at, never}),
    T.

remember(T, Kid, Key) -> ets:insert(T, {{kid, Kid}, Key}), nil.

lookup(T, Kid) ->
    case ets:lookup(T, {kid, Kid}) of
        [{_, Key}] -> {ok, Key};
        [] -> {error, nil}
    end.

may_reload(T) ->
    Now = erlang:monotonic_time(millisecond),
    [{_, At}] = ets:lookup(T, reloaded_at),
    case At =:= never orelse Now - At >= ?RELOAD_EVERY_MS of
        true -> ets:insert(T, {reloaded_at, Now}), true;
        false -> false
    end.
