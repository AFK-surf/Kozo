-module(kozo_index_test_ffi).
-export([parse/1]).

parse(Bin) ->
    case kozo_redis_ffi:parse(Bin) of
        {ok, V, Rest} -> {{ok, V}, Rest};
        {more, Need} -> {{error, Need}, <<>>}
    end.
