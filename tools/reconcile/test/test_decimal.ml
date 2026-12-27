module Decimal = Reconcile_lib.Decimal

let run () =
  (* Scaling: the value is an integer number of 1e-8 units. *)
  Check.eq_amount ~what:"0.01940000" 1_940_000
    (Check.ok ~what:"parse 0.01940000" (Decimal.of_string "0.01940000"));
  Check.eq_amount ~what:"1" 100_000_000
    (Check.ok ~what:"parse 1" (Decimal.of_string "1"));
  Check.eq_amount ~what:"0" 0 (Check.ok ~what:"parse 0" (Decimal.of_string "0"));
  Check.eq_amount ~what:"0.00000001" 1
    (Check.ok ~what:"parse 0.00000001" (Decimal.of_string "0.00000001"));
  Check.eq_amount ~what:"123.456" 12_345_600_000
    (Check.ok ~what:"parse 123.456" (Decimal.of_string "123.456"));
  Check.eq_amount ~what:"leading zeros" 50_000_000
    (Check.ok ~what:"parse 000.5" (Decimal.of_string "000.5"));
  Check.eq_amount ~what:"trailing zeros are significant" 1_940_000
    (Check.ok ~what:"parse 0.0194" (Decimal.of_string "0.0194"));

  (* Round trips. *)
  Check.eq_string ~what:"to_string 0.01940000" "0.01940000"
    (Decimal.to_string 1_940_000);
  Check.eq_string ~what:"to_string 1" "1.00000000" (Decimal.to_string 100_000_000);
  Check.eq_string ~what:"to_string 0" "0.00000000" (Decimal.to_string 0);
  Check.eq_string ~what:"to_string 123.456" "123.45600000"
    (Decimal.to_string 12_345_600_000);

  (* Addition stays in integer space. *)
  Check.eq_amount ~what:"0.1 + 0.2" 30_000_000
    (Decimal.add
       (Check.ok ~what:"parse 0.1" (Decimal.of_string "0.1"))
       (Check.ok ~what:"parse 0.2" (Decimal.of_string "0.2")));

  (* Rejected inputs. *)
  Check.error ~what:"empty" (Decimal.of_string "");
  Check.error ~what:"negative" (Decimal.of_string "-1.0");
  Check.error ~what:"negative zero" (Decimal.of_string "-0");
  Check.error ~what:"plus sign" (Decimal.of_string "+1");
  Check.error ~what:"nine fractional digits" (Decimal.of_string "1.123456789");
  Check.error ~what:"letters" (Decimal.of_string "abc");
  Check.error ~what:"trailing dot" (Decimal.of_string "1.");
  Check.error ~what:"leading dot" (Decimal.of_string ".5");
  Check.error ~what:"comma separator" (Decimal.of_string "1,5");
  Check.error ~what:"embedded space" (Decimal.of_string " 1");
  Check.error ~what:"two dots" (Decimal.of_string "1.2.3");
  Check.error ~what:"out of range" (Decimal.of_string "99999999999999999999");
  Check.error ~what:"exponent notation" (Decimal.of_string "1e-8");
  ()
