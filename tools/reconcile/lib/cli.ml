(** Command line front end, shared by the executable and the end-to-end test. *)

exception Usage of string

let usage_text = {|reconcile - compare a vendor billing statement with gateway cost records

usage:
  reconcile --statement FILE --gateway FILE [--json]
  reconcile --help

options:
  --statement FILE   desensitized statement CSV
                     (channel,currency,request_ref,amount[,day])
  --gateway FILE     gateway cost JSONL export
  --json             print one JSON object instead of the human report
  -h, --help         print this help

exit status:
  0   no discrepancies
  1   discrepancies found
  2   usage or parse error
|}

type options = {
  statement : string option;
  gateway : string option;
  json : bool;
  help : bool;
}

let parse_args args =
  let rec loop opts = function
    | [] -> opts
    | "--statement" :: [] -> raise (Usage "--statement requires a file argument")
    | "--gateway" :: [] -> raise (Usage "--gateway requires a file argument")
    | "--statement" :: file :: rest ->
      if opts.statement <> None then raise (Usage "--statement given more than once");
      loop { opts with statement = Some file } rest
    | "--gateway" :: file :: rest ->
      if opts.gateway <> None then raise (Usage "--gateway given more than once");
      loop { opts with gateway = Some file } rest
    | "--json" :: rest -> loop { opts with json = true } rest
    | ("--help" | "-h") :: _ -> { opts with help = true }
    | other :: _ -> raise (Usage (Printf.sprintf "unexpected argument %S" other))
  in
  loop { statement = None; gateway = None; json = false; help = false } args

let run ?(out = stdout) ?(err = stderr) args =
  let options =
    match parse_args args with
    | options -> Ok options
    | exception Usage msg -> Error msg
  in
  match options with
  | Error msg ->
    output_string err (Printf.sprintf "reconcile: %s\n\n%s" msg usage_text);
    2
  | Ok options ->
    if options.help then begin
      output_string out usage_text;
      0
    end else
      match (options.statement, options.gateway) with
      | Some statement, Some gateway ->
        let report =
          try
            Ok
              (Matcher.reconcile ~statement_path:statement ~gateway_path:gateway
                 (Parse.parse_statement statement)
                 (Parse.parse_gateway gateway))
          with Parse.Error msg -> Error msg
        | Sys_error msg -> Error msg
        in
        (match report with
        | Error msg ->
          output_string err (Printf.sprintf "reconcile: %s\n" msg);
          2
        | Ok report ->
          if options.json then output_string out (Report.json_string report ^ "\n")
          else output_string out (Report.human_string report);
          if Model.discrepancy_count report = 0 then 0 else 1)
      | _ ->
        output_string err
          "reconcile: both --statement and --gateway are required\n\n";
        output_string err usage_text;
        2
