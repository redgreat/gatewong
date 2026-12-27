(** Minimal JSON reader and writer.

    Only what the reconciliation tool needs: objects, arrays, strings with
    escapes, integers, floats, booleans and null.  Dependency free on purpose so
    the tool builds offline with the OCaml standard library alone. *)

type t =
  | Null
  | Bool of bool
  | Int of int
  | Float of float
  | String of string
  | Array of t list
  | Object of (string * t) list

exception Parse_error of string

let is_null = function Null -> true | _ -> false

let member name = function
  | Object fields -> (
      match List.find_opt (fun (k, _) -> k = name) fields with
      | Some (_, v) -> Some v
      | None -> None)
  | _ -> None

let as_string = function String s -> Some s | _ -> None

let as_int = function Int i -> Some i | _ -> None

let as_bool = function Bool b -> Some b | _ -> None

(* ------------------------------------------------------------------ parsing *)

let parse (input : string) : t =
  let len = String.length input in
  let pos = ref 0 in

  let fail msg = raise (Parse_error (Printf.sprintf "%s at offset %d" msg !pos)) in

  let peek () = if !pos < len then Some input.[!pos] else None in

  let skip_ws () =
    let more = ref true in
    while !more && !pos < len do
      match input.[!pos] with
      | ' ' | '\t' | '\n' | '\r' -> incr pos
      | _ -> more := false
    done
  in

  let is_digit c = c >= '0' && c <= '9' in

  let hex_value c =
    match c with
    | '0' .. '9' -> Char.code c - Char.code '0'
    | 'a' .. 'f' -> Char.code c - Char.code 'a' + 10
    | 'A' .. 'F' -> Char.code c - Char.code 'A' + 10
    | _ -> -1
  in

  let read_hex4 () =
    let acc = ref 0 in
    for _ = 1 to 4 do
      match peek () with
      | Some c when hex_value c >= 0 ->
        acc := (!acc lsl 4) lor hex_value c;
        incr pos
      | _ -> fail "invalid \\u escape"
    done;
    !acc
  in

  let add_utf8 buf cp =
    if cp < 0x80 then Buffer.add_char buf (Char.chr cp)
    else if cp < 0x800 then begin
      Buffer.add_char buf (Char.chr (0xC0 lor (cp lsr 6)));
      Buffer.add_char buf (Char.chr (0x80 lor (cp land 0x3F)))
    end else if cp < 0x10000 then begin
      Buffer.add_char buf (Char.chr (0xE0 lor (cp lsr 12)));
      Buffer.add_char buf (Char.chr (0x80 lor ((cp lsr 6) land 0x3F)));
      Buffer.add_char buf (Char.chr (0x80 lor (cp land 0x3F)))
    end else begin
      Buffer.add_char buf (Char.chr (0xF0 lor (cp lsr 18)));
      Buffer.add_char buf (Char.chr (0x80 lor ((cp lsr 12) land 0x3F)));
      Buffer.add_char buf (Char.chr (0x80 lor ((cp lsr 6) land 0x3F)));
      Buffer.add_char buf (Char.chr (0x80 lor (cp land 0x3F)))
    end
  in

  let parse_unicode_escape buf =
    let cp = read_hex4 () in
    if cp >= 0xD800 && cp <= 0xDBFF then begin
      if !pos + 1 < len && input.[!pos] = '\\' && input.[!pos + 1] = 'u' then begin
        pos := !pos + 2;
        let low = read_hex4 () in
        if low >= 0xDC00 && low <= 0xDFFF then
          add_utf8 buf (0x10000 + ((cp - 0xD800) lsl 10) + (low - 0xDC00))
        else fail "invalid low surrogate"
      end else fail "missing low surrogate"
    end else if cp >= 0xDC00 && cp <= 0xDFFF then fail "unexpected low surrogate"
    else add_utf8 buf cp
  in

  let parse_string () =
    incr pos;
    let buf = Buffer.create 16 in
    let closed = ref false in
    while not !closed do
      match peek () with
      | None -> fail "unterminated string"
      | Some '"' ->
        incr pos;
        closed := true
      | Some '\\' ->
        incr pos;
        (match peek () with
        | None -> fail "unterminated escape sequence"
        | Some c ->
          incr pos;
          match c with
          | '"' -> Buffer.add_char buf '"'
          | '\\' -> Buffer.add_char buf '\\'
          | '/' -> Buffer.add_char buf '/'
          | 'b' -> Buffer.add_char buf '\b'
          | 'f' -> Buffer.add_char buf '\012'
          | 'n' -> Buffer.add_char buf '\n'
          | 'r' -> Buffer.add_char buf '\r'
          | 't' -> Buffer.add_char buf '\t'
          | 'u' -> parse_unicode_escape buf
          | _ -> fail "invalid escape sequence")
      | Some c ->
        incr pos;
        Buffer.add_char buf c
    done;
    Buffer.contents buf
  in

  let parse_number () =
    let start = !pos in
    (match peek () with Some '-' -> incr pos | _ -> ());
    let int_start = !pos in
    while !pos < len && is_digit input.[!pos] do
      incr pos
    done;
    if !pos = int_start then fail "invalid number";
    let is_float = ref false in
    if !pos < len && input.[!pos] = '.' then begin
      is_float := true;
      incr pos;
      let frac_start = !pos in
      while !pos < len && is_digit input.[!pos] do
        incr pos
      done;
      if !pos = frac_start then fail "invalid number"
    end;
    if !pos < len && (input.[!pos] = 'e' || input.[!pos] = 'E') then begin
      is_float := true;
      incr pos;
      (match peek () with Some ('+' | '-') -> incr pos | _ -> ());
      let exp_start = !pos in
      while !pos < len && is_digit input.[!pos] do
        incr pos
      done;
      if !pos = exp_start then fail "invalid number exponent"
    end;
    let text = String.sub input start (!pos - start) in
    if !is_float then Float (float_of_string text)
    else match int_of_string_opt text with
      | Some i -> Int i
      | None -> fail "integer literal out of range"
  in

  let expect_literal word =
    let n = String.length word in
    if !pos + n <= len && String.sub input !pos n = word then pos := !pos + n
    else fail (Printf.sprintf "expected %S" word)
  in

  let rec parse_value () =
    skip_ws ();
    match peek () with
    | None -> fail "unexpected end of input"
    | Some '{' -> parse_object ()
    | Some '[' -> parse_array ()
    | Some '"' -> String (parse_string ())
    | Some 't' ->
      expect_literal "true";
      Bool true
    | Some 'f' ->
      expect_literal "false";
      Bool false
    | Some 'n' ->
      expect_literal "null";
      Null
    | Some ('-' | '0' .. '9') -> parse_number ()
    | Some _ -> fail "unexpected character"
  and parse_object () =
    incr pos;
    let fields = ref [] in
    skip_ws ();
    (match peek () with
    | Some '}' ->
      incr pos;
      Object []
    | _ ->
      let done_obj = ref false in
      while not !done_obj do
        skip_ws ();
        (match peek () with
        | Some '"' -> ()
        | _ -> fail "expected object key");
        let key = parse_string () in
        skip_ws ();
        (match peek () with
        | Some ':' -> incr pos
        | _ -> fail "expected ':'");
        let value = parse_value () in
        fields := (key, value) :: !fields;
        skip_ws ();
        (match peek () with
        | Some ',' ->
          incr pos;
          skip_ws ();
          (match peek () with
          | Some '}' -> fail "trailing comma in object"
          | _ -> ())
        | Some '}' -> done_obj := true
        | _ -> fail "expected ',' or '}'")
      done;
      incr pos;
      Object (List.rev !fields))
  and parse_array () =
    incr pos;
    let items = ref [] in
    skip_ws ();
    (match peek () with
    | Some ']' ->
      incr pos;
      Array []
    | _ ->
      let done_arr = ref false in
      while not !done_arr do
        let value = parse_value () in
        items := value :: !items;
        skip_ws ();
        (match peek () with
        | Some ',' ->
          incr pos;
          skip_ws ();
          (match peek () with
          | Some ']' -> fail "trailing comma in array"
          | _ -> ())
        | Some ']' -> done_arr := true
        | _ -> fail "expected ',' or ']'")
      done;
      incr pos;
      Array (List.rev !items))
  in

  let value = parse_value () in
  skip_ws ();
  if !pos <> len then fail "trailing content after JSON value";
  value

