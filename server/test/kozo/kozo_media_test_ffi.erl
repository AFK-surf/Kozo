-module(kozo_media_test_ffi).
-export([http/4, head_only/2, lie_about_size/3, flip/2]).

%% One HTTP request with OTP's client: {Status, [{lower-case name, value}], Body}.
http(Method, Url, Headers, Body) ->
    {ok, _} = application:ensure_all_started(inets),
    H = [{binary_to_list(K), binary_to_list(V)} || {K, V} <- Headers],
    Type = proplists:get_value("content-type", H, "application/octet-stream"),
    Request = case Method of
        get -> {binary_to_list(Url), H};
        head -> {binary_to_list(Url), H};
        delete when Body =:= <<>> -> {binary_to_list(Url), H};
        _ -> {binary_to_list(Url), H, Type, Body}
    end,
    {ok, {{_, Status, _}, Answered, Answer}} =
        httpc:request(Method, Request, [{timeout, 30000}, {autoredirect, false}],
                      [{body_format, binary}]),
    {Status,
     [{list_to_binary(string:lowercase(K)), list_to_binary(V)} || {K, V} <- Answered],
     Answer}.

%% A request's head alone sent to Port (no body follows), and the first answer's status
%% line: what a client that waits for `100 Continue` is told first.
head_only(Port, Head) ->
    {ok, S} = gen_tcp:connect("127.0.0.1", Port, [binary, {active, false}]),
    ok = gen_tcp:send(S, Head),
    {ok, Answer} = gen_tcp:recv(S, 0, 5000),
    gen_tcp:close(S),
    [Line | _] = binary:split(Answer, <<"\r\n">>),
    Line.

%% In the central directory, change the first uncompressed size Size to Claimed.
lie_about_size(Archive, Size, Claimed) ->
    {At, _} = lists:last(binary:matches(Archive, <<16#04034b50:32/little>>)),
    [{Central, _} | _] = binary:matches(Archive, <<16#02014b50:32/little>>, [{scope, {At, byte_size(Archive) - At}}]),
    {Found, 4} = binary:match(Archive, <<Size:32/little>>, [{scope, {Central, byte_size(Archive) - Central}}]),
    <<Before:Found/binary, _:32, After/binary>> = Archive,
    <<Before/binary, Claimed:32/little, After/binary>>.

flip(Bytes, At) ->
    <<Before:At/binary, Byte, After/binary>> = Bytes,
    <<Before/binary, (Byte bxor 255), After/binary>>.
