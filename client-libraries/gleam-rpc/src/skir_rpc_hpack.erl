-module(skir_rpc_hpack).
-export([
    new/0,
    new/1,
    set_max_table_size/2,
    encode/2,
    decode/2
]).

-record(hpack_state, {
    max_size = 4096 :: non_neg_integer(),
    size = 0 :: non_neg_integer(),
    dyn = [] :: [{binary(), binary()}]
}).

new() ->
    #hpack_state{}.

new(MaxSize) ->
    #hpack_state{max_size = MaxSize}.

set_max_table_size(State, NewMax) ->
    evict(State#hpack_state{max_size = NewMax}).

%% ============================================================================
%% Encoding
%% ============================================================================

encode(Headers, State) ->
    encode_loop(Headers, State, []).

encode_loop([], State, Acc) ->
    {iolist_to_binary(lists:reverse(Acc)), State};
encode_loop([{Name0, Val0} | Rest], State, Acc) ->
    Name = ensure_bin(Name0),
    Val = ensure_bin(Val0),
    case find_exact(Name, Val, State) of
        {ok, Idx} ->
            Bin = encode_int(Idx, 7, 2#10000000),
            encode_loop(Rest, State, [Bin | Acc]);
        not_found ->
            case find_name(Name, State) of
                {ok, NameIdx} ->
                    %% Literal header field with incremental indexing - indexed name
                    HBin = [
                        encode_int(NameIdx, 6, 2#01000000),
                        encode_string(Val)
                    ],
                    State1 = add_dynamic(Name, Val, State),
                    encode_loop(Rest, State1, [HBin | Acc]);
                not_found ->
                    %% Literal header field with incremental indexing - new name
                    HBin = [
                        <<2#01000000:8>>,
                        encode_string(Name),
                        encode_string(Val)
                    ],
                    State1 = add_dynamic(Name, Val, State),
                    encode_loop(Rest, State1, [HBin | Acc])
            end
    end.

encode_string(Bin) ->
    Len = byte_size(Bin),
    [encode_int(Len, 7, 0), Bin].

encode_int(Val, PrefixBits, PrefixMask) ->
    MaxPrefix = (1 bsl PrefixBits) - 1,
    if
        Val < MaxPrefix ->
            <<(PrefixMask bor Val):8>>;
        true ->
            First = <<(PrefixMask bor MaxPrefix):8>>,
            Rest = encode_int_cont(Val - MaxPrefix, []),
            iolist_to_binary([First | Rest])
    end.

encode_int_cont(I, Acc) when I >= 128 ->
    Byte = (I band 127) bor 128,
    encode_int_cont(I bsr 7, [<<Byte:8>> | Acc]);
encode_int_cont(I, Acc) ->
    lists:reverse([<<I:8>> | Acc]).

%% ============================================================================
%% Decoding
%% ============================================================================

decode(Bin, State) ->
    decode_loop(Bin, State, []).

decode_loop(<<>>, State, Acc) ->
    {ok, lists:reverse(Acc), State};
decode_loop(<<1:1, _/bits>> = Bin, State, Acc) ->
    %% 6.1 Indexed Header Field Representation
    case decode_int(Bin, 7) of
        {ok, 0, _} ->
            {error, invalid_index};
        {ok, Idx, Rest} ->
            case lookup_index(Idx, State) of
                {ok, Pair} -> decode_loop(Rest, State, [Pair | Acc]);
                error -> {error, invalid_index}
            end;
        Error ->
            Error
    end;
decode_loop(<<0:1, 1:1, _/bits>> = Bin, State, Acc) ->
    %% 6.2.1 Literal Header Field with Incremental Indexing
    case decode_literal(Bin, 6, State) of
        {ok, Name, Val, Rest} ->
            State1 = add_dynamic(Name, Val, State),
            decode_loop(Rest, State1, [{Name, Val} | Acc]);
        Error ->
            Error
    end;
decode_loop(<<0:2, 1:1, _/bits>> = Bin, State, Acc) ->
    %% 6.3 Dynamic Table Size Update
    case decode_int(Bin, 5) of
        {ok, NewMax, Rest} ->
            State1 = set_max_table_size(State, NewMax),
            decode_loop(Rest, State1, Acc);
        Error ->
            Error
    end;
decode_loop(<<0:4, _/bits>> = Bin, State, Acc) ->
    %% 6.2.2 Literal Header Field without Indexing
    case decode_literal(Bin, 4, State) of
        {ok, Name, Val, Rest} ->
            decode_loop(Rest, State, [{Name, Val} | Acc]);
        Error ->
            Error
    end;
decode_loop(<<0:3, 1:1, _/bits>> = Bin, State, Acc) ->
    %% 6.2.3 Literal Header Field Never Indexed
    case decode_literal(Bin, 4, State) of
        {ok, Name, Val, Rest} ->
            decode_loop(Rest, State, [{Name, Val} | Acc]);
        Error ->
            Error
    end;
decode_loop(_, _, _) ->
    {error, malformed_hpack}.

decode_literal(Bin, PrefixBits, State) ->
    case decode_int(Bin, PrefixBits) of
        {ok, 0, Rest1} ->
            case decode_string(Rest1) of
                {ok, Name, Rest2} ->
                    case decode_string(Rest2) of
                        {ok, Val, Rest3} -> {ok, Name, Val, Rest3};
                        Err -> Err
                    end;
                Err ->
                    Err
            end;
        {ok, Idx, Rest1} ->
            case lookup_index(Idx, State) of
                {ok, {Name, _}} ->
                    case decode_string(Rest1) of
                        {ok, Val, Rest2} -> {ok, Name, Val, Rest2};
                        Err -> Err
                    end;
                error ->
                    {error, invalid_index}
            end;
        Err ->
            Err
    end.

decode_int(<<Byte:8, Rest/binary>>, PrefixBits) ->
    MaxPrefix = (1 bsl PrefixBits) - 1,
    Val = Byte band MaxPrefix,
    if
        Val < MaxPrefix ->
            {ok, Val, Rest};
        true ->
            decode_int_cont(Rest, Val, 0)
    end;
decode_int(_, _) ->
    {error, truncated_int}.

decode_int_cont(<<B:8, Rest/binary>>, Acc, Shift) when Shift =< 28 ->
    Acc1 = Acc + ((B band 127) bsl Shift),
    case B band 128 of
        0 -> {ok, Acc1, Rest};
        _ -> decode_int_cont(Rest, Acc1, Shift + 7)
    end;
decode_int_cont(_, _, _) ->
    {error, truncated_int}.

decode_string(<<H:1, _/bits>> = Bin) ->
    case decode_int(Bin, 7) of
        {ok, Len, Rest} when byte_size(Rest) >= Len ->
            <<StrBin:Len/binary, Tail/binary>> = Rest,
            case H of
                0 ->
                    {ok, StrBin, Tail};
                1 ->
                    case huffman_decode(StrBin) of
                        {ok, Decoded} -> {ok, Decoded, Tail};
                        Err -> Err
                    end
            end;
        _ ->
            {error, truncated_string}
    end;
decode_string(_) ->
    {error, truncated_string}.

%% ============================================================================
%% Dynamic + Static Table
%% ============================================================================

add_dynamic(Name, Val, State = #hpack_state{max_size = MaxSize, size = Size, dyn = Dyn}) ->
    EntrySize = byte_size(Name) + byte_size(Val) + 32,
    if
        EntrySize > MaxSize ->
            State#hpack_state{size = 0, dyn = []};
        true ->
            evict(State#hpack_state{
                size = Size + EntrySize,
                dyn = [{Name, Val} | Dyn]
            })
    end.

evict(State = #hpack_state{max_size = MaxSize, size = Size}) when Size =< MaxSize ->
    State;
evict(State = #hpack_state{dyn = []}) ->
    State#hpack_state{size = 0};
evict(State = #hpack_state{size = Size, dyn = Dyn}) ->
    {Init, {LastName, LastVal}} = pop_last(Dyn),
    EntrySize = byte_size(LastName) + byte_size(LastVal) + 32,
    evict(State#hpack_state{size = Size - EntrySize, dyn = Init}).

pop_last([Last]) ->
    {[], Last};
pop_last([H | T]) ->
    {Init, Last} = pop_last(T),
    {[H | Init], Last}.

lookup_index(Idx, _State) when Idx >= 1, Idx =< 61 ->
    {ok, static_entry(Idx)};
lookup_index(Idx, #hpack_state{dyn = Dyn}) when Idx > 61 ->
    DynIdx = Idx - 61,
    if
        DynIdx =< length(Dyn) -> {ok, lists:nth(DynIdx, Dyn)};
        true -> error
    end;
lookup_index(_, _) ->
    error.

find_exact(Name, Val, #hpack_state{dyn = Dyn}) ->
    case static_exact(Name, Val) of
        {ok, Idx} -> {ok, Idx};
        not_found -> find_dyn_exact(Name, Val, Dyn, 62)
    end.

find_dyn_exact(_, _, [], _) ->
    not_found;
find_dyn_exact(Name, Val, [{Name, Val} | _], Idx) ->
    {ok, Idx};
find_dyn_exact(Name, Val, [_ | Rest], Idx) ->
    find_dyn_exact(Name, Val, Rest, Idx + 1).

find_name(Name, #hpack_state{dyn = Dyn}) ->
    case static_name(Name) of
        {ok, Idx} -> {ok, Idx};
        not_found -> find_dyn_name(Name, Dyn, 62)
    end.

find_dyn_name(_, [], _) ->
    not_found;
find_dyn_name(Name, [{Name, _} | _], Idx) ->
    {ok, Idx};
find_dyn_name(Name, [_ | Rest], Idx) ->
    find_dyn_name(Name, Rest, Idx + 1).

ensure_bin(B) when is_binary(B) -> B;
ensure_bin(L) when is_list(L) -> list_to_binary(L).

%% ============================================================================
%% RFC 7541 Appendix A: Static Table (1..61)
%% ============================================================================

static_entry(1) -> {<<":authority">>, <<>>};
static_entry(2) -> {<<":method">>, <<"GET">>};
static_entry(3) -> {<<":method">>, <<"POST">>};
static_entry(4) -> {<<":path">>, <<"/">>};
static_entry(5) -> {<<":path">>, <<"/index.html">>};
static_entry(6) -> {<<":scheme">>, <<"http">>};
static_entry(7) -> {<<":scheme">>, <<"https">>};
static_entry(8) -> {<<":status">>, <<"200">>};
static_entry(9) -> {<<":status">>, <<"204">>};
static_entry(10) -> {<<":status">>, <<"206">>};
static_entry(11) -> {<<":status">>, <<"304">>};
static_entry(12) -> {<<":status">>, <<"400">>};
static_entry(13) -> {<<":status">>, <<"404">>};
static_entry(14) -> {<<":status">>, <<"500">>};
static_entry(15) -> {<<"accept-charset">>, <<>>};
static_entry(16) -> {<<"accept-encoding">>, <<"gzip, deflate">>};
static_entry(17) -> {<<"accept-language">>, <<>>};
static_entry(18) -> {<<"accept-ranges">>, <<>>};
static_entry(19) -> {<<"accept">>, <<>>};
static_entry(20) -> {<<"access-control-allow-origin">>, <<>>};
static_entry(21) -> {<<"age">>, <<>>};
static_entry(22) -> {<<"allow">>, <<>>};
static_entry(23) -> {<<"authorization">>, <<>>};
static_entry(24) -> {<<"cache-control">>, <<>>};
static_entry(25) -> {<<"content-disposition">>, <<>>};
static_entry(26) -> {<<"content-encoding">>, <<>>};
static_entry(27) -> {<<"content-language">>, <<>>};
static_entry(28) -> {<<"content-length">>, <<>>};
static_entry(29) -> {<<"content-location">>, <<>>};
static_entry(30) -> {<<"content-range">>, <<>>};
static_entry(31) -> {<<"content-type">>, <<>>};
static_entry(32) -> {<<"cookie">>, <<>>};
static_entry(33) -> {<<"date">>, <<>>};
static_entry(34) -> {<<"etag">>, <<>>};
static_entry(35) -> {<<"expect">>, <<>>};
static_entry(36) -> {<<"expires">>, <<>>};
static_entry(37) -> {<<"from">>, <<>>};
static_entry(38) -> {<<"host">>, <<>>};
static_entry(39) -> {<<"if-match">>, <<>>};
static_entry(40) -> {<<"if-modified-since">>, <<>>};
static_entry(41) -> {<<"if-none-match">>, <<>>};
static_entry(42) -> {<<"if-range">>, <<>>};
static_entry(43) -> {<<"if-unmodified-since">>, <<>>};
static_entry(44) -> {<<"last-modified">>, <<>>};
static_entry(45) -> {<<"link">>, <<>>};
static_entry(46) -> {<<"location">>, <<>>};
static_entry(47) -> {<<"max-forwards">>, <<>>};
static_entry(48) -> {<<"proxy-authenticate">>, <<>>};
static_entry(49) -> {<<"proxy-authorization">>, <<>>};
static_entry(50) -> {<<"range">>, <<>>};
static_entry(51) -> {<<"referer">>, <<>>};
static_entry(52) -> {<<"refresh">>, <<>>};
static_entry(53) -> {<<"retry-after">>, <<>>};
static_entry(54) -> {<<"server">>, <<>>};
static_entry(55) -> {<<"set-cookie">>, <<>>};
static_entry(56) -> {<<"strict-transport-security">>, <<>>};
static_entry(57) -> {<<"transfer-encoding">>, <<>>};
static_entry(58) -> {<<"user-agent">>, <<>>};
static_entry(59) -> {<<"vary">>, <<>>};
static_entry(60) -> {<<"via">>, <<>>};
static_entry(61) -> {<<"www-authenticate">>, <<>>}.

static_exact(<<":method">>, <<"GET">>) -> {ok, 2};
static_exact(<<":method">>, <<"POST">>) -> {ok, 3};
static_exact(<<":path">>, <<"/">>) -> {ok, 4};
static_exact(<<":path">>, <<"/index.html">>) -> {ok, 5};
static_exact(<<":scheme">>, <<"http">>) -> {ok, 6};
static_exact(<<":scheme">>, <<"https">>) -> {ok, 7};
static_exact(<<":status">>, <<"200">>) -> {ok, 8};
static_exact(<<":status">>, <<"204">>) -> {ok, 9};
static_exact(<<":status">>, <<"206">>) -> {ok, 10};
static_exact(<<":status">>, <<"304">>) -> {ok, 11};
static_exact(<<":status">>, <<"400">>) -> {ok, 12};
static_exact(<<":status">>, <<"404">>) -> {ok, 13};
static_exact(<<":status">>, <<"500">>) -> {ok, 14};
static_exact(<<"accept-encoding">>, <<"gzip, deflate">>) -> {ok, 16};
static_exact(_, _) -> not_found.

static_name(<<":authority">>) -> {ok, 1};
static_name(<<":method">>) -> {ok, 2};
static_name(<<":path">>) -> {ok, 4};
static_name(<<":scheme">>) -> {ok, 6};
static_name(<<":status">>) -> {ok, 8};
static_name(<<"accept-charset">>) -> {ok, 15};
static_name(<<"accept-encoding">>) -> {ok, 16};
static_name(<<"accept-language">>) -> {ok, 17};
static_name(<<"accept-ranges">>) -> {ok, 18};
static_name(<<"accept">>) -> {ok, 19};
static_name(<<"access-control-allow-origin">>) -> {ok, 20};
static_name(<<"age">>) -> {ok, 21};
static_name(<<"allow">>) -> {ok, 22};
static_name(<<"authorization">>) -> {ok, 23};
static_name(<<"cache-control">>) -> {ok, 24};
static_name(<<"content-disposition">>) -> {ok, 25};
static_name(<<"content-encoding">>) -> {ok, 26};
static_name(<<"content-language">>) -> {ok, 27};
static_name(<<"content-length">>) -> {ok, 28};
static_name(<<"content-location">>) -> {ok, 29};
static_name(<<"content-range">>) -> {ok, 30};
static_name(<<"content-type">>) -> {ok, 31};
static_name(<<"cookie">>) -> {ok, 32};
static_name(<<"date">>) -> {ok, 33};
static_name(<<"etag">>) -> {ok, 34};
static_name(<<"expect">>) -> {ok, 35};
static_name(<<"expires">>) -> {ok, 36};
static_name(<<"from">>) -> {ok, 37};
static_name(<<"host">>) -> {ok, 38};
static_name(<<"if-match">>) -> {ok, 39};
static_name(<<"if-modified-since">>) -> {ok, 40};
static_name(<<"if-none-match">>) -> {ok, 41};
static_name(<<"if-range">>) -> {ok, 42};
static_name(<<"if-unmodified-since">>) -> {ok, 43};
static_name(<<"last-modified">>) -> {ok, 44};
static_name(<<"link">>) -> {ok, 45};
static_name(<<"location">>) -> {ok, 46};
static_name(<<"max-forwards">>) -> {ok, 47};
static_name(<<"proxy-authenticate">>) -> {ok, 48};
static_name(<<"proxy-authorization">>) -> {ok, 49};
static_name(<<"range">>) -> {ok, 50};
static_name(<<"referer">>) -> {ok, 51};
static_name(<<"refresh">>) -> {ok, 52};
static_name(<<"retry-after">>) -> {ok, 53};
static_name(<<"server">>) -> {ok, 54};
static_name(<<"set-cookie">>) -> {ok, 55};
static_name(<<"strict-transport-security">>) -> {ok, 56};
static_name(<<"transfer-encoding">>) -> {ok, 57};
static_name(<<"user-agent">>) -> {ok, 58};
static_name(<<"vary">>) -> {ok, 59};
static_name(<<"via">>) -> {ok, 60};
static_name(<<"www-authenticate">>) -> {ok, 61};
static_name(_) -> not_found.

%% ============================================================================
%% RFC 7541 Appendix B: Huffman Decoding
%% ============================================================================

huffman_decode(Bin) ->
    Trie = get_huffman_trie(),
    huff_walk(Bin, Trie, Trie, 0, []).

huff_walk(<<>>, _Root, _Node, RemBits, Acc) ->
    if
        RemBits =< 7 -> {ok, list_to_binary(lists:reverse(Acc))};
        true -> {error, invalid_huffman_padding}
    end;
huff_walk(<<Bit:1, Rest/bits>>, Root, {Left, Right}, RemBits, Acc) ->
    Next =
        case Bit of
            0 -> Left;
            1 -> Right
        end,
    case Next of
        {leaf, 256} ->
            {error, huffman_eos};
        {leaf, Sym} ->
            huff_walk(Rest, Root, Root, 0, [Sym | Acc]);
        {_, _} = Branch ->
            huff_walk(Rest, Root, Branch, RemBits + 1, Acc);
        undefined ->
            {error, invalid_huffman}
    end;
huff_walk(_, _, _, _, _) ->
    {error, invalid_huffman}.

get_huffman_trie() ->
    case persistent_term:get(skir_rpc_hpack_huff_trie, undefined) of
        undefined ->
            Trie = build_huffman_trie(),
            persistent_term:put(skir_rpc_hpack_huff_trie, Trie),
            Trie;
        Trie ->
            Trie
    end.

build_huffman_trie() ->
    lists:foldl(
        fun({Sym, Code, Len}, Tree) ->
            insert_huff(Tree, Sym, Code, Len)
        end,
        {undefined, undefined},
        huffman_table()
    ).

insert_huff(_Node, Sym, _Code, 0) ->
    {leaf, Sym};
insert_huff(Node, Sym, Code, Len) ->
    {Left, Right} =
        case Node of
            undefined -> {undefined, undefined};
            {L, R} -> {L, R}
        end,
    Bit = (Code bsr (Len - 1)) band 1,
    case Bit of
        0 -> {insert_huff(Left, Sym, Code, Len - 1), Right};
        1 -> {Left, insert_huff(Right, Sym, Code, Len - 1)}
    end.

%% Exact RFC 7541 Appendix B table: {Symbol, Code, BitLength}
huffman_table() ->
    [
        {0, 16#1ff8, 13}, {1, 16#7fffd8, 23}, {2, 16#fffffe2, 28}, {3, 16#fffffe3, 28},
        {4, 16#fffffe4, 28}, {5, 16#fffffe5, 28}, {6, 16#fffffe6, 28}, {7, 16#fffffe7, 28},
        {8, 16#fffffe8, 28}, {9, 16#ffffea, 24}, {10, 16#3ffffffc, 30}, {11, 16#fffffe9, 28},
        {12, 16#fffffea, 28}, {13, 16#3ffffffd, 30}, {14, 16#fffffeb, 28}, {15, 16#fffffec, 28},
        {16, 16#fffffed, 28}, {17, 16#fffffee, 28}, {18, 16#fffffef, 28}, {19, 16#ffffff0, 28},
        {20, 16#ffffff1, 28}, {21, 16#ffffff2, 28}, {22, 16#3ffffffe, 30}, {23, 16#ffffff3, 28},
        {24, 16#ffffff4, 28}, {25, 16#ffffff5, 28}, {26, 16#ffffff6, 28}, {27, 16#ffffff7, 28},
        {28, 16#ffffff8, 28}, {29, 16#ffffff9, 28}, {30, 16#ffffffa, 28}, {31, 16#ffffffb, 28},
        {32, 16#14, 6}, {33, 16#3f8, 10}, {34, 16#3f9, 10}, {35, 16#ffa, 12},
        {36, 16#1ff9, 13}, {37, 16#15, 6}, {38, 16#f8, 8}, {39, 16#7fa, 11},
        {40, 16#3fa, 10}, {41, 16#3fb, 10}, {42, 16#f9, 8}, {43, 16#7fb, 11},
        {44, 16#fa, 8}, {45, 16#16, 6}, {46, 16#17, 6}, {47, 16#18, 6},
        {48, 16#0, 5}, {49, 16#1, 5}, {50, 16#2, 5}, {51, 16#19, 6},
        {52, 16#1a, 6}, {53, 16#1b, 6}, {54, 16#1c, 6}, {55, 16#1d, 6},
        {56, 16#1e, 6}, {57, 16#1f, 6}, {58, 16#5c, 7}, {59, 16#fb, 8},
        {60, 16#7ffc, 15}, {61, 16#20, 6}, {62, 16#ffb, 12}, {63, 16#3fc, 10},
        {64, 16#1ffa, 13}, {65, 16#21, 6}, {66, 16#5d, 7}, {67, 16#5e, 7},
        {68, 16#5f, 7}, {69, 16#60, 7}, {70, 16#61, 7}, {71, 16#62, 7},
        {72, 16#63, 7}, {73, 16#64, 7}, {74, 16#65, 7}, {75, 16#66, 7},
        {76, 16#67, 7}, {77, 16#68, 7}, {78, 16#69, 7}, {79, 16#6a, 7},
        {80, 16#6b, 7}, {81, 16#6c, 7}, {82, 16#6d, 7}, {83, 16#6e, 7},
        {84, 16#6f, 7}, {85, 16#70, 7}, {86, 16#71, 7}, {87, 16#72, 7},
        {88, 16#fc, 8}, {89, 16#73, 7}, {90, 16#fd, 8}, {91, 16#1ffb, 13},
        {92, 16#7fff0, 19}, {93, 16#1ffc, 13}, {94, 16#3ffc, 14}, {95, 16#22, 6},
        {96, 16#7ffd, 15}, {97, 16#3, 5}, {98, 16#23, 6}, {99, 16#4, 5},
        {100, 16#24, 6}, {101, 16#5, 5}, {102, 16#25, 6}, {103, 16#26, 6},
        {104, 16#27, 6}, {105, 16#6, 5}, {106, 16#74, 7}, {107, 16#75, 7},
        {108, 16#28, 6}, {109, 16#29, 6}, {110, 16#2a, 6}, {111, 16#7, 5},
        {112, 16#2b, 6}, {113, 16#76, 7}, {114, 16#2c, 6}, {115, 16#8, 5},
        {116, 16#9, 5}, {117, 16#2d, 6}, {118, 16#77, 7}, {119, 16#78, 7},
        {120, 16#79, 7}, {121, 16#7a, 7}, {122, 16#7b, 7}, {123, 16#7ffe, 15},
        {124, 16#7fc, 11}, {125, 16#3ffd, 14}, {126, 16#1ffd, 13}, {127, 16#ffffffc, 28},
        {128, 16#fffe6, 20}, {129, 16#3fffd2, 22}, {130, 16#fffe7, 20}, {131, 16#fffe8, 20},
        {132, 16#3fffd3, 22}, {133, 16#3fffd4, 22}, {134, 16#3fffd5, 22}, {135, 16#7fffd9, 23},
        {136, 16#3fffd6, 22}, {137, 16#7fffda, 23}, {138, 16#7fffdb, 23}, {139, 16#7fffdc, 23},
        {140, 16#7fffdd, 23}, {141, 16#7fffde, 23}, {142, 16#ffffeb, 24}, {143, 16#7fffdf, 23},
        {144, 16#ffffec, 24}, {145, 16#ffffed, 24}, {146, 16#3fffd7, 22}, {147, 16#7fffe0, 23},
        {148, 16#ffffee, 24}, {149, 16#7fffe1, 23}, {150, 16#7fffe2, 23}, {151, 16#7fffe3, 23},
        {152, 16#7fffe4, 23}, {153, 16#1fffdc, 21}, {154, 16#3fffd8, 22}, {155, 16#7fffe5, 23},
        {156, 16#3fffd9, 22}, {157, 16#7fffe6, 23}, {158, 16#7fffe7, 23}, {159, 16#ffffef, 24},
        {160, 16#3fffda, 22}, {161, 16#1fffdd, 21}, {162, 16#fffe9, 20}, {163, 16#3fffdb, 22},
        {164, 16#3fffdc, 22}, {165, 16#7fffe8, 23}, {166, 16#7fffe9, 23}, {167, 16#1fffde, 21},
        {168, 16#7fffea, 23}, {169, 16#3fffdd, 22}, {170, 16#3fffde, 22}, {171, 16#fffff0, 24},
        {172, 16#1fffdf, 21}, {173, 16#3fffdf, 22}, {174, 16#7fffeb, 23}, {175, 16#7fffec, 23},
        {176, 16#1fffe0, 21}, {177, 16#1fffe1, 21}, {178, 16#3fffe0, 22}, {179, 16#1fffe2, 21},
        {180, 16#7fffed, 23}, {181, 16#3fffe1, 22}, {182, 16#7fffee, 23}, {183, 16#7fffef, 23},
        {184, 16#fffea, 20}, {185, 16#3fffe2, 22}, {186, 16#3fffe3, 22}, {187, 16#3fffe4, 22},
        {188, 16#7ffff0, 23}, {189, 16#3fffe5, 22}, {190, 16#3fffe6, 22}, {191, 16#7ffff1, 23},
        {192, 16#3ffffe0, 26}, {193, 16#3ffffe1, 26}, {194, 16#fffeb, 20}, {195, 16#7fff1, 19},
        {196, 16#3fffe7, 22}, {197, 16#7ffff2, 23}, {198, 16#3fffe8, 22}, {199, 16#1ffffec, 25},
        {200, 16#3ffffe2, 26}, {201, 16#3ffffe3, 26}, {202, 16#3ffffe4, 26}, {203, 16#7ffffde, 27},
        {204, 16#7ffffdf, 27}, {205, 16#3ffffe5, 26}, {206, 16#fffff1, 24}, {207, 16#1ffffed, 25},
        {208, 16#7fff2, 19}, {209, 16#1fffe3, 21}, {210, 16#3ffffe6, 26}, {211, 16#7ffffe0, 27},
        {212, 16#7ffffe1, 27}, {213, 16#3ffffe7, 26}, {214, 16#7ffffe2, 27}, {215, 16#fffff2, 24},
        {216, 16#1fffe4, 21}, {217, 16#1fffe5, 21}, {218, 16#3ffffe8, 26}, {219, 16#3ffffe9, 26},
        {220, 16#ffffffd, 28}, {221, 16#7ffffe3, 27}, {222, 16#7ffffe4, 27}, {223, 16#7ffffe5, 27},
        {224, 16#fffec, 20}, {225, 16#fffff3, 24}, {226, 16#fffed, 20}, {227, 16#1fffe6, 21},
        {228, 16#3fffe9, 22}, {229, 16#1fffe7, 21}, {230, 16#1fffe8, 21}, {231, 16#7ffff3, 23},
        {232, 16#3fffea, 22}, {233, 16#3fffeb, 22}, {234, 16#1ffffee, 25}, {235, 16#1ffffef, 25},
        {236, 16#fffff4, 24}, {237, 16#fffff5, 24}, {238, 16#3ffffea, 26}, {239, 16#7ffff4, 23},
        {240, 16#3ffffeb, 26}, {241, 16#7ffffe6, 27}, {242, 16#3ffffec, 26}, {243, 16#3ffffed, 26},
        {244, 16#7ffffe7, 27}, {245, 16#7ffffe8, 27}, {246, 16#7ffffe9, 27}, {247, 16#7ffffea, 27},
        {248, 16#7ffffeb, 27}, {249, 16#ffffffe, 28}, {250, 16#7ffffec, 27}, {251, 16#7ffffed, 27},
        {252, 16#7ffffee, 27}, {253, 16#7ffffef, 27}, {254, 16#7fffff0, 27}, {255, 16#3ffffee, 26},
        {256, 16#3fffffff, 30}
    ].
