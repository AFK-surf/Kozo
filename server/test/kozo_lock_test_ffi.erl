-module(kozo_lock_test_ffi).
-export([reentrant/0, exclusive_fifo/0, holder_crash_releases/0, raise_releases/0,
         waiter_crash_dropped/0, keys_independent/0]).

%% A holder asking again for the key it holds gets an error at once, and still holds it.
reentrant() ->
    K = make_ref(),
    Inner = kozo_lock:with_lock(K, fun() ->
        Taken = try kozo_lock:with_lock(K, fun() -> inner end)
                catch error:{kozo_lock_reentrant, K} -> refused end,
        {Taken, free(K)}
    end),
    Inner =:= {refused, false} andalso free(K).

%% Waiters are served one at a time, first come first served.
exclusive_fifo() ->
    K = make_ref(),
    Self = self(),
    Go = make_ref(),
    Holder = spawn(fun() -> kozo_lock:with_lock(K, fun() -> Self ! {held, self()}, receive Go -> ok end end) end),
    receive {held, Holder} -> ok end,
    Waiters = [begin
                   P = spawn(fun() -> kozo_lock:with_lock(K, fun() -> Self ! {ran, N, self()}, timer_sleep(5) end) end),
                   wait_until(fun() -> blocked(P) end),
                   P
               end || N <- lists:seq(1, 5)],
    Holder ! Go,
    Order = [receive {ran, N, _} -> N end || _ <- Waiters],
    Order =:= [1, 2, 3, 4, 5].

%% A holder that exits without returning frees the key for the next waiter.
holder_crash_releases() ->
    K = make_ref(),
    Self = self(),
    Holder = spawn(fun() -> kozo_lock:with_lock(K, fun() -> Self ! held, receive never -> ok end end) end),
    receive held -> ok end,
    W = spawn(fun() -> kozo_lock:with_lock(K, fun() -> Self ! {got, self()} end) end),
    wait_until(fun() -> blocked(W) end),
    exit(Holder, kill),
    receive {got, W} -> true after 2000 -> false end.

%% Fun raising releases the lock and the exception reaches the caller unchanged.
raise_releases() ->
    K = make_ref(),
    Caught = try kozo_lock:with_lock(K, fun() -> erlang:error(boom) end)
             catch error:boom -> boom end,
    Caught =:= boom andalso free(K).

%% A waiter that exits is dropped from the queue: the next one is served.
waiter_crash_dropped() ->
    K = make_ref(),
    Self = self(),
    Go = make_ref(),
    Holder = spawn(fun() -> kozo_lock:with_lock(K, fun() -> Self ! held, receive Go -> ok end end) end),
    receive held -> ok end,
    W1 = spawn(fun() -> kozo_lock:with_lock(K, fun() -> Self ! {got, 1} end) end),
    wait_until(fun() -> blocked(W1) end),
    W2 = spawn(fun() -> kozo_lock:with_lock(K, fun() -> Self ! {got, 2} end) end),
    wait_until(fun() -> blocked(W2) end),
    exit(W1, kill),
    wait_until(fun() -> not is_process_alive(W1) end),
    Holder ! Go,
    receive {got, 2} -> true after 2000 -> false end
        andalso receive {got, 1} -> false after 50 -> true end.

%% Different keys never wait for each other.
keys_independent() ->
    K1 = make_ref(), K2 = make_ref(),
    kozo_lock:with_lock(K1, fun() ->
        Self = self(),
        spawn(fun() -> kozo_lock:with_lock(K2, fun() -> Self ! other end) end),
        receive other -> true after 2000 -> false end
    end).

%% Whether another process takes K within a second (the caller does not hold it then).
free(K) ->
    Self = self(),
    Ref = make_ref(),
    P = spawn(fun() -> kozo_lock:with_lock(K, fun() -> Self ! Ref end) end),
    receive Ref -> true after 1000 -> exit(P, kill), false end.

%% Waiting in a receive: a process that asked for a key it did not get.
blocked(P) -> erlang:process_info(P, status) =:= {status, waiting}.

wait_until(F) ->
    case F() of
        true -> ok;
        false -> timer_sleep(1), wait_until(F)
    end.

timer_sleep(Ms) -> receive after Ms -> ok end.
