%% A resource owns the flock descriptor on both OTP and beamc.
-module(kozo_localfs_nif).
-on_load(init/0).
-export([try_lock/2, unlock/1]).

init() ->
    case erlang:load_nif("kozo_localfs_nif", 0) of
        {error, {load_failed, _}} = Error ->
            case os:getenv("KOZO_LOCALFS_NIF") of
                false -> Error;
                Path -> erlang:load_nif(Path, 0)
            end;
        Result -> Result
    end.

try_lock(_Directory, _Mode) ->
    erlang:nif_error(nif_not_loaded).

unlock(_Lock) ->
    erlang:nif_error(nif_not_loaded).
