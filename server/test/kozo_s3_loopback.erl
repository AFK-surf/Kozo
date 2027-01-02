%% A loopback S3 for the tests: path-style requests on
%% 127.0.0.1, objects in memory, and every request's AWS SigV4 signature
%% checked from the raw request with its own canonicalisation (not
%% kozo/storage/s3_sigv4's), so a client signing wrongly is refused with
%% 403 SignatureDoesNotMatch as S3 would.  It serves GET/PUT/HEAD/DELETE of
%% objects with Range, ListObjectsV2 (prefix, delimiter, max-keys, paging
%% with at most `PageCap` keys per page), CopyObject and the four multipart
%% upload requests, and can fail the next requests with 503 to test retries.
-module(kozo_s3_loopback).
-export([start/5, stop/1, fail_next/2, drop_next_put/1, ignore_conditions/1, stats/1, keys/1, part_sizes/1]).

-define(TIMEOUT, 30000).

%% start(Bucket, AccessKey, Secret, SessionToken, PageCap) -> {Port, Server}.
%% SessionToken is {some, Token} or none (as Gleam passes an Option).
start(Bucket, AccessKey, Secret, Token, PageCap) ->
    Parent = self(),
    Server = spawn(fun() ->
        Objects = ets:new(objects, [ordered_set, public]),
        Uploads = ets:new(uploads, [set, public]),
        Counters = ets:new(counters, [set, public]),
        ets:insert(Counters, [{fail, 0}, {requests, 0}, {bad_signatures, 0}]),
        {ok, Listen} = gen_tcp:listen(0, [binary, {ip, {127, 0, 0, 1}}, {active, false},
                                          {packet, http_bin}, {reuseaddr, true},
                                          {backlog, 128}]),
        {ok, Port} = inet:port(Listen),
        St = #{bucket => Bucket, key => AccessKey, secret => Secret,
               token => case Token of {some, T} -> T; _ -> none end,
               page => PageCap, objects => Objects, uploads => Uploads,
               counters => Counters},
        Parent ! {self(), Port},
        Acceptor = spawn_link(fun() -> accept(Listen, St) end),
        ok = gen_tcp:controlling_process(Listen, Acceptor),
        receive
            {stop, From} -> gen_tcp:close(Listen), From ! stopped
        end
    end),
    receive {Server, Port} -> {Port, Server} after 5000 -> error(s3_loopback_start) end.

stop(Server) ->
    Server ! {stop, self()},
    receive stopped -> nil after 5000 -> nil end.

fail_next(Server, N) ->
    {_, _, Counters} = named(Server),
    ets:insert(Counters, {fail, N}),
    nil.

drop_next_put(Server) ->
    {_, _, Counters} = named(Server),
    ets:insert(Counters, {drop_next_put, true}),
    nil.

ignore_conditions(Server) ->
    {_, _, Counters} = named(Server),
    ets:insert(Counters, {ignore_conditions, true}),
    nil.

%% {objects, uploads in progress, requests, bad signatures}
stats(Server) ->
    {Objects, Uploads, Counters} = named(Server),
    [{_, Requests}] = ets:lookup(Counters, requests),
    [{_, Bad}] = ets:lookup(Counters, bad_signatures),
    {ets:info(Objects, size), ets:info(Uploads, size), Requests, Bad}.

part_sizes(Server) ->
    {_, Uploads, _} = named(Server),
    [{_, _, Parts}] = ets:tab2list(Uploads),
    [byte_size(Bytes) || {_, Bytes} <- lists:sort(maps:to_list(Parts))].

keys(Server) ->
    {Objects, _, _} = named(Server),
    [K || {K, _, _} <- ets:tab2list(Objects)].

named(Server) ->
    Owned = [{ets:info(T, name), T} || T <- ets:all(), ets:info(T, owner) =:= Server],
    {proplists:get_value(objects, Owned), proplists:get_value(uploads, Owned),
     proplists:get_value(counters, Owned)}.

%% ------------------------------------------------------------ HTTP

