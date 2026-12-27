module Json = Reconcile_lib.Json
module Model = Reconcile_lib.Model
module Parse = Reconcile_lib.Parse
module Matcher = Reconcile_lib.Matcher

let data_dir () =
  let rec find = function
    | [] -> failwith "cannot locate the test/data directory"
    | dir :: rest ->
      if Sys.file_exists (Filename.concat dir "statement.csv") then dir else find rest
  in
  find [ "data"; Filename.concat "test" "data" ]

let read_file path =
  let ic = open_in_bin path in
  let n = in_channel_length ic in
  let content = really_input_string ic n in
  close_in ic;
  content

let write_temp prefix content =
  let path = Filename.temp_file prefix ".csv" in
  let oc = open_out path in
  output_string oc content;
  close_out oc;
  path

let run_cli args =
  let out_path = Filename.temp_file "reconcile-test" ".out" in
  let err_path = Filename.temp_file "reconcile-test" ".err" in
  let code =
    let oc = open_out out_path in
    let ec = open_out err_path in
    let code = Reconcile_lib.Cli.run ~out:oc ~err:ec args in
    close_out oc;
    close_out ec;
    code
  in
  let out = read_file out_path in
  let err = read_file err_path in
  Sys.remove out_path;
  Sys.remove err_path;
  (code, out, err)

let rec get value = function
  | [] -> Some value
  | name :: rest -> (
      match Json.member name value with Some v -> get v rest | None -> None)

let array_length = function Some (Json.Array items) -> List.length items | _ -> -1

