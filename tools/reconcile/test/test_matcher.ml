module Decimal = Reconcile_lib.Decimal
module Model = Reconcile_lib.Model
module Matcher = Reconcile_lib.Matcher

let amount text =
  match Decimal.of_string text with Ok v -> v | Error msg -> failwith msg

let st_line ?(day = None) ?(request_ref = "") channel currency text =
  {
    Model.sl_channel = channel;
    Model.sl_currency = currency;
    Model.sl_request_ref = (if request_ref = "" then None else Some request_ref);
    Model.sl_amount = amount text;
    Model.sl_day = day;
    Model.sl_line = 0;
  }

let gw_line ?(request_id = None) ?(seq = None) ?(request_ref = "") channel currency text
    day =
  {
    Model.gl_channel = channel;
    Model.gl_currency = currency;
    Model.gl_request_ref = (if request_ref = "" then None else Some request_ref);
    Model.gl_amount = amount text;
    Model.gl_day = day;
    Model.gl_request_id = request_id;
    Model.gl_seq = seq;
    Model.gl_line = 0;
  }

let reconcile statement gateway =
  Matcher.reconcile ~statement_path:"statement.csv" ~gateway_path:"gateway.jsonl"
    statement gateway

let run () =
  (* 1. A key present on both sides with equal amounts is not a discrepancy. *)
  let report =
    reconcile [ st_line ~request_ref:"r1" "acme" "USD" "0.01000000" ]
      [ gw_line ~request_ref:"r1" "acme" "USD" "0.01000000" "2024-03-01" ]
  in
  Check.eq_int ~what:"clean keyed: count" 0 (Model.discrepancy_count report);
  Check.eq_int ~what:"clean keyed: matched" 1 report.Model.r_matched_keys;

  (* 2. mismatch: same key, different amount. *)
  let report =
    reconcile [ st_line ~request_ref:"r1" "acme" "USD" "0.02000000" ]
      [ gw_line ~request_ref:"r1" "acme" "USD" "0.03000000" "2024-03-01" ]
  in
  Check.eq_int ~what:"mismatch: count" 1 (List.length report.Model.r_mismatch);
  Check.eq_int ~what:"mismatch: total discrepancies" 1 (Model.discrepancy_count report);
  (match report.Model.r_mismatch with
  | [ entry ] ->
    Check.eq_string ~what:"mismatch: channel" "acme" entry.Model.mm_key.Model.Key.channel;
    Check.eq_amount ~what:"mismatch: statement" 2_000_000 entry.Model.mm_statement_amount;
    Check.eq_amount ~what:"mismatch: gateway" 3_000_000 entry.Model.mm_gateway_amount
  | _ ->
    Check.failf "mismatch: expected exactly one entry");

  (* 3. missing: in the gateway only. *)
  let report =
    reconcile []
      [
        gw_line ~request_ref:"r9" ~request_id:(Some "req-9") ~seq:(Some 2) "gamma" "USD"
          "0.05000000" "2024-03-02";
      ]
  in
  Check.eq_int ~what:"missing: count" 1 (List.length report.Model.r_missing);
  Check.eq_int ~what:"missing: no matched keys" 0 report.Model.r_matched_keys;
  (match report.Model.r_missing with
  | [ entry ] ->
    Check.eq_string ~what:"missing: ref" "r9" entry.Model.ms_key.Model.Key.request_ref;
    Check.eq_string ~what:"missing: day" "2024-03-02" entry.Model.ms_day;
    Check.eq_int ~what:"missing: seq" 2
      (match entry.Model.ms_seq with Some s -> s | None -> -1)
  | _ -> Check.failf "missing: expected exactly one entry");

  (* 4. unmatched: in the statement only. *)
  let report =
    reconcile [ st_line ~request_ref:"r3" "beta" "EUR" "0.04000000" ] []
  in
  Check.eq_int ~what:"unmatched: count" 1 (List.length report.Model.r_unmatched);
  Check.eq_int ~what:"unmatched: total discrepancies" 1
    (Model.discrepancy_count report);

  (* 5. duplicate: the same key twice in the statement. *)
  let report =
    reconcile
      [
        st_line ~request_ref:"r1" "acme" "USD" "0.01000000";
        st_line ~request_ref:"r1" "acme" "USD" "0.01000000";
      ]
      [ gw_line ~request_ref:"r1" "acme" "USD" "0.02000000" "2024-03-01" ]
  in
  Check.eq_int ~what:"duplicate: count" 1 (List.length report.Model.r_duplicate);
  (match report.Model.r_duplicate with
  | [ entry ] ->
    Check.eq_int ~what:"duplicate: occurrences" 2 entry.Model.md_count;
    Check.eq_amount ~what:"duplicate: total" 2_000_000 entry.Model.md_total
  | _ -> Check.failf "duplicate: expected exactly one entry");
  (* The duplicated statement total equals the gateway total, so no mismatch. *)
  Check.eq_int ~what:"duplicate: no mismatch" 0 (List.length report.Model.r_mismatch);

  (* 6. duplicate on the gateway side is reported as well. *)
  let report =
    reconcile [ st_line ~request_ref:"r1" "acme" "USD" "0.02000000" ]
      [
        gw_line ~request_ref:"r1" "acme" "USD" "0.01000000" "2024-03-01";
        gw_line ~request_ref:"r1" "acme" "USD" "0.01000000" "2024-03-01";
      ]
  in
  Check.eq_int ~what:"gateway duplicate: count" 1 (List.length report.Model.r_duplicate);
  (match report.Model.r_duplicate with
  | [ entry ] ->
    Check.eq_int ~what:"gateway duplicate: occurrences" 2 entry.Model.md_count
  | _ -> Check.failf "gateway duplicate: expected exactly one entry");

  (* 7. Period summary over the whole period when the statement has no day. *)
  let report =
    reconcile
      [
        st_line "acme" "USD" "0.10000000";
        st_line "beta" "EUR" "0.20000000";
        st_line "epsilon" "USD" "0.08000000";
      ]
      [
        gw_line "acme" "USD" "0.04000000" "2024-03-01";
        gw_line "acme" "USD" "0.06000000" "2024-03-02";
        gw_line "beta" "EUR" "0.25000000" "2024-03-03";
        gw_line "delta" "USD" "0.07000000" "2024-03-04";
      ]
  in
  Check.eq_int ~what:"period: mode" 0
    (match report.Model.r_day_mode with Model.Whole_period -> 0 | Model.Per_day -> 1);
  (* acme/USD totals agree (0.10 on both sides), so it stays silent. *)
  Check.eq_int ~what:"period: mismatch" 1 (List.length report.Model.r_period_mismatch);
  Check.eq_int ~what:"period: missing" 1 (List.length report.Model.r_period_missing);
  Check.eq_int ~what:"period: unmatched" 1 (List.length report.Model.r_period_unmatched);
  (match report.Model.r_period_mismatch with
  | [ entry ] ->
    Check.eq_string ~what:"period mismatch: channel" "beta" entry.Model.pm_channel;
    Check.eq_amount ~what:"period mismatch: statement" 20_000_000
      entry.Model.pm_statement_amount;
    Check.eq_amount ~what:"period mismatch: gateway" 25_000_000
      entry.Model.pm_gateway_amount
  | _ -> Check.failf "period mismatch: expected exactly one entry");

  (* 8. Per-day period summary when the statement carries a day column. *)
  let report =
    reconcile
      [
        st_line ~day:(Some "2024-03-01") "acme" "USD" "0.10000000";
        st_line ~day:(Some "2024-03-02") "acme" "USD" "0.20000000";
      ]
      [
        gw_line "acme" "USD" "0.10000000" "2024-03-01";
        gw_line "acme" "USD" "0.25000000" "2024-03-02";
      ]
  in
  Check.eq_int ~what:"per-day: mode" 1
    (match report.Model.r_day_mode with Model.Per_day -> 1 | Model.Whole_period -> 0);
  Check.eq_int ~what:"per-day: one mismatch" 1 (List.length report.Model.r_period_mismatch);
  (match report.Model.r_period_mismatch with
  | [ entry ] ->
    Check.eq_string ~what:"per-day: day" "2024-03-02"
      (match entry.Model.pm_day with Some d -> d | None -> "");
    Check.eq_amount ~what:"per-day: statement" 20_000_000
      entry.Model.pm_statement_amount
  | _ -> Check.failf "per-day: expected exactly one entry");
  Check.eq_int ~what:"per-day: no keyed discrepancy" 0
    (List.length report.Model.r_missing + List.length report.Model.r_unmatched);

  (* 9. Rows with a request_ref never fall into the period summary. *)
  let report =
    reconcile [ st_line ~request_ref:"r1" "acme" "USD" "0.01000000" ] []
  in
  Check.eq_int ~what:"keyed row: no period entry" 0
    (List.length report.Model.r_period_unmatched
     + List.length report.Model.r_period_missing
     + List.length report.Model.r_period_mismatch);
  ()