accept(Listen, St) ->
    case gen_tcp:accept(Listen) of
        {ok, Sock} ->
            Pid = spawn(fun() -> receive go -> serve(Sock, St) end end),
            ok = gen_tcp:controlling_process(Sock, Pid),
            Pid ! go,
            accept(Listen, St);
        {error, _} -> ok
    end.

serve(Sock, St) ->
    case gen_tcp:recv(Sock, 0, ?TIMEOUT) of
        {ok, {http_request, Method, {abs_path, Target}, _}} ->
            case headers(Sock, []) of
                {ok, Hs} ->
                    Len = binary_to_integer(maps:get(<<"content-length">>, Hs, <<"0">>)),
                    ok = inet:setopts(Sock, [{packet, raw}]),
                    Body = case Len of
                        0 -> <<>>;
                        _ -> {ok, B} = gen_tcp:recv(Sock, Len, ?TIMEOUT), B
                    end,
                    ok = inet:setopts(Sock, [{packet, http_bin}]),
                    M = method(Method),
                    {Status, RespHs, RespBody} =
                        try handle(M, Target, Hs, Body, St)
                        catch C:R:S -> {500, [], error_xml(<<"InternalError">>,
                                                          iolist_to_binary(io_lib:format("~tp", [{C, R, S}])))}
                        end,
                    Out = [<<"HTTP/1.1 ">>, integer_to_binary(Status), <<" X\r\n">>,
                           [[K, <<": ">>, V, <<"\r\n">>] || {K, V} <- RespHs],
                           <<"content-length: ">>,
                           integer_to_binary(case lists:keyfind(<<"x-length">>, 1, RespHs) of
                                                 {_, L} -> binary_to_integer(L);
                                                 false -> byte_size(RespBody)
                                             end),
                           <<"\r\n\r\n">>,
                           case M of <<"HEAD">> -> <<>>; _ -> RespBody end],
                    case drop_reply(M, Status, St) of
                        true -> gen_tcp:close(Sock);
                        false ->
                            case gen_tcp:send(Sock, Out) of
                                ok -> serve(Sock, St);
                                _ -> gen_tcp:close(Sock)
                            end
                    end;
                _ -> gen_tcp:close(Sock)
            end;
        _ -> gen_tcp:close(Sock)
    end.

