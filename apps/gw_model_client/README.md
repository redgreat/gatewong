# gw_model_client

OpenAI-compatible Chat Completions client for OTP 27+ and Gun 2.2.
The caller opens a dedicated Gun connection and closes it in an Erlang
`after` clause. Pass a binary Host header, endpoint path, bearer secret,
a map with binary JSON keys and an absolute monotonic millisecond deadline.

```erlang
Deadline = erlang:monotonic_time(millisecond) + 120000,
gw_model_client:chat(Conn, Host, <<"/v1/chat/completions">>, Secret, Payload, Deadline).
```

The result is `{ok, Map}`, `{error, Reason}` or `{stream, State}`.
Call `gw_model_client:next(State)` for each batch. It returns
`{ok, Events, NewState}` or `{error, Reason}`. Process events in order,
stop on the atom `done` and treat EOF before that marker as an interrupted stream.
