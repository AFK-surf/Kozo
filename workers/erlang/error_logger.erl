%% Kozo's own `error_logger` for the Workers build, which has no `kernel`: only what stdlib
%% calls on its way to `logger` (workers/erlang/logger.erl). proc_lib builds a crash report
%% with limit_term/1 and get_format_depth/0, and zip warns with format/2. Never part of the
%% native build, which has the real one.
-module(error_logger).
-export([limit_term/1, get_format_depth/0, format/2]).

limit_term(Term) -> Term.

get_format_depth() -> unlimited.

%% The format alone: its arguments may hold anything.
format(Format, _Args) ->
    erlang:display({kozo_log, warning, Format}),
    ok.
