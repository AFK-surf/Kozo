%% LocalFs primitives (DESIGN.md D9): every path is resolved component by
%% component inside the workspace root. Ordinary paths may follow links
%% within that root. Private .kozo paths cannot use a directory alias.
%% Callers pass paths already checked by
%% kozo/storage/path (relative, no `..`, no NUL).
-module(kozo_localfs_ffi).
-export([open_temp_write/2, temp_write/2, temp_commit/3, temp_abort/1,
         open_root/1, list/2, stat/2, read_range/4, read_all/2,
         write_atomic/3, delete/2, mkdir_p/2, test_connection/1, is_internal/1,
         read_head/2, publish/4, with_maintenance/3, with_snapshot/2,
         link_immutable/3]).

-include_lib("kernel/include/file.hrl").

-define(MAX_LINKS, 40).
-define(TMP_PREFIX, ".kozo-").
-define(PENDING, ".kozo-publish-pending").
-define(NEXT, ".kozo-publish-next").
-define(MAINTENANCE, <<".kozo-maintenance">>).

%% Create the root if needed and return its real path.
open_root(Root0) ->
    Root = unicode:characters_to_list(Root0),
    Absolute = filename:absname(Root),
    Result = case ensure_root(Absolute) of
        ok -> real_path(Absolute);
        Error -> Error
    end,
    case Result of
        {error, E} -> {error, err(E)};
        Ok -> Ok
    end.

real_path(Absolute) ->
    case resolved("/", split(unicode:characters_to_list(Absolute)), strict, root) of
        {ok, Path} -> {ok, unicode:characters_to_binary(Path)};
        Error -> Error
    end.

