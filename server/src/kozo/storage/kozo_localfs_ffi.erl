%% LocalFs primitives (DESIGN.md D9): every path is resolved component by
%% component inside the workspace root, following symbolic links only while
%% they stay inside it.  Callers pass paths already checked by
%% kozo/storage/path (relative, no `..`, no NUL).
-module(kozo_localfs_ffi).
-export([open_temp_write/2, temp_write/2, temp_commit/3, temp_abort/1,
         open_root/1, list/2, stat/2, read_range/4, read_all/2,
         write_atomic/3, delete/2, mkdir_p/2, test_connection/1, is_internal/1]).

-include_lib("kernel/include/file.hrl").

-define(MAX_LINKS, 40).
-define(TMP_PREFIX, ".kozo-").

%% Create the root if needed and return its real path.
open_root(Root0) ->
    Root = unicode:characters_to_list(Root0),
    case filelib:ensure_path(Root) of
        ok ->
            case walk("/", split(filename:absname(Root)), [], 0, strict) of
                {ok, Segs} -> {ok, unicode:characters_to_binary(join("/", Segs))};
                {error, E} -> {error, err(E)}
            end;
        {error, E} -> {error, err(E)}
    end.

%% ------------------------------------------------------------ resolution

split(Path) -> [S || S <- string:split(Path, "/", all), S =/= ""].

join(Root, []) -> Root;
join("/", Segs) -> "/" ++ lists:join("/", Segs);
join(Root, Segs) -> Root ++ "/" ++ lists:join("/", Segs).

%% Resolve Queue (segments) against Cur (real segments under Root).  Mode
%% `strict`: everything must exist; `leaf`: the last component may be
%% missing (it is then taken as named).
walk(_Root, [], Cur, _Links, _Mode) -> {ok, lists:reverse(Cur)};
walk(_Root, _Q, _Cur, Links, _Mode) when Links > ?MAX_LINKS -> {error, eloop};
walk(Root, [".." | Rest], Cur, Links, Mode) ->
    case Cur of
        [] -> {error, escape};
        [_ | Up] -> walk(Root, Rest, Up, Links, Mode)
    end;
