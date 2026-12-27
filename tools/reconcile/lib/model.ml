(** Data types shared by the parser, the matcher and the report writer. *)

(** One desensitized statement row: channel,currency,request_ref,amount[,day]. *)
type statement_line = {
  sl_channel : string;
  sl_currency : string;
  sl_request_ref : string option;
  sl_amount : Decimal.t;
  sl_day : string option;
  sl_line : int;
}

(** One gateway cost record from the JSONL export. *)
type gateway_line = {
  gl_channel : string;
  gl_currency : string;
  gl_request_ref : string option;
  gl_amount : Decimal.t;
  gl_day : string;
  gl_request_id : string option;
  gl_seq : int option;
  gl_line : int;
}

module Key = struct
  type t = {
    channel : string;
    currency : string;
    request_ref : string;
  }

  let make channel currency request_ref = { channel; currency; request_ref }

  let compare a b =
    match String.compare a.channel b.channel with
    | 0 -> (
        match String.compare a.currency b.currency with
        | 0 -> String.compare a.request_ref b.request_ref
        | c -> c)
    | c -> c

  let equal a b = compare a b = 0
end

module Key_set = Set.Make (Key)
module Key_map = Map.Make (Key)

module Period_key = struct
  type t = {
    channel : string;
    currency : string;
    day : string option;
  }

  let make channel currency day = { channel; currency; day }

  let compare_day a b =
    match a, b with
    | None, None -> 0
    | None, Some _ -> -1
    | Some _, None -> 1
    | Some x, Some y -> String.compare x y

  let compare a b =
    match String.compare a.channel b.channel with
    | 0 -> (
        match String.compare a.currency b.currency with
        | 0 -> compare_day a.day b.day
        | c -> c)
    | c -> c

  let equal a b = compare a b = 0
end

module Period_map = Map.Make (Period_key)

(** [Per_day] when the statement carries a day column, [Whole_period] otherwise.
    The statement CSV has no day field in its documented form, so period totals
    then collapse to (channel, currency) on both sides. *)
type day_mode =
  | Per_day
  | Whole_period

type duplicate_source =
  | From_statement
  | From_gateway

type missing_entry = {
  ms_key : Key.t;
  ms_amount : Decimal.t;
  ms_count : int;
  ms_day : string;
  ms_line : int;
  ms_request_id : string option;
  ms_seq : int option;
}

type duplicate_entry = {
  md_key : Key.t;
  md_source : duplicate_source;
  md_count : int;
  md_total : Decimal.t;
  md_line : int;
}

type mismatch_entry = {
  mm_key : Key.t;
  mm_statement_amount : Decimal.t;
  mm_gateway_amount : Decimal.t;
  mm_statement_count : int;
  mm_gateway_count : int;
}

type unmatched_entry = {
  mu_key : Key.t;
  mu_amount : Decimal.t;
  mu_count : int;
  mu_line : int;
}

type period_entry = {
  pe_channel : string;
  pe_currency : string;
  pe_day : string option;
  pe_amount : Decimal.t;
  pe_count : int;
}

type period_mismatch_entry = {
  pm_channel : string;
  pm_currency : string;
  pm_day : string option;
  pm_statement_amount : Decimal.t;
  pm_gateway_amount : Decimal.t;
}

type report = {
  r_statement_path : string;
  r_gateway_path : string;
  r_day_mode : day_mode;
  r_statement_lines : int;
  r_gateway_lines : int;
  r_matched_keys : int;
  r_missing : missing_entry list;
  r_duplicate : duplicate_entry list;
  r_mismatch : mismatch_entry list;
  r_unmatched : unmatched_entry list;
  r_period_missing : period_entry list;
  r_period_mismatch : period_mismatch_entry list;
  r_period_unmatched : period_entry list;
}

let discrepancy_count r =
  List.length r.r_missing
  + List.length r.r_duplicate
  + List.length r.r_mismatch
  + List.length r.r_unmatched
  + List.length r.r_period_missing
  + List.length r.r_period_mismatch
  + List.length r.r_period_unmatched
