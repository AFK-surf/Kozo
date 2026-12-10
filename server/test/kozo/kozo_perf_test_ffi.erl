-module(kozo_perf_test_ffi).
-export([measure/1]).

%% Run Work in a fresh process: {Reductions, PeakBytes}.  Reductions count the
%% work done (a BIF by the bytes it goes through) whatever else the machine does,
%% so they do not move with a busy runner as time does.  The peak is the largest
%% heap the process had (young + old heap, heap fragments and the off-heap binaries
%% it held), from its garbage-collection trace and from its size when Work returned.
measure(Work) ->
    Self = self(),
    Pid = spawn(fun() ->
        receive go -> ok end,
        {reductions, R0} = process_info(self(), reductions),
        _ = Work(),
        {reductions, R1} = process_info(self(), reductions),
        {memory, Memory} = process_info(self(), memory),
        {binary, Bins} = process_info(self(), binary),
        Held = lists:sum([Size || {_, Size, _} <- Bins]),
        Self ! {measured, self(), R1 - R0, Memory + Held}
    end),
    1 = erlang:trace(Pid, true, [garbage_collection]),
    Pid ! go,
    collect(Pid, 0).

collect(Pid, Peak) ->
    receive
        {trace, Pid, _, Info} -> collect(Pid, max(Peak, words(Info) * erlang:system_info(wordsize)));
        {measured, Pid, Reductions, Last} -> drain(Pid, max(Peak, Last), Reductions)
    end.

%% Trace messages sent before the answer arrive before it; nothing comes after.
drain(Pid, Peak, Reductions) ->
    receive
        {trace, Pid, _, Info} -> drain(Pid, max(Peak, words(Info) * erlang:system_info(wordsize)), Reductions)
    after 0 -> {Reductions, Peak}
    end.

words(Info) ->
    lists:sum([V || {K, V} <- Info,
                    lists:member(K, [heap_size, old_heap_size, mbuf_size,
                                     bin_vheap_size, bin_old_vheap_size])]).
