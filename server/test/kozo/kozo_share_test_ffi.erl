-module(kozo_share_test_ffi).
-export([new/0, put/3, get/2, delete/2, all/1]).

new() -> ets:new(kozo_share_test, [set, public]).

put(T, Token, Share) -> ets:insert(T, {Token, Share}), nil.

get(T, Token) ->
    case ets:lookup(T, Token) of
        [{_, Share}] -> {ok, Share};
        [] -> {error, nil}
    end.

delete(T, Token) -> ets:delete(T, Token), nil.

all(T) -> [Share || {_, Share} <- ets:tab2list(T)].
