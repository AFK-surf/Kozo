-module(kozo_index_test_ffi).
-export([parse/1, status_text/1]).

%% `{error, -1}`: not a reply at all (the client drops the connection).
parse(Bin) ->
    try kozo_redis_ffi:parse(Bin) of
        {ok, V, Rest} -> {{ok, V}, Rest};
        {more, Need} -> {{error, Need}, <<>>}
    catch _:_ -> {{error, -1}, <<>>}
    end.

%% What `sys:get_status` (and a crash report) shows of the client.
status_text(Client) ->
    iolist_to_binary(io_lib:format("~p", [sys:get_status(Client)])).
