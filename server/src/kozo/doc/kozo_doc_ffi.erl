-module(kozo_doc_ffi).
-export([exclusive/2, utf8_prefix/1,
         occurrences/3, replace_once/3, find_all/3, ascii_lower/1,
         asset_refs/1, utf8_slice/3, now_ms/0, utc_stamp/1]).

%% --- one writer at a time --------------------------------------------------------
%% A lock by name, held by no process of ours: `global` gives it to one caller at a
%% time and takes it back if the holder dies.

exclusive(Key, Fun) ->
    global:trans({{kozo_doc, Key}, self()}, Fun, [node()], infinity).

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
