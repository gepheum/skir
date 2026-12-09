(** Pure OCaml RFC 7541 HPACK header compression encoder and decoder (static
    table, dynamic table, integer prefix codec, and full Huffman decoder). *)

(* RFC 7541 Appendix A: Static Table (1-indexed; index 0 is unused) *)
let static_table : (string * string) array =
  [|
    ("", "");
    (":authority", "");
    (":method", "GET");
    (":method", "POST");
    (":path", "/");
    (":path", "/index.html");
    (":scheme", "http");
    (":scheme", "https");
    (":status", "200");
    (":status", "204");
    (":status", "206");
    (":status", "304");
    (":status", "400");
    (":status", "404");
    (":status", "500");
    ("accept-charset", "");
    ("accept-encoding", "gzip, deflate");
    ("accept-language", "");
    ("accept-ranges", "");
    ("accept", "");
    ("access-control-allow-origin", "");
    ("age", "");
    ("allow", "");
    ("authorization", "");
    ("cache-control", "");
    ("content-disposition", "");
    ("content-encoding", "");
    ("content-language", "");
    ("content-length", "");
    ("content-location", "");
    ("content-range", "");
    ("content-type", "");
    ("cookie", "");
    ("date", "");
    ("etag", "");
    ("expect", "");
    ("expires", "");
    ("from", "");
    ("host", "");
    ("if-match", "");
    ("if-modified-since", "");
    ("if-none-match", "");
    ("if-range", "");
    ("if-unmodified-since", "");
    ("last-modified", "");
    ("link", "");
    ("location", "");
    ("max-forwards", "");
    ("proxy-authenticate", "");
    ("proxy-authorization", "");
    ("range", "");
    ("referer", "");
    ("refresh", "");
    ("retry-after", "");
    ("server", "");
    ("set-cookie", "");
    ("strict-transport-security", "");
    ("transfer-encoding", "");
    ("user-agent", "");
    ("vary", "");
    ("via", "");
    ("www-authenticate", "");
  |]

let static_table_len = Array.length static_table - 1 (* 61 *)

