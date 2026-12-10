-module(skir_rpc_server_ffi).
-export([
    start_server/5,
    shutdown_server/2,
    send_headers/4,
    send_data/3,
    send_simple_response/4,
    read_event/2,
    is_h2/1
]).

-define(MAX_H1_HEADER_BYTES, 65536).
-define(MAX_CHUNK_LINE_BYTES, 1024).

%% ============================================================================
%% Server Lifecycle
%% ============================================================================

start_server(HostBin, Port, TlsOpt, TransportOpts, OnRequest) ->
    _ = application:ensure_all_started(ssl),
    OptsMap = normalize_transport_opts(TransportOpts),
    HostStr = binary_to_list(HostBin),
    case inet:parse_address(HostStr) of
        {ok, IpAddr} ->
            do_listen(IpAddr, HostBin, Port, TlsOpt, OptsMap, OnRequest);
        {error, _} ->
            case inet:getaddr(HostStr, inet) of
                {ok, IpAddr} -> do_listen(IpAddr, HostBin, Port, TlsOpt, OptsMap, OnRequest);
                {error, Reason} -> {error, iolist_to_binary(io_lib:format("invalid host ~s: ~p", [HostBin, Reason]))}
            end
    end.

normalize_transport_opts({MaxReceiveBytes, MaxConcurrentStreams, MaxRapidResets, HeaderReadTimeoutMs, IdleTimeoutMs}) ->
    #{
        max_receive_bytes => MaxReceiveBytes,
        max_concurrent_streams => max(1, MaxConcurrentStreams),
        max_rapid_resets => MaxRapidResets,
        header_read_timeout_ms =>
            case HeaderReadTimeoutMs of
                N when is_integer(N), N > 0 -> N;
                _ -> 30000
            end,
        idle_timeout_ms =>
            case IdleTimeoutMs of
                M when is_integer(M), M > 0 -> M;
                _ -> 60000
            end
    }.

