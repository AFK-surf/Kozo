#!/usr/bin/env escript
%% limits.escript ARTEFACTS OUT: compiles modules of Kozo again with other limits, so that a few hundred records make an
%% index of several levels, and a few documents a migration of several batches. The code that uses the limits is Kozo's.
%% Gleam writes a constant's value wherever it is used, so the value is replaced everywhere in the module. Fails when the
%% module's source no longer has the constant as it is here, or when the value stands for something else there too.
-mode(compile).

limits() ->
    [{"kozo/sync/tree", [{"const page_bytes = 61_440\n", 61440, 8192}]},
     {"kozo/maintenance/migrate", [{"const batch_items = 128\n", 128, 6}, {"const batch_bytes = 4_194_304\n", 4194304, 65536}]}].

main([Artefacts, Out]) ->
    [begin
         {ok, Source} = file:read_file(filename:join("src", Name ++ ".gleam")),
         Module = lists:flatten(string:replace(Name, "/", "@", all)),
         {ok, File} = file:read_file(filename:join(Artefacts, Module ++ ".abstr")),
         Forms = lists:foldl(fun({Constant, Limit, Other}, Forms) ->
             [_] = binary:matches(Source, list_to_binary(Constant)),
             ["const", Word | _] = string:lexemes(Constant, " "),
             {match, Uses} = re:run(Source, "\\b" ++ Word ++ "\\b", [global]),
             case {count(Limit, Forms), length(Uses) - 1} of
                 {N, N} when N > 0 -> replace(Limit, Other, Forms);
                 Counts -> error({Module, Constant, {in_the_module_and_the_source, Counts}})
             end
         end, binary_to_term(File), Changes),
         {ok, _, Beam} = compile:forms(Forms, [deterministic, return_errors]),
         ok = file:write_file(filename:join(Out, Module ++ ".beam"), Beam)
     end || {Name, Changes} <- limits()].

replace(Limit, Other, {integer, At, Limit}) -> {integer, At, Other};
replace(Limit, Other, Form) when is_tuple(Form) -> list_to_tuple(replace(Limit, Other, tuple_to_list(Form)));
replace(Limit, Other, [Form | Forms]) -> [replace(Limit, Other, Form) | replace(Limit, Other, Forms)];
replace(_, _, Form) -> Form.

count(Limit, {integer, _, Limit}) -> 1;
count(Limit, Form) when is_tuple(Form) -> count(Limit, tuple_to_list(Form));
count(Limit, [Form | Forms]) -> count(Limit, Form) + count(Limit, Forms);
count(_, _) -> 0.
