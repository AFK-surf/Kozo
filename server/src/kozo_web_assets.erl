%% Stand-in for the web app when it is not built in (`gleam test`, `gleam run`).
%% scripts/build-server-beamc.sh replaces this module with the one
%% server/scripts/gen_web_assets.escript compiles from the real web build, which
%% has the same two functions.
-module(kozo_web_assets).
-export([lookup/1, paths/0]).

-define(INDEX, <<"<!doctype html><meta charset=\"utf-8\"><title>Kozo</title>"
                 "<p>This server was built without its web app: run scripts/build-server-beamc.sh.\n">>).
-define(FONTS, <<"/* no fonts in this build */\n">>).

lookup(<<"/index.html">>) ->
    {ok, <<"text/html; charset=utf-8">>, <<"\"stand-in-index\"">>, <<"no-cache">>, ?INDEX};
lookup(<<"/fonts/kozo-fonts.css">>) ->
    {ok, <<"text/css; charset=utf-8">>, <<"\"stand-in-fonts\"">>,
     <<"public, max-age=31536000, immutable">>, ?FONTS};
lookup(_) ->
    not_found.

paths() -> [<<"/fonts/kozo-fonts.css">>, <<"/index.html">>].
