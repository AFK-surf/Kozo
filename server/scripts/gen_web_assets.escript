#!/usr/bin/env escript
%% Compile the web build (scripts/build-web.sh OUT_DIR) into the module `kozo_web_assets`,
%% which the server links in and serves from memory:
%%
%%   gen_web_assets.escript WEB_DIR OUT_DIR    # -> OUT_DIR/kozo_web_assets.beam
%%
%%   kozo_web_assets:lookup(<<"/fonts/kozo-fonts.css">>)
%%     -> {ok, ContentType, ETag, CacheControl, Bytes} | not_found
%%
%% Every file under WEB_DIR is served at its path. The table is one literal map built as
%% Core Erlang, so the bytes go into the module as binaries, never as source text.
%% server/src/kozo_web_assets.erl is the stand-in `gleam test` and `gleam run` use.
-mode(compile).

main([WebDir, OutDir]) ->
    Files = lists:sort(filelib:wildcard("**", WebDir)),
    Assets = [asset(WebDir, F) || F <- Files, filelib:is_regular(filename:join(WebDir, F))],
    lists:member(<<"/index.html">>, [P || {P, _} <- Assets])
        orelse fail("~ts has no index.html", [WebDir]),
    Table = maps:from_list(Assets),
    Module = cerl:c_module(
        cerl:c_atom(kozo_web_assets),
        [cerl:c_var({lookup, 1}), cerl:c_var({paths, 0}),
         cerl:c_var({module_info, 0}), cerl:c_var({module_info, 1})],
        [],
        [{cerl:c_var({lookup, 1}),
          fun1(fun(Path) ->
                   cerl:c_call(cerl:c_atom(maps), cerl:c_atom(get),
                               [Path, cerl:abstract(Table), cerl:c_atom(not_found)])
               end)},
         {cerl:c_var({paths, 0}),
          cerl:c_fun([], cerl:abstract(lists:sort(maps:keys(Table))))},
         {cerl:c_var({module_info, 0}),
          cerl:c_fun([], cerl:c_call(cerl:c_atom(erlang), cerl:c_atom(get_module_info),
                                     [cerl:c_atom(kozo_web_assets)]))},
         {cerl:c_var({module_info, 1}),
          fun1(fun(Key) ->
                   cerl:c_call(cerl:c_atom(erlang), cerl:c_atom(get_module_info),
                               [cerl:c_atom(kozo_web_assets), Key])
               end)}]),
    {ok, kozo_web_assets, Beam} = compile:forms(Module, [from_core, binary, report]),
    ok = filelib:ensure_dir(filename:join(OutDir, "x")),
    ok = file:write_file(filename:join(OutDir, "kozo_web_assets.beam"), Beam),
    Bytes = lists:sum([byte_size(element(5, V)) || V <- maps:values(Table)]),
    io:format("web assets: ~b files, ~.1f MB~n", [map_size(Table), Bytes / 1048576]).

fun1(Body) ->
    Arg = cerl:c_var(arg),
    cerl:c_fun([Arg], Body(Arg)).

asset(WebDir, File) ->
    {ok, Bytes} = file:read_file(filename:join(WebDir, File)),
    Path = unicode:characters_to_binary([$/ | File]),
    Hash = binary:encode_hex(crypto:hash(sha256, Bytes), lowercase),
    ETag = <<$", (binary:part(Hash, 0, 32))/binary, $">>,
    {Path, {ok, content_type(filename:extension(File)), ETag, cache_control(File), Bytes}}.

%% Fonts are never changed in place (a new set is a new build of new files), so a
%% browser keeps them; everything else is revalidated with its ETag.
cache_control("fonts/" ++ _) -> <<"public, max-age=31536000, immutable">>;
cache_control(_) -> <<"no-cache">>.

content_type(".html") -> <<"text/html; charset=utf-8">>;
content_type(".js") -> <<"text/javascript; charset=utf-8">>;
content_type(".mjs") -> <<"text/javascript; charset=utf-8">>;
content_type(".css") -> <<"text/css; charset=utf-8">>;
content_type(".wasm") -> <<"application/wasm">>;
content_type(".woff2") -> <<"font/woff2">>;
content_type(".json") -> <<"application/json">>;
content_type(".svg") -> <<"image/svg+xml">>;
content_type(".png") -> <<"image/png">>;
content_type(".md") -> <<"text/markdown; charset=utf-8">>;
content_type(".txt") -> <<"text/plain; charset=utf-8">>;
content_type("") -> <<"text/plain; charset=utf-8">>;
content_type(Ext) -> fail("no content type for ~ts files", [Ext]).

fail(Format, Args) ->
    io:format(standard_error, "gen_web_assets: " ++ Format ++ "~n", Args),
    halt(1).
