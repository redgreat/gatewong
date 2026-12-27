(** Exact decimal amounts.

    Amounts are integers scaled by 10^8.  Floats never appear on the amount
    path: the vendor statement and the gateway export both carry decimal
    strings, and every arithmetic operation below is integer arithmetic. *)

type t = int

let scale = 100_000_000

let max_units = (max_int - (scale - 1)) / scale

let of_int_units n = n * scale

let is_digit c = c >= '0' && c <= '9'

let digits_in_range s start stop =
  let ok = ref true in
  let i = ref start in
  while !ok && !i < stop do
    if not (is_digit s.[!i]) then ok := false;
    incr i
  done;
  !ok

let of_string (s : string) : (t, string) result =
  let bad msg = Error (Printf.sprintf "invalid amount %S: %s" s msg) in
  let n = String.length s in
  if n = 0 then bad "empty string"
  else if s.[0] = '-' then bad "negative amounts are not allowed"
  else if not (is_digit s.[0]) then bad "must start with a digit"
  else
    let dot = String.index_opt s '.' in
    let int_end, frac_start, frac_end =
      match dot with None -> (n, n, n) | Some i -> (i, i + 1, n)
    in
    if not (digits_in_range s 0 int_end) then bad "integer part has non-digit characters"
    else if dot <> None && frac_start = frac_end then bad "missing fractional digits"
    else if not (digits_in_range s frac_start frac_end) then
      bad "fractional part has non-digit characters"
    else if frac_end - frac_start > 8 then bad "more than 8 fractional digits"
    else
      let int_text = String.sub s 0 int_end in
      match int_of_string_opt int_text with
      | None -> bad "amount out of range"
      | Some int_part ->
        if int_part > max_units then bad "amount out of range"
        else
          let frac_text = String.sub s frac_start (frac_end - frac_start) in
          let padded = frac_text ^ String.make (8 - String.length frac_text) '0' in
          let frac = int_of_string padded in
          Ok (int_part * scale + frac)

let to_string (v : t) : string =
  let neg = v < 0 in
  let magnitude = if neg then -v else v in
  let text = Printf.sprintf "%d.%08d" (magnitude / scale) (magnitude mod scale) in
  if neg then "-" ^ text else text

let add (a : t) (b : t) : t = a + b
