-module(skir_rpc_h2_conn).
-export([
    start_server/5,
    start_server/6,
    start_client/4,
    open_stream/3,
    send_headers/4,
    send_data/4,
    reset_stream/3,
    send_goaway/1,
    close/1,
    get_stats/1
]).

-define(PREFACE, <<"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n">>).

-define(FRAME_DATA, 0).
-define(FRAME_HEADERS, 1).
-define(FRAME_PRIORITY, 2).
-define(FRAME_RST_STREAM, 3).
-define(FRAME_SETTINGS, 4).
-define(FRAME_PING, 6).
-define(FRAME_GOAWAY, 7).
-define(FRAME_WINDOW_UPDATE, 8).
-define(FRAME_CONTINUATION, 9).

-define(FLAG_END_STREAM, 16#01).
-define(FLAG_ACK, 16#01).
-define(FLAG_END_HEADERS, 16#04).
-define(FLAG_PADDED, 16#08).
-define(FLAG_PRIORITY, 16#20).

-define(ERR_NO_ERROR, 16#00).
-define(ERR_REFUSED_STREAM, 16#07).
-define(ERR_ENHANCE_YOUR_CALM, 16#0B).

-define(LOCAL_WINDOW_SIZE, 1048576).
-define(DEFAULT_MAX_CONCURRENT_STREAMS, 256).
-define(RAPID_RESET_WINDOW_MS, 10000).
-define(MAX_H2_HEADER_BLOCK_BYTES, 65536).

-record(stream, {
    id :: pos_integer(),
    chan :: pid(),
    send_win :: integer(),
    send_queue = queue:new() :: queue:queue({binary(), boolean()}),
    headers_received = false :: boolean(),
    local_closed = false :: boolean(),
    remote_closed = false :: boolean()
}).

-record(state, {
    role :: server | client,
    transport :: gen_tcp | ssl,
    socket :: any(),
    buf = <<>> :: binary(),
    preface_done = false :: boolean(),
    hpack_enc :: any(),
    hpack_dec :: any(),
    next_stream_id = 1 :: pos_integer(),
    last_peer_stream_id = 0 :: non_neg_integer(),
    streams = #{} :: #{pos_integer() => #stream{}},
    conn_send_win = 65535 :: integer(),
    peer_initial_window_size = 65535 :: integer(),
    peer_max_frame_size = 16384 :: pos_integer(),
    peer_max_concurrent_streams = 100 :: pos_integer(),
    draining = false :: boolean(),
    closed = false :: boolean(),
    pending_headers = undefined :: undefined | {pos_integer(), boolean(), binary()},
    on_stream :: undefined | fun((pid(), pos_integer(), [{binary(), binary()}], pid(), any()) -> any()),
    peer_cert :: any(),
    on_close :: undefined | fun(() -> any()),
    keepalive_interval_ms = undefined :: undefined | pos_integer(),
    keepalive_timeout_ms = 5000 :: pos_integer(),
    ping_timer = undefined :: undefined | reference(),
    ping_deadline_timer = undefined :: undefined | reference(),
    local_max_concurrent_streams = ?DEFAULT_MAX_CONCURRENT_STREAMS :: pos_integer(),
    max_rapid_resets = 512 :: pos_integer(),
    rst_window_start_ms = 0 :: integer(),
    rst_count = 0 :: non_neg_integer(),
    header_read_timeout_ms = 30000 :: non_neg_integer(),
    idle_timeout_ms = 60000 :: non_neg_integer(),
    preface_timer = undefined :: undefined | reference(),
    idle_timer = undefined :: undefined | reference()
}).

%% ============================================================================
%% Public API
%% ============================================================================

start_server(Transport, Socket, InitBuf, PeerCert, Callbacks) ->
    start_server(Transport, Socket, InitBuf, PeerCert, #{}, Callbacks).

start_server(Transport, Socket, InitBuf, PeerCert, Opts, {OnStream, OnClose}) ->
    MaxStreams = max(1, maps:get(max_concurrent_streams, Opts, ?DEFAULT_MAX_CONCURRENT_STREAMS)),
    MaxRapidResets =
        case maps:get(max_rapid_resets, Opts, 0) of
            N when is_integer(N), N > 0 -> N;
            _ -> max(MaxStreams * 2, 100)
        end,
    HeaderReadTimeoutMs = maps:get(header_read_timeout_ms, Opts, 30000),
    IdleTimeoutMs = maps:get(idle_timeout_ms, Opts, 60000),
    Pid = spawn(fun() ->
        State0 = #state{
            role = server,
            transport = Transport,
            socket = Socket,
            buf = InitBuf,
            preface_done = false,
            hpack_enc = skir_rpc_hpack:new(),
            hpack_dec = skir_rpc_hpack:new(),
            on_stream = OnStream,
            peer_cert = PeerCert,
            on_close = OnClose,
            local_max_concurrent_streams = MaxStreams,
            max_rapid_resets = MaxRapidResets,
            header_read_timeout_ms = HeaderReadTimeoutMs,
            idle_timeout_ms = IdleTimeoutMs
        },
        receive
            {socket_ready} ->
                send_initial_settings(State0),
                PrefTimer =
                    if
                        HeaderReadTimeoutMs > 0 ->
                            erlang:send_after(HeaderReadTimeoutMs, self(), preface_timeout);
                        true ->
                            undefined
                    end,
                set_active_once(Transport, Socket),
                State1 = process_buf(State0#state{preface_timer = PrefTimer}),
                State2 = refresh_idle_timer(State1),
                loop(State2)
        end
    end),
    _ = Transport:controlling_process(Socket, Pid),
    Pid ! {socket_ready},
    Pid.

start_client(Transport, Socket, Opts, OnClose) ->
    KeepaliveInterval = maps:get(keepalive_interval_ms, Opts, undefined),
    KeepaliveTimeout = maps:get(keepalive_timeout_ms, Opts, 5000),
    Parent = self(),
    Ref = make_ref(),
    Pid = spawn(fun() ->
        State0 = #state{
            role = client,
            transport = Transport,
            socket = Socket,
            buf = <<>>,
            preface_done = true,
            hpack_enc = skir_rpc_hpack:new(),
            hpack_dec = skir_rpc_hpack:new(),
            next_stream_id = 1,
            on_close = OnClose,
            keepalive_interval_ms = KeepaliveInterval,
            keepalive_timeout_ms = KeepaliveTimeout
        },
        receive
            {socket_ready} ->
                case transport_send(Transport, Socket, ?PREFACE) of
                    ok ->
                        send_initial_settings(State0),
                        set_active_once(Transport, Socket),
                        State1 = schedule_keepalive(State0),
                        Parent ! {Ref, {ok, self()}},
                        loop(State1);
                    {error, Reason} ->
                        Parent ! {Ref, {error, Reason}}
                end
        end
    end),
    case Transport:controlling_process(Socket, Pid) of
        ok ->
            Pid ! {socket_ready},
            receive
                {Ref, Res} -> Res
            after 10000 ->
                {error, timeout}
            end;
        {error, Reason} ->
            {error, Reason}
    end.

open_stream(ConnPid, Headers, EndStream) ->
    Ref = make_ref(),
    MRef = monitor(process, ConnPid),
    ConnPid ! {open_stream, Headers, EndStream, self(), Ref},
    receive
        {Ref, Res} ->
            demonitor(MRef, [flush]),
            Res;
        {'DOWN', MRef, process, ConnPid, _} ->
            {error, closed}
    after 15000 ->
        demonitor(MRef, [flush]),
        {error, timeout}
    end.

send_headers(ConnPid, StreamId, Headers, EndStream) ->
    ConnPid ! {send_headers, StreamId, Headers, EndStream},
    ok.

send_data(ConnPid, StreamId, Bin, EndStream) ->
    ConnPid ! {send_data, StreamId, Bin, EndStream},
    ok.

reset_stream(ConnPid, StreamId, ErrorCode) ->
    ConnPid ! {reset_stream, StreamId, ErrorCode},
    ok.

send_goaway(ConnPid) ->
    ConnPid ! send_goaway,
    ok.

close(ConnPid) ->
    ConnPid ! close,
    ok.

get_stats(ConnPid) ->
    Ref = make_ref(),
    MRef = monitor(process, ConnPid),
    ConnPid ! {get_stats, self(), Ref},
    receive
        {Ref, Stats} ->
            demonitor(MRef, [flush]),
            {ok, Stats};
        {'DOWN', MRef, process, ConnPid, _} ->
            {error, closed}
    after 2000 ->
        demonitor(MRef, [flush]),
        {error, timeout}
    end.

%% ============================================================================
%% Main Loop
%% ============================================================================

loop(#state{closed = true} = State) ->
    cleanup(State);
loop(State = #state{transport = Transport, socket = Socket}) ->
    receive
        {tcp, Socket, Data} ->
            set_active_once(Transport, Socket),
            State1 = process_buf(State#state{buf = <<(State#state.buf)/binary, Data/binary>>}),
            loop(refresh_idle_timer(State1));
        {ssl, Socket, Data} ->
            set_active_once(Transport, Socket),
            State1 = process_buf(State#state{buf = <<(State#state.buf)/binary, Data/binary>>}),
            loop(refresh_idle_timer(State1));
        {tcp_closed, Socket} ->
            cleanup(State#state{closed = true});
        {ssl_closed, Socket} ->
            cleanup(State#state{closed = true});
        {tcp_error, Socket, _Reason} ->
            cleanup(State#state{closed = true});
        {ssl_error, Socket, _Reason} ->
            cleanup(State#state{closed = true});
        {open_stream, Headers, EndStream, From, Ref} ->
            State1 = handle_open_stream(Headers, EndStream, From, Ref, State),
            loop(State1);
        {send_headers, StreamId, Headers, EndStream} ->
            State1 = handle_send_headers(StreamId, Headers, EndStream, State),
            loop(refresh_idle_timer(State1));
        {send_data, StreamId, Bin, EndStream} ->
            State1 = handle_send_data(StreamId, Bin, EndStream, State),
            loop(refresh_idle_timer(State1));
        {reset_stream, StreamId, ErrorCode} ->
            State1 = handle_local_reset(StreamId, ErrorCode, State),
            loop(refresh_idle_timer(State1));
        send_goaway ->
            State1 = handle_send_goaway(State),
            loop(State1);
        {get_stats, From, Ref} ->
            Stats = #{
                active_streams => maps:size(State#state.streams),
                max_concurrent_streams => State#state.peer_max_concurrent_streams,
                draining => State#state.draining
            },
            From ! {Ref, Stats},
            loop(State);
        keepalive_ping ->
            State1 = handle_keepalive_ping(State),
            loop(State1);
        keepalive_timeout ->
            cleanup(State#state{closed = true});
        preface_timeout ->
            case State#state.preface_done of
                false -> cleanup(State#state{closed = true});
                true -> loop(State#state{preface_timer = undefined})
            end;
        idle_timeout ->
            case {State#state.role, maps:size(State#state.streams)} of
                {server, 0} ->
                    LastId = State#state.last_peer_stream_id,
                    Goaway = make_frame(?FRAME_GOAWAY, 0, 0, <<LastId:32, ?ERR_NO_ERROR:32>>),
                    _ = transport_send(Transport, Socket, Goaway),
                    cleanup(State#state{closed = true});
                _ ->
                    loop(State#state{idle_timer = undefined})
            end;
        close ->
            cleanup(State#state{closed = true})
    end.

cleanup(#state{
    transport = Transport,
    socket = Socket,
    streams = Streams,
    on_close = OnClose,
    ping_timer = PT,
    ping_deadline_timer = PDT,
    preface_timer = PrefT,
    idle_timer = IdleT
}) ->
    cancel_timer(PT),
    cancel_timer(PDT),
    cancel_timer(PrefT),
    cancel_timer(IdleT),
    maps:foreach(
        fun(_Id, #stream{chan = Chan}) ->
            skir_rpc_sys_ffi:chan_push(Chan, conn_closed),
            skir_rpc_sys_ffi:chan_close(Chan)
        end,
        Streams
    ),
    try Transport:close(Socket) catch _:_ -> ok end,
    case OnClose of
        undefined -> ok;
        Fun -> try Fun() catch _:_ -> ok end
    end,
    ok.

%% ============================================================================
%% Outbound Operations
%% ============================================================================

send_initial_settings(#state{transport = Transport, socket = Socket, local_max_concurrent_streams = MaxStreams}) ->
    %% SETTINGS: MAX_CONCURRENT_STREAMS, INITIAL_WINDOW_SIZE=1MB
    Payload = <<
        3:16, MaxStreams:32,
        4:16, (?LOCAL_WINDOW_SIZE):32
    >>,
    SettingsFrame = make_frame(?FRAME_SETTINGS, 0, 0, Payload),
    WinDelta = ?LOCAL_WINDOW_SIZE - 65535,
    WinFrame = make_frame(?FRAME_WINDOW_UPDATE, 0, 0, <<WinDelta:32>>),
    _ = transport_send(Transport, Socket, [SettingsFrame, WinFrame]),
    ok.

handle_open_stream(
    Headers,
    EndStream,
    From,
    Ref,
    State = #state{
        draining = Draining,
        streams = Streams,
        peer_max_concurrent_streams = MaxStreams,
        next_stream_id = StreamId,
        peer_initial_window_size = InitWin
    }
) ->
    if
        Draining ->
            From ! {Ref, {error, draining}},
            State;
        map_size(Streams) >= MaxStreams ->
            From ! {Ref, {error, max_streams}},
            State;
        true ->
            Chan = skir_rpc_sys_ffi:chan_new(),
            Stream = #stream{
                id = StreamId,
                chan = Chan,
                send_win = InitWin,
                local_closed = EndStream
            },
            {Encoded, HpackEnc1} = skir_rpc_hpack:encode(Headers, State#state.hpack_enc),
            Flags =
                case EndStream of
                    true -> ?FLAG_END_HEADERS bor ?FLAG_END_STREAM;
                    false -> ?FLAG_END_HEADERS
                end,
            case send_header_frames(StreamId, Flags, Encoded, State) of
                ok ->
                    Streams1 = maps:put(StreamId, Stream, Streams),
                    From ! {Ref, {ok, StreamId, Chan}},
                    State#state{
                        hpack_enc = HpackEnc1,
                        next_stream_id = StreamId + 2,
                        streams = Streams1
                    };
                {error, Reason} ->
                    skir_rpc_sys_ffi:chan_close(Chan),
                    From ! {Ref, {error, Reason}},
                    State#state{closed = true}
            end
    end.

handle_send_headers(StreamId, Headers, EndStream, State = #state{streams = Streams}) ->
    case maps:find(StreamId, Streams) of
        error ->
            State;
        {ok, Stream} ->
            {Encoded, HpackEnc1} = skir_rpc_hpack:encode(Headers, State#state.hpack_enc),
            Flags =
                case EndStream of
                    true -> ?FLAG_END_HEADERS bor ?FLAG_END_STREAM;
                    false -> ?FLAG_END_HEADERS
                end,
            case send_header_frames(StreamId, Flags, Encoded, State) of
                ok ->
                    Stream1 = Stream#stream{local_closed = Stream#stream.local_closed orelse EndStream},
                    State1 = State#state{hpack_enc = HpackEnc1},
                    update_or_prune_stream(Stream1, State1);
                {error, _} ->
                    State#state{closed = true}
            end
    end.

send_header_frames(StreamId, Flags, Encoded, #state{transport = Transport, socket = Socket, peer_max_frame_size = MaxFrame}) ->
    if
        byte_size(Encoded) =< MaxFrame ->
            Frame = make_frame(?FRAME_HEADERS, Flags, StreamId, Encoded),
            transport_send(Transport, Socket, Frame);
        true ->
            <<First:MaxFrame/binary, Rest/binary>> = Encoded,
            FirstFlags = Flags band (bnot ?FLAG_END_HEADERS),
            FirstFrame = make_frame(?FRAME_HEADERS, FirstFlags, StreamId, First),
            ContFrames = split_continuations(StreamId, Rest, MaxFrame, []),
            transport_send(Transport, Socket, [FirstFrame | ContFrames])
    end.

split_continuations(StreamId, Bin, MaxFrame, Acc) when byte_size(Bin) =< MaxFrame ->
    lists:reverse([make_frame(?FRAME_CONTINUATION, ?FLAG_END_HEADERS, StreamId, Bin) | Acc]);
split_continuations(StreamId, Bin, MaxFrame, Acc) ->
    <<Chunk:MaxFrame/binary, Rest/binary>> = Bin,
    Frame = make_frame(?FRAME_CONTINUATION, 0, StreamId, Chunk),
    split_continuations(StreamId, Rest, MaxFrame, [Frame | Acc]).

handle_send_data(StreamId, Bin, EndStream, State = #state{streams = Streams}) ->
    case maps:find(StreamId, Streams) of
        error ->
            State;
        {ok, Stream = #stream{send_queue = Q}} ->
            Q1 = queue:in({Bin, EndStream}, Q),
            flush_stream_data(Stream#stream{send_queue = Q1}, State)
    end.

flush_stream_data(Stream = #stream{id = StreamId, send_queue = Q, send_win = SWin}, State = #state{conn_send_win = CWin, peer_max_frame_size = MaxFrame, transport = Transport, socket = Socket}) ->
    case queue:out(Q) of
        {empty, _} ->
            update_or_prune_stream(Stream, State);
        {{value, {<<>>, true}}, Q1} ->
            Frame = make_frame(?FRAME_DATA, ?FLAG_END_STREAM, StreamId, <<>>),
            case transport_send(Transport, Socket, Frame) of
                ok ->
                    Stream1 = Stream#stream{send_queue = Q1, local_closed = true},
                    update_or_prune_stream(Stream1, State);
                {error, _} ->
                    State#state{closed = true}
            end;
        {{value, {<<>>, false}}, Q1} ->
            flush_stream_data(Stream#stream{send_queue = Q1}, State);
        {{value, {Bin, EndStream}}, Q1} ->
            Avail = min(CWin, SWin),
            if
                Avail =< 0 ->
                    update_or_prune_stream(Stream, State);
                true ->
                    ChunkLen = min(min(byte_size(Bin), MaxFrame), Avail),
                    <<Chunk:ChunkLen/binary, Rest/binary>> = Bin,
                    IsLast = (byte_size(Rest) =:= 0) andalso EndStream,
                    Flags =
                        case IsLast of
                            true -> ?FLAG_END_STREAM;
                            false -> 0
                        end,
                    Frame = make_frame(?FRAME_DATA, Flags, StreamId, Chunk),
                    case transport_send(Transport, Socket, Frame) of
                        ok ->
                            Q2 =
                                case byte_size(Rest) of
                                    0 -> Q1;
                                    _ -> queue:in_r({Rest, EndStream}, Q1)
                                end,
                            Stream1 = Stream#stream{
                                send_queue = Q2,
                                send_win = SWin - ChunkLen,
                                local_closed = Stream#stream.local_closed orelse IsLast
                            },
                            State1 = State#state{conn_send_win = CWin - ChunkLen},
                            flush_stream_data(Stream1, State1);
                        {error, _} ->
                            State#state{closed = true}
                    end
            end
    end.

flush_all_streams(State = #state{streams = Streams}) ->
    Ids = maps:keys(Streams),
    lists:foldl(
        fun(Id, AccState) ->
            case maps:find(Id, AccState#state.streams) of
                {ok, Stream} -> flush_stream_data(Stream, AccState);
                error -> AccState
            end
        end,
        State,
        Ids
    ).

handle_local_reset(StreamId, ErrorCode, State = #state{transport = Transport, socket = Socket, streams = Streams}) ->
    Frame = make_frame(?FRAME_RST_STREAM, 0, StreamId, <<ErrorCode:32>>),
    _ = transport_send(Transport, Socket, Frame),
    case maps:take(StreamId, Streams) of
        {#stream{chan = Chan}, Streams1} ->
            skir_rpc_sys_ffi:chan_close(Chan),
            State#state{streams = Streams1};
        error ->
            State
    end.

handle_send_goaway(State = #state{transport = Transport, socket = Socket, last_peer_stream_id = LastId}) ->
    Frame = make_frame(?FRAME_GOAWAY, 0, 0, <<LastId:32, 0:32>>),
    _ = transport_send(Transport, Socket, Frame),
    State#state{draining = true}.

update_or_prune_stream(#stream{id = Id, local_closed = true, remote_closed = true}, State = #state{streams = Streams}) ->
    State#state{streams = maps:remove(Id, Streams)};
update_or_prune_stream(Stream = #stream{id = Id}, State = #state{streams = Streams}) ->
    State#state{streams = maps:put(Id, Stream, Streams)}.

%% ============================================================================
%% Inbound Frame Processing
%% ============================================================================

process_buf(State = #state{closed = true}) ->
    State;
process_buf(State = #state{preface_done = false, buf = Buf}) ->
    PrefLen = byte_size(?PREFACE),
    if
        byte_size(Buf) < PrefLen ->
            State;
        true ->
            case Buf of
                <<"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n", Rest/binary>> ->
                    cancel_timer(State#state.preface_timer),
                    process_buf(State#state{preface_done = true, preface_timer = undefined, buf = Rest});
                _ ->
                    State#state{closed = true}
            end
    end;
process_buf(State = #state{buf = <<Len:24, Type:8, Flags:8, _:1, StreamId:31, Rest/binary>>}) when byte_size(Rest) >= Len ->
    <<Payload:Len/binary, Tail/binary>> = Rest,
    State1 = handle_frame(Type, Flags, StreamId, Payload, State#state{buf = Tail}),
    process_buf(State1);
process_buf(State) ->
    State.

handle_frame(?FRAME_SETTINGS, Flags, 0, Payload, State = #state{transport = Transport, socket = Socket}) ->
    case (Flags band ?FLAG_ACK) =/= 0 of
        true ->
            State;
        false ->
            State1 = apply_settings(Payload, State),
            Ack = make_frame(?FRAME_SETTINGS, ?FLAG_ACK, 0, <<>>),
            _ = transport_send(Transport, Socket, Ack),
            flush_all_streams(State1)
    end;
handle_frame(?FRAME_PING, Flags, 0, Payload, State = #state{transport = Transport, socket = Socket}) when byte_size(Payload) =:= 8 ->
    case (Flags band ?FLAG_ACK) =/= 0 of
        true ->
            cancel_timer(State#state.ping_deadline_timer),
            State1 = State#state{ping_deadline_timer = undefined},
            schedule_keepalive(State1);
        false ->
            Ack = make_frame(?FRAME_PING, ?FLAG_ACK, 0, Payload),
            _ = transport_send(Transport, Socket, Ack),
            State
    end;
handle_frame(?FRAME_GOAWAY, _Flags, 0, <<_R:1, _LastStreamId:31, _ErrCode:32, _Debug/binary>>, State) ->
    State#state{draining = true};
handle_frame(?FRAME_WINDOW_UPDATE, _Flags, 0, <<_:1, Inc:31>>, State) when Inc > 0 ->
    State1 = State#state{conn_send_win = State#state.conn_send_win + Inc},
    flush_all_streams(State1);
handle_frame(?FRAME_WINDOW_UPDATE, _Flags, StreamId, <<_:1, Inc:31>>, State = #state{streams = Streams}) when Inc > 0 ->
    case maps:find(StreamId, Streams) of
        {ok, Stream} ->
            flush_stream_data(Stream#stream{send_win = Stream#stream.send_win + Inc}, State);
        error ->
            State
    end;
handle_frame(?FRAME_RST_STREAM, _Flags, StreamId, <<ErrCode:32>>, State = #state{role = Role, streams = Streams}) ->
    State1 =
        case maps:take(StreamId, Streams) of
            {#stream{chan = Chan}, Streams1} ->
                skir_rpc_sys_ffi:chan_push(Chan, {rst, ErrCode}),
                skir_rpc_sys_ffi:chan_close(Chan),
                State#state{streams = Streams1};
            error ->
                State
        end,
    case Role of
        server ->
            check_rapid_reset(State1);
        client ->
            State1
    end;
handle_frame(?FRAME_HEADERS, Flags, StreamId, Payload, State) ->
    case strip_headers_payload(Flags, Payload) of
        {ok, Fragment} ->
            EndStream = (Flags band ?FLAG_END_STREAM) =/= 0,
            EndHeaders = (Flags band ?FLAG_END_HEADERS) =/= 0,
            case EndHeaders of
                true ->
                    deliver_headers_block(StreamId, EndStream, Fragment, State);
                false ->
                    State#state{pending_headers = {StreamId, EndStream, Fragment}}
            end;
        error ->
            State#state{closed = true}
    end;
handle_frame(?FRAME_CONTINUATION, Flags, StreamId, Fragment, State = #state{pending_headers = {StreamId, EndStream, Prev}}) ->
    Combined = <<Prev/binary, Fragment/binary>>,
    if
        byte_size(Combined) > ?MAX_H2_HEADER_BLOCK_BYTES ->
            State#state{closed = true};
        true ->
            case (Flags band ?FLAG_END_HEADERS) =/= 0 of
                true ->
                    deliver_headers_block(StreamId, EndStream, Combined, State#state{pending_headers = undefined});
                false ->
                    State#state{pending_headers = {StreamId, EndStream, Combined}}
            end
    end;
handle_frame(?FRAME_DATA, Flags, StreamId, Payload, State = #state{streams = Streams, transport = Transport, socket = Socket}) ->
    DataLen = byte_size(Payload),
    Data =
        case (Flags band ?FLAG_PADDED) =/= 0 of
            true ->
                case Payload of
                    <<PadLen:8, Rest/binary>> when byte_size(Rest) >= PadLen ->
                        ActualLen = byte_size(Rest) - PadLen,
                        <<D:ActualLen/binary, _/binary>> = Rest,
                        D;
                    _ ->
                        <<>>
                end;
            false ->
                Payload
        end,
    %% Replenish flow control windows
    if
        DataLen > 0 ->
            ConnWU = make_frame(?FRAME_WINDOW_UPDATE, 0, 0, <<DataLen:32>>),
            StreamWU = make_frame(?FRAME_WINDOW_UPDATE, 0, StreamId, <<DataLen:32>>),
            _ = transport_send(Transport, Socket, [ConnWU, StreamWU]);
        true ->
            ok
    end,
    EndStream = (Flags band ?FLAG_END_STREAM) =/= 0,
    case maps:find(StreamId, Streams) of
        {ok, Stream = #stream{chan = Chan}} ->
            if
                byte_size(Data) > 0 ->
                    skir_rpc_sys_ffi:chan_push(Chan, {data, Data});
                true ->
                    ok
            end,
            if
                EndStream ->
                    skir_rpc_sys_ffi:chan_push(Chan, end_stream),
                    update_or_prune_stream(Stream#stream{remote_closed = true}, State);
                true ->
                    State
            end;
        error ->
            State
    end;
handle_frame(?FRAME_PRIORITY, _Flags, _StreamId, _Payload, State) ->
    State;
handle_frame(_Type, _Flags, _StreamId, _Payload, State) ->
    State.

deliver_headers_block(StreamId, EndStream, HeaderBlock, State = #state{role = Role, streams = Streams}) ->
    case skir_rpc_hpack:decode(HeaderBlock, State#state.hpack_dec) of
        {ok, Headers, HpackDec1} ->
            State1 = State#state{hpack_dec = HpackDec1},
            case Role of
                server ->
                    case maps:find(StreamId, Streams) of
                        error ->
                            case maps:size(Streams) >= State1#state.local_max_concurrent_streams of
                                true ->
                                    RstFrame = make_frame(?FRAME_RST_STREAM, 0, StreamId, <<?ERR_REFUSED_STREAM:32>>),
                                    _ = transport_send(State1#state.transport, State1#state.socket, RstFrame),
                                    State1;
                                false ->
                                    Chan = skir_rpc_sys_ffi:chan_new(),
                                    if
                                        EndStream ->
                                            skir_rpc_sys_ffi:chan_push(Chan, end_stream);
                                        true ->
                                            ok
                                    end,
                                    Stream = #stream{
                                        id = StreamId,
                                        chan = Chan,
                                        send_win = State1#state.peer_initial_window_size,
                                        headers_received = true,
                                        remote_closed = EndStream
                                    },
                                    LastId = max(State1#state.last_peer_stream_id, StreamId),
                                    State2 = State1#state{
                                        last_peer_stream_id = LastId,
                                        streams = maps:put(StreamId, Stream, Streams)
                                    },
                                    ConnPid = self(),
                                    OnStream = State2#state.on_stream,
                                    PeerCert = State2#state.peer_cert,
                                    spawn(fun() -> OnStream(ConnPid, StreamId, Headers, Chan, PeerCert) end),
                                    State2
                            end;
                        {ok, Stream = #stream{chan = Chan}} ->
                            %% Trailing headers from client
                            if
                                EndStream ->
                                    skir_rpc_sys_ffi:chan_push(Chan, end_stream),
                                    update_or_prune_stream(Stream#stream{remote_closed = true}, State1);
                                true ->
                                    State1
                            end
                    end;
                client ->
                    case maps:find(StreamId, Streams) of
                        {ok, Stream = #stream{chan = Chan, headers_received = HadHeaders}} ->
                            case HadHeaders of
                                false ->
                                    skir_rpc_sys_ffi:chan_push(Chan, {headers, Headers});
                                true ->
                                    skir_rpc_sys_ffi:chan_push(Chan, {trailers, Headers})
                            end,
                            if
                                EndStream ->
                                    skir_rpc_sys_ffi:chan_push(Chan, end_stream),
                                    skir_rpc_sys_ffi:chan_close(Chan),
                                    update_or_prune_stream(
                                        Stream#stream{headers_received = true, remote_closed = true},
                                        State1
                                    );
                                true ->
                                    update_or_prune_stream(Stream#stream{headers_received = true}, State1)
                            end;
                        error ->
                            State1
                    end
            end;
        {error, _} ->
            State#state{closed = true}
    end.

strip_headers_payload(Flags, Payload) ->
    Padded = (Flags band ?FLAG_PADDED) =/= 0,
    HasPrio = (Flags band ?FLAG_PRIORITY) =/= 0,
    Res1 =
        case Padded of
            true ->
                case Payload of
                    <<PadLen:8, Rest/binary>> when byte_size(Rest) >= PadLen ->
                        Actual = byte_size(Rest) - PadLen,
                        <<Body:Actual/binary, _/binary>> = Rest,
                        {ok, Body};
                    _ ->
                        error
                end;
            false ->
                {ok, Payload}
        end,
    case Res1 of
        error ->
            error;
        {ok, Body1} ->
            case HasPrio of
                true ->
                    case Body1 of
                        <<_:40, Frag/binary>> -> {ok, Frag};
                        _ -> error
                    end;
                false ->
                    {ok, Body1}
            end
    end.

apply_settings(<<Id:16, Val:32, Rest/binary>>, State) ->
    State1 =
        case Id of
            1 ->
                State#state{hpack_enc = skir_rpc_hpack:set_max_table_size(State#state.hpack_enc, Val)};
            3 ->
                State#state{peer_max_concurrent_streams = max(1, Val)};
            4 ->
                Delta = Val - State#state.peer_initial_window_size,
                Streams1 = maps:map(
                    fun(_K, S) -> S#stream{send_win = S#stream.send_win + Delta} end,
                    State#state.streams
                ),
                State#state{peer_initial_window_size = Val, streams = Streams1};
            5 when Val >= 16384, Val =< 16777215 ->
                State#state{peer_max_frame_size = Val};
            _ ->
                State
        end,
    apply_settings(Rest, State1);
apply_settings(_, State) ->
    State.

%% ============================================================================
%% Rapid Reset & Idle Timeout Helpers
%% ============================================================================

check_rapid_reset(
    State = #state{
        transport = Transport,
        socket = Socket,
        last_peer_stream_id = LastId,
        max_rapid_resets = MaxResets,
        rst_window_start_ms = WinStart,
        rst_count = RstCount
    }
) ->
    Now = erlang:monotonic_time(millisecond),
    {WinStart1, Count1} =
        if
            WinStart =:= 0 orelse (Now - WinStart) >= ?RAPID_RESET_WINDOW_MS ->
                {Now, 1};
            true ->
                {WinStart, RstCount + 1}
        end,
    if
        Count1 > MaxResets ->
            Goaway = make_frame(?FRAME_GOAWAY, 0, 0, <<LastId:32, ?ERR_ENHANCE_YOUR_CALM:32>>),
            _ = transport_send(Transport, Socket, Goaway),
            State#state{
                rst_window_start_ms = WinStart1,
                rst_count = Count1,
                draining = true,
                closed = true
            };
        true ->
            State#state{
                rst_window_start_ms = WinStart1,
                rst_count = Count1
            }
    end.

refresh_idle_timer(State = #state{closed = true}) ->
    State;
refresh_idle_timer(State = #state{role = server, preface_done = true, idle_timeout_ms = IdleMs, streams = Streams}) when IdleMs > 0 ->
    cancel_timer(State#state.idle_timer),
    case maps:size(Streams) of
        0 ->
            T = erlang:send_after(IdleMs, self(), idle_timeout),
            State#state{idle_timer = T};
        _ ->
            State#state{idle_timer = undefined}
    end;
refresh_idle_timer(State) ->
    State.

%% ============================================================================
%% Keepalive PING Helpers
%% ============================================================================

schedule_keepalive(State = #state{keepalive_interval_ms = undefined}) ->
    State;
schedule_keepalive(State = #state{keepalive_interval_ms = Interval}) ->
    cancel_timer(State#state.ping_timer),
    T = erlang:send_after(Interval, self(), keepalive_ping),
    State#state{ping_timer = T}.

handle_keepalive_ping(State = #state{transport = Transport, socket = Socket, keepalive_timeout_ms = Timeout}) ->
    PingFrame = make_frame(?FRAME_PING, 0, 0, <<1, 2, 3, 4, 5, 6, 7, 8>>),
    case transport_send(Transport, Socket, PingFrame) of
        ok ->
            cancel_timer(State#state.ping_deadline_timer),
            DT = erlang:send_after(Timeout, self(), keepalive_timeout),
            State#state{ping_timer = undefined, ping_deadline_timer = DT};
        {error, _} ->
            State#state{closed = true}
    end.

cancel_timer(undefined) -> ok;
cancel_timer(Ref) -> _ = erlang:cancel_timer(Ref), ok.

%% ============================================================================
%% Frame & Transport Helpers
%% ============================================================================

make_frame(Type, Flags, StreamId, Payload) ->
    Len = byte_size(Payload),
    <<Len:24, Type:8, Flags:8, 0:1, StreamId:31, Payload/binary>>.

transport_send(gen_tcp, Socket, Data) ->
    gen_tcp:send(Socket, Data);
transport_send(ssl, Socket, Data) ->
    ssl:send(Socket, Data).

set_active_once(gen_tcp, Socket) ->
    _ = inet:setopts(Socket, [{active, once}]),
    ok;
set_active_once(ssl, Socket) ->
    _ = ssl:setopts(Socket, [{active, once}]),
    ok.
