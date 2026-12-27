(** Readers for the two desensitized inputs.

    Both readers only look at the documented fields; unknown JSON keys are
    ignored and nothing else is ever read from the files. *)

exception Error of string

let strip_cr line =
  let n = String.length line in
  if n > 0 && line.[n - 1] = '\r' then String.sub line 0 (n - 1) else line

let is_blank line =
  let ok = ref true in
  String.iter (fun c -> if c <> ' ' && c <> '\t' then ok := false) line;
  !ok

let trim s =
  let n = String.length s in
  let start = ref 0 in
  while !start < n && (s.[!start] = ' ' || s.[!start] = '\t') do
    incr start
  done;
  let stop = ref n in
  while !stop > !start && (s.[!stop - 1] = ' ' || s.[!stop - 1] = '\t') do
    decr stop
  done;
  String.sub s !start (!stop - !start)

let read_lines path =
  let ic =
    try open_in_bin path
    with Sys_error msg -> raise (Error (Printf.sprintf "cannot read %s: %s" path msg))
  in
  let rec loop acc n =
    match input_line ic with
    | line -> loop ((strip_cr line, n) :: acc) (n + 1)
    | exception End_of_file -> List.rev acc
  in
  let rows =
    try loop [] 1
    with exn ->
      close_in_noerr ic;
      raise exn
  in
  close_in_noerr ic;
  rows

let split_commas line =
  let rec loop acc start i =
    if i >= String.length line then String.sub line start (i - start) :: acc
    else if line.[i] = ',' then
      loop (String.sub line start (i - start) :: acc) (i + 1) (i + 1)
    else loop acc start (i + 1)
  in
  List.rev (loop [] 0 0)

let index_of name list =
  let rec loop i = function
    | [] -> None
    | x :: xs -> if x = name then Some i else loop (i + 1) xs
  in
  loop 0 list

let is_digit c = c >= '0' && c <= '9'

let all_digits s start stop =
  let ok = ref true in
  let i = ref start in
  while !ok && !i < stop do
    if not (is_digit s.[!i]) then ok := false;
    incr i
  done;
  !ok

let valid_day s =
  let n = String.length s in
  n = 10
  && s.[4] = '-'
  && s.[7] = '-'
  && all_digits s 0 4
  && all_digits s 5 7
  && all_digits s 8 10
  && (let month = int_of_string (String.sub s 5 2) in
      month >= 1 && month <= 12)
  && (let day = int_of_string (String.sub s 8 2) in
      day >= 1 && day <= 31)

(* --------------------------------------------------------------- statement *)

let parse_statement path =
  let rows = List.filter (fun (line, _) -> not (is_blank line)) (read_lines path) in
  match rows with
  | [] -> raise (Error (Printf.sprintf "%s: statement file is empty" path))
  | (header, header_no) :: rest ->
    let columns = List.map trim (split_commas header) in
    List.iter
      (fun name ->
        match name with
        | "channel" | "currency" | "request_ref" | "amount" | "day" -> ()
        | _ ->
          raise
            (Error
               (Printf.sprintf "%s:%d: unknown statement column %S (expected \
                                channel,currency,request_ref,amount[,day])"
                  path header_no name)))
      columns;
    let column name =
      match index_of name columns with
      | Some i -> i
      | None ->
        raise
          (Error
             (Printf.sprintf "%s:%d: statement header is missing the %S column"
                path header_no name))
    in
    let channel_i = column "channel" in
    let currency_i = column "currency" in
    let request_ref_i = column "request_ref" in
    let amount_i = column "amount" in
    let day_i = index_of "day" columns in
    let lines =
      List.map
        (fun (line, no) ->
          let fields = Array.of_list (List.map trim (split_commas line)) in
          if Array.length fields <> List.length columns then
            raise
              (Error
                 (Printf.sprintf "%s:%d: expected %d comma-separated fields, found %d"
                    path no (List.length columns) (Array.length fields)));
          let amount_text = fields.(amount_i) in
          let amount =
            match Decimal.of_string amount_text with
            | Ok v -> v
            | Error msg -> raise (Error (Printf.sprintf "%s:%d: %s" path no msg))
          in
          let request_ref =
            let text = fields.(request_ref_i) in
            if text = "" then None else Some text
          in
          let day =
            match day_i with
            | None -> None
            | Some i ->
              let text = fields.(i) in
              if text = "" then
                raise
                  (Error
                     (Printf.sprintf "%s:%d: day column is present but empty" path no))
              else if not (valid_day text) then
                raise
                  (Error
                     (Printf.sprintf "%s:%d: day %S is not a YYYY-MM-DD date" path no
                        text))
              else Some text
          in
          {
            Model.sl_channel = fields.(channel_i);
            sl_currency = fields.(currency_i);
            sl_request_ref = request_ref;
            sl_amount = amount;
            sl_day = day;
            sl_line = no;
          })
        rest
    in
    lines

(* ----------------------------------------------------------------- gateway *)

let gateway_field path no obj name =
  match Json.member name obj with
  | Some value -> value
  | None ->
    raise
      (Error (Printf.sprintf "%s:%d: gateway record is missing the %S field" path no name))

let gateway_string path no obj name =
  match gateway_field path no obj name with
  | Json.String s -> s
  | Json.Null ->
    raise
      (Error
         (Printf.sprintf "%s:%d: gateway field %S must be a string, found null" path no
            name))
  | _ ->
    raise
      (Error
         (Printf.sprintf "%s:%d: gateway field %S must be a string" path no name))

let gateway_optional_string path no obj name =
  match Json.member name obj with
  | None | Some Json.Null -> None
  | Some (Json.String s) -> Some s
  | Some _ ->
    raise
      (Error
         (Printf.sprintf "%s:%d: gateway field %S must be a string or null" path no name))

let gateway_optional_int path no obj name =
  match Json.member name obj with
  | None | Some Json.Null -> None
  | Some (Json.Int i) -> Some i
  | Some _ ->
    raise
      (Error
         (Printf.sprintf "%s:%d: gateway field %S must be an integer or null" path no
            name))

let parse_gateway_line path no line =
  let obj =
    match Json.parse line with
    | value -> value
    | exception Json.Parse_error msg ->
      raise (Error (Printf.sprintf "%s:%d: invalid JSON: %s" path no msg))
  in
  (match obj with
  | Json.Object _ -> ()
  | _ ->
    raise
      (Error (Printf.sprintf "%s:%d: gateway line must be a JSON object" path no)));
  let amount_text = gateway_string path no obj "amount" in
  let amount =
    match Decimal.of_string amount_text with
    | Ok v -> v
    | Error msg -> raise (Error (Printf.sprintf "%s:%d: %s" path no msg))
  in
  let day = gateway_string path no obj "day" in
  if not (valid_day day) then
    raise
      (Error (Printf.sprintf "%s:%d: day %S is not a YYYY-MM-DD date" path no day));
  let request_ref =
    match gateway_optional_string path no obj "request_ref" with
    | None -> None
    | Some "" -> None
    | Some s -> Some s
  in
  {
    Model.gl_channel = gateway_string path no obj "channel";
    gl_currency = gateway_string path no obj "currency";
    gl_request_ref = request_ref;
    gl_amount = amount;
    gl_day = day;
    gl_request_id = gateway_optional_string path no obj "request_id";
    gl_seq = gateway_optional_int path no obj "seq";
    gl_line = no;
  }

let parse_gateway path =
  let rows = List.filter (fun (line, _) -> not (is_blank line)) (read_lines path) in
  List.map (fun (line, no) -> parse_gateway_line path no line) rows
