%% Node-local request coalescing only. Persistent identity, progress and
%% publication are decided by Storage, so eviction and other replicas are safe.
-module(kozo_upgrade_ffi).
-export([schedule/3]).

schedule(Control, Workspace, Work) ->
    Pid = server(),
    Ref = erlang:monitor(process, Pid),
    Pid ! {schedule, {Control, Workspace}, Work, self(), Ref},
    receive
        {Ref, Result} ->
            erlang:demonitor(Ref, [flush]),
            Result;
        {'DOWN', Ref, process, Pid, _} ->
            {error, {unavailable, <<"workspace upgrade scheduler stopped">>}}
    end.

server() ->
    case whereis(?MODULE) of
        undefined ->
            Pid = spawn(fun() -> loop(#{}, #{}) end),
            try register(?MODULE, Pid) of
                true -> Pid
            catch
                error:badarg ->
                    exit(Pid, kill),
                    server()
            end;
        Pid -> Pid
    end.

loop(Jobs, Refs) ->
    receive
        {schedule, Key, Work, Caller, Ref} ->
            case maps:find(Key, Jobs) of
                {ok, {failed, Error, _}} ->
                    Caller ! {Ref, Error},
                    loop(Jobs, Refs);
                {ok, _} ->
                    Caller ! {Ref, {ok, nil}},
                    loop(Jobs, Refs);
                error ->
                    Server = self(),
                    {Pid, Mon} = spawn_monitor(fun() ->
                        Server ! {finished, Key, self(), Work()}
                    end),
                    Caller ! {Ref, {ok, nil}},
                    loop(Jobs#{Key => {running, Pid, Mon}}, Refs#{Mon => Key})
            end;
        {finished, Key, Pid, Result} ->
            case maps:find(Key, Jobs) of
                {ok, {running, Pid, Mon}} ->
                    erlang:demonitor(Mon, [flush]),
                    loop(complete(Jobs, Key, Result), maps:remove(Mon, Refs));
                _ -> loop(Jobs, Refs)
            end;
        {'DOWN', Mon, process, _, _} ->
            case maps:take(Mon, Refs) of
                {Key, Rest} ->
                    Error = {error, {unavailable, <<"workspace upgrade worker stopped">>}},
                    loop(complete(Jobs, Key, Error), Rest);
                error -> loop(Jobs, Refs)
            end;
        {expire, Key, Ref} ->
            case maps:find(Key, Jobs) of
                {ok, {failed, _, Ref}} -> loop(maps:remove(Key, Jobs), Refs);
                _ -> loop(Jobs, Refs)
            end
    end.

complete(Jobs, Key, {ok, nil}) ->
    maps:remove(Key, Jobs);
complete(Jobs, Key, {error, _} = Error) ->
    %% Let callers see the actual failure. Expiration only removes its
    %% local report. A subsequent authorized call can resume the work.
    Ref = make_ref(),
    erlang:send_after(5000, self(), {expire, Key, Ref}),
    Jobs#{Key => {failed, Error, Ref}}.
