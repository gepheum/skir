-module(skir_rpc_client_ffi).
-export([
    pool_new/4,
    pool_connect/4,
    pool_open_stream/6,
    pool_close/1,
    stream_send_data/3,
    stream_reset/1,
    stream_read_event/2
]).

-record(pool_state, {
    max_sessions :: pos_integer(),
    keepalive_interval :: undefined | pos_integer(),
    keepalive_timeout :: pos_integer(),
    tls_opt :: any(),
    %% #{ {Scheme, Host, Port} => [ConnPid] }
    sessions = #{} :: map(),
    %% #{ MonRef => {Key, ConnPid} }
    monitors = #{} :: map()
}).

pool_new(MaxSessions, KeepaliveIntervalOpt, KeepaliveTimeoutMs, TlsOpt) ->
    _ = application:ensure_all_started(ssl),
    KAInt =
        case KeepaliveIntervalOpt of
            {some, Ms} when Ms > 0 -> Ms;
            _ -> undefined
        end,
    spawn(fun() ->
        pool_loop(#pool_state{
            max_sessions = max(1, MaxSessions),
            keepalive_interval = KAInt,
            keepalive_timeout = max(100, KeepaliveTimeoutMs),
            tls_opt = TlsOpt
        })
    end).

pool_connect(PoolPid, Scheme, Host, Port) ->
    Ref = make_ref(),
    MRef = monitor(process, PoolPid),
    PoolPid ! {connect, {Scheme, Host, Port}, self(), Ref},
    receive
        {Ref, Res} ->
            demonitor(MRef, [flush]),
            Res;
        {'DOWN', MRef, process, PoolPid, _} ->
            {error, <<"client pool closed">>}
    after 15000 ->
        demonitor(MRef, [flush]),
        {error, <<"connect timeout">>}
    end.

pool_open_stream(PoolPid, Scheme, Host, Port, Headers, EndStream) ->
    Ref = make_ref(),
    MRef = monitor(process, PoolPid),
    PoolPid ! {open_stream, {Scheme, Host, Port}, Headers, EndStream, self(), Ref},
    receive
        {Ref, Res} ->
            demonitor(MRef, [flush]),
            Res;
        {'DOWN', MRef, process, PoolPid, _} ->
            {error, <<"client pool closed">>}
    after 15000 ->
        demonitor(MRef, [flush]),
        {error, <<"open stream timeout">>}
    end.

pool_close(PoolPid) ->
    PoolPid ! close,
    nil.

%% ============================================================================
%% Pool Loop
%% ============================================================================

pool_loop(State) ->
    receive
        {'DOWN', MRef, process, _Pid, _Reason} ->
            State1 = remove_monitored(MRef, State),
            pool_loop(State1);
        {connect, Key, From, Ref} ->
            case ensure_session(Key, State) of
                {ok, _ConnPid, State1} ->
                    From ! {Ref, {ok, nil}},
                    pool_loop(State1);
                {error, Reason, State1} ->
                    From ! {Ref, {error, Reason}},
                    pool_loop(State1)
            end;
        {open_stream, Key, Headers, EndStream, From, Ref} ->
            case try_open_on_pool(Key, Headers, EndStream, State) of
                {ok, Handle, State1} ->
                    From ! {Ref, {ok, Handle}},
                    pool_loop(State1);
                {error, Reason, State1} ->
                    From ! {Ref, {error, Reason}},
                    pool_loop(State1)
            end;
        close ->
            maps:foreach(
                fun(_Key, Pids) ->
                    lists:foreach(fun(P) -> skir_rpc_h2_conn:close(P) end, Pids)
                end,
                State#pool_state.sessions
            ),
            ok
    end.