walk(Root, ["." | Rest], Cur, Links, Mode) -> walk(Root, Rest, Cur, Links, Mode);
walk(Root, [Seg | Rest], Cur, Links, Mode) ->
    Path = join(Root, lists:reverse([Seg | Cur])),
    case file:read_link_info(Path) of
        {ok, #file_info{type = symlink}} ->
            {ok, Target} = file:read_link(Path),
            case Target of
                "/" ++ _ ->
                    case under(Root, Target) of
                        {ok, Inside} -> walk(Root, Inside ++ Rest, [], Links + 1, Mode);
                        error -> {error, escape}
                    end;
                _ -> walk(Root, split(Target) ++ Rest, Cur, Links + 1, Mode)
            end;
        {ok, #file_info{type = directory}} -> walk(Root, Rest, [Seg | Cur], Links, Mode);
        {ok, _} when Rest =:= [] -> walk(Root, Rest, [Seg | Cur], Links, Mode);
        {ok, _} -> {error, enotdir};
        {error, enoent} when Rest =:= [], Mode =:= leaf ->
            {ok, lists:reverse([Seg | Cur])};
        {error, E} -> {error, E}
    end.

%% The segments of an absolute Target below Root, or error when outside.
under("/", Target) -> {ok, split(Target)};
under(Root, Target) ->
    RootSegs = split(Root),
    TSegs = split(Target),
    case lists:prefix(RootSegs, TSegs) of
        true -> {ok, lists:nthtail(length(RootSegs), TSegs)};
        false -> error
    end.

resolve(Root0, Rel, Mode) ->
    Root = unicode:characters_to_list(Root0),
    case walk(Root, split(unicode:characters_to_list(Rel)), [], 0, Mode) of
        {ok, Segs} -> {ok, join(Root, Segs)};
        {error, _} = E -> E
    end.

with(Root, Rel, Mode, Fun) ->
    case resolve(Root, Rel, Mode) of
        {ok, Path} ->
            case Fun(Path) of
                {error, E} -> {error, err(E)};
                Ok -> Ok
            end;
        {error, E} -> {error, err(E)}
    end.

%% ------------------------------------------------------------ primitives

list(Root, Rel) ->
    with(Root, Rel, strict, fun(Dir) ->
        case file:list_dir(Dir) of
            {ok, Names} ->
                Prefix = case Rel of <<>> -> <<>>; _ -> <<Rel/binary, "/">> end,
                Entries = lists:filtermap(
                    fun(Name) ->
                        NameBin = unicode:characters_to_binary(Name),
                        Child = <<Prefix/binary, NameBin/binary>>,
                        case is_internal(NameBin) of
                            true -> false;
                            false ->
                                %% Links leading outside the root are not shown.
                                case stat(Root, Child) of
                                    {ok, {stat, Size, Mtime, IsDir}} ->
                                        {true, {entry, Child, IsDir, Size, Mtime}};
                                    {error, _} -> false
                                end
                        end
                    end, Names),
                {ok, lists:sort(Entries)};
            Error -> Error
        end
    end).

is_internal(<<?TMP_PREFIX, _/binary>>) -> true;
is_internal(_) -> false.

stat(Root, Rel) ->
    with(Root, Rel, strict, fun(Path) ->
        case file:read_file_info(Path, [{time, posix}]) of
            {ok, #file_info{type = Type, size = Size, mtime = Mtime}} ->
                IsDir = Type =:= directory,
                {ok, {stat, case IsDir of true -> 0; false -> Size end,
                      Mtime * 1000, IsDir}};
            Error -> Error
        end
    end).

read_range(_Root, _Rel, Offset, Length) when Offset < 0; Length < 0 ->
    {error, {invalid_path, <<"negative offset or length">>}};
read_range(Root, Rel, Offset, Length) ->
    with(Root, Rel, strict, fun(Path) ->
        case file:open(Path, [read, raw, binary]) of
            {ok, F} ->
                try file:pread(F, Offset, Length) of
                    {ok, Data} -> {ok, Data};
                    eof -> {ok, <<>>};
                    Error -> Error
                after
                    file:close(F)
                end;
            Error -> Error
        end
    end).

read_all(Root, Rel) ->
    with(Root, Rel, strict, fun(Path) ->
        case filelib:is_dir(Path) of
            true -> {error, eisdir};
            false -> file:read_file(Path)
        end
    end).

%% Write a temporary file beside the target, flush it to disk, then rename
%% it over the target: rename(2) is atomic within one directory.
write_atomic(Root, Rel, Data) ->
    with(Root, Rel, leaf, fun(Path) ->
        case filelib:is_dir(Path) of
            true -> {error, eisdir};
            false ->
                Tmp = filename:join(filename:dirname(Path),
                                    ?TMP_PREFIX ++ "tmp-" ++ random_hex()),
                case write_synced(Tmp, Data) of
                    ok ->
                        case file:rename(Tmp, Path) of
                            ok -> {ok, nil};
                            Error -> _ = file:delete(Tmp), Error
                        end;
                    Error -> _ = file:delete(Tmp), Error
                end
        end
    end).

write_synced(Path, Data) ->
    case file:open(Path, [write, exclusive, raw, binary]) of
        {ok, F} ->
            try
                case file:write(F, Data) of
                    ok -> file:datasync(F);
                    Error -> Error
                end
            after
                file:close(F)
            end;
        Error -> Error
    end.

%% Streamed writes: a temporary file in Dir, renamed onto the target on
%% commit.  A janitor process removes the temporary file if the opener exits
%% without committing or aborting.
open_temp_write(Root, Dir) ->
    case mkdir_p(Root, Dir) of
        {ok, nil} ->
            with(Root, Dir, strict, fun(DirPath) ->
                Tmp = filename:join(DirPath, ?TMP_PREFIX ++ "up-" ++ random_hex()),
                case file:open(Tmp, [write, exclusive, binary]) of
                    {ok, F} ->
                        Owner = self(),
                        Janitor = spawn(fun() -> janitor(Owner, Tmp) end),
                        {ok, #{file => F, tmp => Tmp, janitor => Janitor}};
                    Error -> Error
                end
            end);
        Error -> Error
    end.

janitor(Owner, Tmp) ->
    Mon = monitor(process, Owner),
    receive
        done -> ok;
        {'DOWN', Mon, process, _, _} -> _ = file:delete(Tmp)
    end.

temp_write(#{file := F}, Data) ->
    case file:write(F, Data) of
        ok -> {ok, nil};
        {error, E} -> {error, err(E)}
    end.

temp_commit(#{file := F, tmp := Tmp, janitor := J} = H, Root, Rel) ->
    Synced = file:datasync(F),
    _ = file:close(F),
    Result = case Synced of
        ok ->
            {Parent, _} = parent_leaf(Rel),
            case mkdir_p(Root, Parent) of
                {ok, nil} ->
                    with(Root, Rel, leaf, fun(Path) ->
                        case filelib:is_dir(Path) of
                            true -> {error, eisdir};
                            false ->
                                case file:rename(Tmp, Path) of
                                    ok -> {ok, nil};
                                    Error -> Error
                                end
                        end
                    end);
                Error -> Error
            end;
        {error, E} -> {error, err(E)}
    end,
    case Result of
        {ok, nil} -> J ! done, Result;
        _ -> temp_abort(H), Result
    end.

temp_abort(#{file := F, tmp := Tmp, janitor := J}) ->
    _ = file:close(F),
    _ = file:delete(Tmp),
    J ! done,
    nil.

%% A link is deleted itself, never what it points at.
delete(_Root, <<>>) -> {error, {invalid_path, <<"cannot delete the root">>}};
delete(Root, Rel) ->
    {Parent, Leaf} = parent_leaf(Rel),
    with(Root, Parent, strict, fun(Dir) ->
        Path = filename:join(Dir, Leaf),
        case file:read_link_info(Path) of
            {ok, #file_info{type = directory}} ->
                case file:del_dir(Path) of
                    ok -> {ok, nil};
                    {error, eexist} -> {error, enotempty};
                    Error -> Error
                end;
            {ok, _} ->
                case file:delete(Path) of
                    ok -> {ok, nil};
                    Error -> Error
                end;
            Error -> Error
        end
    end).

parent_leaf(Rel) ->
    case string:split(Rel, "/", trailing) of
        [Leaf] -> {<<>>, unicode:characters_to_list(Leaf)};
        [Parent, Leaf] -> {Parent, unicode:characters_to_list(Leaf)}
    end.

mkdir_p(Root, Rel) ->
    Segs = string:split(Rel, "/", all),
    mkdir_each(Root, [], [S || S <- Segs, S =/= <<>>]).

mkdir_each(_Root, _Done, []) -> {ok, nil};
mkdir_each(Root, Done, [Seg | Rest]) ->
    Rel = iolist_to_binary(lists:join("/", lists:reverse([Seg | Done]))),
    R = with(Root, Rel, leaf, fun(Path) ->
        case file:make_dir(Path) of
            ok -> {ok, nil};
            {error, eexist} ->
                case filelib:is_dir(Path) of
                    true -> {ok, nil};
                    false -> {error, eexist}
                end;
            Error -> Error
        end
    end),
    case R of
        {ok, nil} -> mkdir_each(Root, [Seg | Done], Rest);
        Error -> Error
    end.

test_connection(Root) ->
    with(Root, <<>>, strict, fun(Path) ->
        Probe = filename:join(Path, ?TMP_PREFIX ++ "probe-" ++ random_hex()),
        case write_synced(Probe, <<>>) of
            ok -> _ = file:delete(Probe), {ok, <<"local">>};
            Error -> Error
        end
    end).

%% ------------------------------------------------------------ helpers

random_hex() -> binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(8), lowercase)).

err(enoent) -> not_found;
err(enotdir) -> not_found;
err(eacces) -> permission_denied;
err(eperm) -> permission_denied;
err(escape) -> {invalid_path, <<"leads outside the workspace">>};
err(eloop) -> {invalid_path, <<"too many levels of symbolic links">>};
err(eexist) -> already_exists;
err({invalid_path, _} = E) -> E;
err(E) -> {io_error, unicode:characters_to_binary(io_lib:format("~tp", [E]))}.
