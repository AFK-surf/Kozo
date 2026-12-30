-module(kozo_mem_storage_ffi).
-export([new/0, list/2, stat/2, read_range/4, read_all/2, write/3, delete/2, mkdir_p/2,
         read_head/2, publish/4, writes/1, touch/2, temp_open/1, temp_write/3, temp_commit/3, temp_abort/2, temps/1, largest_chunk/1]).

%% An in-memory directory tree in a public ETS table:
%%   {Path, file, Bytes, MtimeMs} | {Path, dir, <<>>, MtimeMs} | {'$clock', Ms} | {'$writes', N}
%% It is as strict as a file system: a file can only be written into a directory that
%% exists, and every write gets a later mtime than the one before.

new() ->
    T = ets:new(kozo_mem_storage, [set, public]),
    ets:insert(T, [{'$clock', 1700000000000}, {'$writes', 0}, {'$largest_chunk', 0}]),
    T.

tick(T) -> ets:update_counter(T, '$clock', 1000).

writes(T) -> ets:lookup_element(T, '$writes', 2).

%% Give a file a new mtime without changing it.
touch(T, Path) ->
    case ets:lookup(T, Path) of
        [{_, file, Bytes, _}] -> ets:insert(T, {Path, file, Bytes, tick(T)}), nil;
        _ -> nil
    end.

check(Path) ->
    Segments = binary:split(Path, <<"/">>, [global]),
    Bad = lists:any(fun(S) -> S =:= <<"..">> orelse S =:= <<".">> orelse S =:= <<>> end, Segments),
    case Path =/= <<>> andalso Bad of
        true -> {error, {invalid_path, Path}};
        false -> ok
    end.

is_dir(_T, <<>>) -> true;
is_dir(T, Path) ->
    case ets:lookup(T, Path) of
        [{_, dir, _, _}] -> true;
        _ -> false
    end.

parent(Path) ->
    case binary:split(Path, <<"/">>, [global]) of
        [_] -> <<>>;
        Segments -> iolist_to_binary(lists:join(<<"/">>, lists:droplast(Segments)))
    end.

list(T, Dir) ->
    case {check(Dir), is_dir(T, Dir)} of
        {{error, E}, _} -> {error, E};
        {ok, false} -> {error, not_found};
        {ok, true} ->
            Rows = [R || {P, _, _, _} = R <- ets:tab2list(T), is_binary(P), P =/= <<>>, parent(P) =:= Dir],
            {ok, lists:sort([{entry, P, Kind =:= dir, byte_size(B), M} || {P, Kind, B, M} <- Rows])}
    end.

stat(T, Path) ->
    case {check(Path), ets:lookup(T, Path)} of
        {{error, E}, _} -> {error, E};
        {ok, [{_, Kind, B, M}]} -> {ok, {stat, byte_size(B), M, Kind =:= dir}};
        {ok, []} when Path =:= <<>> -> {ok, {stat, 0, 0, true}};
        {ok, []} -> {error, not_found}
    end.

read_all(T, Path) ->
    case {check(Path), ets:lookup(T, Path)} of
        {{error, E}, _} -> {error, E};
        {ok, [{_, file, B, _}]} -> {ok, B};
        _ -> {error, not_found}
    end.

read_range(T, Path, Start, Len) ->
    case read_all(T, Path) of
        {ok, B} when Start >= 0, Len >= 0 ->
            From = min(Start, byte_size(B)),
            {ok, binary:part(B, From, min(Len, byte_size(B) - From))};
        {ok, _} -> {error, {invalid_path, <<"range">>}};
        Error -> Error
    end.

write(T, Path, Bytes) ->
    case {check(Path), Path =/= <<>> andalso is_dir(T, parent(Path)), is_dir(T, Path)} of
        {{error, E}, _, _} -> {error, E};
        {ok, true, false} ->
            ets:update_counter(T, '$writes', 1),
            ets:insert(T, {Path, file, Bytes, tick(T)}),
            {ok, nil};
        {ok, false, _} -> {error, not_found};
        {ok, _, true} -> {error, {io_error, <<"is a directory">>}}
    end.

read_head(T, Path) ->
    case {check_child(Path), ets:lookup(T, Path)} of
        {{error, _} = Error, _} -> Error;
        {ok, [{_, file, Bytes, Mtime}]} -> {ok, {versioned, Bytes, {version, integer_to_binary(Mtime)}}};
        {ok, [{_, dir, _, _}]} -> {error, {io_error, <<"is a directory">>}};
        {ok, []} -> {error, not_found}
    end.

