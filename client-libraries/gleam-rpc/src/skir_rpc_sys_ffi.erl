-module(skir_rpc_sys_ffi).
-export([
    now_ms/0,
    sleep_ms/1,
    random_float/0,
    gzip_compress/1,
    gzip_decompress_bounded/2,
    deflate_compress/1,
    deflate_decompress_bounded/2,
    dns_resolve/1,
    cell_new/1,
    cell_get/1,
    cell_set/2,
    cell_update/2,
    cancel_new/0,
    cancel_trigger/1,
    cancel_is_cancelled/1,
    cancel_on_cancel/2,
    spawn_fn/1,
    chan_new/0,
    chan_push/2,
    chan_close/1,
    chan_pop/2,
    url_encode/1,
    url_decode/1,
    pem_to_server_ssl_opts/4,
    pem_to_client_ssl_opts/5,
    health_new/0,
    health_set/3,
    health_get/2,
    health_subscribe/2,
    health_unsubscribe/3
]).

now_ms() ->
    erlang:system_time(millisecond).

sleep_ms(Ms) when Ms =< 0 ->
    nil;
sleep_ms(Ms) ->
    timer:sleep(Ms),
    nil.

random_float() ->
    rand:uniform().

%% ============================================================================
%% Bounded Gzip & Deflate Compression / Decompression (Zip-Bomb Protection)
%% ============================================================================

gzip_compress(Bin) ->
    Z = zlib:open(),
    try
        ok = zlib:deflateInit(Z, default, deflated, 16 + 15, 8, default),
        Out = zlib:deflate(Z, Bin, finish),
        ok = zlib:deflateEnd(Z),
        {ok, iolist_to_binary(Out)}
    catch
        _:Reason ->
            {error, iolist_to_binary(io_lib:format("gzip compress failed: ~p", [Reason]))}
    after
        zlib:close(Z)
    end.

gzip_decompress_bounded(Bin, MaxBytes) ->
    inflate_bounded(Bin, 16 + 15, MaxBytes).

deflate_compress(Bin) ->
    Z = zlib:open(),
    try
        ok = zlib:deflateInit(Z, default, deflated, 15, 8, default),
        Out = zlib:deflate(Z, Bin, finish),
        ok = zlib:deflateEnd(Z),
        {ok, iolist_to_binary(Out)}
    catch
        _:Reason ->
            {error, iolist_to_binary(io_lib:format("deflate compress failed: ~p", [Reason]))}
    after
        zlib:close(Z)
    end.

deflate_decompress_bounded(Bin, MaxBytes) ->
    case inflate_bounded(Bin, 15, MaxBytes) of
        {ok, _} = Ok ->
            Ok;
        {error, resource_exhausted} = Err ->
            Err;
        {error, _} ->
            %% Fallback to raw deflate (-15) if peer used raw deflate
            inflate_bounded(Bin, -15, MaxBytes)
    end.

inflate_bounded(Bin, WindowBits, MaxBytes) ->
    Z = zlib:open(),
    try
        ok = zlib:inflateInit(Z, WindowBits),
        Res = inflate_safe_loop(Z, zlib:safeInflate(Z, Bin), MaxBytes, 0, []),
        case Res of
            {ok, Out} ->
                try zlib:inflateEnd(Z) catch _:_ -> ok end,
                {ok, Out};
            Err ->
                Err
        end
    catch
        _:Reason ->
            {error, {data_error, iolist_to_binary(io_lib:format("decompress failed: ~p", [Reason]))}}
    after
        zlib:close(Z)
    end.

inflate_safe_loop(Z, {continue, Chunk}, MaxBytes, Total, Acc) ->
    Bin = iolist_to_binary(Chunk),
    NewTotal = Total + byte_size(Bin),
    if
        NewTotal > MaxBytes ->
            {error, resource_exhausted};
        true ->
            inflate_safe_loop(Z, zlib:safeInflate(Z, []), MaxBytes, NewTotal, [Bin | Acc])
    end;
inflate_safe_loop(_Z, {finished, Chunk}, MaxBytes, Total, Acc) ->
    Bin = iolist_to_binary(Chunk),
    NewTotal = Total + byte_size(Bin),
    if
        NewTotal > MaxBytes ->
            {error, resource_exhausted};
        true ->
            {ok, iolist_to_binary(lists:reverse([Bin | Acc]))}
    end.

