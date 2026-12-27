module Decimal = Reconcile_lib.Decimal

(** Tiny assertion helper so the tests stay standard-library only. *)

let checks = ref 0

let failures = ref 0

let failf fmt =
  Printf.ksprintf
    (fun message ->
      incr failures;
      Printf.printf "FAIL: %s\n%!" message)
    fmt

let eq_int ~what expected actual =
  incr checks;
  if expected <> actual then failf "%s: expected %d, got %d" what expected actual

let eq_string ~what expected actual =
  incr checks;
  if expected <> actual then failf "%s: expected %S, got %S" what expected actual

let eq_amount ~what expected actual =
  incr checks;
  if expected <> actual then
    failf "%s: expected %s, got %s" what (Decimal.to_string expected)
      (Decimal.to_string actual)

let ok ~what = function
  | Ok value ->
    incr checks;
    value
  | Error message ->
    incr checks;
    failf "%s: expected success, got error %S" what message;
    0

let error ~what = function
  | Error _ -> incr checks
  | Ok _ ->
    incr checks;
    failf "%s: expected a parse error, got success" what

let is_true ~what value =
  incr checks;
  if not value then failf "%s: expected true" what

let starts_with s ~prefix =
  let n = String.length prefix in
  String.length s >= n && String.sub s 0 n = prefix

let ends_with s ~suffix =
  let n = String.length suffix in
  let m = String.length s in
  m >= n && String.sub s (m - n) n = suffix

let summary () =
  Printf.printf "%d checks, %d failures\n%!" !checks !failures;
  if !failures > 0 then exit 1
