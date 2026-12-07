-module(kozo_events_test_ffi).
-export([open/2, read_until/3, close/1]).

open(Port, Request) ->
    {ok, Socket} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}]),
    ok = gen_tcp:send(Socket, Request),
    Socket.

%% Everything received (chunk framing included) up to and including Marker.
read_until(Socket, Marker, TimeoutMs) -> read_until(Socket, Marker, TimeoutMs, <<>>).

read_until(Socket, Marker, TimeoutMs, Acc) ->
    %% Chunk sizes and CRLFs sit between frames, never inside one line of them.
    case binary:match(Acc, Marker) of
        nomatch ->
            case gen_tcp:recv(Socket, 0, TimeoutMs) of
                {ok, More} -> read_until(Socket, Marker, TimeoutMs, <<Acc/binary, More/binary>>);
                {error, Reason} ->
                    {error, iolist_to_binary(io_lib:format("~p after ~ts", [Reason, Acc]))}
            end;
        _ -> {ok, Acc}
    end.

close(Socket) -> gen_tcp:close(Socket), nil.