%% ============================================================================
%% DNS Resolution
%% ============================================================================

dns_resolve(HostBin) ->
    HostStr = binary_to_list(HostBin),
    V4 =
        case inet:getaddrs(HostStr, inet) of
            {ok, Addrs4} -> [list_to_binary(inet:ntoa(A)) || A <- Addrs4];
            {error, _} -> []
        end,
    V6 =
        case inet:getaddrs(HostStr, inet6) of
            {ok, Addrs6} -> [list_to_binary(inet:ntoa(A)) || A <- Addrs6];
            {error, _} -> []
        end,
    All = V4 ++ V6,
    case All of
        [] -> {error, <<"DNS resolution returned no addresses for ", HostBin/binary>>};
        _ -> {ok, All}
    end.

%% ============================================================================
%% Process-Backed Mutable Cell (Safe Across BEAM Processes)
%% ============================================================================

cell_new(InitVal) ->
    spawn(fun() -> cell_loop(InitVal) end).

cell_loop(Val) ->
    receive
        {get, From, Ref} ->
            From ! {Ref, Val},
            cell_loop(Val);
        {set, NewVal, From, Ref} ->
            From ! {Ref, ok},
            cell_loop(NewVal);
        {update, Fun, From, Ref} ->
            NewVal = Fun(Val),
            From ! {Ref, NewVal},
            cell_loop(NewVal)
    end.

cell_get(Pid) ->
    Ref = make_ref(),
    Pid ! {get, self(), Ref},
    receive
        {Ref, Val} -> Val
    end.

cell_set(Pid, NewVal) ->
    Ref = make_ref(),
    Pid ! {set, NewVal, self(), Ref},
    receive
        {Ref, ok} -> nil
    end.

cell_update(Pid, Fun) ->
    Ref = make_ref(),
    Pid ! {update, Fun, self(), Ref},
    receive
        {Ref, NewVal} -> NewVal
    end.

%% ============================================================================
%% Cancellation Token (Process-Backed)
%% ============================================================================

cancel_new() ->
    spawn(fun() -> cancel_loop(false, []) end).

cancel_loop(Cancelled, Listeners) ->
    receive
        {is_cancelled, From, Ref} ->
            From ! {Ref, Cancelled},
            cancel_loop(Cancelled, Listeners);
        {on_cancel, Cb, From, Ref} ->
            From ! {Ref, ok},
            case Cancelled of
                true ->
                    spawn(fun() -> try Cb() catch _:_ -> ok end end),
                    cancel_loop(true, []);
                false ->
                    cancel_loop(false, [Cb | Listeners])
            end;
        trigger ->
            case Cancelled of
                true ->
                    cancel_loop(true, []);
                false ->
                    lists:foreach(fun(Cb) -> spawn(fun() -> try Cb() catch _:_ -> ok end end) end, lists:reverse(Listeners)),
                    cancel_loop(true, [])
            end
    end.

cancel_trigger(Pid) ->
    Pid ! trigger,
    nil.

cancel_is_cancelled(Pid) ->
    Ref = make_ref(),
    Pid ! {is_cancelled, self(), Ref},
    receive
        {Ref, B} -> B
    end.

cancel_on_cancel(Pid, Cb) ->
    Ref = make_ref(),
    Pid ! {on_cancel, Cb, self(), Ref},
    receive
        {Ref, ok} -> nil
    end.

spawn_fn(Fun) ->
    spawn(fun() -> Fun() end),
    nil.

%% ============================================================================
%% Unbounded FIFO Channel (for push-based streams & health watch)
%% ============================================================================

chan_new() ->
    spawn(fun() -> chan_loop(queue:new(), false, undefined) end).

chan_loop(Q, Closed, Waiter) ->
    receive
        {push, Item} ->
            case Closed of
                true ->
                    chan_loop(Q, true, Waiter);
                false ->
                    case Waiter of
                        {From, Ref} ->
                            From ! {Ref, {item, Item}},
                            chan_loop(Q, false, undefined);
                        undefined ->
                            chan_loop(queue:in(Item, Q), false, undefined)
                    end
            end;
        close ->
            case Waiter of
                {From, Ref} ->
                    From ! {Ref, closed},
                    chan_loop(Q, true, undefined);
                undefined ->
                    chan_loop(Q, true, undefined)
            end;
        {pop, From, Ref} ->
            case queue:out(Q) of
                {{value, Item}, Q1} ->
                    From ! {Ref, {item, Item}},
                    chan_loop(Q1, Closed, undefined);
                {empty, _} ->
                    case Closed of
                        true ->
                            From ! {Ref, closed},
                            chan_loop(Q, true, undefined);
                        false ->
                            chan_loop(Q, false, {From, Ref})
                    end
            end;
        {cancel_wait, Ref} ->
            case Waiter of
                {_, Ref} -> chan_loop(Q, Closed, undefined);
                _ -> chan_loop(Q, Closed, Waiter)
            end
    end.

