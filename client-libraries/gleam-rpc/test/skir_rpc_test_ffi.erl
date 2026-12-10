-module(skir_rpc_test_ffi).
-export([
    http_request/4,
    generate_test_certs/0,
    run_node_script/2,
    start_node_server/2,
    stop_port/1,
    cwd/0,
    tcp_connect/2,
    tcp_send/2,
    tcp_recv_all/2,
    tcp_recv_some/2,
    tcp_close/1,
    h2_encode_headers/1,
    h2_make_frame/4,
    h2_read_frames/2
]).

cwd() ->
    {ok, Dir} = file:get_cwd(),
    list_to_binary(Dir).

http_request(MethodBin, UrlBin, HeadersList, BodyBin) ->
    _ = application:ensure_all_started(inets),
    _ = application:ensure_all_started(ssl),
    Method = list_to_atom(string:lowercase(binary_to_list(MethodBin))),
    Url = binary_to_list(UrlBin),
    ReqHeaders = [{binary_to_list(K), binary_to_list(V)} || {K, V} <- HeadersList],
    {ContentType, FilteredHeaders} =
        lists:foldl(
            fun({K, V}, {CtAcc, HAcc}) ->
                case string:lowercase(K) of
                    "content-type" -> {V, HAcc};
                    _ -> {CtAcc, [{K, V} | HAcc]}
                end
            end,
            {"text/plain; charset=utf-8", []},
            ReqHeaders
        ),
    Req =
        case Method of
            post -> {Url, lists:reverse(FilteredHeaders), ContentType, BodyBin};
            _ -> {Url, ReqHeaders}
        end,
    case httpc:request(Method, Req, [{timeout, 10000}, {autoredirect, false}], [{body_format, binary}]) of
        {ok, {{_, Status, _}, RespHeaders, RespBody}} ->
            NormH = [{list_to_binary(string:lowercase(K)), list_to_binary(V)} || {K, V} <- RespHeaders],
            BodyOut =
                if
                    is_binary(RespBody) -> RespBody;
                    is_list(RespBody) -> list_to_binary(RespBody);
                    true -> <<>>
                end,
            {ok, {Status, NormH, BodyOut}};
        {error, Reason} ->
            {error, iolist_to_binary(io_lib:format("~p", [Reason]))}
    end.

%% Generates CA, server (SAN=127.0.0.1,localhost), and client PEM certs using openssl.
generate_test_certs() ->
    Dir = "/tmp/skir_gleam_rpc_certs_" ++ integer_to_list(erlang:unique_integer([positive])),
    ok = filelib:ensure_dir(Dir ++ "/x"),
    Cmd =
        "set -e\n"
        "cd " ++ Dir ++ "\n"
        "openssl req -x509 -newkey rsa:2048 -nodes -keyout ca.key -out ca.crt -days 1 -subj '/CN=SkirTestCA' 2>/dev/null\n"
        "openssl req -newkey rsa:2048 -nodes -keyout server.key -out server.csr -subj '/CN=localhost' 2>/dev/null\n"
        "printf 'subjectAltName=DNS:localhost,IP:127.0.0.1\\nextendedKeyUsage=serverAuth\\n' > server.ext\n"
        "openssl x509 -req -in server.csr -CA ca.crt -CAkey ca.key -CAcreateserial -out server.crt -days 1 -extfile server.ext 2>/dev/null\n"
        "openssl req -newkey rsa:2048 -nodes -keyout client.key -out client.csr -subj '/CN=SkirTestClient' 2>/dev/null\n"
        "printf 'extendedKeyUsage=clientAuth\\n' > client.ext\n"
        "openssl x509 -req -in client.csr -CA ca.crt -CAkey ca.key -CAcreateserial -out client.crt -days 1 -extfile client.ext 2>/dev/null\n",
    _ = os:cmd(Cmd),
    {ok, CaPem} = file:read_file(Dir ++ "/ca.crt"),
    {ok, ServerCert} = file:read_file(Dir ++ "/server.crt"),
    {ok, ServerKey} = file:read_file(Dir ++ "/server.key"),
    {ok, ClientCert} = file:read_file(Dir ++ "/client.crt"),
    {ok, ClientKey} = file:read_file(Dir ++ "/client.key"),
    _ = os:cmd("rm -rf " ++ Dir),
    {CaPem, ServerCert, ServerKey, ClientCert, ClientKey}.

%% Runs a short-lived Node.js ESM script and returns {ok, StdoutBin} or {error, OutputBin}.
run_node_script(ScriptBin, EnvPairs) ->
    TmpFile = "/tmp/skir_gleam_interop_" ++ integer_to_list(erlang:unique_integer([positive])) ++ ".mjs",
    ok = file:write_file(TmpFile, ScriptBin),
    Env = [{binary_to_list(K), binary_to_list(V)} || {K, V} <- EnvPairs],
    Node = os:find_executable("node"),
    Port = open_port(
        {spawn_executable, Node},
        [{args, [TmpFile]}, {env, Env}, binary, exit_status, stderr_to_stdout]
    ),
    Res = collect_port_output(Port, []),
    _ = file:delete(TmpFile),
    Res.

collect_port_output(Port, Acc) ->
    receive
        {Port, {data, Data}} ->
            collect_port_output(Port, [Data | Acc]);
        {Port, {exit_status, 0}} ->
            {ok, iolist_to_binary(lists:reverse(Acc))};
        {Port, {exit_status, Code}} ->
            Out = iolist_to_binary(lists:reverse(Acc)),
            {error, iolist_to_binary(io_lib:format("node exited ~p: ~s", [Code, Out]))}
    after 30000 ->
        try port_close(Port) catch _:_ -> ok end,
        {error, <<"node script timed out">>}
    end.