(* RFC 7541 Appendix B: Huffman code table (code, bit_len) for symbols 0..256 *)
let huffman_codes : (int * int) array =
  [|
    (0x1ff8, 13); (0x7fffd8, 23); (0xfffffe2, 28); (0xfffffe3, 28);
    (0xfffffe4, 28); (0xfffffe5, 28); (0xfffffe6, 28); (0xfffffe7, 28);
    (0xfffffe8, 28); (0xffffea, 24); (0x3ffffffc, 30); (0xfffffe9, 28);
    (0xfffffea, 28); (0x3ffffffd, 30); (0xfffffeb, 28); (0xfffffec, 28);
    (0xfffffed, 28); (0xfffffee, 28); (0xfffffef, 28); (0xffffff0, 28);
    (0xffffff1, 28); (0xffffff2, 28); (0x3ffffffe, 30); (0xffffff3, 28);
    (0xffffff4, 28); (0xffffff5, 28); (0xffffff6, 28); (0xffffff7, 28);
    (0xffffff8, 28); (0xffffff9, 28); (0xffffffa, 28); (0xffffffb, 28);
    (0x14, 6); (0x3f8, 10); (0x3f9, 10); (0xffa, 12);
    (0x1ff9, 13); (0x15, 6); (0xf8, 8); (0x7fa, 11);
    (0x3fa, 10); (0x3fb, 10); (0xf9, 8); (0x7fb, 11);
    (0xfa, 8); (0x16, 6); (0x17, 6); (0x18, 6);
    (0x0, 5); (0x1, 5); (0x2, 5); (0x19, 6);
    (0x1a, 6); (0x1b, 6); (0x1c, 6); (0x1d, 6);
    (0x1e, 6); (0x1f, 6); (0x5c, 7); (0xfb, 8);
    (0x7ffc, 15); (0x20, 6); (0xffb, 12); (0x3fc, 10);
    (0x1ffa, 13); (0x21, 6); (0x5d, 7); (0x5e, 7);
    (0x5f, 7); (0x60, 7); (0x61, 7); (0x62, 7);
    (0x63, 7); (0x64, 7); (0x65, 7); (0x66, 7);
    (0x67, 7); (0x68, 7); (0x69, 7); (0x6a, 7);
    (0x6b, 7); (0x6c, 7); (0x6d, 7); (0x6e, 7);
    (0x6f, 7); (0x70, 7); (0x71, 7); (0x72, 7);
    (0xfc, 8); (0x73, 7); (0xfd, 8); (0x1ffb, 13);
    (0x7fff0, 19); (0x1ffc, 13); (0x3ffc, 14); (0x22, 6);
    (0x7ffd, 15); (0x3, 5); (0x23, 6); (0x4, 5);
    (0x24, 6); (0x5, 5); (0x25, 6); (0x26, 6);
    (0x27, 6); (0x6, 5); (0x74, 7); (0x75, 7);
    (0x28, 6); (0x29, 6); (0x2a, 6); (0x7, 5);
    (0x2b, 6); (0x76, 7); (0x2c, 6); (0x8, 5);
    (0x9, 5); (0x2d, 6); (0x77, 7); (0x78, 7);
    (0x79, 7); (0x7a, 7); (0x7b, 7); (0x7ffe, 15);
    (0x7fc, 11); (0x3ffd, 14); (0x1ffd, 13); (0xffffffc, 28);
    (0xfffe6, 20); (0x3fffd2, 22); (0xfffe7, 20); (0xfffe8, 20);
    (0x3fffd3, 22); (0x3fffd4, 22); (0x3fffd5, 22); (0x7fffd9, 23);
    (0x3fffd6, 22); (0x7fffda, 23); (0x7fffdb, 23); (0x7fffdc, 23);
    (0x7fffdd, 23); (0x7fffde, 23); (0xffffeb, 24); (0x7fffdf, 23);
    (0xffffec, 24); (0xffffed, 24); (0x3fffd7, 22); (0x7fffe0, 23);
    (0xffffee, 24); (0x7fffe1, 23); (0x7fffe2, 23); (0x7fffe3, 23);
    (0x7fffe4, 23); (0x1fffdc, 21); (0x3fffd8, 22); (0x7fffe5, 23);
    (0x3fffd9, 22); (0x7fffe6, 23); (0x7fffe7, 23); (0xffffef, 24);
    (0x3fffda, 22); (0x1fffdd, 21); (0xfffe9, 20); (0x3fffdb, 22);
    (0x3fffdc, 22); (0x7fffe8, 23); (0x7fffe9, 23); (0x1fffde, 21);
    (0x7fffea, 23); (0x3fffdd, 22); (0x3fffde, 22); (0xfffff0, 24);
    (0x1fffdf, 21); (0x3fffdf, 22); (0x7fffeb, 23); (0x7fffec, 23);
    (0x1fffe0, 21); (0x1fffe1, 21); (0x3fffe0, 22); (0x1fffe2, 21);
    (0x7fffed, 23); (0x3fffe1, 22); (0x7fffee, 23); (0x7fffef, 23);
    (0xfffea, 20); (0x3fffe2, 22); (0x3fffe3, 22); (0x3fffe4, 22);
    (0x7ffff0, 23); (0x3fffe5, 22); (0x3fffe6, 22); (0x7ffff1, 23);
    (0x3ffffe0, 26); (0x3ffffe1, 26); (0xfffeb, 20); (0x7fff1, 19);
    (0x3fffe7, 22); (0x7ffff2, 23); (0x3fffe8, 22); (0x1ffffec, 25);
    (0x3ffffe2, 26); (0x3ffffe3, 26); (0x3ffffe4, 26); (0x7ffffde, 27);
    (0x7ffffdf, 27); (0x3ffffe5, 26); (0xfffff1, 24); (0x1ffffed, 25);
    (0x7fff2, 19); (0x1fffe3, 21); (0x3ffffe6, 26); (0x7ffffe0, 27);
    (0x7ffffe1, 27); (0x3ffffe7, 26); (0x7ffffe2, 27); (0xfffff2, 24);
    (0x1fffe4, 21); (0x1fffe5, 21); (0x3ffffe8, 26); (0x3ffffe9, 26);
    (0xffffffd, 28); (0x7ffffe3, 27); (0x7ffffe4, 27); (0x7ffffe5, 27);
    (0xfffec, 20); (0xfffff3, 24); (0xfffed, 20); (0x1fffe6, 21);
    (0x3fffe9, 22); (0x1fffe7, 21); (0x1fffe8, 21); (0x7ffff3, 23);
    (0x3fffea, 22); (0x3fffeb, 22); (0x1ffffee, 25); (0x1ffffef, 25);
    (0xfffff4, 24); (0xfffff5, 24); (0x3ffffea, 26); (0x7ffff4, 23);
    (0x3ffffeb, 26); (0x7ffffe6, 27); (0x3ffffec, 26); (0x3ffffed, 26);
    (0x7ffffe7, 27); (0x7ffffe8, 27); (0x7ffffe9, 27); (0x7ffffea, 27);
    (0x7ffffeb, 27); (0xffffffe, 28); (0x7ffffec, 27); (0x7ffffed, 27);
    (0x7ffffee, 27); (0x7ffffef, 27); (0x7fffff0, 27); (0x3ffffee, 26);
    (0x3fffffff, 30); (* EOS = 256 *)
  |]

