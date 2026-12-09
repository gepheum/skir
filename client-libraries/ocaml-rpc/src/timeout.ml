(** Wire encoding and parsing for the [skir-timeout] header:
    [<1..8 digits><unit>] where [<unit>] is [H], [M], [S], [m], [u], or [n]. *)

let max_value = 99_999_999L

let format_timeout_ms (ms : int64) : string =
  let ms = if ms < 1L then 1L else ms in
  if ms <= max_value then Printf.sprintf "%Ldm" ms
  else
    let secs = Int64.div (Int64.add ms 999L) 1000L in
    if secs <= max_value then Printf.sprintf "%LdS" secs
    else
      let mins = Int64.div (Int64.add secs 59L) 60L in
      if mins <= max_value then Printf.sprintf "%LdM" mins
      else
        let hrs = Int64.div (Int64.add mins 59L) 60L in
        let clamped = if hrs > max_value then max_value else hrs in
        Printf.sprintf "%LdH" clamped

let parse_timeout_ms (s : string) : int64 option =
  let s = String.trim s in
  let len = String.length s in
  if len < 2 || len > 9 then None
  else
    let unit_ch = s.[len - 1] in
    let num_str = String.sub s 0 (len - 1) in
    let all_digits =
      let ok = ref true in
      String.iter
        (fun c -> if c < '0' || c > '9' then ok := false)
        num_str;
      !ok
    in
    if not all_digits then None
    else
      match Int64.of_string_opt num_str with
      | None -> None
      | Some n -> (
        match unit_ch with
        | 'H' -> Some (Int64.mul n 3_600_000L)
        | 'M' -> Some (Int64.mul n 60_000L)
        | 'S' -> Some (Int64.mul n 1_000L)
        | 'm' -> Some n
        | 'u' ->
          Some (if n = 0L then 0L else max 1L (Int64.div (Int64.add n 999L) 1_000L))
        | 'n' ->
          Some
            (if n = 0L then 0L
             else max 1L (Int64.div (Int64.add n 999_999L) 1_000_000L))
        | _ -> None)
