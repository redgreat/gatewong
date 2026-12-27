(** Report rendering: a human readable summary and the `--json` document. *)

let money = Decimal.to_string

let day_text = function Some day -> day | None -> "all"

let source_text = function
  | Model.From_statement -> "statement"
  | Model.From_gateway -> "gateway"

let granularity_text = function
  | Model.Per_day -> "per day (channel, currency, day)"
  | Model.Whole_period -> "whole period (channel, currency)"

let section b title count render =
  Printf.bprintf b "  %s: %d\n" title count;
  List.iter (fun line -> Printf.bprintf b "    %s\n" line) (render ())

let human_string (r : Model.report) =
  let b = Buffer.create 4096 in
  Printf.bprintf b "Reconciliation report\n";
  Printf.bprintf b "  statement: %s (%d lines)\n" r.Model.r_statement_path
    r.Model.r_statement_lines;
  Printf.bprintf b "  gateway:   %s (%d lines)\n" r.Model.r_gateway_path
    r.Model.r_gateway_lines;
  Printf.bprintf b "  period granularity: %s\n" (granularity_text r.Model.r_day_mode);
  Printf.bprintf b "\nKey matching on (channel, currency, request_ref)\n";
  Printf.bprintf b "  matched keys: %d\n" r.Model.r_matched_keys;
  section b "missing" (List.length r.Model.r_missing) (fun () ->
      List.map
        (fun (e : Model.missing_entry) ->
          Printf.sprintf
            "channel=%s currency=%s request_ref=%s amount=%s count=%d day=%s line=%d%s%s"
            e.Model.ms_key.Model.Key.channel e.Model.ms_key.Model.Key.currency
            e.Model.ms_key.Model.Key.request_ref (money e.Model.ms_amount) e.Model.ms_count
            e.Model.ms_day e.Model.ms_line
            (match e.Model.ms_request_id with
            | Some id -> " request_id=" ^ id
            | None -> "")
            (match e.Model.ms_seq with
            | Some seq -> Printf.sprintf " seq=%d" seq
            | None -> ""))
        r.Model.r_missing);
  section b "duplicate" (List.length r.Model.r_duplicate) (fun () ->
      List.map
        (fun (e : Model.duplicate_entry) ->
          Printf.sprintf "source=%s channel=%s currency=%s request_ref=%s count=%d \
                          total=%s line=%d"
            (source_text e.Model.md_source) e.Model.md_key.Model.Key.channel
            e.Model.md_key.Model.Key.currency e.Model.md_key.Model.Key.request_ref
            e.Model.md_count (money e.Model.md_total) e.Model.md_line)
        r.Model.r_duplicate);
  section b "mismatch" (List.length r.Model.r_mismatch) (fun () ->
      List.map
        (fun (e : Model.mismatch_entry) ->
          Printf.sprintf "channel=%s currency=%s request_ref=%s statement=%s gateway=%s"
            e.Model.mm_key.Model.Key.channel e.Model.mm_key.Model.Key.currency
            e.Model.mm_key.Model.Key.request_ref (money e.Model.mm_statement_amount)
            (money e.Model.mm_gateway_amount))
        r.Model.r_mismatch);
  section b "unmatched" (List.length r.Model.r_unmatched) (fun () ->
      List.map
        (fun (e : Model.unmatched_entry) ->
          Printf.sprintf "channel=%s currency=%s request_ref=%s amount=%s count=%d line=%d"
            e.Model.mu_key.Model.Key.channel e.Model.mu_key.Model.Key.currency
            e.Model.mu_key.Model.Key.request_ref (money e.Model.mu_amount) e.Model.mu_count
            e.Model.mu_line)
        r.Model.r_unmatched);
  Printf.bprintf b "\nPeriod summary on %s\n"
    (match r.Model.r_day_mode with
    | Model.Per_day -> "(channel, currency, day)"
    | Model.Whole_period -> "(channel, currency)");
  section b "period_missing" (List.length r.Model.r_period_missing) (fun () ->
      List.map
        (fun (e : Model.period_entry) ->
          Printf.sprintf "channel=%s currency=%s day=%s amount=%s count=%d"
            e.Model.pe_channel e.Model.pe_currency (day_text e.Model.pe_day)
            (money e.Model.pe_amount) e.Model.pe_count)
        r.Model.r_period_missing);
  section b "period_mismatch" (List.length r.Model.r_period_mismatch) (fun () ->
      List.map
        (fun (e : Model.period_mismatch_entry) ->
          Printf.sprintf "channel=%s currency=%s day=%s statement=%s gateway=%s"
            e.Model.pm_channel e.Model.pm_currency (day_text e.Model.pm_day)
            (money e.Model.pm_statement_amount) (money e.Model.pm_gateway_amount))
        r.Model.r_period_mismatch);
  section b "period_unmatched" (List.length r.Model.r_period_unmatched) (fun () ->
      List.map
        (fun (e : Model.period_entry) ->
          Printf.sprintf "channel=%s currency=%s day=%s amount=%s count=%d"
            e.Model.pe_channel e.Model.pe_currency (day_text e.Model.pe_day)
            (money e.Model.pe_amount) e.Model.pe_count)
        r.Model.r_period_unmatched);
  let count = Model.discrepancy_count r in
  Printf.bprintf b "\n";
  if count = 0 then Printf.bprintf b "Result: no discrepancies\n"
  else Printf.bprintf b "Result: %d discrepancies found\n" count;
  Buffer.contents b