type huff_node = {
  mutable left : huff_node option;
  mutable right : huff_node option;
  mutable sym : int; (* -1 for internal node, 0..256 for leaf *)
}

let huff_root : huff_node =
  let make () = { left = None; right = None; sym = -1 } in
  let root = make () in
  Array.iteri
    (fun sym (code, blen) ->
      let node = ref root in
      for i = blen - 1 downto 0 do
        let bit = (code lsr i) land 1 in
        if bit = 0 then (
          match !node.left with
          | Some n -> node := n
          | None ->
            let n = make () in
            !node.left <- Some n;
            node := n)
        else
          match !node.right with
          | Some n -> node := n
          | None ->
            let n = make () in
            !node.right <- Some n;
            node := n
      done;
      !node.sym <- sym)
    huffman_codes;
  root

let huffman_decode (s : string) : (string, string) result =
  let len = String.length s in
  let out = Buffer.create (len * 2) in
  let node = ref huff_root in
  let bits_since_leaf = ref 0 in
  let all_ones = ref true in
  let err = ref None in
  let i = ref 0 in
  while !i < len && !err = None do
    let byte = Char.code (String.unsafe_get s !i) in
    let b = ref 7 in
    while !b >= 0 && !err = None do
      let bit = (byte lsr !b) land 1 in
      if bit = 0 then all_ones := false;
      incr bits_since_leaf;
      let next_opt = if bit = 0 then !node.left else !node.right in
      (match next_opt with
      | None -> err := Some "Invalid Huffman sequence"
      | Some n ->
        if n.sym = 256 then err := Some "Unexpected Huffman EOS symbol"
        else if n.sym >= 0 then (
          Buffer.add_char out (Char.chr n.sym);
          node := huff_root;
          bits_since_leaf := 0;
          all_ones := true)
        else node := n);
      decr b
    done;
    incr i
  done;
  match !err with
  | Some e -> Error e
  | None ->
    if !bits_since_leaf > 7 || (not !all_ones) then
      Error "Invalid Huffman padding"
    else Ok (Buffer.contents out)

type dyn_table = {
  mutable entries : (string * string) list;
  mutable size : int;
  mutable max_size : int;
}

let create_dyn_table ?(max_size = 4096) () =
  { entries = []; size = 0; max_size }

let entry_size k v = String.length k + String.length v + 32

let evict (t : dyn_table) =
  let rec drop_last = function
    | [] -> []
    | [ (k, v) ] ->
      t.size <- t.size - entry_size k v;
      []
    | x :: xs -> x :: drop_last xs
  in
  while t.size > t.max_size && t.entries <> [] do
    t.entries <- drop_last t.entries
  done

let set_max_size (t : dyn_table) (new_max : int) =
  t.max_size <- new_max;
  evict t

let add_entry (t : dyn_table) (k : string) (v : string) =
  let esz = entry_size k v in
  if esz > t.max_size then (
    t.entries <- [];
    t.size <- 0)
  else (
    t.entries <- (k, v) :: t.entries;
    t.size <- t.size + esz;
    evict t)

let lookup (t : dyn_table) (idx : int) : (string * string) option =
  if idx <= 0 then None
  else if idx <= static_table_len then Some static_table.(idx)
  else
    let dyn_idx = idx - static_table_len - 1 in
    List.nth_opt t.entries dyn_idx

type decoder = {
  dyn : dyn_table;
  mutable max_allowed_table_size : int;
}

let create_decoder ?(max_table_size = 4096) () =
  {
    dyn = create_dyn_table ~max_size:max_table_size ();
    max_allowed_table_size = max_table_size;
  }

let set_decoder_max_table_size (d : decoder) (sz : int) =
  d.max_allowed_table_size <- sz;
  set_max_size d.dyn sz

let decode_int (s : string) (pos : int ref) (prefix_bits : int) :
    (int, string) result =
  let len = String.length s in
  if !pos >= len then Error "HPACK integer truncated"
  else
    let mask = (1 lsl prefix_bits) - 1 in
    let first = Char.code (String.unsafe_get s !pos) land mask in
    incr pos;
    if first < mask then Ok first
    else
      let rec loop acc shift =
        if !pos >= len then Error "HPACK integer continuation truncated"
        else if shift > 28 then Error "HPACK integer overflow"
        else
          let b = Char.code (String.unsafe_get s !pos) in
          incr pos;
          let acc = acc + ((b land 0x7F) lsl shift) in
          if b land 0x80 = 0 then Ok acc else loop acc (shift + 7)
      in
      loop first 0

