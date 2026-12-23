# Deployment

A galdr app is one executable and one SQLite file on one machine.
[bifrost's deployment guide](https://github.com/aoprisan/bifrost/blob/main/docs/deployment.md)
applies to it: stopping, TLS, who can use what, the metrics and what they mean, backup
and restore, durability, capacity. This page has what differs. `just operate-check` runs the
health check, the metrics, a backup under writes, a kill and a restore on both transports.

## Build

```bash
roc build main.roc --output=app
```

On x64 Linux the result is one static file that also runs in an empty container image. Add
CA certificates if the app calls HTTPS services.

## Settings

All of them are environment variables. A wrong value stops the start with a message.

| Variable | Default | |
| --- | --- | --- |
| `GALDR_ADDRESS` | `127.0.0.1` | The IP address to listen on: `0.0.0.0` in a container. |
| `PORT` | `8080` | |
| `GALDR_DB` | `app.sqlite` | The database file, on a local disk. |
| `GALDR_TRANSPORT` | `httpz` | `std_io` is the other one. |
| `GALDR_APP_NAME`, `GALDR_PUBLIC_URL` | `galdr app`, none | Shown to agents; the URL appears in the agent card. |
| `GALDR_METRICS_TOKEN` | off | Serves `/metrics` to whoever sends it as a bearer token. |
| `GALDR_COST_BUDGET` | unlimited | Cost units per caller per hour. |
| `GALDR_CALLER` | `peer` | Who counts as one caller. Behind a proxy on this machine set `proxy`, or all clients share one budget. `credential` counts by `Authorization` header. |
| `GALDR_TRUSTED_PROXIES` | this machine | Addresses whose `X-Forwarded-For` ops see as the client address. It does not change `GALDR_CALLER`. |
| `GALDR_CONTEXT_HEADERS`, `GALDR_CORS_ORIGINS`, `GALDR_MAX_BODY` | | [rest-bindings.md](rest-bindings.md) |
| `GALDR_LIVE_*`, `GALDR_TRACE`, `GALDR_NOT_FOUND` | | [rest-bindings.md](rest-bindings.md), [feeds.md](feeds.md) |
| `GALDR_RETRY_DAYS` | `30` | How long a finished call is remembered. |
| `GALDR_DURABLE_WRITES` | `on` | `off` answers calls before their writes are on the disk: faster on a slow disk, but a power loss can undo the last ones. |
| Service secrets, `GALDR_SERVICE_<NAME>_URL` | | [services.md](services.md) |
| `GALDR_GEOIP` | none | A CSV file of address ranges, for `Service.geoip` ([services.md](services.md)). |

Never set `AGENT_CONTRACT_AUTO_APPROVE` in production: it skips human approvals.

`<app> call NAME [JSON | @FILE] [--key KEY]` runs one op on `GALDR_DB` and prints its answer,
also while the server runs. It reaches the ops kept for the operator (`Op.operator`): settings,
loading data, repairs. Without `--key` every call is a new one.

With systemd, keep secrets in a file only the service can read (`EnvironmentFile=`).
`TimeoutStopSec` must be longer than the slowest service's `timeout_ms`.

## Upgrade

1. Back up the database.
2. Try the new version's [migrations](migrations.md): `app migrate --dry-run`.
3. Re-run recorded calls against the new code: `app replay <record>...`
   ([dev-loop.md](dev-loop.md)).
4. Stop the old version and start the new one. They cannot share a database.
