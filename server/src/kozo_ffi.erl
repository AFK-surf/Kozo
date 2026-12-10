-module(kozo_ffi).
-export([plain_arguments/0, lines/1, web_asset/1, version/0]).

%% The arguments after `-extra` (how both `gleam run` and the native release pass them).
plain_arguments() ->
    [unicode:characters_to_binary(A) || A <- init:get_plain_arguments()].

%% Split after every line feed, keeping it. Works on bytes: Erlang's (and so Gleam's)
%% string functions treat CRLF as one character and would not split there.
lines(Text) ->
    Parts = binary:split(Text, <<"\n">>, [global]),
    {Ended, [Last]} = lists:split(length(Parts) - 1, Parts),
    [<<L/binary, "\n">> || L <- Ended] ++ [Last || Last =/= <<>>].

%% The Workers build has no application controller (no `kernel`): its entry sets the
%% version it was built as (`kozo_workers`). `gleam run` and `gleam test` start without
%% loading the application itself.
version() ->
    case persistent_term:get(kozo_version, undefined) of
        undefined -> application_version();
        Version -> Version
    end.

application_version() ->
    case application:get_key(kozo, vsn) of
        {ok, Vsn} ->
            unicode:characters_to_binary([$v | Vsn]);
        undefined ->
            ok = application:load(kozo),
            application_version()
    end.

%% A file of the web app: kozo's priv directory, which the native build carries in the
%% executable (`beamc --embed kozo/priv=<web build>`, read without a copy) and which is
%% server/priv (a stand-in page) under `gleam test` and `gleam run`.
web_asset(<<"/", Path/binary>>) ->
    Segments = binary:split(Path, <<"/">>, [global]),
    case lists:any(fun(S) -> lists:member(S, [<<>>, <<".">>, <<"..">>]) end, Segments) of
        true -> {error, nil};
        false ->
            case file:read_file(filename:join([code:priv_dir(kozo) | Segments])) of
                {ok, Bytes} ->
                    Hash = binary:encode_hex(crypto:hash(sha256, Bytes), lowercase),
                    ETag = <<$", (binary:part(Hash, 0, 32))/binary, $">>,
                    {ok, {content_type(filename:extension(Path)), ETag, cache_control(Path), Bytes}};
                {error, _} ->
                    {error, nil}
            end
    end;
web_asset(_) ->
    {error, nil}.

%% Fonts are never changed in place (a new set is a new build of new files), so a
%% browser keeps them; everything else is revalidated with its ETag.
cache_control(<<"fonts/", _/binary>>) -> <<"public, max-age=31536000, immutable">>;
cache_control(_) -> <<"no-cache">>.

content_type(<<".html">>) -> <<"text/html; charset=utf-8">>;
content_type(<<".js">>) -> <<"text/javascript; charset=utf-8">>;
content_type(<<".mjs">>) -> <<"text/javascript; charset=utf-8">>;
content_type(<<".css">>) -> <<"text/css; charset=utf-8">>;
content_type(<<".wasm">>) -> <<"application/wasm">>;
content_type(<<".woff2">>) -> <<"font/woff2">>;
content_type(<<".json">>) -> <<"application/json">>;
content_type(<<".svg">>) -> <<"image/svg+xml">>;
content_type(<<".png">>) -> <<"image/png">>;
content_type(<<".md">>) -> <<"text/markdown; charset=utf-8">>;
content_type(<<".txt">>) -> <<"text/plain; charset=utf-8">>;
content_type(<<>>) -> <<"text/plain; charset=utf-8">>;
content_type(_) -> <<"application/octet-stream">>.