let decode_string (s : string) (pos : int ref) : (string, string) result =
  let len = String.length s in
  if !pos >= len then Error "HPACK string truncated"
  else
    let huff = Char.code (String.unsafe_get s !pos) land 0x80 <> 0 in
    match decode_int s pos 7 with
    | Error e -> Error e
    | Ok slen ->
      if slen < 0 || !pos + slen > len then Error "HPACK string out of bounds"
      else
        let raw = String.sub s !pos slen in
        pos := !pos + slen;
        if huff then huffman_decode raw else Ok raw

let decode (d : decoder) (block : string) :
    ((string * string) list, string) result =
  let len = String.length block in
  let pos = ref 0 in
  let rec loop acc =
    if !pos >= len then Ok (List.rev acc)
    else
      let b = Char.code (String.unsafe_get block !pos) in
      if b land 0x80 <> 0 then
        (* Indexed Header Field Representation *)
        match decode_int block pos 7 with
        | Error e -> Error e
        | Ok idx -> (
          match lookup d.dyn idx with
          | None -> Error (Printf.sprintf "HPACK invalid index %d" idx)
          | Some pair -> loop (pair :: acc))
      else if b land 0x40 <> 0 then
        (* Literal Header Field with Incremental Indexing *)
        match decode_int block pos 6 with
        | Error e -> Error e
        | Ok idx -> (
          let name_res =
            if idx = 0 then decode_string block pos
            else
              match lookup d.dyn idx with
              | Some (k, _) -> Ok k
              | None -> Error (Printf.sprintf "HPACK invalid name index %d" idx)
          in
          match name_res with
          | Error e -> Error e
          | Ok name -> (
            match decode_string block pos with
            | Error e -> Error e
            | Ok value ->
              add_entry d.dyn name value;
              loop ((name, value) :: acc)))
      else if b land 0x20 <> 0 then
        (* Dynamic Table Size Update *)
        match decode_int block pos 5 with
        | Error e -> Error e
        | Ok new_sz ->
          if new_sz > d.max_allowed_table_size then
            Error "HPACK dynamic table size exceeds maximum"
          else (
            set_max_size d.dyn new_sz;
            loop acc)
      else
        (* Literal Header Field without Indexing (0000) or Never Indexed (0001) *)
        match decode_int block pos 4 with
        | Error e -> Error e
        | Ok idx -> (
          let name_res =
            if idx = 0 then decode_string block pos
            else
              match lookup d.dyn idx with
              | Some (k, _) -> Ok k
              | None -> Error (Printf.sprintf "HPACK invalid name index %d" idx)
          in
          match name_res with
          | Error e -> Error e
          | Ok name -> (
            match decode_string block pos with
            | Error e -> Error e
            | Ok value -> loop ((name, value) :: acc)))
  in
  loop []

(* Encoder *)
type encoder = {
  mutable max_table_size : int;
}

let create_encoder ?(max_table_size = 4096) () = { max_table_size }

let encode_int (buf : Buffer.t) (prefix_bits : int) (prefix_flags : int)
    (v : int) =
  let mask = (1 lsl prefix_bits) - 1 in
  if v < mask then Buffer.add_char buf (Char.chr (prefix_flags lor v))
  else (
    Buffer.add_char buf (Char.chr (prefix_flags lor mask));
    let rem = ref (v - mask) in
    while !rem >= 128 do
      Buffer.add_char buf (Char.chr ((!rem land 0x7F) lor 0x80));
      rem := !rem lsr 7
    done;
    Buffer.add_char buf (Char.chr !rem))

let encode_string (buf : Buffer.t) (s : string) =
  encode_int buf 7 0x00 (String.length s);
  Buffer.add_string buf s

let find_static_exact (k : string) (v : string) : int option =
  let found = ref None in
  let i = ref 1 in
  while !i <= static_table_len && !found = None do
    let sk, sv = static_table.(!i) in
    if sk = k && sv = v then found := Some !i;
    incr i
  done;
  !found

let find_static_name (k : string) : int option =
  let found = ref None in
  let i = ref 1 in
  while !i <= static_table_len && !found = None do
    let sk, _ = static_table.(!i) in
    if sk = k then found := Some !i;
    incr i
  done;
  !found

let encode (_enc : encoder) (headers : (string * string) list) : string =
  let buf = Buffer.create 256 in
  List.iter
    (fun (k, v) ->
      let lk = String.lowercase_ascii k in
      match find_static_exact lk v with
      | Some idx -> encode_int buf 7 0x80 idx
      | None -> (
        match find_static_name lk with
        | Some idx ->
          encode_int buf 4 0x00 idx;
          encode_string buf v
        | None ->
          Buffer.add_char buf '\x00';
          encode_string buf lk;
          encode_string buf v))
    headers;
  Buffer.contents buf