let run () =
  let dir = data_dir () in
  let statement_path = Filename.concat dir "statement.csv" in
  let gateway_path = Filename.concat dir "gateway.jsonl" in
  let clean_statement = Filename.concat dir "clean_statement.csv" in
  let clean_gateway = Filename.concat dir "clean_gateway.jsonl" in

  (* The parser reads only the documented fields. *)
  let statement = Parse.parse_statement statement_path in
  let gateway = Parse.parse_gateway gateway_path in
  Check.eq_int ~what:"e2e: statement rows" 7 (List.length statement);
  Check.eq_int ~what:"e2e: gateway rows" 6 (List.length gateway);

  let report =
    Matcher.reconcile ~statement_path ~gateway_path statement gateway
  in
  Check.eq_int ~what:"e2e: matched keys" 2 report.Model.r_matched_keys;
  Check.eq_int ~what:"e2e: missing" 1 (List.length report.Model.r_missing);
  Check.eq_int ~what:"e2e: duplicate" 1 (List.length report.Model.r_duplicate);
  Check.eq_int ~what:"e2e: mismatch" 2 (List.length report.Model.r_mismatch);
  Check.eq_int ~what:"e2e: unmatched" 1 (List.length report.Model.r_unmatched);
  Check.eq_int ~what:"e2e: period_missing" 1
    (List.length report.Model.r_period_missing);
  Check.eq_int ~what:"e2e: period_mismatch" 1
    (List.length report.Model.r_period_mismatch);
  Check.eq_int ~what:"e2e: period_unmatched" 1
    (List.length report.Model.r_period_unmatched);
  Check.eq_int ~what:"e2e: total" 8 (Model.discrepancy_count report);

  (* The specific expected rows are present. *)
  (match report.Model.r_missing with
  | [ entry ] ->
    Check.eq_string ~what:"e2e: missing channel" "gamma"
      entry.Model.ms_key.Model.Key.channel;
    Check.eq_string ~what:"e2e: missing ref" "req-009"
      entry.Model.ms_key.Model.Key.request_ref;
    Check.eq_amount ~what:"e2e: missing amount" 5_000_000 entry.Model.ms_amount
  | _ -> Check.failf "e2e: expected one missing entry");
  (match report.Model.r_unmatched with
  | [ entry ] ->
    Check.eq_string ~what:"e2e: unmatched ref" "req-003"
      entry.Model.mu_key.Model.Key.request_ref
  | _ -> Check.failf "e2e: expected one unmatched entry");
  (match report.Model.r_duplicate with
  | [ entry ] ->
    Check.eq_int ~what:"e2e: duplicate count" 2 entry.Model.md_count;
    Check.eq_amount ~what:"e2e: duplicate total" 2_000_000 entry.Model.md_total
  | _ -> Check.failf "e2e: expected one duplicate entry");

  (* The human report through the real CLI. *)
  let code, out, err =
    run_cli [ "--statement"; statement_path; "--gateway"; gateway_path ]
  in
  Check.eq_int ~what:"e2e: cli exit code" 1 code;
  Check.eq_string ~what:"e2e: cli stderr" "" err;
  Check.is_true ~what:"e2e: human report headline"
    (String.length out > 0 && String.sub out 0 21 = "Reconciliation report");
  Check.is_true ~what:"e2e: human report result line"
    (let tail = String.sub out (String.length out - 30) 30 in
     Check.ends_with tail ~suffix:"Result: 8 discrepancies found\n");

  (* The JSON document is a single object with every discrepancy list. *)
  let code, out, _ = run_cli [ "--statement"; statement_path; "--gateway"; gateway_path;
                               "--json" ]
  in
  Check.eq_int ~what:"e2e: json exit code" 1 code;
  let parsed =
    match Json.parse out with
    | value -> value
    | exception Json.Parse_error msg -> failwith ("json output is invalid: " ^ msg)
  in
  Check.eq_int ~what:"e2e: json count" 8
    (match get parsed [ "discrepancy_count" ] with Some (Json.Int i) -> i | _ -> -1);
  Check.eq_int ~what:"e2e: json missing" 1
    (array_length (get parsed [ "discrepancies"; "missing" ]));
  Check.eq_int ~what:"e2e: json duplicate" 1
    (array_length (get parsed [ "discrepancies"; "duplicate" ]));
  Check.eq_int ~what:"e2e: json mismatch" 2
    (array_length (get parsed [ "discrepancies"; "mismatch" ]));
  Check.eq_int ~what:"e2e: json unmatched" 1
    (array_length (get parsed [ "discrepancies"; "unmatched" ]));
  Check.eq_int ~what:"e2e: json period_missing" 1
    (array_length (get parsed [ "discrepancies"; "period_missing" ]));
  Check.eq_int ~what:"e2e: json period_mismatch" 1
    (array_length (get parsed [ "discrepancies"; "period_mismatch" ]));
  Check.eq_int ~what:"e2e: json period_unmatched" 1
    (array_length (get parsed [ "discrepancies"; "period_unmatched" ]));
  Check.eq_int ~what:"e2e: json statement_lines" 7
    (match get parsed [ "counts"; "statement_lines" ] with
    | Some (Json.Int i) -> i
    | _ -> -1);

  (* No discrepancies means exit code 0. *)
  let code, out, _ = run_cli [ "--statement"; clean_statement; "--gateway"; clean_gateway ]
  in
  Check.eq_int ~what:"e2e: clean exit code" 0 code;
  Check.is_true ~what:"e2e: clean report" (Check.ends_with out ~suffix:"Result: no discrepancies\n");

  (* Usage and parse errors mean exit code 2. *)
  let code, _, err = run_cli [] in
  Check.eq_int ~what:"e2e: no arguments" 2 code;
  Check.is_true ~what:"e2e: usage on stderr"
    (Check.starts_with err ~prefix:"reconcile: both --statement and --gateway are required");

  let code, _, err = run_cli [ "--statement"; statement_path ] in
  Check.eq_int ~what:"e2e: missing gateway" 2 code;
  Check.is_true ~what:"e2e: missing gateway message" (String.length err > 0);

  let code, _, err = run_cli [ "--nope" ] in
  Check.eq_int ~what:"e2e: unknown flag" 2 code;
  Check.is_true ~what:"e2e: unknown flag message"
    (Check.starts_with err ~prefix:"reconcile: unexpected argument");

  let code, _, err =
    run_cli [ "--statement"; Filename.concat dir "absent.csv"; "--gateway"; gateway_path ]
  in
  Check.eq_int ~what:"e2e: absent file" 2 code;
  Check.is_true ~what:"e2e: absent file message"
    (Check.starts_with err ~prefix:"reconcile: cannot read");

  let code, out, _ = run_cli [ "--help" ] in
  Check.eq_int ~what:"e2e: help exit code" 0 code;
  Check.is_true ~what:"e2e: help text" (Check.starts_with out ~prefix:"reconcile - compare");

  (* A malformed amount is a parse error, not a silent zero. *)
  let bad = write_temp "reconcile-bad-amount"
              "channel,currency,request_ref,amount\nacme,USD,req-001,0.123456789\n"
  in
  let code, _, err = run_cli [ "--statement"; bad; "--gateway"; clean_gateway ] in
  Sys.remove bad;
  Check.eq_int ~what:"e2e: bad amount exit code" 2 code;
  Check.is_true ~what:"e2e: bad amount message"
    (Check.starts_with err ~prefix:"reconcile: ");

  let bad = write_temp "reconcile-bad-header"
              "channel,currency,amount\nacme,USD,0.1\n"
  in
  let code, _, err = run_cli [ "--statement"; bad; "--gateway"; clean_gateway ] in
  Sys.remove bad;
  Check.eq_int ~what:"e2e: bad header exit code" 2 code;
  Check.is_true ~what:"e2e: bad header message"
    (Check.starts_with err ~prefix:"reconcile: ");

  let bad = write_temp "reconcile-bad-json" "channel,currency,request_ref,amount\nacme,USD,,0.1\n" in
  let bad_gateway = Filename.temp_file "reconcile-bad-gateway" ".jsonl" in
  let oc = open_out bad_gateway in
  output_string oc "{not json}\n";
  close_out oc;
  let code, _, err = run_cli [ "--statement"; bad; "--gateway"; bad_gateway ] in
  Sys.remove bad;
  Sys.remove bad_gateway;
  Check.eq_int ~what:"e2e: bad json exit code" 2 code;
  Check.is_true ~what:"e2e: bad json message"
    (Check.starts_with err ~prefix:"reconcile: ");
  ()
