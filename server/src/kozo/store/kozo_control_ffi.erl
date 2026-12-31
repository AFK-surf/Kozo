-module(kozo_control_ffi).
-export([read_text_file/1]).

read_text_file(Path) ->
    case file:read_file(Path) of
        {ok, B} -> {ok, B};
        {error, _} -> {error, nil}
    end.
