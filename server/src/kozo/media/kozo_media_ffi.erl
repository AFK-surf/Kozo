-module(kozo_media_ffi).
-export([find/2, zip_entries/2, zip_read/3, zip_create/1, zip_range_directory/3, zip_fold_directory/6, zip_range_fold/6, portable_name/1, next_media_link/1]).

%% Byte offset of the first Pattern in Bin.
find(Bin, Pattern) ->
    case binary:match(Bin, Pattern) of
        {At, _} -> {ok, At};
        nomatch -> {error, nil}
    end.

%% An archive can be unpacked on a case-insensitive filesystem. Reject
%% names that would alias canonically equivalent or casefolded paths.
portable_name(Name) ->
    unicode:characters_to_nfc_binary(string:casefold(Name)).

%% Split at a Markdown image opener outside code spans and escapes. The
%% caller has already skipped fenced code and raw blocks.
next_media_link(Bin) ->
    next_media_link(Bin, 0).

next_media_link(Bin, At) when At >= byte_size(Bin) ->
    {error, nil};
next_media_link(Bin, At) ->
    Scope = {scope, {At, byte_size(Bin) - At}},
    case binary:match(Bin, [<<"![">>, <<"`">>, <<92>>], [Scope]) of
        {Start, 2} ->
            <<Prefix:Start/binary, _:2/binary, Rest/binary>> = Bin,
            {ok, {Prefix, Rest}};
        {Start, 1} ->
            case binary:at(Bin, Start) of
                92 -> next_media_link(Bin, Start + 2);
                96 ->
                    Stop = ticks_end(Bin, Start + 1),
                    case closing_ticks(Bin, Stop, Stop - Start) of
                        nomatch -> next_media_link(Bin, Stop);
                        End -> next_media_link(Bin, End)
                    end
            end;
        nomatch -> {error, nil}
    end.

ticks_end(Bin, At) when At >= byte_size(Bin) -> At;
ticks_end(Bin, At) ->
    case binary:at(Bin, At) of
        96 -> ticks_end(Bin, At + 1);
        _ -> At
    end.

closing_ticks(Bin, At, _) when At >= byte_size(Bin) -> nomatch;
closing_ticks(Bin, At, Size) ->
    case binary:match(Bin, <<"`">>, [{scope, {At, byte_size(Bin) - At}}]) of
        {Start, 1} ->
            Stop = ticks_end(Bin, Start + 1),
            case Stop - Start of
                Size -> Stop;
                _ -> closing_ticks(Bin, Stop, Size)
            end;
        nomatch -> nomatch
    end.

%% --- reading a ZIP archive, bounded ---------------------------------------------
%% OTP's `zip` inflates a whole member before anyone can look at its size, so one small
%% archive can ask for gigabytes.  This reader takes the directory from the archive's
%% end and inflates a member in pieces, giving up as soon as it passes the limit.