publish(T, Path, Expected, Bytes) ->
    case {check_child(Path), is_dir(T, parent(Path)), ets:lookup(T, Path)} of
        {{error, _} = Error, _, _} -> Error;
        {ok, false, _} -> {error, not_found};
        {ok, true, [{_, dir, _, _}]} -> {error, {io_error, <<"is a directory">>}};
        {ok, true, []} when Expected =:= absent ->
            published(T, ets:insert_new(T, {Path, file, Bytes, tick(T)}));
        {ok, true, [{_, file, _, Mtime}]} ->
            Version = integer_to_binary(Mtime),
            case Expected of
                {matching, {version, Version}} ->
                    Replacement = {Path, file, Bytes, tick(T)},
                    Spec = [{{Path, file, '_', Mtime}, [], [{const, Replacement}]}],
                    published(T, ets:select_replace(T, Spec) =:= 1);
                _ -> {error, precondition_failed}
            end;
        {ok, true, []} -> {error, precondition_failed}
    end.

published(T, true) ->
    ets:update_counter(T, '$writes', 1),
    {ok, nil};
published(_, false) -> {error, precondition_failed}.

check_child(<<>>) -> {error, {invalid_path, <<>>}};
check_child(Path) -> check(Path).

delete(T, Path) ->
    case {check(Path), ets:lookup(T, Path)} of
        {{error, E}, _} -> {error, E};
        {ok, [{_, file, _, _}]} ->
            ets:update_counter(T, '$writes', 1),
            ets:delete(T, Path),
            {ok, nil};
        %% A directory only when empty, as on disk.
        {ok, [{_, dir, _, _}]} ->
            case [P || {P, _, _, _} <- ets:tab2list(T), is_binary(P), P =/= <<>>, parent(P) =:= Path] of
                [] ->
                    ets:update_counter(T, '$writes', 1),
                    ets:delete(T, Path),
                    {ok, nil};
                _ -> {error, {io_error, <<"directory not empty">>}}
            end;
        {ok, []} -> {error, not_found}
    end.

mkdir_p(_T, <<>>) -> {ok, nil};
mkdir_p(T, Path) ->
    case check(Path) of
        {error, E} -> {error, E};
        ok ->
            case ets:lookup(T, Path) of
                [{_, dir, _, _}] -> {ok, nil};
                [{_, file, _, _}] -> {error, already_exists};
                [] ->
                    case mkdir_p(T, parent(Path)) of
                        {ok, nil} -> ets:insert(T, {Path, dir, <<>>, tick(T)}), {ok, nil};
                        Error -> Error
                    end
            end
    end.

%% --- streamed writes: {{'$temp', Ref}, ReversedChunks} ---------------------------

temp_open(T) ->
    Ref = make_ref(),
    ets:insert(T, {{'$temp', Ref}, []}),
    {ok, Ref}.

temp_write(T, Ref, Chunk) ->
    case ets:lookup(T, {'$temp', Ref}) of
        [{Key, Chunks}] ->
            ets:insert(T, {'$largest_chunk', max(byte_size(Chunk), largest_chunk(T))}),
            ets:insert(T, {Key, [Chunk | Chunks]}),
            {ok, nil};
        [] -> {error, {io_error, <<"the temporary file is closed">>}}
    end.

temp_commit(T, Ref, Path) ->
    case ets:lookup(T, {'$temp', Ref}) of
        [{Key, Chunks}] ->
            %% Like the real ones: parents are made, and the handle ends either way.
            ets:delete(T, Key),
            case mkdir_p(T, parent(Path)) of
                {ok, nil} -> write(T, Path, iolist_to_binary(lists:reverse(Chunks)));
                Error -> Error
            end;
        [] -> {error, {io_error, <<"the temporary file is closed">>}}
    end.

temp_abort(T, Ref) -> ets:delete(T, {'$temp', Ref}), nil.

%% How many temporary files are open: none may be left behind.
temps(T) -> length([K || {{'$temp', _} = K, _} <- ets:tab2list(T)]).

%% The largest piece any streamed write was given.
largest_chunk(T) -> ets:lookup_element(T, '$largest_chunk', 2).