drop_reply(<<"PUT">>, 200, #{counters := C}) ->
    ets:take(C, drop_next_put) =/= [];
drop_reply(_, _, _) -> false.

method(M) when is_atom(M) -> atom_to_binary(M);
method(M) -> M.

headers(Sock, Acc) ->
    case gen_tcp:recv(Sock, 0, ?TIMEOUT) of
        {ok, {http_header, _, Name, _, Value}} ->
            N = string:lowercase(case Name of A when is_atom(A) -> atom_to_binary(A); B -> B end),
            headers(Sock, [{N, Value} | Acc]);
        {ok, http_eoh} -> {ok, maps:from_list(lists:reverse(Acc))};
        Other -> Other
    end.

%% ------------------------------------------------------------ S3

handle(M, Target, Hs, Body, St = #{counters := C}) ->
    ets:update_counter(C, requests, 1),
    {RawPath, RawQuery} = case binary:split(Target, <<"?">>) of
        [P, Q] -> {P, Q};
        [P] -> {P, <<>>}
    end,
    Query = parse_query(RawQuery),
    case verify(M, RawPath, Query, Hs, Body, St) of
        {error, Code, Message} ->
            ets:update_counter(C, bad_signatures, 1),
            {403, [], error_xml(Code, Message)};
        ok ->
            case ets:lookup(C, fail) of
                [{fail, N}] when N > 0 ->
                    ets:insert(C, {fail, N - 1}),
                    {503, [], error_xml(<<"SlowDown">>, <<"Please reduce your request rate.">>)};
                _ ->
                    Bucket = maps:get(bucket, St),
                    case binary:split(uri_string:percent_decode(RawPath), <<"/">>, []) of
                        [<<>>, Rest] ->
                            case binary:split(Rest, <<"/">>) of
                                [Bucket] -> bucket(M, Query, St);
                                [Bucket, Key] -> object(M, Key, Query, Hs, Body, St);
                                _ -> {404, [], error_xml(<<"NoSuchBucket">>, <<"The specified bucket does not exist">>)}
                            end
                    end
            end
    end.

bucket(<<"GET">>, Q, St = #{objects := O, page := Cap}) ->
    case maps:get(<<"list-type">>, Q, undefined) of
        <<"2">> ->
            Prefix = maps:get(<<"prefix">>, Q, <<>>),
            Delim = maps:get(<<"delimiter">>, Q, <<>>),
            Max = min(binary_to_integer(maps:get(<<"max-keys">>, Q, <<"1000">>)), Cap),
            After = case maps:get(<<"continuation-token">>, Q, undefined) of
                undefined -> <<>>;
                Tk -> binary:decode_hex(Tk)
            end,
            Names = lists:usort(
                [case Delim =/= <<>> andalso
                      binary:match(K, Delim, [{scope, {byte_size(Prefix), byte_size(K) - byte_size(Prefix)}}]) of
                     {Pos, Len} -> {prefix, binary:part(K, 0, Pos + Len)};
                     _ -> {key, K, Bin, T}
                 end
                 || {K, Bin, T} <- ets:tab2list(O), is_prefix(Prefix, K)]),
            Sorted = lists:sort(fun(A, B) -> name(A) =< name(B) end, Names),
            Rest = [E || E <- Sorted, name(E) > After],
            {Page, More} = case length(Rest) > Max of
                true -> lists:split(Max, Rest);
                false -> {Rest, []}
            end,
            Token = case {More, Page} of
                {[], _} -> <<>>;
                {_, _} -> [<<"<NextContinuationToken>">>,
                           binary:encode_hex(name(lists:last(Page))),
                           <<"</NextContinuationToken>">>]
            end,
            Xml = [<<"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<ListBucketResult xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\"><Name>">>,
                   maps:get(bucket, St), <<"</Name><Prefix>">>, esc(Prefix),
                   <<"</Prefix><KeyCount>">>, integer_to_binary(length(Page)),
                   <<"</KeyCount><MaxKeys>">>, integer_to_binary(Max),
                   <<"</MaxKeys><IsTruncated>">>, atom_to_binary(More =/= []),
                   <<"</IsTruncated>">>,
                   [case E of
                        {key, K, Bin, T} ->
                            [<<"<Contents><Key>">>, esc(K), <<"</Key><LastModified>">>, iso(T),
                             <<"</LastModified><ETag>&quot;">>, etag(Bin),
                             <<"&quot;</ETag><Size>">>, integer_to_binary(byte_size(Bin)),
                             <<"</Size><StorageClass>STANDARD</StorageClass></Contents>">>];
                        {prefix, P} ->
                            [<<"<CommonPrefixes><Prefix>">>, esc(P), <<"</Prefix></CommonPrefixes>">>]
                    end || E <- Page],
                   Token, <<"</ListBucketResult>">>],
            {200, [{<<"content-type">>, <<"application/xml">>}], iolist_to_binary(Xml)};
        _ -> {400, [], error_xml(<<"NotImplemented">>, <<"only ListObjectsV2">>)}
    end;
bucket(_, _, _) -> {405, [], error_xml(<<"MethodNotAllowed">>, <<>>)}.

name({key, K, _, _}) -> K;
name({prefix, P}) -> P.

is_prefix(P, K) -> binary:longest_common_prefix([P, K]) =:= byte_size(P).

object(<<"GET">>, Key, _Q, Hs, _Body, #{objects := O}) ->
    case ets:lookup(O, Key) of
        [] -> no_such_key();
        [{_, Bin, T}] ->
            Size = byte_size(Bin),
            case maps:get(<<"range">>, Hs, undefined) of
                undefined -> {200, meta(Bin, T), Bin};
                <<"bytes=", Spec/binary>> ->
                    [S, E] = binary:split(Spec, <<"-">>),
                    Start = binary_to_integer(S),
                    End = min(binary_to_integer(E), Size - 1),
                    case Start >= Size of
                        true -> {416, [], error_xml(<<"InvalidRange">>, <<"The requested range is not satisfiable">>)};
                        false ->
                            Part = binary:part(Bin, Start, End - Start + 1),
                            {206, [{<<"content-range">>,
                                    iolist_to_binary(io_lib:format("bytes ~b-~b/~b", [Start, End, Size]))}],
                             Part}
                    end
            end
    end;
object(<<"HEAD">>, Key, _Q, _Hs, _Body, #{objects := O}) ->
    case ets:lookup(O, Key) of
        [] -> {404, [], <<>>};
        [{_, Bin, T}] -> {200, [{<<"x-length">>, integer_to_binary(byte_size(Bin))} | meta(Bin, T)], <<>>}
    end;
object(<<"PUT">>, Key, Q, Hs, Body, St = #{objects := O, uploads := U}) ->
    case {maps:get(<<"x-amz-copy-source">>, Hs, undefined), Q} of
        {undefined, #{<<"partNumber">> := N, <<"uploadId">> := Id}} ->
            case ets:lookup(U, Id) of
                [{Id, Key, Parts}] ->
                    ets:insert(U, {Id, Key, Parts#{binary_to_integer(N) => Body}}),
                    {200, [{<<"etag">>, [$", etag(Body), $"]}], <<>>};
                _ -> {404, [], error_xml(<<"NoSuchUpload">>, <<>>)}
            end;
        {undefined, _} ->
            case put_object(Key, Body, Hs, St) of
                true -> {200, [{<<"etag">>, [$", etag(Body), $"]}], <<>>};
                false -> {412, [], error_xml(<<"PreconditionFailed">>, <<>>)}
            end;
        {Source, _} ->
            Bucket = maps:get(bucket, St),
            Prefix = <<"/", Bucket/binary, "/">>,
            Decoded = uri_string:percent_decode(Source),
            case is_prefix(Prefix, Decoded) andalso
                 ets:lookup(O, binary:part(Decoded, byte_size(Prefix), byte_size(Decoded) - byte_size(Prefix))) of
                [{_, Bin, _}] ->
                    T = now_ms(),
                    ets:insert(O, {Key, Bin, T}),
                    {200, [], iolist_to_binary([<<"<CopyObjectResult><LastModified>">>, iso(T),
                                                <<"</LastModified><ETag>&quot;">>, etag(Bin),
                                                <<"&quot;</ETag></CopyObjectResult>">>])};
                _ -> no_such_key()
            end
    end;
object(<<"POST">>, Key, Q, _Hs, Body, #{objects := O, uploads := U}) ->
    case Q of
        #{<<"uploads">> := _} ->
            Id = binary:encode_hex(crypto:strong_rand_bytes(16)),
            ets:insert(U, {Id, Key, #{}}),
            {200, [], iolist_to_binary([<<"<InitiateMultipartUploadResult><Key>">>, esc(Key),
                                        <<"</Key><UploadId>">>, Id, <<"</UploadId></InitiateMultipartUploadResult>">>])};
        #{<<"uploadId">> := Id} ->
            case ets:lookup(U, Id) of
                [{Id, Key, Parts}] ->
                    Listed = [{binary_to_integer(N), unq(E)} ||
                              {_, [N, E]} <- lists:zip(lists:seq(1, length(re_all(Body))), re_all(Body))],
                    Ok = [N || {N, _} <- Listed] =:= lists:seq(1, maps:size(Parts))
                         andalso lists:all(fun({N, E}) -> etag(maps:get(N, Parts, <<>>)) =:= E end, Listed),
                    case Ok of
                        false -> {400, [], error_xml(<<"InvalidPart">>, <<"parts or ETags do not match">>)};
                        true ->
                            Bin = iolist_to_binary([maps:get(N, Parts) || {N, _} <- Listed]),
                            ets:insert(O, {Key, Bin, now_ms()}),
                            ets:delete(U, Id),
                            {200, [], iolist_to_binary([<<"<CompleteMultipartUploadResult><Key>">>, esc(Key),
                                                        <<"</Key><ETag>&quot;">>, etag(Bin),
                                                        <<"-1&quot;</ETag></CompleteMultipartUploadResult>">>])}
                    end;
                _ -> {404, [], error_xml(<<"NoSuchUpload">>, <<>>)}
            end
    end;
object(<<"DELETE">>, Key, Q, _Hs, _Body, #{objects := O, uploads := U}) ->
    case Q of
        #{<<"uploadId">> := Id} ->
            case ets:lookup(U, Id) of
                [{Id, Key, _}] -> ets:delete(U, Id), {204, [], <<>>};
                _ -> {404, [], error_xml(<<"NoSuchUpload">>, <<>>)}
            end;
        _ -> ets:delete(O, Key), {204, [], <<>>}
    end.

put_object(Key, Body, Hs, #{objects := O, counters := C}) ->
    Replacement = {Key, Body, now_ms()},
    case ets:member(C, ignore_conditions) of
        true -> ets:insert(O, Replacement);
        false ->
            case Hs of
                #{<<"if-none-match">> := <<"*">>} -> ets:insert_new(O, Replacement);
                #{<<"if-match">> := Etag} ->
                    case ets:lookup(O, Key) of
                        [{_, Bin, _} = Previous] ->
                            Encoded = iolist_to_binary([$", etag(Bin), $"]),
                            Encoded =:= Etag andalso
                                ets:select_replace(O, [{Previous, [], [{const, Replacement}]}]) =:= 1;
                        [] -> false
                    end;
                _ -> ets:insert(O, Replacement)
            end
    end.

re_all(Body) ->
    case re:run(Body, <<"<PartNumber>([0-9]+)</PartNumber><ETag>([^<]*)</ETag>">>,
                [global, {capture, all_but_first, binary}]) of
        {match, L} -> L;
        nomatch -> []
    end.

unq(E) -> binary:replace(binary:replace(E, <<"&quot;">>, <<>>, [global]), <<"\"">>, <<>>, [global]).

no_such_key() -> {404, [], error_xml(<<"NoSuchKey">>, <<"The specified key does not exist.">>)}.

meta(Bin, T) ->
    [{<<"etag">>, [$", etag(Bin), $"]},
     {<<"last-modified">>, http_date(T)},
     {<<"accept-ranges">>, <<"bytes">>}].

etag(Bin) -> binary:encode_hex(crypto:hash(md5, Bin), lowercase).

now_ms() -> erlang:system_time(millisecond).

iso(Ms) ->
    {{Y, Mo, D}, {H, Mi, S}} = calendar:system_time_to_universal_time(Ms div 1000, second),
    iolist_to_binary(io_lib:format("~4..0b-~2..0b-~2..0bT~2..0b:~2..0b:~2..0b.~3..0bZ",
                                   [Y, Mo, D, H, Mi, S, Ms rem 1000])).

http_date(Ms) ->
    {{Y, Mo, D}, {H, Mi, S}} = DT = calendar:system_time_to_universal_time(Ms div 1000, second),
    Day = element(calendar:day_of_the_week(element(1, DT)), {"Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"}),
    Mon = element(Mo, {"Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"}),
    iolist_to_binary(io_lib:format("~s, ~2..0b ~s ~4..0b ~2..0b:~2..0b:~2..0b GMT", [Day, D, Mon, Y, H, Mi, S])).

esc(B) ->
    lists:foldl(fun({F, T}, Acc) -> binary:replace(Acc, F, T, [global]) end, B,
                [{<<"&">>, <<"&amp;">>}, {<<"<">>, <<"&lt;">>}, {<<">">>, <<"&gt;">>}]).

error_xml(Code, Message) ->
    iolist_to_binary([<<"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<Error><Code>">>, Code,
                      <<"</Code><Message>">>, esc(Message), <<"</Message></Error>">>]).

%% ------------------------------------------------------------ SigV4, checked

parse_query(<<>>) -> #{};
parse_query(Raw) ->
    maps:from_list([case binary:split(P, <<"=">>) of
                        [K, V] -> {uri_string:percent_decode(K), uri_string:percent_decode(V)};
                        [K] -> {uri_string:percent_decode(K), <<>>}
                    end || P <- binary:split(Raw, <<"&">>, [global]), P =/= <<>>]).

verify(M, RawPath, Query, Hs, Body, St) ->
    Auth = maps:get(<<"authorization">>, Hs, <<>>),
    case re:run(Auth, <<"^AWS4-HMAC-SHA256 Credential=([^/]+)/([0-9]{8})/([^/]+)/s3/aws4_request, ?SignedHeaders=([^,]+), ?Signature=([0-9a-f]{64})$">>,
                [{capture, all_but_first, binary}]) of
        nomatch -> {error, <<"AccessDenied">>, <<"no SigV4 Authorization header">>};
        {match, [Key, Date, Region, Signed, Signature]} ->
            Names = binary:split(Signed, <<";">>, [global]),
            Hash = maps:get(<<"x-amz-content-sha256">>, Hs, <<>>),
            AmzDate = maps:get(<<"x-amz-date">>, Hs, <<>>),
            Token = case maps:get(token, St) of none -> none; T -> {ok, T} end,
            Need = [<<"host">>, <<"x-amz-content-sha256">>, <<"x-amz-date">>]
                ++ [<<"x-amz-security-token">> || maps:get(token, St) =/= none]
                ++ [N || {N, _} <- maps:to_list(Hs), is_prefix(<<"x-amz-">>, N)],
            BodyOk = Hash =:= hex_sha256(Body),
            DateOk = byte_size(AmzDate) >= 8 andalso binary_part(AmzDate, 0, 8) =:= Date,
            TokenOk = Token =:= none orelse Token =:= {ok, maps:get(<<"x-amz-security-token">>, Hs, <<>>)},
            if
                Key =/= map_get(key, St) -> {error, <<"InvalidAccessKeyId">>, Key};
                not BodyOk -> {error, <<"XAmzContentSHA256Mismatch">>, Hash};
                not DateOk -> {error, <<"AccessDenied">>, <<"date">>};
                not TokenOk -> {error, <<"InvalidToken">>, <<"the session token is wrong">>};
                true ->
                    case [N || N <- Need, not lists:member(N, Names)] of
                        [_ | _] = Missing -> {error, <<"AccessDenied">>, iolist_to_binary(lists:join(",", Missing))};
                        [] ->
                            Canonical = iolist_to_binary(lists:join(<<"\n">>, [
                                M,
                                enc(uri_string:percent_decode(RawPath), true),
                                lists:join(<<"&">>, [[K, <<"=">>, V] || {K, V} <- lists:sort(
                                    [{enc(K, false), enc(V, false)} || {K, V} <- maps:to_list(Query)])]),
                                [[N, <<":">>, trim(maps:get(N, Hs, <<>>)), <<"\n">>] || N <- Names],
                                Signed,
                                Hash])),
                            Scope = <<Date/binary, "/", Region/binary, "/s3/aws4_request">>,
                            ToSign = <<"AWS4-HMAC-SHA256\n", AmzDate/binary, "\n", Scope/binary, "\n",
                                       (hex_sha256(Canonical))/binary>>,
                            K1 = hmac(<<"AWS4", (maps:get(secret, St))/binary>>, Date),
                            K2 = hmac(hmac(hmac(K1, Region), <<"s3">>), <<"aws4_request">>),
                            case binary:encode_hex(hmac(K2, ToSign), lowercase) of
                                Signature -> ok;
                                _ -> {error, <<"SignatureDoesNotMatch">>, Canonical}
                            end
                    end
            end
    end.

hex_sha256(B) -> binary:encode_hex(crypto:hash(sha256, B), lowercase).

hmac(K, D) -> crypto:mac(hmac, sha256, K, D).

trim(V) -> iolist_to_binary(lists:join(<<" ">>, [P || P <- binary:split(string:trim(V), <<" ">>, [global]), P =/= <<>>])).

%% RFC 3986: unreserved bytes stay, `/` stays in paths, the rest is %XX.
enc(B, KeepSlash) ->
    << <<(enc_byte(C, KeepSlash))/binary>> || <<C>> <= B >>.

enc_byte(C, _) when C >= $A, C =< $Z; C >= $a, C =< $z; C >= $0, C =< $9;
                    C =:= $-; C =:= $.; C =:= $_; C =:= $~ -> <<C>>;
enc_byte($/, true) -> <<"/">>;
enc_byte(C, _) -> iolist_to_binary(io_lib:format("%~2.16.0B", [C])).
