-module(kozo_test_ffi).
-export([compare/2, nomatch/0, tmp_dir/0, append/2, size/1, unique/0, write_bytes/2, symlink/2,
         read_bytes/1, sleep/1, hang_up/0]).

tmp_dir() ->
    Base = os:getenv("TMPDIR", "/tmp"),
    Dir = filename:join(Base, "kozo-test-" ++ integer_to_list(erlang:unique_integer([positive]))
                              ++ "-" ++ binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(4)))),
    ok = filelib:ensure_path(Dir),
    list_to_binary(Dir).

unique() -> integer_to_binary(erlang:unique_integer([positive])).

append(Path, Bytes) -> ok = file:write_file(Path, Bytes, [append]), nil.
write_bytes(Path, Bytes) -> ok = file:write_file(Path, Bytes), nil.
read_bytes(Path) -> {ok, B} = file:read_file(Path), B.
size(Path) -> filelib:file_size(Path).
symlink(Target, Link) -> ok = file:make_symlink(Target, Link), nil.
sleep(Ms) -> timer:sleep(Ms), nil.
nomatch() -> nomatch.

compare(A, B) when A < B -> lt;
compare(A, B) when A > B -> gt;
compare(_, _) -> eq.

%% A server that closes every connection without an answer: its port.
hang_up() ->
    Self = self(),
    spawn(fun() ->
        {ok, L} = gen_tcp:listen(0, [binary, {ip, {127, 0, 0, 1}}, {active, false}]),
        {ok, Port} = inet:port(L),
        Self ! {hang_up, Port},
        hang_up(L)
    end),
    receive {hang_up, Port} -> Port end.

hang_up(L) ->
    {ok, S} = gen_tcp:accept(L),
    {ok, _} = gen_tcp:recv(S, 0, 5000),
    ok = gen_tcp:close(S),
    hang_up(L).
