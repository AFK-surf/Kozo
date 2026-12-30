%% The simulation has no system certificates. httpc asks for them even for the plain HTTP that the simulation uses.
-module(pubkey_os_cacerts).
-export([load/0, load/1, get/0, clear/0]).
load() -> ok.
load(_) -> ok.
get() -> [].
clear() -> true.
