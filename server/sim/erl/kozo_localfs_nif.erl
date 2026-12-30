%% The S3 simulation has no host filesystem lock. The release linker uses
%% this module in place of the native NIF, whose on_load needs a host library.
-module(kozo_localfs_nif).
-export([try_lock/2, unlock/1]).

try_lock(_Directory, _Mode) ->
    {error, unsupported_publication}.

unlock(_Lock) ->
    error(unsupported_publication).
