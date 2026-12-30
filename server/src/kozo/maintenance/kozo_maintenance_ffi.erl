-module(kozo_maintenance_ffi).
-export([disjoint_local/2, require_local_directory/1, archive_directory/2]).
-include_lib("kernel/include/file.hrl").

%% Resolve existing parents before comparing, with no directory creation.
disjoint_local(A, B) ->
    case {canonical(A), canonical(B)} of
        {{ok, Source}, {ok, Target}} ->
            case contains(Source, Target) orelse contains(Target, Source) of
                true -> {error, <<"source and destination directories overlap">>};
                false -> {ok, nil}
            end;
        {{error, Why}, _} -> {error, Why};
        {_, {error, Why}} -> {error, Why}
    end.

canonical(Path) ->
    Absolute = filename:absname(Path),
    case file:read_file_info(Absolute) of
        {ok, #file_info{type = directory}} ->
            case kozo_localfs_ffi:open_root(Absolute) of
                {ok, Real} -> {ok, Real};
                {error, _} -> path_error(<<"cannot resolve directory">>, Path)
            end;
        {error, enoent} ->
            case {file:read_link_info(Absolute), filename:basename(Absolute)} of
                {{error, enoent}, Leaf} when Leaf =/= <<".">>, Leaf =/= <<"..">> ->
                    case canonical(filename:dirname(Absolute)) of
                        {ok, Parent} -> {ok, filename:join(Parent, Leaf)};
                        Error -> Error
                    end;
                _ -> path_error(<<"cannot resolve directory">>, Path)
            end;
        _ -> path_error(<<"cannot read directory">>, Path)
    end.

contains(Parent, Child) ->
    lists:prefix(filename:split(Parent), filename:split(Child))
    orelse case identity(Parent) of
        {ok, Id} -> ancestor_has_identity(Child, Id);
        error -> false
    end.

identity(Path) ->
    case file:read_file_info(Path) of
        {ok, #file_info{type = directory, major_device = Device, inode = Inode}} ->
            {ok, {Device, Inode}};
        _ -> error
    end.

ancestor_has_identity(Path, Id) ->
    case identity(Path) of
        {ok, Id} -> true;
        _ ->
            case filename:dirname(Path) of
                Path -> false;
                Parent -> ancestor_has_identity(Parent, Id)
            end
    end.

require_local_directory(Path) ->
    case identity(Path) of
        {ok, _} -> {ok, nil};
        error -> path_error(<<"directory does not exist or cannot be read">>, Path)
    end.

%% Archives contain the instance's control records, including credentials.
%% Create the archive directory privately before writing any bytes there.
archive_directory(Path, Create) ->
    case file:read_file_info(Path) of
        {ok, #file_info{type = directory, mode = Mode}} when (Mode band 8#077) =:= 0 ->
            {ok, nil};
        {ok, #file_info{type = directory}} ->
            path_error(<<"archive directory must be private (chmod 700)">>, Path);
        {error, enoent} when Create ->
            case filelib:ensure_path(filename:dirname(Path)) of
                ok ->
                    case file:make_dir(Path) of
                        ok ->
                            case file:change_mode(Path, 8#700) of
                                ok -> {ok, nil};
                                {error, _} -> path_error(<<"cannot make archive directory private">>, Path)
                            end;
                        {error, _} -> path_error(<<"cannot create archive directory">>, Path)
                    end;
                {error, _} -> path_error(<<"cannot create parent directory">>, Path)
            end;
        _ -> path_error(<<"cannot read archive directory">>, Path)
    end.

path_error(Message, Path) ->
    {error, <<Message/binary, ": ", Path/binary>>}.
