-module(skir_client_http1_ffi).
-export([post/4, now_ms/0]).

now_ms() ->
    erlang:system_time(millisecond).

post(UrlBin, HeadersList, BodyBin, TimeoutMs) ->
    _ = application:ensure_all_started(inets),
    _ = application:ensure_all_started(ssl),
    UrlStr = binary_to_list(UrlBin),
    ReqHeaders = [
        {binary_to_list(K), binary_to_list(V)}
     || {K, V} <- HeadersList
    ],
    ContentType = find_content_type(HeadersList, "text/plain; charset=utf-8"),
    HttpOpts =
        case TimeoutMs of
            T when is_integer(T), T > 0 ->
                [{timeout, T}, {connect_timeout, min(T, 10000)}, {autoredirect, false}];
            _ ->
                [{autoredirect, false}]
        end,
    Opts = [{body_format, binary}],
    case httpc:request(post, {UrlStr, ReqHeaders, ContentType, BodyBin}, HttpOpts, Opts) of
        {ok, {{_Ver, StatusCode, _Reason}, RespHeaders, RespBody}} ->
            NormHeaders = [
                {list_to_binary(string:lowercase(K)), list_to_binary(V)}
             || {K, V} <- RespHeaders
            ],
            BodyOut =
                if
                    is_binary(RespBody) -> RespBody;
                    is_list(RespBody) -> list_to_binary(RespBody);
                    true -> <<>>
                end,
            {ok, {StatusCode, NormHeaders, BodyOut}};
        {error, timeout} ->
            {error, ffi_timeout};
        {error, {failed_connect, _}} ->
            {error, {ffi_transport, <<"connection failed">>}};
        {error, Reason} ->
            Msg = iolist_to_binary(io_lib:format("~p", [Reason])),
            {error, {ffi_transport, Msg}}
    end.

find_content_type([], Default) ->
    Default;
find_content_type([{K, V} | Rest], Default) ->
    case string:lowercase(binary_to_list(K)) of
        "content-type" -> binary_to_list(V);
        _ -> find_content_type(Rest, Default)
    end.
