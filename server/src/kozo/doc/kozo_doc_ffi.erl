-module(kozo_doc_ffi).
-export([exclusive/2, max_doc_bytes/0, set_max_doc_bytes/1, utf8_prefix/1,
         occurrences/3, replace_once/3, find_all/3, ascii_lower/1,
         asset_refs/1, utf8_slice/3, now_ms/0, utc_stamp/1,
         lines/1, drop_newline/1, trim/1, trim_start/1, trim_end/1, is_blank/1,
         is_rule/1]).

%% --- one writer at a time --------------------------------------------------------
%% A lock by name (`kozo_lock`): one caller at a time, taken back if the holder dies.

exclusive(Key, Fun) ->
    kozo_lock:with_lock({kozo_doc, Key}, Fun).

%% --- the deployment's document size limit ----------------------------------------
%% Configuration set once at start (kozo/services, KOZO_MAX_DOC_BYTES), not state.

max_doc_bytes() -> persistent_term:get(kozo_max_doc_bytes, 16777216).

set_max_doc_bytes(Bytes) -> persistent_term:put(kozo_max_doc_bytes, Bytes), nil.

%% --- byte search -------------------------------------------------------------

%% How many times Needle occurs in Hay (overlapping occurrences count), up to Max.
occurrences(_Hay, <<>>, _Max) -> 0;
occurrences(Hay, Needle, Max) -> occurrences(Hay, Needle, 0, 0, Max).

occurrences(_Hay, _Needle, _From, Count, Max) when Count >= Max -> Count;
occurrences(Hay, Needle, From, Count, Max) ->
    case binary:match(Hay, Needle, [{scope, {From, byte_size(Hay) - From}}]) of
        {At, _} -> occurrences(Hay, Needle, At + 1, Count + 1, Max);
        nomatch -> Count
    end.

%% Replace the first occurrence of Old.
replace_once(Hay, Old, New) ->
    case binary:match(Hay, Old) of
        {At, Len} ->
            <<Before:At/binary, _:Len/binary, After/binary>> = Hay,
            {ok, <<Before/binary, New/binary, After/binary>>};
        nomatch -> {error, nil}
    end.

%% Byte offsets of the non-overlapping occurrences of Needle, at most Max.
find_all(_Hay, <<>>, _Max) -> [];
find_all(Hay, Needle, Max) -> find_all(Hay, Needle, 0, Max, []).

find_all(_Hay, _Needle, _From, 0, Acc) -> lists:reverse(Acc);
find_all(Hay, Needle, From, Left, Acc) ->
    case binary:match(Hay, Needle, [{scope, {From, byte_size(Hay) - From}}]) of
        {At, Len} -> find_all(Hay, Needle, At + Len, Left - 1, [At | Acc]);
        nomatch -> lists:reverse(Acc)
    end.

%% Lower-case A-Z only, so every byte offset stays where it was.
ascii_lower(Bin) -> << <<(lower(C))>> || <<C>> <= Bin >>.

lower(C) when C >= $A, C =< $Z -> C + 32;
lower(C) -> C.

%% The bytes [From, From + Len) of Bin, widened to the right and narrowed from the
%% left so that no UTF-8 sequence is cut.  Returns {Start, Slice}.
utf8_slice(Bin, From, Len) ->
    Size = byte_size(Bin),
    Start = forward(Bin, min(max(From, 0), Size), Size),
    End = forward(Bin, min(max(Start, From + Len), Size), Size),
    {Start, binary:part(Bin, Start, End - Start)}.

forward(_Bin, At, Size) when At >= Size -> Size;
forward(Bin, At, Size) ->
    case binary:at(Bin, At) band 16#C0 of
        16#80 -> forward(Bin, At + 1, Size);
        _ -> At
    end.

%% Bin without a UTF-8 sequence cut off at its end.
utf8_prefix(Bin) ->
    case unicode:characters_to_binary(Bin, utf8, utf8) of
        {incomplete, Good, _} -> Good;
        {error, Good, _} -> Good;
        Good -> Good
    end.

%% --- Markdown lines ------------------------------------------------------------
%% Byte-level stand-ins for the grapheme functions the line parser calls on every
%% line (`string.trim`, `string.drop_end`, `string.replace`).  Each answers exactly
%% what the Gleam function would.  It decides by bytes and code points where no
%% grapheme can change the answer (a code point that is not whitespace is never part
%% of a whitespace grapheme; CR LF is whitespace either way) and hands anything else
%% to `string:trim`, as `gleam/string` does.

