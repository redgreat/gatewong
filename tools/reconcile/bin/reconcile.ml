let () =
  let args =
    if Array.length Sys.argv > 1 then
      Array.to_list (Array.sub Sys.argv 1 (Array.length Sys.argv - 1))
    else []
  in
  exit (Reconcile_lib.Cli.run args)