do_listen(IpAddr, HostBin, Port, TlsOpt, OptsMap, OnRequest) ->
    BaseOpts = [
        binary,
        {active, false},
        {reuseaddr, true},
        {nodelay, true},
        {ip, IpAddr}
    ],
    ListenRes =
        case TlsOpt of
            none ->
                case gen_tcp:listen(Port, BaseOpts) of
                    {ok, LS1} ->
                        {ok, AP1} = inet:port(LS1),
                        {ok, gen_tcp, LS1, AP1, <<"http">>};
                    {error, R1} ->
                        {error, R1}
                end;
            {some, {CertPem, KeyPem, CaPemOpt, RequireClientCert}} ->
                SslOpts = skir_rpc_sys_ffi:pem_to_server_ssl_opts(
                    CertPem, KeyPem, CaPemOpt, RequireClientCert
                ),
                case ssl:listen(Port, BaseOpts ++ SslOpts) of
                    {ok, LS2} ->
                        {ok, {_Addr, AP2}} = ssl:sockname(LS2),
                        {ok, ssl, LS2, AP2, <<"https">>};
                    {error, R2} ->
                        {error, R2}
                end
        end,
    case ListenRes of
        {error, Reason} ->
            {error, iolist_to_binary(io_lib:format("listen failed: ~p", [Reason]))};
        {ok, Transport, LSock, ActualPort, Scheme} ->
            HandlerKey = {?MODULE, handler, make_ref()},
            persistent_term:put(HandlerKey, OnRequest),
            MgrPid = spawn(fun() ->
                mgr_loop(Transport, LSock, HandlerKey, #{}, #{}, undefined)
            end),
            _ = Transport:controlling_process(LSock, MgrPid),
            AcceptorPid = spawn(fun() ->
                accept_loop(Transport, LSock, MgrPid, OptsMap, HandlerKey)
            end),
            MgrPid ! {set_acceptor, AcceptorPid},
            {ok, {MgrPid, Scheme, HostBin, ActualPort}}
    end.

shutdown_server(MgrPid, GracePeriodMs) ->
    Ref = make_ref(),
    MRef = monitor(process, MgrPid),
    MgrPid ! {shutdown, GracePeriodMs, self(), Ref},
    receive
        {Ref, ok} ->
            demonitor(MRef, [flush]),
            nil;
        {'DOWN', MRef, process, MgrPid, _} ->
            nil
    after GracePeriodMs + 5000 ->
        demonitor(MRef, [flush]),
        nil
    end.

%% ============================================================================
%% Server Manager (tracks H2 connections + in-flight requests for graceful GOAWAY)
%% ============================================================================

mgr_loop(Transport, LSock, HandlerKey, Conns, InFlight, ShutdownWaiter) ->
    receive
        {set_acceptor, _AccPid} ->
            mgr_loop(Transport, LSock, HandlerKey, Conns, InFlight, ShutdownWaiter);
        {register_conn, ConnPid} ->
            MRef = monitor(process, ConnPid),
            mgr_loop(Transport, LSock, HandlerKey, maps:put(MRef, ConnPid, Conns), InFlight, ShutdownWaiter);
        {register_call, CallPid} ->
            MRef = monitor(process, CallPid),
            mgr_loop(Transport, LSock, HandlerKey, Conns, maps:put(MRef, CallPid, InFlight), ShutdownWaiter);
        {'DOWN', MRef, process, _Pid, _Reason} ->
            Conns1 = maps:remove(MRef, Conns),
            InFlight1 = maps:remove(MRef, InFlight),
            case {ShutdownWaiter, map_size(InFlight1)} of
                {{From, Ref, TimerRef}, 0} ->
                    _ = erlang:cancel_timer(TimerRef),
                    maps:foreach(fun(_, CPid) -> skir_rpc_h2_conn:close(CPid) end, Conns1),
                    try persistent_term:erase(HandlerKey) catch _:_ -> ok end,
                    From ! {Ref, ok},
                    ok;
                _ ->
                    mgr_loop(Transport, LSock, HandlerKey, Conns1, InFlight1, ShutdownWaiter)
            end;
        {shutdown, GraceMs, From, Ref} ->
            try Transport:close(LSock) catch _:_ -> ok end,
            maps:foreach(fun(_, CPid) -> skir_rpc_h2_conn:send_goaway(CPid) end, Conns),
            case map_size(InFlight) of
                0 ->
                    maps:foreach(fun(_, CPid) -> skir_rpc_h2_conn:close(CPid) end, Conns),
                    try persistent_term:erase(HandlerKey) catch _:_ -> ok end,
                    From ! {Ref, ok},
                    ok;
                _ ->
                    TimerRef = erlang:send_after(max(1, GraceMs), self(), grace_expired),
                    mgr_loop(Transport, LSock, HandlerKey, Conns, InFlight, {From, Ref, TimerRef})
            end;
        grace_expired ->
            maps:foreach(fun(_, CPid) -> skir_rpc_h2_conn:close(CPid) end, Conns),
            try persistent_term:erase(HandlerKey) catch _:_ -> ok end,
            case ShutdownWaiter of
                {From, Ref, _} -> From ! {Ref, ok};
                undefined -> ok
            end,
            ok
    end.

%% ============================================================================
%% Accept Loop + Single-Port HTTP/2 & HTTP/1.1 Demuxing
%% ============================================================================

accept_loop(gen_tcp, LSock, MgrPid, OptsMap, HandlerKey) ->
    case gen_tcp:accept(LSock) of
        {ok, Sock} ->
            Worker = spawn(fun() ->
                receive
                    socket_ready -> handle_tcp_conn(Sock, MgrPid, OptsMap, HandlerKey)
                end
            end),
            _ = gen_tcp:controlling_process(Sock, Worker),
            Worker ! socket_ready,
            accept_loop(gen_tcp, LSock, MgrPid, OptsMap, HandlerKey);
        {error, closed} ->
            ok;
        {error, _} ->
            accept_loop(gen_tcp, LSock, MgrPid, OptsMap, HandlerKey)
    end;
accept_loop(ssl, LSock, MgrPid, OptsMap, HandlerKey) ->
    case ssl:transport_accept(LSock) of
        {ok, TLSSock} ->
            Worker = spawn(fun() ->
                receive
                    socket_ready -> handle_ssl_conn(TLSSock, MgrPid, OptsMap, HandlerKey)
                end
            end),
            _ = ssl:controlling_process(TLSSock, Worker),
            Worker ! socket_ready,
            accept_loop(ssl, LSock, MgrPid, OptsMap, HandlerKey);
        {error, closed} ->
            ok;
        {error, _} ->
            accept_loop(ssl, LSock, MgrPid, OptsMap, HandlerKey)
    end.

handle_tcp_conn(Sock, MgrPid, OptsMap, HandlerKey) ->
    HeaderTimeout = maps:get(header_read_timeout_ms, OptsMap, 30000),
    DeadlineMs = erlang:monotonic_time(millisecond) + HeaderTimeout,
    case gen_tcp:recv(Sock, 4, HeaderTimeout) of
        {ok, <<"PRI ">>} ->
            start_h2_server_conn(gen_tcp, Sock, <<"PRI ">>, none, MgrPid, OptsMap, HandlerKey);
        {ok, First4} ->
            handle_h1_conn(gen_tcp, Sock, First4, none, MgrPid, OptsMap, DeadlineMs, HandlerKey);
        {error, _} ->
            _ = gen_tcp:close(Sock),
            ok
    end.

handle_ssl_conn(TLSSock, MgrPid, OptsMap, HandlerKey) ->
    HeaderTimeout = maps:get(header_read_timeout_ms, OptsMap, 30000),
    case ssl:handshake(TLSSock, HeaderTimeout) of
        {ok, Sock} ->
            DeadlineMs = erlang:monotonic_time(millisecond) + HeaderTimeout,
            PeerCert =
                case ssl:peercert(Sock) of
                    {ok, Der} -> {some, Der};
                    _ -> none
                end,
            case ssl:negotiated_protocol(Sock) of
                {ok, <<"h2">>} ->
                    start_h2_server_conn(ssl, Sock, <<>>, PeerCert, MgrPid, OptsMap, HandlerKey);
                _ ->
                    handle_h1_conn(ssl, Sock, <<>>, PeerCert, MgrPid, OptsMap, DeadlineMs, HandlerKey)
            end;
        {error, _} ->
            _ = ssl:close(TLSSock),
            ok
    end.

start_h2_server_conn(Transport, Sock, InitBuf, PeerCert, MgrPid, OptsMap, HandlerKey) ->
    OnStream = fun(ConnPid, StreamId, RawHeaders, Chan, CertOpt) ->
        MgrPid ! {register_call, self()},
        {Method, Path, NormHeaders} = split_h2_headers(RawHeaders),
        Handle = {h2, ConnPid, StreamId, Chan},
        OnRequest = persistent_term:get(HandlerKey),
        OnRequest(Method, Path, NormHeaders, CertOpt, Handle)
    end,
    OnClose = fun() -> ok end,
    ConnPid = skir_rpc_h2_conn:start_server(Transport, Sock, InitBuf, PeerCert, OptsMap, {OnStream, OnClose}),
    MgrPid ! {register_conn, ConnPid},
    ok.

split_h2_headers(Headers) ->
    lists:foldl(
        fun({K, V}, {M, P, Acc}) ->
            case K of
                <<":method">> -> {V, P, Acc};
                <<":path">> -> {M, V, Acc};
                <<":scheme">> -> {M, P, Acc};
                <<":authority">> -> {M, P, [{<<"host">>, V} | Acc]};
                _ -> {M, P, [{K, V} | Acc]}
            end
        end,
        {<<"GET">>, <<"/">>, []},
        Headers
    ).

%% ============================================================================
%% HTTP/1.1 Connection Handler
%% ============================================================================

handle_h1_conn(Transport, Sock, InitBuf, PeerCert, MgrPid, OptsMap, DeadlineMs, HandlerKey) ->
    case read_h1_headers(Transport, Sock, InitBuf, DeadlineMs) of
        {ok, Method, Path, Headers, BodyBuf} ->
            MaxReceive = maps:get(max_receive_bytes, OptsMap, 4194304),
            UpperMethod = string:uppercase(binary_to_list(Method)),
            IsSimplePost = (UpperMethod =:= "POST") andalso (not is_framed_content_type(Headers)),
            case IsSimplePost andalso (MaxReceive > 0) andalso content_length_exceeds(Headers, MaxReceive) of
                true ->
                    send_h1_error_and_close(Transport, Sock, 413, <<"Payload Too Large">>);
                false ->
                    MgrPid ! {register_call, self()},
                    Chan = skir_rpc_sys_ffi:chan_new(),
                    MaxBody =
                        case IsSimplePost andalso (MaxReceive > 0) of
                            true -> MaxReceive;
                            false -> infinity
                        end,
                    spawn(fun() -> feed_h1_body(Transport, Sock, Headers, BodyBuf, MaxBody, Chan) end),
                    ChunkedCell = skir_rpc_sys_ffi:cell_new(false),
                    Handle = {h1, Transport, Sock, Chan, ChunkedCell},
                    try
                        OnRequest = persistent_term:get(HandlerKey),
                        OnRequest(Method, Path, Headers, PeerCert, Handle)
                    after
                        try Transport:close(Sock) catch _:_ -> ok end
                    end
            end;
        {error, headers_too_large} ->
            send_h1_error_and_close(Transport, Sock, 431, <<"Request Header Fields Too Large">>);
        {error, bad_request_line} ->
            send_h1_error_and_close(Transport, Sock, 400, <<"Bad Request">>);
        {error, bad_request} ->
            send_h1_error_and_close(Transport, Sock, 400, <<"Bad Request">>);
        {error, _} ->
            try Transport:close(Sock) catch _:_ -> ok end,
            ok
    end.

send_h1_error_and_close(Transport, Sock, Status, Body) ->
    CL = integer_to_binary(byte_size(Body)),
    Headers = [
        {<<"content-type">>, <<"text/plain; charset=utf-8">>},
        {<<"content-length">>, CL},
        {<<"connection">>, <<"close">>}
    ],
    HeadBin = format_h1_head(Status, Headers),
    _ = Transport:send(Sock, [HeadBin, Body]),
    try Transport:close(Sock) catch _:_ -> ok end,
    ok.

is_framed_content_type(Headers) ->
    case find_header(<<"content-type">>, Headers) of
        {ok, CT} ->
            Lower = string:lowercase(string:trim(binary_to_list(CT))),
            lists:prefix("application/skir", Lower);
        error ->
            false
    end.

content_length_exceeds(Headers, MaxBytes) ->
    case find_header(<<"content-length">>, Headers) of
        {ok, LenBin} ->
            try
                binary_to_integer(string:trim(LenBin)) > MaxBytes
            catch
                _:_ -> false
            end;
        error ->
            false
    end.

read_h1_headers(Transport, Sock, Buf, DeadlineMs) ->
    case binary:match(Buf, <<"\r\n\r\n">>) of
        {Pos, 4} when Pos > ?MAX_H1_HEADER_BYTES ->
            {error, headers_too_large};
        {Pos, 4} ->
            <<HeaderPart:Pos/binary, "\r\n\r\n", Rest/binary>> = Buf,
            parse_h1_header_part(HeaderPart, Rest);
        nomatch when byte_size(Buf) > ?MAX_H1_HEADER_BYTES ->
            {error, headers_too_large};
        nomatch ->
            Rem = DeadlineMs - erlang:monotonic_time(millisecond),
            if
                Rem =< 0 ->
                    {error, timeout};
                true ->
                    case Transport:recv(Sock, 0, Rem) of
                        {ok, More} ->
                            read_h1_headers(Transport, Sock, <<Buf/binary, More/binary>>, DeadlineMs);
                        {error, Reason} ->
                            {error, Reason}
                    end
            end
    end.

parse_h1_header_part(HeaderPart, BodyBuf) ->
    case binary:split(HeaderPart, <<"\r\n">>, [global]) of
        [ReqLine | HeaderLines] ->
            case binary:split(ReqLine, <<" ">>, [global]) of
                [Method, Path | _] ->
                    Headers = parse_h1_header_lines(HeaderLines, []),
                    {ok, Method, Path, Headers, BodyBuf};
                _ ->
                    {error, bad_request_line}
            end;
        _ ->
            {error, bad_request}
    end.

parse_h1_header_lines([], Acc) ->
    lists:reverse(Acc);
parse_h1_header_lines([<<>> | Rest], Acc) ->
    parse_h1_header_lines(Rest, Acc);
parse_h1_header_lines([Line | Rest], Acc) ->
    case binary:split(Line, <<":">>) of
        [K, V] ->
            Key = list_to_binary(string:lowercase(string:trim(binary_to_list(K)))),
            Val = list_to_binary(string:trim(binary_to_list(V))),
            parse_h1_header_lines(Rest, [{Key, Val} | Acc]);
        _ ->
            parse_h1_header_lines(Rest, Acc)
    end.

feed_h1_body(Transport, Sock, Headers, InitBuf, MaxBody, Chan) ->
    IsChunked =
        case find_header(<<"transfer-encoding">>, Headers) of
            {ok, TE} ->
                string:find(string:lowercase(binary_to_list(TE)), "chunked") =/= nomatch;
            error ->
                false
        end,
    case IsChunked of
        true ->
            feed_h1_chunked(Transport, Sock, InitBuf, MaxBody, 0, Chan);
        false ->
            case find_header(<<"content-length">>, Headers) of
                {ok, LenBin} ->
                    Len =
                        try
                            binary_to_integer(string:trim(LenBin))
                        catch
                            _:_ -> 0
                        end,
                    if
                        MaxBody =/= infinity andalso Len > MaxBody ->
                            skir_rpc_sys_ffi:chan_push(Chan, payload_too_large),
                            skir_rpc_sys_ffi:chan_close(Chan);
                        true ->
                            feed_h1_fixed(Transport, Sock, InitBuf, Len, Chan)
                    end;
                error ->
                    if
                        MaxBody =/= infinity andalso byte_size(InitBuf) > MaxBody ->
                            skir_rpc_sys_ffi:chan_push(Chan, payload_too_large),
                            skir_rpc_sys_ffi:chan_close(Chan);
                        true ->
                            if
                                byte_size(InitBuf) > 0 ->
                                    skir_rpc_sys_ffi:chan_push(Chan, {data, InitBuf});
                                true ->
                                    ok
                            end,
                            skir_rpc_sys_ffi:chan_push(Chan, end_stream),
                            skir_rpc_sys_ffi:chan_close(Chan)
                    end
            end
    end.

feed_h1_fixed(_Transport, _Sock, _Buf, Rem, Chan) when Rem =< 0 ->
    skir_rpc_sys_ffi:chan_push(Chan, end_stream),
    skir_rpc_sys_ffi:chan_close(Chan);
feed_h1_fixed(Transport, Sock, Buf, Rem, Chan) when byte_size(Buf) > 0 ->
    Take = min(byte_size(Buf), Rem),
    <<Chunk:Take/binary, Rest/binary>> = Buf,
    skir_rpc_sys_ffi:chan_push(Chan, {data, Chunk}),
    feed_h1_fixed(Transport, Sock, Rest, Rem - Take, Chan);
feed_h1_fixed(Transport, Sock, <<>>, Rem, Chan) ->
    case Transport:recv(Sock, 0, 30000) of
        {ok, Data} ->
            feed_h1_fixed(Transport, Sock, Data, Rem, Chan);
        {error, _} ->
            skir_rpc_sys_ffi:chan_push(Chan, {rst, 0}),
            skir_rpc_sys_ffi:chan_close(Chan)
    end.

feed_h1_chunked(Transport, Sock, Buf, MaxBody, TotalRead, Chan) ->
    case binary:match(Buf, <<"\r\n">>) of
        {Pos, 2} ->
            <<SizeLine:Pos/binary, "\r\n", Rest/binary>> = Buf,
            SizeHex = string:trim(hd(string:split(binary_to_list(SizeLine), ";"))),
            ChunkSize =
                try
                    list_to_integer(SizeHex, 16)
                catch
                    _:_ -> -1
                end,
            if
                ChunkSize < 0 ->
                    skir_rpc_sys_ffi:chan_push(Chan, {rst, 0}),
                    skir_rpc_sys_ffi:chan_close(Chan);
                ChunkSize =:= 0 ->
                    skir_rpc_sys_ffi:chan_push(Chan, end_stream),
                    skir_rpc_sys_ffi:chan_close(Chan);
                MaxBody =/= infinity andalso (ChunkSize > MaxBody orelse TotalRead + ChunkSize > MaxBody) ->
                    skir_rpc_sys_ffi:chan_push(Chan, payload_too_large),
                    skir_rpc_sys_ffi:chan_close(Chan);
                true ->
                    case read_exact(Transport, Sock, Rest, ChunkSize + 2) of
                        {ok, <<Chunk:ChunkSize/binary, "\r\n">>, Tail} ->
                            skir_rpc_sys_ffi:chan_push(Chan, {data, Chunk}),
                            feed_h1_chunked(Transport, Sock, Tail, MaxBody, TotalRead + ChunkSize, Chan);
                        _ ->
                            skir_rpc_sys_ffi:chan_push(Chan, {rst, 0}),
                            skir_rpc_sys_ffi:chan_close(Chan)
                    end
            end;
        nomatch when byte_size(Buf) > ?MAX_CHUNK_LINE_BYTES ->
            skir_rpc_sys_ffi:chan_push(Chan, {rst, 0}),
            skir_rpc_sys_ffi:chan_close(Chan);
        nomatch ->
            case Transport:recv(Sock, 0, 30000) of
                {ok, More} ->
                    feed_h1_chunked(Transport, Sock, <<Buf/binary, More/binary>>, MaxBody, TotalRead, Chan);
                {error, _} ->
                    skir_rpc_sys_ffi:chan_push(Chan, {rst, 0}),
                    skir_rpc_sys_ffi:chan_close(Chan)
            end
    end.

read_exact(_Transport, _Sock, Buf, Need) when byte_size(Buf) >= Need ->
    <<Exact:Need/binary, Tail/binary>> = Buf,
    {ok, Exact, Tail};
read_exact(Transport, Sock, Buf, Need) ->
    case Transport:recv(Sock, 0, 30000) of
        {ok, More} -> read_exact(Transport, Sock, <<Buf/binary, More/binary>>, Need);
        {error, R} -> {error, R}
    end.

find_header(_Key, []) -> error;
find_header(Key, [{Key, Val} | _]) -> {ok, Val};
find_header(Key, [_ | Rest]) -> find_header(Key, Rest).

%% ============================================================================
%% Unified Stream Handle Operations (Called from Gleam)
%% ============================================================================

is_h2({h2, _, _, _}) -> true;
is_h2(_) -> false.

send_headers({h2, ConnPid, StreamId, _Chan}, Status, Headers, EndStream) ->
    H2Headers = [{<<":status">>, integer_to_binary(Status)} | Headers],
    skir_rpc_h2_conn:send_headers(ConnPid, StreamId, H2Headers, EndStream),
    nil;
send_headers({h1, Transport, Sock, _Chan, ChunkedCell}, Status, Headers, EndStream) ->
    HasCL = find_header(<<"content-length">>, Headers) =/= error,
    {ExtraHeaders, UseChunked} =
        case {EndStream, HasCL} of
            {true, false} -> {[{<<"content-length">>, <<"0">>}], false};
            {false, false} -> {[{<<"transfer-encoding">>, <<"chunked">>}], true};
            _ -> {[], false}
        end,
    skir_rpc_sys_ffi:cell_set(ChunkedCell, UseChunked),
    HeadBin = format_h1_head(Status, Headers ++ ExtraHeaders),
    _ = Transport:send(Sock, HeadBin),
    nil.

send_data({h2, ConnPid, StreamId, _Chan}, Bin, EndStream) ->
    skir_rpc_h2_conn:send_data(ConnPid, StreamId, Bin, EndStream),
    nil;
send_data({h1, Transport, Sock, _Chan, ChunkedCell}, Bin, EndStream) ->
    UseChunked = skir_rpc_sys_ffi:cell_get(ChunkedCell),
    case UseChunked of
        true ->
            if
                byte_size(Bin) > 0 ->
                    Hex = list_to_binary(integer_to_list(byte_size(Bin), 16)),
                    _ = Transport:send(Sock, [Hex, <<"\r\n">>, Bin, <<"\r\n">>]);
                true ->
                    ok
            end,
            if
                EndStream ->
                    _ = Transport:send(Sock, <<"0\r\n\r\n">>);
                true ->
                    ok
            end;
        false ->
            if
                byte_size(Bin) > 0 -> _ = Transport:send(Sock, Bin);
                true -> ok
            end
    end,
    nil.

send_simple_response({h2, ConnPid, StreamId, _Chan}, Status, Headers, Body) ->
    H2Headers = [{<<":status">>, integer_to_binary(Status)} | Headers],
    case byte_size(Body) of
        0 ->
            skir_rpc_h2_conn:send_headers(ConnPid, StreamId, H2Headers, true);
        _ ->
            skir_rpc_h2_conn:send_headers(ConnPid, StreamId, H2Headers, false),
            skir_rpc_h2_conn:send_data(ConnPid, StreamId, Body, true)
    end,
    nil;
send_simple_response({h1, Transport, Sock, _Chan, _ChunkedCell}, Status, Headers, Body) ->
    CL = integer_to_binary(byte_size(Body)),
    AllHeaders = Headers ++ [{<<"content-length">>, CL}, {<<"connection">>, <<"close">>}],
    HeadBin = format_h1_head(Status, AllHeaders),
    _ = Transport:send(Sock, [HeadBin, Body]),
    nil.

read_event({h2, _ConnPid, _StreamId, Chan}, TimeoutMs) ->
    map_chan_ev(skir_rpc_sys_ffi:chan_pop(Chan, TimeoutMs));
read_event({h1, _Transport, _Sock, Chan, _ChunkedCell}, TimeoutMs) ->
    map_chan_ev(skir_rpc_sys_ffi:chan_pop(Chan, TimeoutMs)).

map_chan_ev({chan_item, {data, Bin}}) -> {ev_data, Bin};
map_chan_ev({chan_item, end_stream}) -> ev_end_stream;
map_chan_ev({chan_item, payload_too_large}) -> ev_payload_too_large;
map_chan_ev({chan_item, {rst, _Code}}) -> ev_cancelled;
map_chan_ev({chan_item, conn_closed}) -> ev_cancelled;
map_chan_ev(chan_closed) -> ev_end_stream;
map_chan_ev(chan_timeout) -> ev_timeout.

format_h1_head(Status, Headers) ->
    StatusLine = [<<"HTTP/1.1 ">>, integer_to_binary(Status), <<" ">>, status_reason(Status), <<"\r\n">>],
    HeaderLines = [[K, <<": ">>, V, <<"\r\n">>] || {K, V} <- Headers],
    iolist_to_binary([StatusLine, HeaderLines, <<"\r\n">>]).

status_reason(200) -> <<"OK">>;
status_reason(204) -> <<"No Content">>;
status_reason(400) -> <<"Bad Request">>;
status_reason(401) -> <<"Unauthorized">>;
status_reason(403) -> <<"Forbidden">>;
status_reason(404) -> <<"Not Found">>;
status_reason(405) -> <<"Method Not Allowed">>;
status_reason(409) -> <<"Conflict">>;
status_reason(413) -> <<"Payload Too Large">>;
status_reason(429) -> <<"Too Many Requests">>;
status_reason(431) -> <<"Request Header Fields Too Large">>;
status_reason(500) -> <<"Internal Server Error">>;
status_reason(501) -> <<"Not Implemented">>;
status_reason(503) -> <<"Service Unavailable">>;
status_reason(504) -> <<"Gateway Timeout">>;
status_reason(_) -> <<"Status">>.
