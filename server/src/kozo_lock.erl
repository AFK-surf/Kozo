%% Node-local mutual exclusion: `with_lock(Key, Fun)` runs Fun while holding Key.
%%
%% It replaces `global:trans({Key, self()}, Fun, [node()], infinity)`, which needs the
%% kernel application's global name server (absent from the Workers build), with the
%% same meaning:
%%   - one holder per key at a time; others wait, without a timeout, served first come,
%%     first served;
%%   - a holder that asks for the key it holds is an error (`kozo_lock_reentrant`), never a
%%     wait: no caller takes the same key twice (each `kozo_doc_ffi:exclusive/2` and
%%     `kozo_control_ffi:with_lock/2` section runs no other section of the same key);
%%   - the lock is released when Fun returns or raises, and when the holder exits.
%% The lock server is one registered process, started on first use and never linked to a
%% caller, so a crashing caller never takes it down.
-module(kozo_lock).
-export([with_lock/2]).

-define(SERVER, kozo_lock).

with_lock(Key, Fun) ->
    Server = server(),
    Ref = erlang:monitor(process, Server),
    Server ! {acquire, Key, self(), Ref},
    receive
        {?SERVER, Ref, granted} -> ok;
        {?SERVER, Ref, reentrant} ->
            erlang:demonitor(Ref, [flush]),
            erlang:error({kozo_lock_reentrant, Key});
        {'DOWN', Ref, process, Server, Reason} -> erlang:error({kozo_lock_down, Reason})
    end,
    try
        Fun()
    after
        Server ! {release, Key, self()},
        erlang:demonitor(Ref, [flush])
    end.

server() ->
    case whereis(?SERVER) of
        undefined ->
            Pid = spawn(fun() -> loop(#{}, #{}) end),
            try register(?SERVER, Pid) of
                true -> Pid
            catch
                error:badarg ->
                    %% Another caller registered one first: use it.
                    exit(Pid, kill),
                    server()
            end;
        Pid ->
            Pid
    end.

%% Locks: Key => {{Holder, Mon}, Waiting queue of {Pid, Ref, Mon}}.
%% Mons: Mon => Key, one monitor per acquire (holding or waiting), dropped at release.
loop(Locks, Mons) ->
    receive
        {acquire, Key, Pid, Ref} ->
            case maps:find(Key, Locks) of
                {ok, {{Pid, _}, _}} ->
                    Pid ! {?SERVER, Ref, reentrant},
                    loop(Locks, Mons);
                error ->
                    Mon = erlang:monitor(process, Pid),
                    grant(Pid, Ref),
                    loop(Locks#{Key => {{Pid, Mon}, queue:new()}}, Mons#{Mon => Key});
                {ok, {Holder, Waiting}} ->
                    Mon = erlang:monitor(process, Pid),
                    loop(Locks#{Key => {Holder, queue:in({Pid, Ref, Mon}, Waiting)}}, Mons#{Mon => Key})
            end;
        {release, Key, Pid} ->
            case maps:find(Key, Locks) of
                {ok, {{Pid, Mon}, Waiting}} ->
                    erlang:demonitor(Mon, [flush]),
                    loop(next(Key, Waiting, Locks), maps:remove(Mon, Mons));
                _ ->
                    loop(Locks, Mons)
            end;
        {'DOWN', Mon, process, _, _} ->
            case maps:take(Mon, Mons) of
                {Key, Mons1} -> loop(drop(Key, Mon, Locks), Mons1);
                error -> loop(Locks, Mons)
            end
    end.

grant(Pid, Ref) -> Pid ! {?SERVER, Ref, granted}.

%% Hand Key to the next waiter, or free it.
next(Key, Waiting, Locks) ->
    case queue:out(Waiting) of
        {{value, {Pid, Ref, Mon}}, Rest} ->
            grant(Pid, Ref),
            Locks#{Key => {{Pid, Mon}, Rest}};
        {empty, _} ->
            maps:remove(Key, Locks)
    end.

%% The process of monitor Mon exited: its hold of Key is released, or it waits no more.
drop(Key, Mon, Locks) ->
    case maps:get(Key, Locks) of
        {{_, Mon}, Waiting} -> next(Key, Waiting, Locks);
        {Holder, Waiting} -> Locks#{Key => {Holder, queue:filter(fun({_, _, M}) -> M =/= Mon end, Waiting)}}
    end.
