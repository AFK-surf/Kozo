-module(kozo_index_ffi).
%% Words of a text for the full-text index (`kozo/index/tokenize`): Latin,
%% Cyrillic and other alphabetic words and numbers in lower case; CJK runs
%% (Han, kana, Hangul) as their adjacent pairs of characters, plus, when
%% indexing, every character alone.  No dictionary, the same for the index
%% and the query, and every word is free of the characters the search engines
%% split on or give a meaning to, so it is one term on Upstash (Tantivy) and on
%% RediSearch alike.
-export([monotonic_ms/0, index_words/2, query_words/1, sha1_hex/1, utf8_prefix/2,
         ws_id_ok/1, cap_words/2, warn/1]).

-define(MAX_WORD, 128).

%% The words of the first MaxBytes bytes of Text, joined by spaces.
index_words(Text, MaxBytes) ->
    Runs = runs(utf8_prefix(Text, MaxBytes)),
    iolist_to_binary(lists:join(<<" ">>, lists:flatmap(fun index_run/1, Runs))).

%% The words a query asks for, each once, in order.
query_words(Text) ->
    dedup(lists:flatmap(fun query_run/1, runs(Text)), #{}, []).

index_run({word, W}) -> [W];
index_run({cjk, [C]}) -> [<<C/utf8>>];
index_run({cjk, Cs}) -> pairs(Cs) ++ [<<C/utf8>> || C <- Cs].

query_run({word, W}) -> [W];
query_run({cjk, [C]}) -> [<<C/utf8>>];
query_run({cjk, Cs}) -> pairs(Cs).

pairs([A, B | Rest]) -> [<<A/utf8, B/utf8>> | pairs([B | Rest])];
pairs(_) -> [].

dedup([], _Seen, Acc) -> lists:reverse(Acc);
dedup([W | Rest], Seen, Acc) ->
    case maps:is_key(W, Seen) of
        true -> dedup(Rest, Seen, Acc);
        false -> dedup(Rest, Seen#{W => true}, [W | Acc])
    end.

%% Runs of word characters ({word, LowerCaseBinary}) and of CJK characters
%% ({cjk, [CodePoint]}); everything else separates them.
runs(Bin) when is_binary(Bin) -> runs(Bin, none, [], []).

runs(<<C/utf8, Rest/binary>>, Kind, Cur, Acc) ->
    case class(C) of
        Kind -> runs(Rest, Kind, [fold(C) | Cur], Acc);
        sep -> runs(Rest, none, [], close(Kind, Cur, Acc));
        New -> runs(Rest, New, [fold(C)], close(Kind, Cur, Acc))
    end;
runs(<<_, Rest/binary>>, Kind, Cur, Acc) ->
    %% Not UTF-8: a separator.
    runs(Rest, none, [], close(Kind, Cur, Acc));
runs(<<>>, Kind, Cur, Acc) ->
    lists:reverse(close(Kind, Cur, Acc)).

close(none, _, Acc) -> Acc;
close(_, [], Acc) -> Acc;
close(word, Cur, Acc) ->
    W = string:lowercase(unicode:characters_to_binary(lists:reverse(Cur))),
    case byte_size(W) > ?MAX_WORD of
        true -> Acc;
        false -> [{word, W} | Acc]
    end;
close(cjk, Cur, Acc) -> [{cjk, lists:reverse(Cur)} | Acc].

%% Full-width ASCII letters and digits are their ASCII selves.
fold(C) when C >= 16#FF10, C =< 16#FF19 -> C - 16#FF10 + $0;
fold(C) when C >= 16#FF21, C =< 16#FF3A -> C - 16#FF21 + $A;
fold(C) when C >= 16#FF41, C =< 16#FF5A -> C - 16#FF41 + $a;
fold(C) -> C.

class(C) when C >= $a, C =< $z -> word;
class(C) when C >= $A, C =< $Z -> word;
class(C) when C >= $0, C =< $9 -> word;
class(C) when C < 16#C0 -> sep;
class(C) when C =:= 16#D7; C =:= 16#F7 -> sep;
class(C) when C >= 16#FF10, C =< 16#FF19 -> word;
class(C) when C >= 16#FF21, C =< 16#FF3A -> word;
class(C) when C >= 16#FF41, C =< 16#FF5A -> word;
class(C) ->
    case cjk(C) of
        true -> cjk;
        false ->
            case punct(C) of
                true -> sep;
                false -> word
            end
    end.

cjk(C) ->
    (C >= 16#3040 andalso C =< 16#30FF)        % hiragana, katakana
        orelse (C >= 16#31F0 andalso C =< 16#31FF)
        orelse (C >= 16#3400 andalso C =< 16#4DBF)  % CJK extension A
        orelse (C >= 16#4E00 andalso C =< 16#9FFF)  % CJK unified
        orelse (C >= 16#F900 andalso C =< 16#FAFF)  % compatibility
        orelse (C >= 16#20000 andalso C =< 16#3FFFF)
        orelse (C >= 16#AC00 andalso C =< 16#D7AF)  % Hangul syllables
        orelse (C >= 16#1100 andalso C =< 16#11FF)
        orelse (C >= 16#3130 andalso C =< 16#318F)
        orelse (C >= 16#FF66 andalso C =< 16#FF9F). % half-width kana

punct(C) ->
    (C >= 16#2000 andalso C =< 16#2BFF)        % punctuation, symbols, arrows
        orelse (C >= 16#3000 andalso C =< 16#303F)  % CJK punctuation
        orelse (C >= 16#FE10 andalso C =< 16#FE6F)
        orelse (C >= 16#FF00 andalso C =< 16#FF65)  % full-width punctuation
        orelse (C >= 16#E000 andalso C =< 16#F8FF)  % private use
        orelse (C >= 16#1F000 andalso C =< 16#1FAFF) % emoji
        orelse (C >= 16#FFF0 andalso C =< 16#FFFF).

%% At most MaxBytes bytes of Bin, never cutting a UTF-8 sequence.
utf8_prefix(Bin, MaxBytes) when byte_size(Bin) =< MaxBytes -> Bin;
utf8_prefix(Bin, MaxBytes) -> back(Bin, MaxBytes).

back(_Bin, 0) -> <<>>;
back(Bin, At) ->
    case binary:at(Bin, At) of
        B when B band 16#C0 =:= 16#80 -> back(Bin, At - 1);
        _ -> binary:part(Bin, 0, At)
    end.

sha1_hex(Bin) ->
    binary:encode_hex(crypto:hash(sha, Bin), lowercase).

%% A workspace id as Kozo makes them: letters, digits, `_` and `-`.
ws_id_ok(<<>>) -> false;
ws_id_ok(Id) ->
    lists:all(fun(C) ->
                  (C >= $a andalso C =< $z) orelse (C >= $A andalso C =< $Z)
                      orelse (C >= $0 andalso C =< $9) orelse C =:= $_ orelse C =:= $-
              end, binary_to_list(Id)).

%% At most MaxBytes bytes of space-separated words, cut after a whole word.
cap_words(Words, MaxBytes) when byte_size(Words) =< MaxBytes -> Words;
cap_words(Words, MaxBytes) ->
    Cut = binary:part(Words, 0, MaxBytes + 1),
    case binary:matches(Cut, <<" ">>) of
        [] -> <<>>;
        Spaces ->
            {At, _} = lists:last(Spaces),
            binary:part(Cut, 0, At)
    end.

%% A line on stderr (never stdout: that is the audit log).
warn(Message) -> io:format(standard_error, "~ts~n", [Message]), nil.

monotonic_ms() -> erlang:monotonic_time(millisecond).
