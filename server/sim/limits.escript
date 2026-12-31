#!/usr/bin/env escript
%% limits.escript ARTEFACTS OUT: compiles modules of Kozo again with other limits, so that a few hundred records make an
%% index of several levels, and a few documents a migration of several batches. The code that uses the limits is Kozo's.
%% Fails when a limit is not in its module any more.
-mode(compile).

limits() ->
    [{'kozo@sync@tree', [{61440, 8192}]},
     {'kozo@maintenance@migrate', [{128, 6}, {4194304, 65536}]}].

main([Artefacts, Out]) ->
    [begin
         {ok, File} = file:read_file(filename:join(Artefacts, atom_to_list(Module) ++ ".abstr")),
         Forms = lists:foldl(fun({Limit, Other}, Forms) ->
             case replace(Limit, Other, Forms) of
                 Forms -> error({no_such_limit, Module, Limit});
                 Changed -> Changed
             end
         end, binary_to_term(File), Changes),
         {ok, Module, Beam} = compile:forms(Forms, [deterministic, return_errors]),
         ok = file:write_file(filename:join(Out, atom_to_list(Module) ++ ".beam"), Beam)
     end || {Module, Changes} <- limits()].

replace(Limit, Other, {integer, At, Limit}) -> {integer, At, Other};
replace(Limit, Other, Form) when is_tuple(Form) -> list_to_tuple(replace(Limit, Other, tuple_to_list(Form)));
replace(Limit, Other, [Form | Forms]) -> [replace(Limit, Other, Form) | replace(Limit, Other, Forms)];
replace(_, _, Form) -> Form.
