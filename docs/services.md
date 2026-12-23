# Outside services

An op reaches another system by returning an effect. The host makes the HTTP call; Roc
stays pure and `hosted {}` stays empty. `examples/checkout` is a complete app, and
`just services-check` runs it against fake providers.

## Declare and call

```roc
import pf.Service

mail = Service.bearer(Service.http("mail.send", Post, "https://mail.example/v1/messages", { id: "msg_planned" }), "MAIL_TOKEN")

ops = [Op.calls(Op.define({ name: "invoice.send", effects: [External], ... }), [mail])]
```

`decide` returns `Effect.external("mail.send", { to, subject, text })`. The host makes
the call and runs `decide` again with the answer:

```roc
Loaded : { ..., external ?: { mail_send : Try({ id : Str }, { status : U16, body : Str }) } }
```

- The key in `loaded.external` is the service's name with `.` as `_`.
  `Effect.external_as("receipt", "mail.send", ...)` uses a label instead, so an op can
  call one service several times.
- Each run of `decide` repeats the calls already made, in order, and may add more after
  them. That is how a receipt is sent only once a charge went through, and how one call
  uses an id from another. Make the later answers optional fields. At most 16 calls.
- `Effect.money_through("pay.charge", ...)` is `external` for services that move money:
  class `Money`, held for a human approval, shown as `money` in plans and traces.
- `Effect.money` goes to a service named `payments.transfer`. If the op does not list
  one, that is a fake which moves nothing, as `mail.send` is; the host warns at startup.

## What `decide` sees

| The service | `decide` gets |
| --- | --- |
| answers 2xx | `Ok(body)`: the JSON, a string if it is not JSON, `{}` if it is empty |
| answers 408, 425, 429 or 5xx, drops the connection, times out, or answers more than 1 MiB | nothing: the call fails with a retryable 500 and is rolled back |
| answers anything else, redirects included | `Err({ status, body })`, for the app to turn into a domain error |

`Service.answer_failures(s)` hands `decide` the second row too, as
`Err({ status, body })`; when nobody answered, `status` is 0 and `body` says why. The op
then turns an outage into its own error or default. Use it for lookups only: a service
that acts may have acted before it failed, and nobody retries with its key.

Redirects are not followed, so a secret never goes to another host.

A plan calls nothing and gets `planned`. So does `<app> sim`. `<app> replay` reuses the
recorded answers.

## Retries

Every call carries an `Idempotency-Key` header (`Service.key_header` renames it). It is
derived from the op, the caller's key and the call's position, so a retry sends the same
one. After a crash during a call, the rows it used wait up to 10 minutes for that retry: a
call that would change them, or call out on their account, gets a retryable 503
`records_in_doubt`. **A service that ignores the key can act twice**: when it acted but its answer was
lost, when a later call in the same op failed, or when the server died before the commit.
Use services that honour a key for anything that matters.

If `decide` returns an error after a call succeeded, nothing is stored, but the outside
world has changed. Check everything that can fail before naming a call.

## Settings

| `Service` function | |
| --- | --- |
| `http(name, method, url, planned)` | `{field}` in the path or query is filled from the request, percent-encoded. Other members are the JSON body, or the query string for Get and Delete. |
| `bearer(s, "VAR")`, `basic(s, "USER_VAR", "PASS_VAR")`, `secret_header(s, "X-Key", "VAR")` | Secrets, by environment variable. |
| `secret_query(s, "api-key", "VAR")` | A secret in the URL's query, for a service that takes its key only there. URLs end up in other people's logs, so prefer a header. |
| `header(s, name, value)` | A fixed header. |
| `form(s)` | A form-encoded body. Members must be strings, numbers or booleans. |
| `multipart(s)` | A `multipart/form-data` body. A member `{ file_name, content_type, base64 }` is a file with those bytes; the others are fields, as in a form. |
| `answer_failures(s)` | Failures are an `Err` for `decide` (above). |
| `key_header(s, name)` | The idempotency header. |
| `timeout_ms(s, ms)` | 10000 by default, 60000 at most. |
| `rename(s, "message_id", "MessageID")` | The JSON name of a member that Roc cannot spell as a field, in requests and answers, at any depth. |

The host reads secrets when it starts, and refuses to serve (or to run
`approvals approve` without a server) while one is missing. They do not reach Roc, traces, replay records
or logs. Requests and answers do appear in traces, so do not put a secret in a request.
A request over 64 KiB (an upload) is kept there as its size and hash only.

`GALDR_SERVICE_<NAME>_URL`, e.g. `GALDR_SERVICE_MAIL_SEND_URL`, replaces a service's URL,
for staging and tests.

Bad declarations stop the host at startup (rules service-http, service-one-meaning,
service-effects).

## Which country an address is in

`Service.geoip` is a service the host answers itself, from the CSV file of address ranges
in `GALDR_GEOIP` (`first address,last address,country`, as db-ip.com's "IP to Country
Lite" has them), read when the server starts. List it with `Op.calls`, and call
`Effect.external("geoip.country", { ip: loaded.request.client_ip })` (`Op.request_context`).
`loaded.external.geoip_country` is `Ok({ country })`: `"RO"`, or `""` for an address in no
range and on a server without the file. It is a service and not part of `loaded.request` so
that traces hold the answer and replays give the same one.

## Limits

- Other requests go on while a service answers. Until the op ends, a write to a row it
  loaded or wrote waits, and so does another op that would call a service with such a
  row: two payments of one order charge once. A `find`, `page` or `all` counts as the
  whole table, so load by id where you can. The op's `load` and `decide` run again with
  each answer.
- `<app> approvals approve` lets the running server make the calls and waits for the end.
  When a service is down, the command exits with 1 and the approval stays pending: approving
  it again sends the same key.
- No proxy support, client certificates, compressed answers, or nested form bodies.
- HTTPS trusts the system's certificates, so a container image needs them installed
  (`ca-certificates`).
