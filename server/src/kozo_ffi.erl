-module(kozo_ffi).
-export([plain_arguments/0, lines/1]).

%% The arguments after `-extra` (how both `gleam run` and the native release pass them).
plain_arguments() ->
    [unicode:characters_to_binary(A) || A <- init:get_plain_arguments()].

%% Split after every line feed, keeping it. Works on bytes: Erlang's (and so Gleam's)
%% string functions treat CRLF as one character and would not split there.
lines(Text) ->
    Parts = binary:split(Text, <<"\n">>, [global]),
    {Ended, [Last]} = lists:split(length(Parts) - 1, Parts),
    [<<L/binary, "\n">> || L <- Ended] ++ [Last || Last =/= <<>>].
