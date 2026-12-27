(** Reconciliation core.

    Keyed rows (both sides carry a non-empty request_ref) are compared on the
    triple (channel, currency, request_ref).  Rows without a request_ref are
    never key-matched; they are aggregated and compared as period totals. *)

type st_agg = {
  st_count : int;
  st_total : Decimal.t;
  st_first_line : int;
}

type gw_agg = {
  gw_count : int;
  gw_total : Decimal.t;
  gw_first : Model.gateway_line;
}

type period_agg = { p_count : int; p_total : Decimal.t }

let empty_period = { p_count = 0; p_total = 0 }

let statement_day_mode statement =
  if List.exists (fun (l : Model.statement_line) -> l.Model.sl_day <> None) statement
  then Model.Per_day
  else Model.Whole_period

let statement_period_key day_mode (l : Model.statement_line) =
  Model.Period_key.make l.Model.sl_channel l.Model.sl_currency
    (match day_mode with Model.Per_day -> l.Model.sl_day | Model.Whole_period -> None)

let gateway_period_key day_mode (l : Model.gateway_line) =
  Model.Period_key.make l.Model.gl_channel l.Model.gl_currency
    (match day_mode with Model.Per_day -> Some l.Model.gl_day | Model.Whole_period -> None)

let add_period map key amount =
  let previous =
    match Model.Period_map.find_opt key map with Some a -> a | None -> empty_period
  in
  Model.Period_map.add key
    { p_count = previous.p_count + 1; p_total = Decimal.add previous.p_total amount }
    map

