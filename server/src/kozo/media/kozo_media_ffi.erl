-module(kozo_media_ffi).
-export([find/2, zip_entries/2, zip_read/3, zip_create/1]).

%% Byte offset of the first Pattern in Bin.
find(Bin, Pattern) ->
    case binary:match(Bin, Pattern) of
        {At, _} -> {ok, At};
        nomatch -> {error, nil}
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

%% [{Name, Bytes}] -> archive bytes, names stored as UTF-8.
zip_create(Files) ->
    Members = [{unicode:characters_to_list(Name), Bytes} || {Name, Bytes} <- Files],
    case zip:create("kozo.zip", Members, [memory]) of
        {ok, {_, Bin}} -> {ok, Bin};
        {error, Reason} -> {error, unicode:characters_to_binary(io_lib:format("~tp", [Reason]))}
    end.
