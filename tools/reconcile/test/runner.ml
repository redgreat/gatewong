let () =
  Test_decimal.run ();
  Test_matcher.run ();
  Test_e2e.run ();
  Check.summary ()