let reconcile ~statement_path ~gateway_path statement gateway =
  let day_mode = statement_day_mode statement in

  let st_keys = ref Model.Key_map.empty in
  let gw_keys = ref Model.Key_map.empty in
  let st_periods = ref Model.Period_map.empty in
  let gw_periods = ref Model.Period_map.empty in

  List.iter
    (fun (l : Model.statement_line) ->
      match l.Model.sl_request_ref with
      | Some request_ref ->
        let key = Model.Key.make l.Model.sl_channel l.Model.sl_currency request_ref in
        let entry =
          match Model.Key_map.find_opt key !st_keys with
          | Some a ->
            {
              st_count = a.st_count + 1;
              st_total = Decimal.add a.st_total l.Model.sl_amount;
              st_first_line = a.st_first_line;
            }
          | None ->
            { st_count = 1; st_total = l.Model.sl_amount; st_first_line = l.Model.sl_line }
        in
        st_keys := Model.Key_map.add key entry !st_keys
      | None ->
        st_periods :=
          add_period !st_periods (statement_period_key day_mode l) l.Model.sl_amount)
    statement;

  List.iter
    (fun (l : Model.gateway_line) ->
      match l.Model.gl_request_ref with
      | Some request_ref ->
        let key = Model.Key.make l.Model.gl_channel l.Model.gl_currency request_ref in
        let entry =
          match Model.Key_map.find_opt key !gw_keys with
          | Some a ->
            {
              gw_count = a.gw_count + 1;
              gw_total = Decimal.add a.gw_total l.Model.gl_amount;
              gw_first = a.gw_first;
            }
          | None -> { gw_count = 1; gw_total = l.Model.gl_amount; gw_first = l }
        in
        gw_keys := Model.Key_map.add key entry !gw_keys
      | None ->
        gw_periods :=
          add_period !gw_periods (gateway_period_key day_mode l) l.Model.gl_amount)
    gateway;

  let all_keys = ref Model.Key_set.empty in
  Model.Key_map.iter (fun k _ -> all_keys := Model.Key_set.add k !all_keys) !st_keys;
  Model.Key_map.iter (fun k _ -> all_keys := Model.Key_set.add k !all_keys) !gw_keys;

  let missing = ref [] in
  let duplicate = ref [] in
  let mismatch = ref [] in
  let unmatched = ref [] in
  let matched_keys = ref 0 in

  Model.Key_set.iter
    (fun key ->
      let st = Model.Key_map.find_opt key !st_keys in
      let gw = Model.Key_map.find_opt key !gw_keys in
      (match st with
      | Some a when a.st_count > 1 ->
        duplicate :=
          {
            Model.md_key = key;
            md_source = Model.From_statement;
            md_count = a.st_count;
            md_total = a.st_total;
            md_line = a.st_first_line;
          }
          :: !duplicate
      | _ -> ());
      (match gw with
      | Some a when a.gw_count > 1 ->
        duplicate :=
          {
            Model.md_key = key;
            md_source = Model.From_gateway;
            md_count = a.gw_count;
            md_total = a.gw_total;
            md_line = a.gw_first.Model.gl_line;
          }
          :: !duplicate
      | _ -> ());
      match st, gw with
      | Some sa, Some ga ->
        incr matched_keys;
        if sa.st_total <> ga.gw_total then
          mismatch :=
            {
              Model.mm_key = key;
              mm_statement_amount = sa.st_total;
              mm_gateway_amount = ga.gw_total;
              mm_statement_count = sa.st_count;
              mm_gateway_count = ga.gw_count;
            }
            :: !mismatch
      | Some sa, None ->
        unmatched :=
          {
            Model.mu_key = key;
            mu_amount = sa.st_total;
            mu_count = sa.st_count;
            mu_line = sa.st_first_line;
          }
          :: !unmatched
      | None, Some ga ->
        missing :=
          {
            Model.ms_key = key;
            ms_amount = ga.gw_total;
            ms_count = ga.gw_count;
            ms_day = ga.gw_first.Model.gl_day;
            ms_line = ga.gw_first.Model.gl_line;
            ms_request_id = ga.gw_first.Model.gl_request_id;
            ms_seq = ga.gw_first.Model.gl_seq;
          }
          :: !missing
      | None, None -> ())
    !all_keys;

  let all_periods = ref Model.Period_map.empty in
  Model.Period_map.iter
    (fun k _ -> all_periods := Model.Period_map.add k () !all_periods)
    !st_periods;
  Model.Period_map.iter
    (fun k _ -> all_periods := Model.Period_map.add k () !all_periods)
    !gw_periods;

  let period_missing = ref [] in
  let period_mismatch = ref [] in
  let period_unmatched = ref [] in

  Model.Period_map.iter
    (fun key _ ->
      let st = Model.Period_map.find_opt key !st_periods in
      let gw = Model.Period_map.find_opt key !gw_periods in
      match st, gw with
      | Some sa, Some ga ->
        if sa.p_total <> ga.p_total then
          period_mismatch :=
            {
              Model.pm_channel = key.Model.Period_key.channel;
              pm_currency = key.Model.Period_key.currency;
              pm_day = key.Model.Period_key.day;
              pm_statement_amount = sa.p_total;
              pm_gateway_amount = ga.p_total;
            }
            :: !period_mismatch
      | Some sa, None ->
        period_unmatched :=
          {
            Model.pe_channel = key.Model.Period_key.channel;
            pe_currency = key.Model.Period_key.currency;
            pe_day = key.Model.Period_key.day;
            pe_amount = sa.p_total;
            pe_count = sa.p_count;
          }
          :: !period_unmatched
      | None, Some ga ->
        period_missing :=
          {
            Model.pe_channel = key.Model.Period_key.channel;
            pe_currency = key.Model.Period_key.currency;
            pe_day = key.Model.Period_key.day;
            pe_amount = ga.p_total;
            pe_count = ga.p_count;
          }
          :: !period_missing
      | None, None -> ())
    !all_periods;

  {
    Model.r_statement_path = statement_path;
    r_gateway_path = gateway_path;
    r_day_mode = day_mode;
    r_statement_lines = List.length statement;
    r_gateway_lines = List.length gateway;
    r_matched_keys = !matched_keys;
    r_missing = List.rev !missing;
    r_duplicate = List.rev !duplicate;
    r_mismatch = List.rev !mismatch;
    r_unmatched = List.rev !unmatched;
    r_period_missing = List.rev !period_missing;
    r_period_mismatch = List.rev !period_mismatch;
    r_period_unmatched = List.rev !period_unmatched;
  }
