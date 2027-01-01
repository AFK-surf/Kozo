%% The guest side of `kozo:r2/1`, the Workers host driver that puts Kozo's instance storage in
%% an R2 bucket (workers/host/r2-driver.ts). One port per exchange; frames as in beamc's
%% frame protocol v1 (beamc_wasm_frame), credit in both directions:
%%
%% guest -> host  01 CALL   <<1, RecvWin:32, Op:str, Args:kv>>
%%                02 DATA   <<2, Data/binary>>   (put and upload bodies, within host credit)
%%                03 END    <<3>>                (the end of a put body)
%%                04 COMMIT <<4, Key:str>>       (an upload becomes the object Key)
%%                0F CREDIT <<16#0F, Bytes:32>>
%% host -> guest  81 REPLY  <<16#81, Meta:kv>>   (terminal)
%%                82 DATA   <<16#82, Data/binary>> * then 83 END (terminal): get, list
%%                8F CREDIT <<16#8F, Bytes:32>>  (for a put or upload body)
%%                FF ERROR  <<255, Reason:str, Message:str>> (terminal)
%%
%% Ops: head {key}, get {key, offset, length}, list {prefix, delimiter, cursor, limit},
%% put {key, size} + body, delete {key}, upload {} + body + COMMIT. Closing an upload's port
%% (abort, or its owner's exit) makes the host abort it: nothing becomes visible.
%% Bytes never sit whole in the guest beyond what the caller holds: bodies stream in frames
%% of at most 64 KiB within the receiver's credit.
-module(kozo_r2_ffi).
-export([head/1, get/3, get_versioned/1, list/4, put/2, put_conditional/4, delete/1,
         upload_open/1, upload_write/2, upload_commit/2, upload_abort/1]).

-define(NAME, "kozo:r2/1").
-define(CALL, 1).
-define(DATA, 2).
-define(END, 3).
-define(COMMIT, 4).
-define(REPLY, 16#81).
-define(HOST_DATA, 16#82).
-define(HOST_END, 16#83).
-define(ERROR, 16#FF).
-define(WINDOW, 262144).
-define(CHUNK, 65535).
-define(TIMEOUT, 120000).

%% {ok, {Size, MtimeMs}} | {error, Why}
head(Key) ->
    case call(<<"head">>, [{<<"key">>, Key}]) of
        {ok, Meta} -> {ok, {int(<<"size">>, Meta), int(<<"mtime">>, Meta)}};
        Error -> Error
    end.

%% At most Length bytes from Offset (Length < 0: all of it). {ok, Bin} | {error, Why}
get(Key, Offset, Length) ->
    call_data(<<"get">>, [{<<"key">>, Key}, {<<"offset">>, integer_to_binary(Offset)},
                          {<<"length">>, integer_to_binary(Length)}]).

%% Get the HTTP ETag from the response that supplies the record bytes.
get_versioned(Key) ->
    with_port(fun(Port) ->
        Args = [{<<"key">>, Key}, {<<"versioned">>, <<"1">>}],
        case command(Port, [<<?CALL, ?WINDOW:32>>, beamc_wasm_frame:str(<<"get">>),
                            beamc_wasm_frame:kv(Args)]) of
            ok ->
                case reply(Port) of
                    {ok, [{<<"etag">>, Etag}]} when Etag =/= <<>> ->
                        case collect(Port, []) of
                            {ok, Bytes} -> {ok, {Bytes, Etag}};
                            Error -> Error
                        end;
                    {ok, _} -> {error, {io, <<"R2 GET omitted the object's ETag">>}};
                    Error -> Error
                end;
            {error, Reason} -> port_error(Reason)
        end
    end).

%% One page: {ok, {[{Key, Size, MtimeMs}], [Prefix], Cursor | <<>>}} | {error, Why}
list(Prefix, Delimited, Cursor, Limit) ->
    Args = [{<<"prefix">>, Prefix}, {<<"limit">>, integer_to_binary(Limit)}]
        ++ [{<<"delimiter">>, <<"/">>} || Delimited]
        ++ [{<<"cursor">>, Cursor} || Cursor =/= <<>>],
    case call_data(<<"list">>, Args) of
        {ok, Bin} -> {ok, parse_list(Bin, [], [], <<>>)};
        Error -> Error
    end.

%% <<1, Key:str, Size:str, Mtime:str>> an object, <<2, Prefix:str>> a folder, <<3, Cursor:str>>.
parse_list(<<>>, Objects, Prefixes, Cursor) ->
    {lists:reverse(Objects), lists:reverse(Prefixes), Cursor};
parse_list(<<1, Rest0/binary>>, O, P, C) ->
    {Key, Rest1} = beamc_wasm_frame:decode_str(Rest0),
    {Size, Rest2} = beamc_wasm_frame:decode_str(Rest1),
    {Mtime, Rest} = beamc_wasm_frame:decode_str(Rest2),
    parse_list(Rest, [{Key, binary_to_integer(Size), binary_to_integer(Mtime)} | O], P, C);
parse_list(<<2, Rest0/binary>>, O, P, C) ->
    {Prefix, Rest} = beamc_wasm_frame:decode_str(Rest0),
    parse_list(Rest, O, [Prefix | P], C);
parse_list(<<3, Rest0/binary>>, O, P, _) ->
    {Cursor, Rest} = beamc_wasm_frame:decode_str(Rest0),
    parse_list(Rest, O, P, Cursor).

%% Replace the object Key with Data: {ok, nil} | {error, Why}
put(Key, Data) ->
    put(Key, Data, []).

put_conditional(Key, Header, Version, Data) ->
    put(Key, Data, [{<<"condition">>, Header}, {<<"version">>, Version}]).

put(Key, Data, Conditions) ->
    Size = iolist_size(Data),
    with_port(fun(Port) ->
        Args = [{<<"key">>, Key}, {<<"size">>, integer_to_binary(Size)} | Conditions],
        case command(Port, [<<?CALL, 0:32>>, beamc_wasm_frame:str(<<"put">>),
                            beamc_wasm_frame:kv(Args)]) of
            ok ->
                case send_body(Port, iolist_to_binary(Data)) of
                    ok -> finish_put(Port);
                    Error -> Error
                end;
            {error, Reason} -> port_error(Reason)
        end
    end).

finish_put(Port) ->
    case command(Port, <<?END>>) of
        ok ->
            case reply(Port) of
                {ok, _} -> {ok, nil};
                Error -> Error
            end;
        {error, Reason} -> port_error(Reason)
    end.

port_error(Reason) ->
    {error, {io, iolist_to_binary(io_lib:format("~p", [Reason]))}}.

%% {ok, nil} | {error, Why}; a missing object is fine.
delete(Key) ->
    case call(<<"delete">>, [{<<"key">>, Key}]) of
        {ok, _} -> {ok, nil};
        Error -> Error
    end.

%% A streamed write: bytes go to the host as they come, nothing is visible until commit.
%% As with the S3 storage, a process of its own holds the port, so the handle may be used
%% from any one process at a time, and the exit of the process that opened it aborts the
%% upload. {ok, Handle} | {error, Why}
upload_open(Tmp) ->
    Owner = self(),
    Ref = make_ref(),
    Pid = spawn(fun() ->
        case beamc_wasm_port:open(?NAME) of
            {ok, Port} ->
                ok = command(Port, [<<?CALL, 0:32>>, beamc_wasm_frame:str(<<"upload">>),
                                    beamc_wasm_frame:kv([{<<"tmp">>, Tmp}])]),
                Owner ! {Ref, ok},
                holder(Port, erlang:monitor(process, Owner));
            {error, Reason} ->
                Owner ! {Ref, {error, {io, atom_to_binary(Reason)}}}
        end
    end),
    receive
        {Ref, ok} -> {ok, Pid};
        {Ref, Error} -> Error
    end.

upload_write(Pid, Data) -> ask(Pid, {write, Data}).

upload_commit(Pid, Key) -> ask(Pid, {commit, Key}).

upload_abort(Pid) ->
    _ = ask(Pid, abort),
    nil.

ask(Pid, Command) ->
    Ref = erlang:monitor(process, Pid),
    Pid ! {self(), Ref, Command},
    receive
        {Ref, Answer} ->
            erlang:demonitor(Ref, [flush]),
            Answer;
        {'DOWN', Ref, process, Pid, _} ->
            {error, {io, <<"the upload handle is finished">>}}
    end.

%% The handle's process: it ends with the handle (commit or abort), or with the opener.
holder(Port, Owner) ->
    receive
        {From, Ref, {write, Data}} ->
            case send_body(Port, iolist_to_binary(Data)) of
                ok ->
                    From ! {Ref, {ok, nil}},
                    holder(Port, Owner);
                Error ->
                    close(Port),
                    From ! {Ref, Error}
            end;
        {From, Ref, {commit, Key}} ->
            Answer = case command(Port, [<<?COMMIT>>, beamc_wasm_frame:str(Key)]) of
                         ok -> case reply(Port) of {ok, _} -> {ok, nil}; E -> E end;
                         {error, Reason} -> {error, {io, iolist_to_binary(io_lib:format("~p", [Reason]))}}
                     end,
            close(Port),
            From ! {Ref, Answer};
        {From, Ref, abort} ->
            close(Port),
            From ! {Ref, ok};
        {'DOWN', Owner, process, _, _} ->
            close(Port);
        {'DOWN', _, port, Port, _} ->
            %% The host gave up on the upload: every later call is an error.
            beamc_wasm_port:finish(Port, ok),
            failed(Owner)
    end.

failed(Owner) ->
    receive
        {From, Ref, abort} -> From ! {Ref, ok};
        {From, Ref, _} ->
            From ! {Ref, {error, {io, <<"the upload failed in the storage">>}}},
            failed(Owner);
        {'DOWN', Owner, process, _, _} -> ok
    end.

%% ---- plumbing ------------------------------------------------------------------------

call(Op, Args) ->
    with_port(fun(Port) ->
        ok = command(Port, [<<?CALL, 0:32>>, beamc_wasm_frame:str(Op), beamc_wasm_frame:kv(Args)]),
        reply(Port)
    end).

call_data(Op, Args) ->
    with_port(fun(Port) ->
        ok = command(Port, [<<?CALL, ?WINDOW:32>>, beamc_wasm_frame:str(Op),
                            beamc_wasm_frame:kv(Args)]),
        collect(Port, [])
    end).

with_port(Fun) ->
    case beamc_wasm_port:open(?NAME) of
        {ok, Port} ->
            try Fun(Port) after close(Port) end;
        {error, Reason} ->
            {error, {io, atom_to_binary(Reason)}}
    end.

close(Port) -> beamc_wasm_port:close(Port).

command(Port, Frame) ->
    case beamc_wasm_port:command(Port, Frame) of
        ok -> ok;
        {error, Reason} -> {error, Reason}
    end.

reply(Port) ->
    receive
        {Port, {data, <<?REPLY, Rest/binary>>}} ->
            {Meta, _} = beamc_wasm_frame:decode_kv(Rest),
            {ok, Meta};
        {Port, {data, <<?ERROR, Body/binary>>}} ->
            failure(beamc_wasm_frame:decode_error(Body));
        {Port, {data, <<16#8F, Bytes:32>>}} ->
            beamc_wasm_port:add_credit(Port, Bytes),
            reply(Port);
        {'DOWN', _, port, Port, Reason} ->
            {error, {io, iolist_to_binary(io_lib:format("the storage port ended: ~p", [Reason]))}}
    after ?TIMEOUT ->
        {error, {io, <<"the storage did not answer in time">>}}
    end.

collect(Port, Acc) ->
    receive
        {Port, {data, <<?HOST_DATA, Data/binary>>}} ->
            case beamc_wasm_port:grant(Port, beamc_wasm_port:frame_cost(byte_size(Data))) of
                ok -> collect(Port, [Data | Acc]);
                {error, Reason} -> {error, {io, iolist_to_binary(io_lib:format("~p", [Reason]))}}
            end;
        {Port, {data, <<?HOST_END>>}} ->
            {ok, iolist_to_binary(lists:reverse(Acc))};
        {Port, {data, <<?ERROR, Body/binary>>}} ->
            failure(beamc_wasm_frame:decode_error(Body));
        {'DOWN', _, port, Port, Reason} ->
            {error, {io, iolist_to_binary(io_lib:format("the storage port ended: ~p", [Reason]))}}
    after ?TIMEOUT ->
        {error, {io, <<"the storage did not answer in time">>}}
    end.

%% Data within the host's credit, in frames of at most 64 KiB.
send_body(_Port, <<>>) -> ok;
send_body(Port, Data) ->
    case beamc_wasm_port:await_credit(Port, ?TIMEOUT) of
        {ok, _} ->
            N = beamc_wasm_port:take_credit(Port, min(?CHUNK, byte_size(Data))),
            <<Chunk:N/binary, Rest/binary>> = Data,
            case command(Port, [?DATA, Chunk]) of
                ok -> send_body(Port, Rest);
                {error, Reason} -> {error, {io, iolist_to_binary(io_lib:format("~p", [Reason]))}}
            end;
        timeout ->
            {error, {io, <<"the storage took no more bytes in time">>}};
        {error, Why} ->
            failure(Why)
    end.

failure({error, {Reason, Message}}) -> failure({Reason, Message});
failure({<<"not_found">>, _}) -> {error, not_found};
failure({<<"precondition_failed">>, _}) -> {error, precondition_failed};
failure({Reason, Message}) when is_binary(Reason) ->
    {error, {io, <<Reason/binary, ": ", Message/binary>>}};
failure(Other) ->
    {error, {io, iolist_to_binary(io_lib:format("~p", [Other]))}}.

int(Key, Meta) ->
    case lists:keyfind(Key, 1, Meta) of
        {_, V} -> binary_to_integer(V);
        false -> 0
    end.