-define(EOCD, 16#06054b50).
-define(CENTRAL, 16#02014b50).
-define(LOCAL, 16#04034b50).

%% {ok, [{Name, Method, Crc, CompressedSize, Size, LocalHeaderOffset}]} in archive order.
zip_entries(Bin, MaxEntries) ->
    try
        Eocd = eocd(Bin, byte_size(Bin) - 22, max(0, byte_size(Bin) - 22 - 65535)),
        <<_:Eocd/binary, ?EOCD:32/little, Disk:16/little, CdDisk:16/little, _:16,
          Count:16/little, CdSize:32/little, CdOffset:32/little, _/binary>> = Bin,
        if
            Disk =/= 0; CdDisk =/= 0 -> {error, <<"a multi-part archive">>};
            Count =:= 16#FFFF; CdSize =:= 16#FFFFFFFF; CdOffset =:= 16#FFFFFFFF ->
                {error, <<"a ZIP64 archive">>};
            Count > MaxEntries -> {error, <<"too many entries">>};
            true ->
                <<_:CdOffset/binary, Central:CdSize/binary, _/binary>> = Bin,
                central(Central, Count, [])
        end
    catch
        throw:Reason -> {error, Reason};
        error:_ -> {error, <<"not a ZIP archive">>}
    end.

eocd(_Bin, At, Min) when At < Min; At < 0 -> throw(<<"not a ZIP archive">>);
eocd(Bin, At, Min) ->
    case Bin of
        <<_:At/binary, ?EOCD:32/little, _/binary>> -> At;
        _ -> eocd(Bin, At - 1, Min)
    end.

central(_Rest, 0, Acc) -> {ok, lists:reverse(Acc)};
central(<<?CENTRAL:32/little, _Made:16, _Need:16, Flags:16/little, Method:16/little,
          _Time:16, _Date:16, Crc:32/little, Comp:32/little, Size:32/little,
          NameLen:16/little, ExtraLen:16/little, CommentLen:16/little, _DiskStart:16,
          _Internal:16, _External:32, Offset:32/little,
          Name:NameLen/binary, _:ExtraLen/binary, _:CommentLen/binary, Rest/binary>>,
        Left, Acc) ->
    if
        Flags band 1 =:= 1 -> throw(<<"an encrypted archive">>);
        Comp =:= 16#FFFFFFFF; Size =:= 16#FFFFFFFF; Offset =:= 16#FFFFFFFF ->
            throw(<<"a ZIP64 archive">>);
        true -> central(Rest, Left - 1, [{entry, name(Name), Method, Crc, Comp, Size, Offset} | Acc])
    end;
central(_, _, _) -> throw(<<"a damaged ZIP directory">>).

%% UTF-8 when it is, else read as Latin-1 (which every byte string is).
name(Name) ->
    case unicode:characters_to_binary(Name, utf8, utf8) of
        Name -> Name;
        _ -> unicode:characters_to_binary(Name, latin1, utf8)
    end.

%% The bytes of one entry, or {error, too_large_entry} past Max, or {error, damaged_entry}.
zip_read(Bin, {entry, _Name, Method, Crc, Comp, _Size, Offset}, Max) ->
    try
        <<_:Offset/binary, ?LOCAL:32/little, _:22/binary, NameLen:16/little,
          ExtraLen:16/little, _:NameLen/binary, _:ExtraLen/binary, Data:Comp/binary,
          _/binary>> = Bin,
        Out = case Method of
            0 when Comp > Max -> throw(too_large_entry);
            0 -> Data;
            8 -> inflate(Data, Max);
            _ -> throw(unsupported)
        end,
        case erlang:crc32(Out) of
            Crc -> {ok, Out};
            _ -> {error, damaged_entry}
        end
    catch
        throw:Why -> {error, Why};
        error:_ -> {error, damaged_entry}
    end.

inflate(Data, Max) ->
    Z = zlib:open(),
    try
        ok = zlib:inflateInit(Z, -15),
        inflate_loop(Z, zlib:safeInflate(Z, Data), [], 0, Max)
    after
        zlib:close(Z)
    end.

inflate_loop(Z, {Status, Output}, Acc, Size, Max) ->
    Size1 = Size + iolist_size(Output),
    if
        Size1 > Max -> throw(too_large_entry);
        Status =:= continue -> inflate_loop(Z, zlib:safeInflate(Z, []), [Acc, Output], Size1, Max);
        Status =:= finished -> iolist_to_binary([Acc, Output]);
        true -> throw(damaged_entry)
    end.

%% The same ZIP32 directory and members, read by bounded ranges. Directory
%% names are small metadata; member data leaves the inflater on each step.
%% Host frames remain 64 KiB; one range operation can assemble bounded
%% input from several frames without a separate remote GET per frame.
-define(RANGE_BYTES, 1048576).

zip_range_directory(Length, Reader, MaxEntries) ->
    try
        TailAt = max(0, Length - 65557),
        Tail = source_bytes(Reader, TailAt, Length - TailAt),
        End = range_eocd(Tail, byte_size(Tail) - 22),
        <<_:End/binary, ?EOCD:32/little, Disk:16/little, CdDisk:16/little,
          Here:16/little, Count:16/little, CdSize:32/little, CdAt:32/little,
          _/binary>> = Tail,
        EndAt = TailAt + End,
        if
            Disk =/= 0; CdDisk =/= 0; Here =/= Count -> invalid_zip(<<"a multi-part archive">>);
            true -> ok
        end,
        {Start, Size, Total, CentralEnd} =
            if
                Count =:= 16#FFFF; CdSize =:= 16#FFFFFFFF; CdAt =:= 16#FFFFFFFF ->
                    zip64_directory(Reader, EndAt);
                true ->
                    {CdAt, CdSize, Count, EndAt}
            end,
        if
            Total > MaxEntries -> invalid_zip(<<"too many entries">>);
            Start + Size =/= CentralEnd; Total * 46 > Size ->
                invalid_zip(<<"invalid ZIP directory position">>);
            true -> {ok, {Start, CentralEnd, Total}}
        end
    catch
        throw:{read_storage, Reason} -> {error, {read_storage_error, Reason}};
        throw:{invalid_zip, _} = Error -> {error, Error};
        error:_ -> {error, {invalid_zip, <<"a damaged ZIP directory">>}}
    end.

range_eocd(_, At) when At < 0 -> invalid_zip(<<"not a ZIP archive">>);
range_eocd(Bin, At) ->
    case Bin of
        <<_:At/binary, ?EOCD:32/little, _:16/binary, Comment:16/little, _:Comment/binary>> -> At;
        _ -> range_eocd(Bin, At - 1)
    end.

zip64_directory(Reader, EndAt) ->
    Locator = EndAt - 20,
    true = Locator >= 0,
    <<16#07064b50:32/little, 0:32, Zip64At:64/little, 1:32/little>> =
        source_bytes(Reader, Locator, 20),
    true = Zip64At + 56 =< Locator,
    <<16#06064b50:32/little, RecordSize:64/little, _:32,
      0:32, 0:32, SameCount:64/little, Count:64/little,
      Size:64/little, Offset:64/little>> = source_bytes(Reader, Zip64At, 56),
    true = SameCount =:= Count andalso Zip64At + 12 + RecordSize =:= Locator,
    {Offset, Size, Count, Zip64At}.

zip_fold_directory(Reader, Start, End, Count, State, Sink) ->
    try
        {ok, range_central(Reader, Start, End, Count, {0, <<>>}, State, Sink)}
    catch
        throw:{invalid_zip, Reason} -> {error, {broken, {not_zip, Reason}}};
        throw:{read_storage, _} = Error -> {error, Error};
        throw:{sink, _} = Error -> {error, Error};
        error:_ -> {error, {broken, {not_zip, <<"a damaged ZIP directory">>}}}
    end.

range_central(_Reader, End, End, 0, _, State, _) -> State;
range_central(_, _, _, 0, _, _, _) -> invalid_zip(<<"wrong ZIP directory size">>);
range_central(Reader, At, End, Left, Window, State, Sink) ->
    {Header, HeaderWindow} = window(Reader, At, 46, End, Window),
    <<?CENTRAL:32/little, _Made:16, _Need:16, Flags:16/little, Method:16/little,
      _Time:16, _Date:16, Crc:32/little, Comp:32/little, Size:32/little,
      NameLen:16/little, ExtraLen:16/little, CommentLen:16/little, Disk:16/little,
      _Internal:16, _External:32, Offset:32/little>> = Header,
    Next = At + 46 + NameLen + ExtraLen + CommentLen,
    if
        (Flags band 1) =/= 0 -> invalid_zip(<<"an encrypted archive">>);
        Disk =/= 0 -> invalid_zip(<<"a multi-part archive">>);
        Next > End -> invalid_zip(<<"invalid ZIP directory entry">>);
        true ->
            {Name, NameWindow} = window(Reader, At + 46, NameLen, End, HeaderWindow),
            {ActualSize, ActualComp, ActualOffset, FinalWindow} =
                case Size =:= 16#FFFFFFFF orelse Comp =:= 16#FFFFFFFF orelse Offset =:= 16#FFFFFFFF of
                    true ->
                        {Extra, ExtraWindow} = window(Reader, At + 46 + NameLen, ExtraLen, End, NameWindow),
                        Payload = find_zip64(Extra),
                        {LargeSize, AfterSize} = zip64_value(Size, Payload),
                        {LargeComp, AfterComp} = zip64_value(Comp, AfterSize),
                        {LargeOffset, _} = zip64_value(Offset, AfterComp),
                        {LargeSize, LargeComp, LargeOffset, ExtraWindow};
                    false -> {Size, Comp, Offset, NameWindow}
                end,
            Entry = {entry, binary:copy(name(Name)), Method, Crc, ActualComp, ActualSize, ActualOffset},
            case Sink(State, At, Entry) of
                {ok, Updated} ->
                    range_central(Reader, Next, End, Left - 1, FinalWindow, Updated, Sink);
                {error, Error} -> throw({sink, Error})
            end
    end.

find_zip64(<<1:16/little, Len:16/little, Data:Len/binary, _/binary>>) -> Data;
find_zip64(<<_:16, Len:16/little, _:Len/binary, Rest/binary>>) -> find_zip64(Rest);
find_zip64(_) -> invalid_zip(<<"missing ZIP64 entry metadata">>).

zip64_value(16#FFFFFFFF, <<Value:64/little, Rest/binary>>) -> {Value, Rest};
zip64_value(16#FFFFFFFF, _) -> invalid_zip(<<"short ZIP64 entry metadata">>);
zip64_value(Value, Rest) -> {Value, Rest}.

window(_, At, Len, _, {Start, Bytes} = Window)
    when At >= Start, At + Len =< Start + byte_size(Bytes) ->
    {binary:part(Bytes, At - Start, Len), Window};
window(Reader, At, Len, End, _) when At + Len =< End ->
    Bytes = source_bytes(Reader, At, min(?RANGE_BYTES, End - At)),
    {binary:part(Bytes, 0, Len), {At, Bytes}};
window(_, _, _, _, _) -> invalid_zip(<<"truncated ZIP directory">>).

source_bytes(Reader, At, Len) ->
    case Reader(At, Len) of
        {ok, Bytes} when byte_size(Bytes) =:= Len -> Bytes;
        {ok, _} -> throw({read_storage, {io_error, <<"short ZIP source read">>}});
        {error, Error} -> throw({read_storage, Error})
    end.

invalid_zip(Reason) -> throw({invalid_zip, Reason}).

zip_range_fold(Reader, DirectoryAt, Entry, Max, Initial, Sink) ->
    {entry, Name, Method, ExpectedCrc, Comp, Size, At} = Entry,
    try
        if Size > Max -> throw(too_large); true -> ok end,
        true = At + 30 =< DirectoryAt,
        <<?LOCAL:32/little, _Version:16, Flags:16/little, Method:16/little,
          _:16/binary, NameLen:16/little, ExtraLen:16/little>> = source_bytes(Reader, At, 30),
        0 = Flags band 1,
        DataAt = At + 30 + NameLen + ExtraLen,
        true = DataAt + Comp =< DirectoryAt,
        Name = name(source_bytes(Reader, At + 30, NameLen)),
        State = {Initial, Sink, 0, Size, 0},
        {Result, _, Size, _, ExpectedCrc} =
            case Method of
                0 when Comp =:= Size -> stored_fold(Reader, DataAt, Comp, State);
                8 -> deflated_fold(Reader, DataAt, Comp, State);
                _ -> throw(damaged)
            end,
        {ok, Result}
    catch
        throw:too_large -> {error, {broken, too_large}};
        throw:damaged -> {error, {broken, {damaged, Name}}};
        throw:{read_storage, _} = Error -> {error, Error};
        throw:{sink, _} = Error -> {error, Error};
        error:_ -> {error, {broken, {damaged, Name}}}
    end.

stored_fold(_, _, 0, State) -> State;
stored_fold(Reader, At, Remaining, State) ->
    Take = min(?RANGE_BYTES, Remaining),
    Next = deliver(source_bytes(Reader, At, Take), State),
    stored_fold(Reader, At + Take, Remaining - Take, Next).

deflated_fold(Reader, At, Comp, State) ->
    Z = zlib:open(),
    try
        ok = zlib:inflateInit(Z, -15, error),
        Next = deflated_input(Reader, At, Comp, Z, State),
        ok = zlib:inflateEnd(Z),
        Next
    after
        zlib:close(Z)
    end.

deflated_input(_, _, 0, _, State) -> State;
deflated_input(Reader, At, Remaining, Z, State) ->
    Take = min(?RANGE_BYTES, Remaining),
    Next = deflated_output(Z, zlib:safeInflate(Z, source_bytes(Reader, At, Take)), State),
    deflated_input(Reader, At + Take, Remaining - Take, Z, Next).

deflated_output(Z, {Status, Chunks}, State) ->
    Next = lists:foldl(fun deliver/2, State, Chunks),
    case Status of
        continue -> deflated_output(Z, zlib:safeInflate(Z, []), Next);
        finished -> Next
    end.

deliver(Bytes, {Value, Sink, Out, Size, Crc}) ->
    NewSize = Out + byte_size(Bytes),
    if
        NewSize > Size -> throw(damaged);
        Bytes =:= <<>> -> {Value, Sink, Out, Size, Crc};
        true ->
            case Sink(Value, Bytes) of
                {ok, Next} -> {Next, Sink, NewSize, Size, erlang:crc32(Crc, Bytes)};
                {error, Error} -> throw({sink, Error})
            end
    end.

%% [{Name, Bytes}] -> archive bytes, names stored as UTF-8.
zip_create(Files) ->
    Members = [{unicode:characters_to_list(Name), Bytes} || {Name, Bytes} <- Files],
    case zip:create("kozo.zip", Members, [memory]) of
        {ok, {_, Bin}} -> {ok, Bin};
        {error, Reason} -> {error, unicode:characters_to_binary(io_lib:format("~tp", [Reason]))}
    end.