%% Every line with its ending, and without it (`kozo_ffi:lines/1` and
%% `drop_newline/1`), as slices of Text: nothing is copied.
lines(Text) ->
    lines(Text, 0, binary:matches(Text, <<"\n">>)).

lines(Text, From, [{At, 1} | More]) ->
    Raw = binary:part(Text, From, At + 1 - From),
    [{Raw, drop_newline(Raw)} | lines(Text, At + 1, More)];
lines(Text, From, []) ->
    case byte_size(Text) - From of
        0 -> [];
        Left -> [{binary:part(Text, From, Left), binary:part(Text, From, Left)}]
    end.

%% A line without its `\n` or `\r\n` (one grapheme either way).
drop_newline(Raw) ->
    case byte_size(Raw) of
        0 -> Raw;
        Size ->
            case binary:at(Raw, Size - 1) of
                $\n when Size >= 2 ->
                    case binary:at(Raw, Size - 2) of
                        $\r -> binary:part(Raw, 0, Size - 2);
                        _ -> binary:part(Raw, 0, Size - 1)
                    end;
                $\n -> <<>>;
                _ -> Raw
            end
    end.

%% `string:trim/2`'s whitespace (`unicode_util:pattern_whitespace/0`): the ASCII
%% ones, and the others.
-define(WS(C), (C =:= $\s orelse C =:= $\t orelse C =:= $\n orelse C =:= $\r
                orelse C =:= $\v orelse C =:= $\f)).