ensure_root(Root) ->
    case file:read_file_info(Root) of
        {ok, #file_info{type = directory}} -> ok;
        {ok, _} -> {error, enotdir};
        {error, enoent} ->
            Parent = filename:dirname(Root),
            case ensure_root(Parent) of
                ok -> make_synced_dir(Root);
                Error -> Error
            end;
        Error -> Error
    end.

%% ------------------------------------------------------------ resolution

split(Path) -> [S || S <- string:split(Path, "/", all), S =/= ""].

join(Root, []) -> Root;
join("/", Segs) -> "/" ++ lists:join("/", Segs);
join(Root, Segs) -> Root ++ "/" ++ lists:join("/", Segs).

%% Mode determines whether the leaf may be missing and whether a leaf
%% symlink is kept as an entry (delete and conditional publication).
walk(_Root, [], Cur, _Links, _Mode, _Scope) -> {ok, lists:reverse(Cur)};
walk(_Root, _Q, _Cur, Links, _Mode, _Scope) when Links > ?MAX_LINKS -> {error, eloop};
walk(Root, [".." | Rest], Cur, Links, Mode, Scope) ->
    case Cur of
        [] -> {error, escape};
        [_ | Up] -> walk(Root, Rest, Up, Links, Mode, Scope)
    end;
walk(Root, ["." | Rest], Cur, Links, Mode, Scope) ->
    walk(Root, Rest, Cur, Links, Mode, Scope);
walk(Root, [Seg | Rest], Cur, Links, Mode, Scope) ->
    Path = join(Root, lists:reverse([Seg | Cur])),
    case file:read_link_info(Path) of
        {ok, #file_info{type = symlink}} when Scope =:= private ->
            {error, private_alias};
        {ok, #file_info{type = symlink}} when Rest =:= [], Mode =:= entry ->
            {ok, lists:reverse([Seg | Cur])};
        {ok, #file_info{type = symlink}} ->
            case link_target(Root, Path, Cur) of
                {ok, Segs, From} ->
                    case Scope =:= ordinary andalso private_segments(Segs) of
                        true -> {error, private_alias};
                        false -> walk(Root, Segs ++ Rest, From, Links + 1, Mode, Scope)
                    end;
                Error -> Error
            end;
        {ok, #file_info{type = directory}} -> walk(Root, Rest, [Seg | Cur], Links, Mode, Scope);
        {ok, _} when Rest =:= [] -> {ok, lists:reverse([Seg | Cur])};
        {ok, _} -> {error, enotdir};
        {error, enoent} when Rest =:= [], Mode =/= strict ->
            {ok, lists:reverse([Seg | Cur])};
        {error, E} -> {error, E}
    end.

link_target(Root, Path, Cur) ->
    case file:read_link(Path) of
        {ok, "/" ++ _ = Target} ->
            case under(Root, Target) of
                {ok, Inside} -> {ok, Inside, []};
                error -> {error, escape}
            end;
        {ok, Target} -> {ok, split(Target), Cur};
        Error -> Error
    end.

private_segments(Segments) ->
    lists:any(fun(S) -> string:equal(S, ".kozo", true) end, Segments).

scope(Rel) ->
    case private_segments(binary:split(Rel, <<"/">>, [global])) of
        true -> private;
        false -> ordinary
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

resolve(Root, Rel, Mode) ->
    resolve(Root, Rel, Mode, scope(Rel)).

resolve(Root0, Rel, Mode, Scope) ->
    Root = unicode:characters_to_list(Root0),
    Segs = split(unicode:characters_to_list(Rel)),
    case Segs of
        [Parent | Rest] ->
            case string:equal(Parent, "workspaces", true) of
                true -> workspace_path(Root, Parent, Rest, Mode, Scope);
                false -> resolved(Root, Segs, Mode, Scope)
            end;
        [] -> {ok, Root}
    end.

%% A workspace namespace must itself use real directories. Resolve links
%% below it against that workspace, even when the adapter was opened at the
%% instance root and received the path through port.scoped.
workspace_path(Root, Workspaces, [], Mode, _Scope) ->
    resolved(Root, [Workspaces], Mode, private);
workspace_path(Root, Workspaces, [Id], Mode, _Scope) ->
    resolved(Root, [Workspaces, Id], Mode, private);
workspace_path(Root, Workspaces, [Id | Segs], Mode, Scope) ->
    case resolved(Root, [Workspaces, Id], strict, private) of
        {ok, Workspace} -> resolved(unicode:characters_to_list(Workspace), Segs, Mode, Scope);
        Error -> Error
    end.

resolved(Root, Segs, Mode, Scope) ->
    case walk(Root, Segs, [], 0, Mode, Scope) of
        {ok, Found} -> {ok, join(Root, Found)};
        {error, _} = Error -> Error
    end.

with(Root, Rel, Mode, Fun) ->
    with(Root, Rel, Mode, scope(Rel), Fun).

with(Root, Rel, Mode, Scope, Fun) ->
    case resolve(Root, Rel, Mode, Scope) of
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
            {ok, Names} -> list_entries(Root, Dir, Rel, Names, []);
            Error -> Error
        end
    end).

list_entries(_, _, _, [], Acc) -> {ok, lists:sort(Acc)};
list_entries(Root, Dir, Rel, [Name | Rest], Acc) ->
    Bin = unicode:characters_to_binary(Name),
    Child = case Rel of <<>> -> Bin; _ -> <<Rel/binary, "/", Bin/binary>> end,
    Result = case is_internal(Bin) of
        true -> hidden;
        false -> list_entry(Root, Dir, Name, Rel, Child)
    end,
    case Result of
        hidden -> list_entries(Root, Dir, Rel, Rest, Acc);
        {ok, Info} -> list_entries(Root, Dir, Rel, Rest, [entry(Child, Info) | Acc]);
        {error, Reason} when Reason =:= eloop; Reason =:= private_alias -> {error, Reason};
        {error, Reason} -> {error, {list_entry, Child, Reason}}
    end.

list_entry(Root, Dir, Name, Rel, Child) ->
    case file:read_link_info(filename:join(Dir, Name), [{time, posix}]) of
        {ok, #file_info{type = symlink}} ->
            case resolve(Root, Child, strict) of
                {error, escape} -> hidden;
                {ok, Target} ->
                    case file:read_file_info(Target, [{time, posix}]) of
                        {ok, #file_info{type = directory} = Info} ->
                            case check_ancestor(Root, Rel, Target) of
                                ok -> {ok, Info};
                                Error -> Error
                            end;
                        Result -> Result
                    end;
                Error -> Error
            end;
        Result -> Result
    end.

check_ancestor(Root, Rel, Target) ->
    case resolve(Root, Rel, strict) of
        {ok, Target} -> {error, eloop};
        {ok, _} when Rel =:= <<>> -> ok;
        {ok, _} ->
            {Parent, _} = parent_leaf(Rel),
            check_ancestor(Root, Parent, Target);
        Error -> Error
    end.

entry(Path, #file_info{type = directory, mtime = T}) -> {entry, Path, true, 0, T * 1000};
entry(Path, #file_info{size = Size, mtime = T}) -> {entry, Path, false, Size, T * 1000}.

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
                        case rename_synced(Tmp, Path) of
                            {ok, nil} = Ok -> Ok;
                            Error -> _ = file:delete(Tmp), Error
                        end;
                    Error -> _ = file:delete(Tmp), Error
                end
        end
    end).

write_synced(Path, Data) ->
    case open_private_file(Path, [write, exclusive, raw, binary]) of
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

%% Set permissions before writing any data, independent of the process umask.
open_private_file(Path, Modes) ->
    case file:open(Path, Modes) of
        {ok, F} ->
            case file:change_mode(Path, 8#600) of
                ok -> {ok, F};
                Error ->
                    _ = file:close(F),
                    _ = file:delete(Path),
                    Error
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
                case open_private_file(Tmp, [write, exclusive, binary]) of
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
                                rename_synced(Tmp, Path)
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
    with(Root, Rel, entry, fun(Path) ->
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
    mkdir_each(Root, [], [S || S <- Segs, S =/= <<>>], scope(Rel)).

mkdir_each(_Root, _Done, [], _Scope) -> {ok, nil};
mkdir_each(Root, Done, [Seg | Rest], Scope) ->
    Rel = iolist_to_binary(lists:join("/", lists:reverse([Seg | Done]))),
    R = with(Root, Rel, leaf, Scope, fun(Path) ->
        case make_synced_dir(Path) of
            ok -> {ok, nil};
            Error -> Error
        end
    end),
    case R of
        {ok, nil} -> mkdir_each(Root, [Seg | Done], Rest, Scope);
        Error -> Error
    end.

make_synced_dir(Path) ->
    case file:make_dir(Path) of
        ok ->
            case file:change_mode(Path, 8#700) of
                ok ->
                    case sync_dir(Path) of
                        ok -> sync_dir(filename:dirname(Path));
                        Error -> Error
                    end;
                Error -> Error
            end;
        {error, eexist} ->
            case filelib:is_dir(Path) of
                %% The concurrent mkdir_p that created this directory may
                %% not have finished syncing its parent yet.
                true -> sync_dir(filename:dirname(Path));
                false -> {error, eexist}
            end;
        Error -> Error
    end.

rename_synced(From, To) ->
    case file:rename(From, To) of
        ok ->
            case sync_dir(filename:dirname(To)) of
                ok -> {ok, nil};
                Error -> Error
            end;
        Error -> Error
    end.

sync_dir(Dir) ->
    with_dir(Dir, fun file:sync/1).

with_dir(Dir, Fun) ->
    case file:open(Dir, [read, raw, binary, directory]) of
        {ok, Fd} ->
            try Fun(Fd) after file:close(Fd) end;
        Error -> Error
    end.

%% --------------------------------------------------------- online backup

with_maintenance(Root, Exclusive, Run) ->
    Result = case real_path(filename:absname(Root)) of
        {ok, Real} -> maintenance_dir(Real);
        Error -> Error
    end,
    case Result of
        {ok, Dir} ->
            Mode = case Exclusive of true -> exclusive; false -> shared end,
            case try_lock(Dir, Mode) of
                {ok, Lock} -> run_locked(Lock, Run);
                busy -> {error, <<"another Kozo maintenance command is running">>};
                {error, E} -> snapshot_error(<<"cannot lock maintenance directory">>, Dir, E)
            end;
        {error, E} -> snapshot_error(<<"cannot prepare maintenance lock">>, Root, E)
    end.

maintenance_dir(Root) ->
    %% The inode stays in place across commands. In particular, removing it
    %% on unlock would let the next command lock a different directory.
    Dir = filename:join(Root, ?MAINTENANCE),
    case file:make_dir(Dir) of
        ok -> {ok, Dir};
        {error, eexist} -> {ok, Dir};
        Error -> Error
    end.

with_snapshot(Path, Run) ->
    Absolute = filename:absname(Path),
    Leaf = filename:basename(Absolute),
    case real_path(filename:dirname(Absolute)) of
        {ok, Parent} ->
            case file:read_link_info(Parent) of
                {ok, #file_info{type = directory, mode = Mode}}
                  when (Mode band 8#077) =:= 0 ->
                    stage_snapshot(Parent, filename:join(Parent, Leaf), Run);
                {ok, _} ->
                    {error, <<"snapshot parent must be a private directory: ", Parent/binary>>};
                {error, E} -> snapshot_error(<<"cannot inspect snapshot parent">>, Parent, E)
            end;
        {error, E} -> snapshot_error(<<"cannot resolve snapshot parent">>, Path, E)
    end.

stage_snapshot(Parent, Target, Run) ->
    case absent(Target) of
        ok ->
            Staging = filename:join(Parent, <<".kozo-snapshot-", (list_to_binary(random_hex()))/binary>>),
            case file:make_dir(Staging) of
                ok ->
                    %% The empty directory is inside a private parent. Set the
                    %% exact mode before the callback writes archive contents.
                    case file:change_mode(Staging, 8#700) of
                        ok -> build_snapshot(Parent, Target, Staging, Run);
                        {error, E} ->
                            cleanup_snapshot(Staging, snapshot_error(<<"cannot set staging mode">>, Staging, E))
                    end;
                {error, E} -> snapshot_error(<<"cannot create snapshot staging directory">>, Staging, E)
            end;
        {error, E} -> snapshot_error(<<"cannot use snapshot destination">>, Target, E)
    end.

build_snapshot(Parent, Target, Staging, Run) ->
    Built = try Run(Staging)
            catch _:_ -> {error, <<"snapshot construction raised an exception">>}
            end,
    case Built of
        {ok, _} ->
            %% The private parent is the coordination point for Kozo commands
            %% publishing in it. Keep construction and validation outside the lock.
            case locked(Parent, exclusive, fun() ->
                case absent(Target) of
                    ok -> file:rename(Staging, Target);
                    Error -> Error
                end
            end) of
                ok ->
                    case sync_dir(Parent) of
                        ok -> Built;
                        {error, E} ->
                            snapshot_error(<<"snapshot was renamed but parent sync failed">>, Target, E)
                    end;
                {error, E} ->
                    cleanup_snapshot(Staging, snapshot_error(<<"cannot publish snapshot">>, Target, E))
            end;
        {error, _} -> cleanup_snapshot(Staging, Built)
    end.

absent(Path) ->
    case file:read_link_info(Path) of
        {error, enoent} -> ok;
        {ok, _} -> {error, eexist};
        Error -> Error
    end.

cleanup_snapshot(Staging, {error, Why} = Error) ->
    case file:del_dir_r(Staging) of
        ok -> Error;
        {error, E} ->
            {error, <<Why/binary, "; cannot clean staging directory ", Staging/binary,
                      ": ", (error_text(E))/binary>>}
    end.

link_immutable(Source, Target, Rel) ->
    %% Even where LocalFs normally follows in-workspace symlinks, an
    %% immutable object and its archive path must use real directory entries.
    Result = case {resolve(filename:absname(Source), Rel, strict, private),
                   resolve(filename:absname(Target), Rel, leaf, private)} of
        {{ok, From}, {ok, To}} -> link_regular(From, To);
        {{error, _} = Error, _} -> Error;
        {_, {error, _} = Error} -> Error
    end,
    case Result of
        {error, E} -> snapshot_error(<<"cannot archive immutable object">>, Rel, E);
        Ok -> Ok
    end.

link_regular(From, To) ->
    case file:read_link_info(From) of
        {ok, #file_info{type = regular}} ->
            case file:make_link(From, To) of
                ok ->
                    case sync_dir(filename:dirname(To)) of
                        ok -> {ok, true};
                        Error -> Error
                    end;
                {error, E} when E =:= exdev; E =:= enotsup; E =:= enosys; E =:= emlink;
                                E =:= eperm ->
                    {ok, false};
                Error -> Error
            end;
        {ok, _} -> {error, not_regular};
        Error -> Error
    end.

snapshot_error(Message, Path, Reason) ->
    {error, <<Message/binary, " ", Path/binary, ": ", (error_text(Reason))/binary>>}.

%% The directory inode is the lock. Head records live in stable directories:
%% neither the directory nor its entries are replaced by out-of-band writers.
%% Close the resource explicitly; its destructor also releases it on exit.
read_head(Root, Rel) ->
    with_head(Root, Rel, fun(Dir, Path) ->
        case locked(Dir, shared, fun() ->
            case pending(Dir) of
                false -> read_record(Path);
                true -> recover;
                Error -> Error
            end
        end) of
            recover ->
                %% Close the shared descriptor before seeking an exclusive
                %% lock. Another reader or writer may have recovered already.
                locked(Dir, exclusive, fun() ->
                    case recover(Dir) of
                        ok -> read_record(Path);
                        Error -> Error
                    end
                end);
            Result -> Result
        end
    end).

publish(Root, Rel, Expected, Data) ->
    with_head(Root, Rel, fun(Dir, Path) ->
        locked(Dir, exclusive, fun() ->
            case recover(Dir) of
                ok ->
                    case matches(Expected, read_record(Path), version(Data)) of
                        ok -> materialize(Dir, Path, Data);
                        Error -> Error
                    end;
                Error -> Error
            end
        end)
    end).

with_head(Root, Rel, Fun) ->
    with(Root, Rel, entry, fun(Path) -> Fun(filename:dirname(Path), Path) end).

locked(Dir, Mode, Fun) ->
    case acquire(Dir, Mode) of
        {ok, Lock} -> run_locked(Lock, Fun);
        Error -> Error
    end.

run_locked(Lock, Fun) ->
    try Fun() after kozo_localfs_nif:unlock(Lock) end.

acquire(Dir, Mode) ->
    case try_lock(Dir, Mode) of
        busy ->
            %% A waiter must not exhaust dirty schedulers while a lock
            %% holder needs one to flush its writes.
            receive after 2 -> acquire(Dir, Mode) end;
        Result -> Result
    end.

try_lock(Dir, Mode) ->
    try kozo_localfs_nif:try_lock(unicode:characters_to_binary(Dir), Mode)
    catch
        error:undef -> {error, unsupported_publication}
    end.

version(Data) ->
    {version, binary:encode_hex(crypto:hash(sha256, Data), lowercase)}.

read_record(Path) ->
    case file:read_link_info(Path) of
        {ok, #file_info{type = regular}} ->
            case file:read_file(Path) of
                {ok, Bytes} -> {ok, {versioned, Bytes, version(Bytes)}};
                Error -> Error
            end;
        {ok, _} -> {error, {invalid_path, <<"publication record must be a regular file">>}};
        Error -> Error
    end.

matches(absent, {error, enoent}, _) -> ok;
matches({matching, V}, {ok, {versioned, _, V}}, Next) when V =/= Next -> ok;
matches(_, {ok, _}, _) -> {error, precondition_failed};
matches(_, {error, enoent}, _) -> {error, precondition_failed};
matches(_, {error, _} = Error, _) -> Error.

pending(Dir) ->
    case file:read_link_info(filename:join(Dir, ?PENDING)) of
        {error, enoent} -> false;
        {ok, #file_info{type = regular}} -> true;
        {ok, _} -> {error, {invalid_path, <<"invalid publication marker">>}};
        Error -> Error
    end.

recover(Dir) ->
    case pending(Dir) of
        true ->
            %% With either the old or the new directory entry on disk,
            %% synchronizing it now makes the observed head authoritative.
            case sync_dir(Dir) of
                ok ->
                    case remove(filename:join(Dir, ?NEXT)) of
                        ok -> remove(filename:join(Dir, ?PENDING));
                        Error -> Error
                    end;
                Error -> Error
            end;
        false -> ok;
        Error -> Error
    end.

materialize(Dir, Path, Data) ->
    Next = filename:join(Dir, ?NEXT),
    case remove(Next) of
        ok ->
            case write_synced(Next, Data) of
                ok -> mark_and_rename(Dir, Path, Next);
                Error -> Error
            end;
        Error -> Error
    end.

mark_and_rename(Dir, Path, Next) ->
    Marker = filename:join(Dir, ?PENDING),
    case write_synced(Marker, <<>>) of
        ok ->
            case sync_dir(Dir) of
                ok -> finish_rename(Dir, Path, Next, Marker);
                Error -> Error
            end;
        Error -> Error
    end.

finish_rename(Dir, Path, Next, Marker) ->
    Result = case file:rename(Next, Path) of
        ok ->
            case sync_dir(Dir) of
                ok -> remove(Marker);
                Error -> Error
            end;
        Error -> Error
    end,
    case Result of
        ok -> {ok, nil};
        {error, Reason} -> {error, {outcome_unknown, error_text(Reason)}}
    end.

remove(Path) ->
    case file:delete(Path) of
        {error, enoent} -> ok;
        Result -> Result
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
err(private_alias) -> {invalid_path, <<"symbolic link in private storage path">>};
err(eloop) -> {invalid_path, <<"too many levels of symbolic links">>};
err(eexist) -> already_exists;
err({invalid_path, _} = E) -> E;
err(precondition_failed) -> precondition_failed;
err(unsupported_publication) -> unsupported_publication;
err({outcome_unknown, _} = E) -> E;
err(E) -> {io_error, error_text(E)}.

error_text(E) -> unicode:characters_to_binary(io_lib:format("~tp", [E])).