(* ----------------------------------------------------------------- printing *)

let escaped s =
  let b = Buffer.create (String.length s + 2) in
  String.iter
    (fun c ->
      match c with
      | '"' -> Buffer.add_string b "\\\""
      | '\\' -> Buffer.add_string b "\\\\"
      | '\n' -> Buffer.add_string b "\\n"
      | '\r' -> Buffer.add_string b "\\r"
      | '\t' -> Buffer.add_string b "\\t"
      | '\b' -> Buffer.add_string b "\\b"
      | '\012' -> Buffer.add_string b "\\f"
      | c when Char.code c < 0x20 ->
        Buffer.add_string b (Printf.sprintf "\\u%04x" (Char.code c))
      | c -> Buffer.add_char b c)
    s;
  Buffer.contents b

let to_string ?(indent = 2) (value : t) : string =
  let b = Buffer.create 512 in
  let rec pp depth v =
    match v with
    | Null -> Buffer.add_string b "null"
    | Bool true -> Buffer.add_string b "true"
    | Bool false -> Buffer.add_string b "false"
    | Int i -> Buffer.add_string b (string_of_int i)
    | Float f -> Buffer.add_string b (string_of_float f)
    | String s ->
      Buffer.add_char b '"';
      Buffer.add_string b (escaped s);
      Buffer.add_char b '"'
    | Array [] -> Buffer.add_string b "[]"
    | Array items ->
      let n = List.length items in
      Buffer.add_string b "[\n";
      List.iteri
        (fun idx item ->
          Buffer.add_string b (String.make ((depth + 1) * indent) ' ');
          pp (depth + 1) item;
          if idx < n - 1 then Buffer.add_char b ',';
          Buffer.add_char b '\n')
        items;
      Buffer.add_string b (String.make (depth * indent) ' ');
      Buffer.add_char b ']'
    | Object [] -> Buffer.add_string b "{}"
    | Object fields ->
      let n = List.length fields in
      Buffer.add_string b "{\n";
      List.iteri
        (fun idx (k, item) ->
          Buffer.add_string b (String.make ((depth + 1) * indent) ' ');
          Buffer.add_char b '"';
          Buffer.add_string b (escaped k);
          Buffer.add_string b "\": ";
          pp (depth + 1) item;
          if idx < n - 1 then Buffer.add_char b ',';
          Buffer.add_char b '\n')
        fields;
      Buffer.add_string b (String.make (depth * indent) ' ');
      Buffer.add_char b '}'
  in
  pp 0 value;
  Buffer.contents b