chan_push(Pid, Item) ->
    Pid ! {push, Item},
    nil.

chan_close(Pid) ->
    Pid ! close,
    nil.

chan_pop(Pid, TimeoutMs) ->
    Ref = make_ref(),
    Pid ! {pop, self(), Ref},
    Wait =
        if
            TimeoutMs < 0 -> infinity;
            true -> TimeoutMs
        end,
    receive
        {Ref, {item, Item}} -> {chan_item, Item};
        {Ref, closed} -> chan_closed
    after Wait ->
        Pid ! {cancel_wait, Ref},
        chan_timeout
    end.

%% ============================================================================
%% Health Status Registry (Supports Check + Watch Subscribers)
%% ============================================================================

health_new() ->
    spawn(fun() -> health_loop(#{<<>> => <<"SERVING">>}, #{}) end).

health_loop(Statuses, Subs) ->
    receive
        {set, Service, Status, From, Ref} ->
            Old = maps:get(Service, Statuses, undefined),
            Statuses1 = maps:put(Service, Status, Statuses),
            if
                Old =/= Status ->
                    Watchers = maps:get(Service, Subs, []),
                    lists:foreach(
                        fun({_Id, Chan}) -> chan_push(Chan, Status) end,
                        Watchers
                    );
                true ->
                    ok
            end,
            From ! {Ref, ok},
            health_loop(Statuses1, Subs);
        {get, Service, From, Ref} ->
            Res =
                case maps:find(Service, Statuses) of
                    {ok, S} -> {ok, S};
                    error -> {error, nil}
                end,
            From ! {Ref, Res},
            health_loop(Statuses, Subs);
        {subscribe, Service, From, Ref} ->
            Id = make_ref(),
            Chan = chan_new(),
            Cur = maps:get(Service, Statuses, <<"SERVICE_UNKNOWN">>),
            chan_push(Chan, Cur),
            Watchers = maps:get(Service, Subs, []),
            Subs1 = maps:put(Service, [{Id, Chan} | Watchers], Subs),
            From ! {Ref, {Id, Chan}},
            health_loop(Statuses, Subs1);
        {unsubscribe, Service, Id} ->
            Watchers = maps:get(Service, Subs, []),
            Watchers1 = lists:keydelete(Id, 1, Watchers),
            case lists:keyfind(Id, 1, Watchers) of
                {Id, Chan} -> chan_close(Chan);
                false -> ok
            end,
            Subs1 = maps:put(Service, Watchers1, Subs),
            health_loop(Statuses, Subs1)
    end.

health_set(Pid, Service, Status) ->
    Ref = make_ref(),
    Pid ! {set, Service, Status, self(), Ref},
    receive
        {Ref, ok} -> nil
    end.

health_get(Pid, Service) ->
    Ref = make_ref(),
    Pid ! {get, Service, self(), Ref},
    receive
        {Ref, Res} -> Res
    end.

health_subscribe(Pid, Service) ->
    Ref = make_ref(),
    Pid ! {subscribe, Service, self(), Ref},
    receive
        {Ref, {Id, Chan}} -> {Id, Chan}
    end.

health_unsubscribe(Pid, Service, Id) ->
    Pid ! {unsubscribe, Service, Id},
    nil.

%% ============================================================================
%% URL Percent Encoding / Decoding
%% ============================================================================

url_encode(Bin) ->
    iolist_to_binary([
        case is_unreserved(B) of
            true -> <<B:8>>;
            false -> io_lib:format("%~2.16.0B", [B])
        end
     || <<B:8>> <= Bin
    ]).

is_unreserved(B) when B >= $A, B =< $Z -> true;
is_unreserved(B) when B >= $a, B =< $z -> true;
is_unreserved(B) when B >= $0, B =< $9 -> true;
is_unreserved($-) -> true;
is_unreserved($_) -> true;
is_unreserved($.) -> true;
is_unreserved($~) -> true;
is_unreserved(_) -> false.

url_decode(Bin) ->
    url_decode_loop(Bin, []).

url_decode_loop(<<>>, Acc) ->
    iolist_to_binary(lists:reverse(Acc));
url_decode_loop(<<$%, H1:8, H2:8, Rest/binary>>, Acc) ->
    case {hex_val(H1), hex_val(H2)} of
        {A, B} when A >= 0, B >= 0 ->
            url_decode_loop(Rest, [<<(A * 16 + B):8>> | Acc]);
        _ ->
            url_decode_loop(<<H1:8, H2:8, Rest/binary>>, [<<$%:8>> | Acc])
    end;
url_decode_loop(<<$+, Rest/binary>>, Acc) ->
    url_decode_loop(Rest, [<<$ :8>> | Acc]);
url_decode_loop(<<B:8, Rest/binary>>, Acc) ->
    url_decode_loop(Rest, [<<B:8>> | Acc]).

hex_val(C) when C >= $0, C =< $9 -> C - $0;
hex_val(C) when C >= $A, C =< $F -> C - $A + 10;
hex_val(C) when C >= $a, C =< $f -> C - $a + 10;
hex_val(_) -> -1.

%% ============================================================================
%% PEM -> OTP :ssl options
%% ============================================================================

pem_to_server_ssl_opts(CertPem, KeyPem, CaPemOpt, RequireClientCert) ->
    CertDers = [Der || {'Certificate', Der, not_encrypted} <- public_key:pem_decode(CertPem)],
    KeyEntries = public_key:pem_decode(KeyPem),
    KeyOpt = decode_key_entry(KeyEntries),
    BaseOpts =
        case CertDers of
            [Single] -> [{cert, Single}, KeyOpt];
            [Leaf | Chain] -> [{certs_keys, [#{cert => [Leaf | Chain], key => element(2, KeyOpt)}]}]
        end,
    CaOpts =
        case CaPemOpt of
            {some, CaPem} ->
                CaDers = [Der || {'Certificate', Der, not_encrypted} <- public_key:pem_decode(CaPem)],
                [{cacerts, CaDers}];
            none ->
                []
        end,
    VerifyOpts =
        case RequireClientCert of
            true -> [{verify, verify_peer}, {fail_if_no_peer_cert, true}];
            false -> [{verify, verify_none}]
        end,
    BaseOpts ++ CaOpts ++ VerifyOpts ++ [{alpn_preferred_protocols, [<<"h2">>, <<"http/1.1">>]}].

pem_to_client_ssl_opts(CaPemOpt, CertPemOpt, KeyPemOpt, ServerNameOpt, RejectUnauthorized) ->
    VerifyOpts =
        case RejectUnauthorized of
            true ->
                case CaPemOpt of
                    {some, CaPem} ->
                        CaDers = [Der || {'Certificate', Der, not_encrypted} <- public_key:pem_decode(CaPem)],
                        [{verify, verify_peer}, {cacerts, CaDers}];
                    none ->
                        [{verify, verify_peer}, {cacerts, public_key:cacerts_get()}]
                end;
            false ->
                [{verify, verify_none}]
        end,
    ClientCertOpts =
        case {CertPemOpt, KeyPemOpt} of
            {{some, CertPem}, {some, KeyPem}} ->
                CertDers = [Der || {'Certificate', Der, not_encrypted} <- public_key:pem_decode(CertPem)],
                KeyOpt = decode_key_entry(public_key:pem_decode(KeyPem)),
                case CertDers of
                    [Single] -> [{cert, Single}, KeyOpt];
                    [Leaf | Chain] -> [{certs_keys, [#{cert => [Leaf | Chain], key => element(2, KeyOpt)}]}]
                end;
            _ ->
                []
        end,
    SniOpts =
        case ServerNameOpt of
            {some, Sni} -> [{server_name_indication, binary_to_list(Sni)}];
            none -> []
        end,
    VerifyOpts ++ ClientCertOpts ++ SniOpts ++ [{alpn_advertised_protocols, [<<"h2">>]}].

decode_key_entry([{Type, Der, not_encrypted} | _]) ->
    {key, {Type, Der}}.