-define(WIDE_WS(C), (C =:= 16#85 orelse C =:= 16#200E orelse C =:= 16#200F
                     orelse C =:= 16#2028 orelse C =:= 16#2029)).

%% `gleam/string.trim`: `trim_start`, then the end.
trim(Bin) -> trim_end(trim_start(Bin)).

%% `gleam/string.trim_start`.
trim_start(Bin) ->
    Size = byte_size(Bin),
    case lead(Bin, 0, Size) of
        fallback -> string:trim(Bin, leading);
        Start -> binary:part(Bin, Start, Size - Start)
    end.

%% `gleam/string.trim_end`.
trim_end(Bin) ->
    case trail(Bin, byte_size(Bin)) of
        fallback -> string:trim(Bin, trailing);
        End -> binary:part(Bin, 0, End)
    end.

%% `gleam/string.trim(Text) == ""`: every code point is whitespace (then so is
%% every grapheme: none of them joins another but CR LF).
is_blank(<<C, Rest/binary>>) when ?WS(C) -> is_blank(Rest);
is_blank(<<C, _/binary>>) when C < 128 -> false;
is_blank(<<C/utf8, Rest/binary>>) when ?WIDE_WS(C) -> is_blank(Rest);
is_blank(<<_/utf8, _/binary>>) -> false;
is_blank(<<>>) -> true.

%% Where the text starts after leading whitespace.  An ASCII byte after ASCII
%% whitespace starts a grapheme of its own; a code point at the very start that is
%% not whitespace starts one that is not.  Anything else (whitespace before a
%% code point a combining mark could be) is `fallback`.
lead(Bin, I, Size) when I < Size ->
    C = binary:at(Bin, I),
    if
        ?WS(C) -> lead(Bin, I + 1, Size);
        C < 128 -> I;
        I =:= 0 -> start_of_text(Bin);
        true -> fallback
    end;
lead(_, I, _) -> I.

start_of_text(<<C/utf8, _/binary>>) when ?WIDE_WS(C) -> fallback;
start_of_text(_) -> 0.

%% Where the text ends before trailing ASCII whitespace, when the code point
%% before it is not whitespace: the grapheme holding that code point is not
%% whitespace, and `string:trim` takes every whitespace byte after it.  This is
%% what OTP does, not what grapheme rules alone would say: a prepended
%% character and a space are one grapheme, yet `string:trim(<<"x", 16#600/utf8,
%% " ">>, trailing)` takes the space.
trail(_Bin, 0) -> 0;
trail(Bin, End) ->
    C = binary:at(Bin, End - 1),
    if
        ?WS(C) -> trail(Bin, End - 1);
        C < 128 -> End;
        true -> last_code_point(Bin, End, End - 1)
    end.

%% Back over UTF-8 continuation bytes to the code point ending at End.
last_code_point(Bin, End, At) ->
    case binary:at(Bin, At) band 16#C0 of
        16#80 -> last_code_point(Bin, End, At - 1);
        _ ->
            <<_:At/binary, C/utf8, _/binary>> = Bin,
            if
                ?WIDE_WS(C) -> fallback;
                true -> End
            end
    end.

%% A thematic break: three or more of one of `-`, `*`, `_` and nothing else but
%% spaces and tabs (`string.replace` takes out space and tab graphemes, then the
%% marks are counted by graphemes).  A code point that is not ASCII decides
%% without graphemes in two places only:
%% - before any mark: the graphemes left start with it or with a space joined to
%%   it, never with a mark;
%% - right after a space: it joins that space exactly when it would join a mark
%%   (a space is no control), so either the space stays as a grapheme of its own
%%   or the code point starts one.  Either way the marks stop short of the end.
%% Anywhere else (right after a mark, or after a tab, which never joins it and is
%% taken out) it may join a mark into a grapheme that starts with it (`---`, a
%% tab and U+0301 is a break): `{error, nil}`, and graphemes decide.
is_rule(Bin) -> rule(Bin, none, 0, none).

%% Prev: the byte before, as `space`, `tab`, `mark` or `none`.
rule(<<$\s, Rest/binary>>, Mark, N, _) -> rule(Rest, Mark, N, space);
rule(<<$\t, Rest/binary>>, Mark, N, _) -> rule(Rest, Mark, N, tab);
rule(<<C, Rest/binary>>, none, 0, _) when C =:= $-; C =:= $*; C =:= $_ -> rule(Rest, C, 1, mark);
rule(<<C, Rest/binary>>, C, N, _) -> rule(Rest, C, N + 1, mark);
rule(<<C, _/binary>>, none, 0, _) when C >= 128 -> {ok, false};
rule(<<C, _/binary>>, _, _, space) when C >= 128 -> {ok, false};
rule(<<C, _/binary>>, _, _, _) when C >= 128 -> {error, nil};
rule(<<>>, _, N, _) -> {ok, N >= 3};
rule(_, _, _, _) -> {ok, false}.

%% --- asset references --------------------------------------------------------

%% Every `assets/<h0..2>/<sha256>.<ext>` in Bin as {Hash, Ext}, first mention first,
%% each hash once.
asset_refs(Bin) ->
    Hits = binary:matches(Bin, <<"assets/">>),
    {Refs, _} = lists:foldl(
        fun({At, 7}, {Acc, Seen}) ->
            case asset_at(Bin, At + 7) of
                {ok, Hash, Ext} ->
                    case sets:is_element(Hash, Seen) of
                        true -> {Acc, Seen};
                        false -> {[{Hash, Ext} | Acc], sets:add_element(Hash, Seen)}
                    end;
                error -> {Acc, Seen}
            end
        end, {[], sets:new()}, Hits),
    lists:reverse(Refs).

asset_at(Bin, At) ->
    case Bin of
        <<_:At/binary, Dir:2/binary, $/, Hash:64/binary, $., Rest/binary>> ->
            Ext = ext(Rest, <<>>),
            case is_hex(Hash) andalso binary:part(Hash, 0, 2) =:= Dir
                 andalso byte_size(Ext) >= 1 andalso byte_size(Ext) =< 8 of
                true -> {ok, Hash, Ext};
                false -> error
            end;
        _ -> error
    end.

ext(<<C, Rest/binary>>, Acc) when C >= $a, C =< $z; C >= $A, C =< $Z; C >= $0, C =< $9 ->
    ext(Rest, <<Acc/binary, C>>);
ext(_, Acc) -> Acc.

is_hex(Bin) -> lists:all(fun(C) -> (C >= $0 andalso C =< $9) orelse (C >= $a andalso C =< $f) end,
                         binary_to_list(Bin)).

%% --- time --------------------------------------------------------------------

now_ms() -> erlang:system_time(millisecond).

%% 20261207T070405123Z
utc_stamp(Ms) ->
    {{Y, Mo, D}, {H, Mi, S}} = calendar:system_time_to_universal_time(Ms div 1000, second),
    iolist_to_binary(io_lib:format("~4..0B~2..0B~2..0BT~2..0B~2..0B~2..0B~3..0BZ",
                                   [Y, Mo, D, H, Mi, S, Ms rem 1000])).
