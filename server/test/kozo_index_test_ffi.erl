-module(kozo_index_test_ffi).
-export([parse/1, status_text/1, kill_worker/1, worker/1]).

parse(Bin) ->
    case kozo_redis_ffi:parse(Bin) of
        {ok, V, Rest} -> {{ok, V}, Rest};
        {more, Need} -> {{error, Need}, <<>>}
    end.

worker({kozo_redis, Ref}) ->
    {_, Pid} = persistent_term:get({kozo_redis, Ref}),
    Pid.

%% What `sys:get_status` (and a crash report) shows of the client.
status_text(Client) ->
    iolist_to_binary(io_lib:format("~p", [sys:get_status(worker(Client))])).

kill_worker(Client) ->
    Pid = worker(Client),
    exit(Pid, kill),
    nil.
