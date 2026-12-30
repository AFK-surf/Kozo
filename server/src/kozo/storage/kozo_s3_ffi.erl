%% The transport of kozo/storage/s3: one HTTP request through OTP's own
%% `httpc` (`inets`, started by gleam_httpc's application) on a profile of
%% its own (kept-alive connections, up to 16 per host), with `ssl`
%% verifying the peer against the operating system's CA certificates.  The
%% request is already signed: the headers, `host` included, are sent as
%% given and the URL's path and query are sent as encoded.
-module(kozo_s3_ffi).
-export([request/5, now_seconds/0]).

now_seconds() -> erlang:system_time(second).

-define(PROFILE, kozo_s3).

profile() ->
    case persistent_term:get(?PROFILE, false) of
        true -> ok;
        false ->
            _ = application:ensure_all_started(inets),
            case inets:start(httpc, [{profile, ?PROFILE}]) of
                {ok, _} -> ok;
                {error, {already_started, _}} -> ok
            end,
            ok = httpc:set_options([{max_sessions, 16}, {max_keep_alive_length, 16},
                                    {keep_alive_timeout, 30000}], ?PROFILE),
            persistent_term:put(?PROFILE, true)
    end.

request(Method, Url, Headers, Body, TimeoutMs) ->
    ok = profile(),
    UrlS = binary_to_list(Url),
    Hs = [{binary_to_list(K), binary_to_list(V)} || {K, V} <- Headers],
    M = list_to_existing_atom(string:lowercase(binary_to_list(Method))),
    Req = case M of
        put -> {UrlS, Hs, "application/octet-stream", Body};
        post -> {UrlS, Hs, "application/xml", Body};
        _ -> {UrlS, Hs}
    end,
    HttpOpts = [{timeout, TimeoutMs}, {connect_timeout, 10000}, {autoredirect, false}],
    RequestOpts = [{body_format, binary}],
    {Http, Options} = case conditional_put(M, Headers) of
        true ->
            %% Per-request socket_opts forces a fresh HTTP/1.1 handler in
            %% OTP 29. A remote close before its first response fails the
            %% request rather than rescheduling it in the keep-alive queue.
            {[{autoretry, 0} | HttpOpts], [{socket_opts, [{nodelay, true}]} | RequestOpts]};
        false -> {HttpOpts, RequestOpts}
    end,
    try httpc:request(M, Req, Http ++ tls(UrlS), Options, ?PROFILE) of
        {ok, {{_, Status, _}, RespHeaders, RespBody}} ->
            {ok, {Status,
                  [{list_to_binary(string:lowercase(K)), unicode:characters_to_binary(V)}
                   || {K, V} <- RespHeaders],
                  RespBody}};
        {error, Reason} -> {error, text(Reason)}
    catch
        Class:Reason -> {error, text({Class, Reason})}
    end.

conditional_put(put, Headers) ->
    lists:keymember(<<"if-match">>, 1, Headers) orelse
        lists:keymember(<<"if-none-match">>, 1, Headers);
conditional_put(_, _) -> false.

tls("https://" ++ Rest) ->
    Host = lists:takewhile(fun(C) -> C =/= $/ andalso C =/= $: andalso C =/= $? end, Rest),
    _ = application:ensure_all_started(ssl),
    [{ssl, [{verify, verify_peer},
            {cacerts, public_key:cacerts_get()},
            {server_name_indication, Host},
            {customize_hostname_check,
             [{match_fun, public_key:pkix_verify_hostname_match_fun(https)}]},
            {depth, 10}]}];
tls(_) -> [].

text(Term) -> unicode:characters_to_binary(io_lib:format("~0tp", [Term])).
