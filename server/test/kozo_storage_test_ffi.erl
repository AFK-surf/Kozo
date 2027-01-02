-module(kozo_storage_test_ffi).
-export([prepare/0, race/1, compete/0, abandon/1, interrupted_writer/0,
         private_directory/1, permissions/1, same_inode/2]).
-include_lib("kernel/include/file.hrl").

private_directory(Path) ->
    ok = file:change_mode(Path, 8#700),
    Path.

permissions(Path) ->
    {ok, #file_info{mode = Mode}} = file:read_link_info(Path),
    Mode band 8#777.

same_inode(A, B) ->
    case {file:read_link_info(A), file:read_link_info(B)} of
        {{ok, #file_info{type = regular, major_device = Device, inode = Inode}},
         {ok, #file_info{type = regular, major_device = Device, inode = Inode}}} -> true;
        _ -> false
    end.

%% Standalone tests use the same stock OTP build as a local gleam run.
prepare() ->
    case os:getenv("KOZO_LOCALFS_NIF") of
        false ->
            Dir = filename:absname("build/localfs-test"),
            Script = filename:absname("../scripts/build-static-nifs.sh"),
            OtpBin = filename:join(code:root_dir(), "bin"),
            Port = open_port({spawn_executable, Script}, [
                {args, ["--localfs", Dir]},
                {env, [{"PATH", OtpBin ++ ":" ++ os:getenv("PATH", "")}]},
                exit_status, use_stdio, stderr_to_stdout, binary
            ]),
            wait_for_compiler(Port, []),
            true = os:putenv("KOZO_LOCALFS_NIF", filename:join(Dir, "kozo_localfs_nif"));
        _ -> ok
    end,
    nil.

wait_for_compiler(Port, Output) ->
    receive
        {Port, {data, Bytes}} -> wait_for_compiler(Port, [Bytes | Output]);
        {Port, {exit_status, 0}} -> ok;
        {Port, {exit_status, Code}} ->
            io:put_chars(standard_error, lists:reverse(Output)),
            error({localfs_nif_compile, Code})
    after 10000 -> error(localfs_nif_compile_timeout)
    end.

%% Two separate OS processes read and contend for the same persisted
%% revision. Each gets an independent OTP file handle and scheduler.
race(Root) ->
    prepare(),
    A = child("compete", [Root, <<"candidate-a">>]),
    B = child("compete", [Root, <<"candidate-b">>]),
    <<"ready">> = line(A),
    <<"ready">> = line(B),
    true = port_command(A, <<"go\n">>),
    true = port_command(B, <<"go\n">>),
    Result = {line(A), line(B)},
    stopped(A),
    stopped(B),
    Result.

abandon(Root) ->
    prepare(),
    Writer = child("interrupted_writer", [Root]),
    <<"locked">> = line(Writer),
    true = port_command(Writer, <<"stop\n">>),
    stopped(Writer),
    nil.

child(Function, Args) ->
    Erl = filename:join([code:root_dir(), "bin", "erl"]),
    Ebin = filename:dirname(code:which(?MODULE)),
    %% The isolated VM also needs the packages used by the storage adapter.
    Build = filename:dirname(filename:dirname(Ebin)),
    Ebins = filelib:wildcard("*/ebin", Build),
    Paths = [filename:join(Build, Path) || Path <- Ebins],
    Command = "kozo_storage_test_ffi:" ++ Function ++ "().",
    open_port({spawn_executable, Erl}, [
        {args, ["+S", "2:2", "+A", "1", "-noshell", "-pa"] ++ Paths ++
               ["-eval", Command, "-extra" | [binary_to_list(Arg) || Arg <- Args]]},
        {line, 1024}, exit_status, use_stdio, stderr_to_stdout, binary
    ]).

interrupted_writer() ->
    [Root] = init:get_plain_arguments(),
    {ok, Lock} = kozo_localfs_nif:try_lock(unicode:characters_to_binary(Root), exclusive),
    ok = file:write_file(filename:join(Root, ".kozo-publish-pending"), <<>>),
    io:format("locked~n"),
    "stop\n" = io:get_line(""),
    %% Keep the resource live until the child exits without unlocking it.
    halt(case is_reference(Lock) of true -> 0; false -> 1 end).

compete() ->
    [Root, Candidate] = init:get_plain_arguments(),
    Dir = unicode:characters_to_binary(Root),
    {ok, {versioned, <<"initial">>, Version}} = kozo_localfs_ffi:read_head(Dir, <<"head">>),
    io:format("ready~n"),
    "go\n" = io:get_line(""),
    case kozo_localfs_ffi:publish(Dir, <<"head">>, {matching, Version}, list_to_binary(Candidate)) of
        {ok, nil} -> io:format("won~n");
        {error, precondition_failed} -> io:format("lost~n");
        Error -> error(Error)
    end,
    halt().

line(Port) ->
    receive
        {Port, {data, {eol, Line}}} -> Line;
        {Port, {exit_status, Status}} -> error({contender_exited, Status})
    after 10000 -> error(contender_timeout)
    end.

stopped(Port) ->
    receive
        {Port, {exit_status, 0}} -> ok;
        {Port, {exit_status, Status}} -> error({contender_exited, Status})
    after 10000 -> error(contender_timeout)
    end.
