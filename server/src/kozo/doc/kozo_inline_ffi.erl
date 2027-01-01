%% Shared bounded look-ahead for SSR and import link rewriting.
-module(kozo_inline_ffi).
-export([code_spans/2, autolink_ends/1, link_delimiter/1, around/4,
         plain_prefix/1, delimiter_prefix/3, mark_offset/2]).

%% Stop at the next possible Markdown action, keeping the intervening
%% bytes in a single binary slice.
plain_prefix(Bin) ->
    prefix(Bin, [<<"\\">>, <<"`">>, <<"![">>, <<"[">>, <<"<">>,
                 <<"*">>, <<"_">>, <<"~~">>, <<"  \n">>]).

delimiter_prefix(Bin, Open, Close) ->
    prefix(Bin, [Open, Close, <<"\\">>]).

prefix(Bin, Tokens) ->
    case binary:match(Bin, Tokens) of
        {At, _} when At > 0 ->
            %% A Unicode prepend character can attach to ASCII punctuation.
            %% On that boundary, consume any grapheme that spans the match.
            case binary:at(Bin, At - 1) >= 128 of
                true -> grapheme_boundary(Bin, At, byte_size(Bin));
                false -> At
            end;
        {0, _} -> 0;
        nomatch -> byte_size(Bin)
    end.

grapheme_boundary(Bin, At, Size) when At =< 0 -> Size - byte_size(Bin);
grapheme_boundary(Bin, At, Size) ->
    [_ | Rest] = string:next_grapheme(Bin),
    case Rest of
        <<_/binary>> ->
            grapheme_boundary(Rest, At - (byte_size(Bin) - byte_size(Rest)), Size);
        [] -> Size
    end.

%% A single mark skips pairs, so the last byte of an odd run closes it.
%% The caller remembers the answer until it advances past that mark.
mark_offset(Bin, Mark) when byte_size(Mark) =:= 1 ->
    single_offset(Bin, Mark, 0);
mark_offset(Bin, Mark) ->
    case binary:match(Bin, Mark) of
        {At, _} -> {ok, At};
        nomatch -> {error, nil}
    end.

single_offset(Bin, Mark, Offset) ->
    case binary:match(Bin, Mark) of
        {At, 1} ->
            case Bin of
                <<_:At/binary, Mark:1/binary, Mark:1/binary, Rest/binary>> ->
                    single_offset(Rest, Mark, Offset + At + 2);
                _ -> {ok, Offset + At}
            end;
        nomatch -> {error, nil}
    end.

%% Map each valid opener's suffix size to its fence and content byte lengths.
%% Build right to left, so finding a closing fence never scans the input again.
code_spans(Bin, Mode) ->
    Runs = tick_runs(Bin, 0, []),
    code_runs(Runs, byte_size(Bin), Mode, #{}, []).

tick_runs(Bin, At, Runs) when At >= byte_size(Bin) -> Runs;
tick_runs(Bin, At, Runs) ->
    case binary:match(Bin, <<"`">>, [{scope, {At, byte_size(Bin) - At}}]) of
        {Start, 1} ->
            End = tick_end(Bin, Start + 1),
            tick_runs(Bin, End, [{Start, End - Start} | Runs]);
        nomatch -> Runs
    end.

tick_end(Bin, At) when At < byte_size(Bin) ->
    case binary:at(Bin, At) of
        96 -> tick_end(Bin, At + 1);
        _ -> At
    end;
tick_end(_Bin, At) -> At.

%% SSR uses the first run at least as long as the opening run, and matches
%% only an exact length. The stack is ordered by increasing run length.
code_runs([{Start, Count} | Rest], Size, html_fence, Spans, Stack) ->
    End = Start + Count,
    {Spans1, Stack1} = ssr_openers(1, Count, End, Size, Spans, Stack),
    code_runs(Rest, Size, html_fence, Spans1, [{Start, Count} | Stack1]);
%% Media import skips to the next exact fence, even past a longer run. Its
%% lexer can start within a run if an escape consumed the first backtick.
code_runs([{Start, Count} | Rest], Size, media, Spans, Seen0) ->
    Seen = case Seen0 of [] -> #{}; _ -> Seen0 end,
    End = Start + Count,
    Spans1 = media_openers(Count, End, Size, Spans, Seen),
    code_runs(Rest, Size, media, Spans1, Seen#{Count => Start});
code_runs([], _Size, _Mode, Spans, _State) -> Spans.

ssr_openers(N, Max, _End, _Size, Spans, Stack) when N > Max -> {Spans, Stack};
ssr_openers(N, Max, End, Size, Spans, [{_, Shorter} | Stack]) when Shorter < N ->
    ssr_openers(N, Max, End, Size, Spans, Stack);
ssr_openers(N, Max, End, Size, Spans, Stack) ->
    Spans1 = case Stack of
        [{Close, N} | _] when Close > End -> Spans#{Size - End + N => {N, Close - End}};
        _ -> Spans
    end,
    ssr_openers(N + 1, Max, End, Size, Spans1, Stack).

media_openers(0, _End, _Size, Spans, _Seen) -> Spans;
media_openers(N, End, Size, Spans, Seen) ->
    Spans1 = case Seen of
        #{N := Close} -> Spans#{Size - End + N => {N, Close - End}};
        _ -> Spans
    end,
    media_openers(N - 1, End, Size, Spans1, Seen).

%% Find the next '>' only within a whitespace-free run. Only possible URLs
%% need an entry, and invalid prefixes cost a fixed comparison.
autolink_ends(Bin) ->
    Tokens = [<<C>> || C <- [60, 62, 127 | lists:seq(0, 32)]],
    autolinks(Bin, Tokens, #{}).

autolinks(Bin, Tokens, Ends) ->
    case binary:match(Bin, <<"<">>) of
        {At, 1} ->
            <<_:At/binary, $<, Rest/binary>> = Bin,
            Next = case url_prefix(Rest) andalso binary:match(Rest, Tokens) of
                {Length, 1} ->
                    case binary:at(Rest, Length) of
                        $> -> Ends#{byte_size(Rest) => Length};
                        _ -> Ends
                    end;
                _ -> Ends
            end,
            autolinks(Rest, Tokens, Next);
        nomatch -> Ends
    end.

url_prefix(Bin) ->
    Prefix = ascii_lower(binary:part(Bin, 0, min(8, byte_size(Bin)))),
    case Prefix of
        <<"https://", _/binary>> -> true;
        <<"http://", _/binary>> -> true;
        <<"mailto:", _/binary>> -> true;
        _ -> false
    end.

%% Find the next image delimiter without rescanning labels that contain
%% another opener. The result is a byte offset and whether it closes a label.
link_delimiter(Bin) ->
    case binary:match(Bin, [<<"](">>, <<"![">>]) of
        {At, 2} ->
            case binary:at(Bin, At) of
                93 -> {ok, around(Bin, 0, At, 2)};
                _ -> {error, true}
            end;
        nomatch -> {error, false}
    end.

%% These offsets are found from ASCII syntax and therefore delimit UTF-8.
around(Bin, Skip, Size, Close) ->
    <<_:Skip/binary, Inner:Size/binary, _:Close/binary, Tail/binary>> = Bin,
    {Inner, Tail}.

ascii_lower(<<C, Rest/binary>>) when C >= $A, C =< $Z ->
    <<(C + 32), (ascii_lower(Rest))/binary>>;
ascii_lower(<<C, Rest/binary>>) -> <<C, (ascii_lower(Rest))/binary>>;
ascii_lower(<<>>) -> <<>>.