(* -------------------------------------------------------------------- json *)

let str s = Json.String s

let num i = Json.Int i

let opt_str = function Some s -> Json.String s | None -> Json.Null

let obj fields = Json.Object fields

let arr items = Json.Array items

let key_fields (k : Model.Key.t) =
  [
    ("channel", str k.Model.Key.channel);
    ("currency", str k.Model.Key.currency);
    ("request_ref", str k.Model.Key.request_ref);
  ]

let json (r : Model.report) =
  let missing =
    List.map
      (fun (e : Model.missing_entry) ->
        obj
          (key_fields e.Model.ms_key
          @ [
              ("amount", str (money e.Model.ms_amount));
              ("count", num e.Model.ms_count);
              ("day", str e.Model.ms_day);
              ("line", num e.Model.ms_line);
              ("request_id", opt_str e.Model.ms_request_id);
              ("seq", match e.Model.ms_seq with Some s -> num s | None -> Json.Null);
            ]))
      r.Model.r_missing
  in
  let duplicate =
    List.map
      (fun (e : Model.duplicate_entry) ->
        obj
          (key_fields e.Model.md_key
          @ [
              ("source", str (source_text e.Model.md_source));
              ("count", num e.Model.md_count);
              ("total", str (money e.Model.md_total));
              ("line", num e.Model.md_line);
            ]))
      r.Model.r_duplicate
  in
  let mismatch =
    List.map
      (fun (e : Model.mismatch_entry) ->
        obj
          (key_fields e.Model.mm_key
          @ [
              ("statement_amount", str (money e.Model.mm_statement_amount));
              ("gateway_amount", str (money e.Model.mm_gateway_amount));
              ("statement_count", num e.Model.mm_statement_count);
              ("gateway_count", num e.Model.mm_gateway_count);
            ]))
      r.Model.r_mismatch
  in
  let unmatched =
    List.map
      (fun (e : Model.unmatched_entry) ->
        obj
          (key_fields e.Model.mu_key
          @ [
              ("amount", str (money e.Model.mu_amount));
              ("count", num e.Model.mu_count);
              ("line", num e.Model.mu_line);
            ]))
      r.Model.r_unmatched
  in
  let period_entry (e : Model.period_entry) =
    obj
      [
        ("channel", str e.Model.pe_channel);
        ("currency", str e.Model.pe_currency);
        ("day", opt_str e.Model.pe_day);
        ("amount", str (money e.Model.pe_amount));
        ("count", num e.Model.pe_count);
      ]
  in
  let period_mismatch =
    List.map
      (fun (e : Model.period_mismatch_entry) ->
        obj
          [
            ("channel", str e.Model.pm_channel);
            ("currency", str e.Model.pm_currency);
            ("day", opt_str e.Model.pm_day);
            ("statement_amount", str (money e.Model.pm_statement_amount));
            ("gateway_amount", str (money e.Model.pm_gateway_amount));
          ])
      r.Model.r_period_mismatch
  in
  obj
    [
      ("statement", str r.Model.r_statement_path);
      ("gateway", str r.Model.r_gateway_path);
      ("period_granularity", str (granularity_text r.Model.r_day_mode));
      ( "counts",
        obj
          [
            ("statement_lines", num r.Model.r_statement_lines);
            ("gateway_lines", num r.Model.r_gateway_lines);
            ("matched_keys", num r.Model.r_matched_keys);
          ] );
      ( "discrepancies",
        obj
          [
            ("missing", arr missing);
            ("duplicate", arr duplicate);
            ("mismatch", arr mismatch);
            ("unmatched", arr unmatched);
            ("period_missing", arr (List.map period_entry r.Model.r_period_missing));
            ("period_mismatch", arr period_mismatch);
            ("period_unmatched", arr (List.map period_entry r.Model.r_period_unmatched));
          ] );
      ("discrepancy_count", num (Model.discrepancy_count r));
    ]

let json_string (r : Model.report) : string = Json.to_string (json r)
