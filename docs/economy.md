# A game's economy

`examples/economy` is a backend for a game: players with wallets and inventories, a catalogue,
recipes and jobs that finish later, budgets and rewards, and a log the game's server follows. It
is bifrost's `examples/economy` in Roc, and gives the answers of
[fehu-economy](https://github.com/aoprisan/fehu), a server written in Rust, on the same paths.
bifrost's [`docs/economy.md`](https://github.com/aoprisan/bifrost/blob/main/docs/economy.md) says
what always holds, who may do what, and what fehu has that these two do not.

```sh
roc build examples/economy/main.roc --output=economy
GALDR_DB=game.db ./economy call world.open '{}'      # the operator's and the game server's keys
GALDR_DB=game.db ./economy                           # http://127.0.0.1:8080
```

The optimized build takes about 100 seconds; `--opt=dev` takes 2.

## How it is written

- `Books.roc` has the rules: moving money, minting, units and their cost, the log. Every
  function takes rows and returns rows and effects, so its tests need no server.
- `main.roc` has the ops: what each loads, may refuse and answers.
- **`Books.pay` is the only way money moves.** It takes from one wallet what it gives another,
  or refuses. Its two wallets must be two rows: both are written whole.
- **Refusals cost nothing.** `decide` returns `Err`, and then there are no effects to take back.
- **`load` cannot look at rows**, so a row that another names is loaded with `Query.refs`: a
  recipe's row lists its goods, a job's row the holdings it will fill.
- **Ids come from the op, the caller and the key**, so two callers who chose the same key do
  not get one id.

## The checks

`just economy-check PORT` (in `just test`) runs `tests/economy.py`, the file bifrost and fehu
have too, on both transports: the rules, 64 callers after the same five units, 600 random calls
whose answers must have the digest of the Rust server's, and two kills under writes, after which
every answered purchase must be there once. `examples/economy/sim.json` plays the game in a
simulated world with cuts and kills and reconciles the books after it.

## Limits

- `Query.all` loads at most 10,000 rows. `catalog.list` and `world.reconcile` load every good.
- About 1,100 transfers per second with 32 connections; bifrost's `docs/economy.md` has the
  numbers beside those of the other two.
- Every call that writes to the log changes the same row, so calls run one after another and a
  plan is stale as soon as another call has written.
- A retry is recognised for `GALDR_RETRY_DAYS` (30). A reward's `source` is remembered forever.