remove_monitored(MRef, State = #pool_state{sessions = Sessions, monitors = Mons}) ->
    case maps:take(MRef, Mons) of
        {{Key, Pid}, Mons1} ->
            List = lists:delete(Pid, maps:get(Key, Sessions, [])),
            Sessions1 =
                case List of
                    [] -> maps:remove(Key, Sessions);
                    _ -> maps:put(Key, List, Sessions)
                end,
            State#pool_state{sessions = Sessions1, monitors = Mons1};
        error ->
            State
    end.

ensure_session(Key, State = #pool_state{sessions = Sessions}) ->
    Existing = maps:get(Key, Sessions, []),
    case find_usable_session(Existing) of
        {ok, Pid} ->
            {ok, Pid, State};
        none ->
            dial_session(Key, State)
    end.

find_usable_session([]) ->
    none;
find_usable_session([Pid | Rest]) ->
    case skir_rpc_h2_conn:get_stats(Pid) of
        {ok, #{draining := false, active_streams := Active, max_concurrent_streams := Max}} when Active < Max ->
            {ok, Pid};
        _ ->
            find_usable_session(Rest)
    end.

try_open_on_pool(Key, Headers, EndStream, State = #pool_state{sessions = Sessions, max_sessions = MaxSess}) ->
    Existing = maps:get(Key, Sessions, []),
    case try_open_existing(Existing, Headers, EndStream) of
        {ok, Handle} ->
            {ok, Handle, State};
        none ->
            LiveCount = length([P || P <- Existing, is_process_alive(P)]),
            if
                LiveCount < MaxSess ->
                    case dial_session(Key, State) of
                        {ok, NewPid, State1} ->
                            case skir_rpc_h2_conn:open_stream(NewPid, Headers, EndStream) of
                                {ok, StreamId, Chan} ->
                                    {ok, {NewPid, StreamId, Chan}, State1};
                                {error, R} ->
                                    {error, iolist_to_binary(io_lib:format("open stream failed: ~p", [R])), State1}
                            end;
                        {error, Reason, State1} ->
                            {error, Reason, State1}
                    end;
                true ->
                    %% Fallback: try dialing if all existing are draining
                    case dial_session(Key, State) of
                        {ok, NewPid, State1} ->
                            case skir_rpc_h2_conn:open_stream(NewPid, Headers, EndStream) of
                                {ok, StreamId, Chan} ->
                                    {ok, {NewPid, StreamId, Chan}, State1};
                                {error, R} ->
                                    {error, iolist_to_binary(io_lib:format("open stream failed: ~p", [R])), State1}
                            end;
                        {error, Reason, State1} ->
                            {error, Reason, State1}
                    end
            end
    end.

try_open_existing([], _Headers, _EndStream) ->
    none;
try_open_existing([Pid | Rest], Headers, EndStream) ->
    case skir_rpc_h2_conn:open_stream(Pid, Headers, EndStream) of
        {ok, StreamId, Chan} ->
            {ok, {Pid, StreamId, Chan}};
        {error, _} ->
            try_open_existing(Rest, Headers, EndStream)
    end.

dial_session(Key = {Scheme, HostBin, Port}, State = #pool_state{sessions = Sessions, monitors = Mons, tls_opt = TlsOpt, keepalive_interval = KAInt, keepalive_timeout = KATimeout}) ->
    HostStr = binary_to_list(HostBin),
    BaseOpts = [binary, {active, false}, {nodelay, true}],
    ConnRes =
        case Scheme of
            <<"https">> ->
                SslOpts =
                    case TlsOpt of
                        {some, {CaPemOpt, CertPemOpt, KeyPemOpt, ServerNameOpt, RejectUnauth}} ->
                            skir_rpc_sys_ffi:pem_to_client_ssl_opts(
                                CaPemOpt, CertPemOpt, KeyPemOpt, ServerNameOpt, RejectUnauth
                            );
                        none ->
                            skir_rpc_sys_ffi:pem_to_client_ssl_opts(none, none, none, none, true)
                    end,
                case ssl:connect(HostStr, Port, BaseOpts ++ SslOpts, 10000) of
                    {ok, S1} -> {ok, ssl, S1};
                    {error, R1} -> {error, R1}
                end;
            _ ->
                case gen_tcp:connect(HostStr, Port, BaseOpts, 10000) of
                    {ok, S2} -> {ok, gen_tcp, S2};
                    {error, R2} -> {error, R2}
                end
        end,
    case ConnRes of
        {error, Reason} ->
            {error, iolist_to_binary(io_lib:format("connect failed: ~p", [Reason])), State};
        {ok, Transport, Sock} ->
            H2Opts = #{
                keepalive_interval_ms => KAInt,
                keepalive_timeout_ms => KATimeout
            },
            case skir_rpc_h2_conn:start_client(Transport, Sock, H2Opts, undefined) of
                {ok, ConnPid} ->
                    MRef = monitor(process, ConnPid),
                    List = [ConnPid | maps:get(Key, Sessions, [])],
                    State1 = State#pool_state{
                        sessions = maps:put(Key, List, Sessions),
                        monitors = maps:put(MRef, {Key, ConnPid}, Mons)
                    },
                    {ok, ConnPid, State1};
                {error, Reason} ->
                    try Transport:close(Sock) catch _:_ -> ok end,
                    {error, iolist_to_binary(io_lib:format("h2 handshake failed: ~p", [Reason])), State}
            end
    end.

%% ============================================================================
%% Stream Handle Operations (Called from Gleam)
%% ============================================================================

stream_send_data({ConnPid, StreamId, _Chan}, Bin, EndStream) ->
    skir_rpc_h2_conn:send_data(ConnPid, StreamId, Bin, EndStream),
    nil.

stream_reset({ConnPid, StreamId, _Chan}) ->
    skir_rpc_h2_conn:reset_stream(ConnPid, StreamId, 8),
    nil.

stream_read_event({_ConnPid, _StreamId, Chan}, TimeoutMs) ->
    case skir_rpc_sys_ffi:chan_pop(Chan, TimeoutMs) of
        {chan_item, {headers, Headers}} -> {cev_headers, Headers};
        {chan_item, {trailers, Trailers}} -> {cev_trailers, Trailers};
        {chan_item, {data, Bin}} -> {cev_data, Bin};
        {chan_item, end_stream} -> cev_end_stream;
        {chan_item, {rst, Code}} -> {cev_rst, Code};
        {chan_item, conn_closed} -> cev_conn_closed;
        chan_closed -> cev_end_stream;
        chan_timeout -> cev_timeout
    end.