%% Starts a background Node.js server script that prints "READY <url>\n" on stdout.
start_node_server(ScriptBin, EnvPairs) ->
    TmpFile = "/tmp/skir_gleam_interop_srv_" ++ integer_to_list(erlang:unique_integer([positive])) ++ ".mjs",
    ok = file:write_file(TmpFile, ScriptBin),
    Env = [{binary_to_list(K), binary_to_list(V)} || {K, V} <- EnvPairs],
    Node = os:find_executable("node"),
    Port = open_port(
        {spawn_executable, Node},
        [{args, [TmpFile]}, {env, Env}, binary, exit_status, stderr_to_stdout, {line, 4096}]
    ),
    wait_for_ready(Port, TmpFile, []).

wait_for_ready(Port, TmpFile, Acc) ->
    receive
        {Port, {data, {eol, <<"READY ", Url/binary>>}}} ->
            {ok, {Port, TmpFile, Url}};
        {Port, {data, {eol, Line}}} ->
            wait_for_ready(Port, TmpFile, [Line | Acc]);
        {Port, {exit_status, Code}} ->
            _ = file:delete(TmpFile),
            Out = iolist_to_binary(lists:join(<<"\n">>, lists:reverse(Acc))),
            {error, iolist_to_binary(io_lib:format("node server exited ~p: ~s", [Code, Out]))}
    after 15000 ->
        try port_close(Port) catch _:_ -> ok end,
        _ = file:delete(TmpFile),
        {error, <<"node server startup timeout">>}
    end.

stop_port({Port, TmpFile, _Url}) ->
    try port_close(Port) catch _:_ -> ok end,
    _ = file:delete(TmpFile),
    nil.

%% ============================================================================
%% Raw TCP & HTTP/2 Frame Helpers for Hardening Tests
%% ============================================================================

tcp_connect(HostBin, Port) ->
    HostStr = binary_to_list(HostBin),
    case gen_tcp:connect(HostStr, Port, [binary, {active, false}, {nodelay, true}], 5000) of
        {ok, Sock} -> {ok, Sock};
        {error, Reason} -> {error, iolist_to_binary(io_lib:format("~p", [Reason]))}
    end.

tcp_send(Sock, Bin) ->
    case gen_tcp:send(Sock, Bin) of
        ok -> {ok, nil};
        {error, Reason} -> {error, iolist_to_binary(io_lib:format("~p", [Reason]))}
    end.

tcp_recv_all(Sock, TimeoutMs) ->
    Deadline = erlang:monotonic_time(millisecond) + TimeoutMs,
    tcp_recv_all_loop(Sock, Deadline, []).

tcp_recv_all_loop(Sock, Deadline, Acc) ->
    Rem = Deadline - erlang:monotonic_time(millisecond),
    if
        Rem =< 0 ->
            {error, {timeout, iolist_to_binary(lists:reverse(Acc))}};
        true ->
            case gen_tcp:recv(Sock, 0, Rem) of
                {ok, Data} ->
                    tcp_recv_all_loop(Sock, Deadline, [Data | Acc]);
                {error, closed} ->
                    {ok, iolist_to_binary(lists:reverse(Acc))};
                {error, Reason} ->
                    {error, {Reason, iolist_to_binary(lists:reverse(Acc))}}
            end
    end.

tcp_recv_some(Sock, TimeoutMs) ->
    case gen_tcp:recv(Sock, 0, TimeoutMs) of
        {ok, Data} -> {ok, Data};
        {error, closed} -> {error, <<"closed">>};
        {error, timeout} -> {error, <<"timeout">>};
        {error, Reason} -> {error, iolist_to_binary(io_lib:format("~p", [Reason]))}
    end.

tcp_close(Sock) ->
    _ = gen_tcp:close(Sock),
    nil.

h2_encode_headers(Headers) ->
    Enc0 = skir_rpc_hpack:new(),
    {Bin, _Enc1} = skir_rpc_hpack:encode(Headers, Enc0),
    Bin.

h2_make_frame(Type, Flags, StreamId, Payload) ->
    Len = byte_size(Payload),
    <<Len:24, Type:8, Flags:8, 0:1, StreamId:31, Payload/binary>>.

%% Reads HTTP/2 frames from Sock until either EOF/closed or TimeoutMs elapses.
%% Returns {Frames, ClosedBool} where each frame is {Type, Flags, StreamId, Payload}.
h2_read_frames(Sock, TimeoutMs) ->
    Deadline = erlang:monotonic_time(millisecond) + TimeoutMs,
    h2_read_frames_loop(Sock, Deadline, <<>>, []).

h2_read_frames_loop(Sock, Deadline, Buf, Acc) ->
    {Frames, RestBuf} = parse_h2_frames(Buf, []),
    Acc1 = Acc ++ Frames,
    Rem = Deadline - erlang:monotonic_time(millisecond),
    if
        Rem =< 0 ->
            {Acc1, false};
        true ->
            case gen_tcp:recv(Sock, 0, Rem) of
                {ok, Data} ->
                    h2_read_frames_loop(Sock, Deadline, <<RestBuf/binary, Data/binary>>, Acc1);
                {error, closed} ->
                    {Acc1, true};
                {error, timeout} ->
                    {Acc1, false};
                {error, _} ->
                    {Acc1, true}
            end
    end.

parse_h2_frames(<<Len:24, Type:8, Flags:8, _:1, StreamId:31, Rest/binary>>, Acc) when byte_size(Rest) >= Len ->
    <<Payload:Len/binary, Tail/binary>> = Rest,
    parse_h2_frames(Tail, [{Type, Flags, StreamId, Payload} | Acc]);
parse_h2_frames(Buf, Acc) ->
    {lists:reverse(Acc), Buf}.
