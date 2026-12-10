%% Kozo's own `logger` for the Workers build, which has no `kernel` (scripts/build-workers.sh
%% gives beamc this module, and error_logger.erl, instead). stdlib calls it: proc_lib's crash
%% reports, supervisor and gen_server error reports. Without it those calls are `undef`, which
%% replaces a crashed process's exit reason with the `undef` of the report. Here every report
%% of an error becomes one line on the host's log (erlang:display/1, so it needs no I/O
%% server) and the exit reason stays the process's own. This is part of the Workers build for
%% good: beamc treats a module that is not an input as `undef`, and linking the real logger
%% would take 18 kernel modules. Never part of the native build, which has the real one.
-module(logger).
-export([allow/2, macro_log/3, macro_log/4, macro_log/5,
         log/2, log/3, log/4,
         emergency/1, emergency/2, emergency/3, alert/1, alert/2, alert/3,
         critical/1, critical/2, critical/3, error/1, error/2, error/3,
         warning/1, warning/2, warning/3, notice/1, notice/2, notice/3,
         info/1, info/2, info/3, debug/1, debug/2, debug/3]).

%% Errors and worse reach the host; the rest is dropped before anything is built.
allow(Level, _Module) -> severe(Level).

macro_log(Location, Level, What) -> out(Level, What, [], Location).
macro_log(Location, Level, What, Meta) -> out(Level, What, Meta, Location).
macro_log(Location, Level, Format, Args, _Meta) -> out(Level, {Format, Args}, [], Location).

log(Level, What) -> out(Level, What, [], #{}).
log(Level, What, Meta) -> out(Level, What, Meta, #{}).
log(Level, Format, Args, _Meta) -> out(Level, {Format, Args}, [], #{}).

emergency(W) -> log(emergency, W). emergency(W, M) -> log(emergency, W, M). emergency(F, A, M) -> log(emergency, F, A, M).
alert(W) -> log(alert, W). alert(W, M) -> log(alert, W, M). alert(F, A, M) -> log(alert, F, A, M).
critical(W) -> log(critical, W). critical(W, M) -> log(critical, W, M). critical(F, A, M) -> log(critical, F, A, M).
error(W) -> log(error, W). error(W, M) -> log(error, W, M). error(F, A, M) -> log(error, F, A, M).
warning(W) -> log(warning, W). warning(W, M) -> log(warning, W, M). warning(F, A, M) -> log(warning, F, A, M).
notice(W) -> log(notice, W). notice(W, M) -> log(notice, W, M). notice(F, A, M) -> log(notice, F, A, M).
info(W) -> log(info, W). info(W, M) -> log(info, W, M). info(F, A, M) -> log(info, F, A, M).
debug(W) -> log(debug, W). debug(W, M) -> log(debug, W, M). debug(F, A, M) -> log(debug, F, A, M).

severe(Level) -> lists:member(Level, [emergency, alert, critical, error]).

out(Level, What, _Meta, Location) ->
    case severe(Level) of
        true -> erlang:display({kozo_log, Level, Location, report(What)});
        false -> ok
    end,
    ok.

%% A report as what says who failed and why, never the process's state, last message,
%% mailbox or dictionary (they can hold anything: entities, tokens). A proc_lib crash report
%% keeps its pid, name, initial call and error_info ({Class, Reason, Stack}); a gen_server or
%% supervisor report its label, name and reason; a format string its format alone.
report(#{label := {proc_lib, crash}, report := [Info | _]}) when is_list(Info) ->
    #{crash => [{K, V} || {K, V} <- Info, lists:member(K, [pid, registered_name, error_info, initial_call])]};
report(#{label := _} = Report) ->
    maps:with([label, name, reason, errorContext, supervisor, child_id], Report);
report({Format, _Args}) when is_list(Format); is_binary(Format) ->
    {format, Format};
report(Other) when is_map(Other) ->
    maps:with([label, name, reason], Other);
report(_) ->
    unformatted.
