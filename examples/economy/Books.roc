import pf.Any
import pf.Effect
import pf.Maybe

## Rows and rules of the economy: whole cents that only the operator creates or
## destroys, goods that are made, held and used up, and work that finishes later.
##
## Every rule takes the rows it needs and returns what they become with the effects that
## store them, so one decision can use several: pay, then issue, then tell. Money moves
## in one place, `pay`: what one wallet loses another gains. So the wallets always hold
## what was minted less what was burned, and `supply.get` can check it.
Books := [].{

	## The most a wallet holds, and the most one call moves.
	max_cents : I64
	max_cents = 1_000_000_000_000_000

	max_qty : I64
	max_qty = 1_000_000

	max_runs : I64
	max_runs = 1000

	## Jobs that run at once, in the whole world.
	max_running : I64
	max_running = 1024

	max_duration_secs : I64
	max_duration_secs = 2_592_000

	whole_bps : I64
	whole_bps = 10_000

	## Facts kept for the game's server (`outbox.read`).
	outbox_cap : I64
	outbox_cap = 10_000

	# --- rows ---

	## What was ever created and destroyed, and how many jobs run now.
	World : { minted_cents : I64, burned_cents : I64, running : I64 }

	## `kind`: treasury, venue, issuer, budget or player. A player's wallet has the
	## player's id, a good's issuer `issuer_{symbol}`. `entries` numbers the movements.
	Wallet : { id : Str, kind : Str, balance_cents : I64, entries : I64 }

	## One movement of money as one wallet sees it, under `{wallet}/{n}`. `tx_id` is the
	## same on both sides.
	Entry : { id : Str, wallet : Str, n : I64, ts_ms : I64, kind : Str, tx_id : Str, amount_cents : I64, balance_cents : I64, symbol : Maybe(Str), memo : Maybe(Str) }

	## A player as the game knows them (`external_id`). The id comes from it, so looking
	## one up needs no search, and a player is one player however often they are sent.
	Player : { id : Str, external_id : Str, created_at_ms : I64 }

	## Stored under its symbol. Every unit was issued by a purchase or a job, and is held
	## by a player until it is consumed: held = issued - consumed.
	Good : { id : Str, name : Str, unit : Str, issued : I64, consumed : I64 }

	## What a player holds of one good, under `{player}/{symbol}`; deleted at zero.
	Holding : { id : Str, player : Str, symbol : Str, qty : I64, cost_cents : I64 }

	## A good the world sells, under its symbol. Without `available` it never runs out.
	Item : { id : Str, price_cents : I64, available : Maybe(I64), issued : I64, note : Maybe(Str) }

	Line : { symbol : Str, qty : I64 }

	## Stored under its name in upper case, with the input symbols once more as `goods`
	## for `Query.refs`.
	Recipe : { id : Str, version : I64, inputs : List(Line), outputs : List(Line), cost_cents : I64, duration_secs : I64, refund_bps : I64, note : Maybe(Str) }

	## A recipe at work. Its inputs and cost are gone, its outputs decided: writing the
	## recipe again changes the next job, not this one. The row also names the `goods`
	## and `holdings` its delivery changes, for `Query.refs`.
	Job : {
		id : Str,
		recipe : Str,
		recipe_version : I64,
		runs : I64,
		trader_id : Str,
		account_id : Str,
		inputs : List(Line),
		outputs : List(Line),
		cost_cents : I64,
		tx_id : Maybe(Str),
		inputs_cost_cents : I64,
		started_at_ms : I64,
		due_at_ms : I64,
		finished_at_ms : Maybe(I64),
		status : Str,
		refund_bps : I64,
		refunded_cents : I64,
	}

	## A pot that rewards are paid from, under its wallet's id.
	Budget : { id : Str, name : Str, created_at_ms : I64, paid_cents : I64, paid_count : I64 }

	Rule : { id : Str, version : I64, budget : Str, amount_cents : I64, note : Maybe(Str), paid_cents : I64, paid_count : I64 }

	## A reward paid, under the game's own name for what earned it (`quest:42`).
	Reward : { id : Str, rule : Str, trader_id : Str, budget : Str, amount_cents : I64, tx_id : Str, balance_cents : I64, at_ms : I64 }

	## The last fact written, the last the game has read, and how many were dropped
	## before it had read them.
	Outbox : { latest : I64, cursor : I64, dropped : I64 }

	## A fact for the game, under its number in 16 digits.
	Fact : { id : Str, seq : I64, kind : Str, at_ms : I64, event : Any }

	# --- money ---

	Payment : { cents : I64, out_kind : Str, in_kind : Str, symbol : Maybe(Str), memo : Maybe(Str), tx : Str, now : I64 }

	Paid : { from : Wallet, to : Wallet, sent : Entry, received : Entry, effects : List(Effect) }

	## Move money between two different wallets, whole or not at all.
	pay : Wallet, Wallet, Payment -> Try(Paid, [InsufficientFunds(Str), BalanceCap(Str)])
	pay = |from, to, p|
		if from.balance_cents < p.cents {
			Err(InsufficientFunds("need ${p.cents.to_str()} cents, ${from.id} has ${from.balance_cents.to_str()}"))
		} else if p.cents > max_cents - to.balance_cents {
			Err(BalanceCap("${to.id} would hold more than ${max_cents.to_str()} cents"))
		} else {
			gone = write(from, p.out_kind, 0 - p.cents, p)
			came = write(to, p.in_kind, p.cents, p)
			Ok({ from: gone.wallet, to: came.wallet, sent: gone.entry, received: came.entry, effects: List.concat(gone.effects, came.effects) })
		}

	## Create money in a wallet (`cents` > 0) or destroy some of it (< 0): the only way
	## the supply changes.
	mint : World, Wallet, I64, Maybe(Str), Str, I64 -> Try({ world : World, wallet : Wallet, entry : Entry, effects : List(Effect) }, [InsufficientFunds(Str), BalanceCap(Str)])
	mint = |world, w, cents, memo, tx, now|
		if cents < 0 and w.balance_cents + cents < 0 {
			Err(InsufficientFunds("need ${(0 - cents).to_str()} cents, ${w.id} has ${w.balance_cents.to_str()}"))
		} else if cents > max_cents - (world.minted_cents - world.burned_cents) {
			# The whole supply fits a wallet, so no sum of wallets overflows.
			Err(BalanceCap("the world would hold more than ${max_cents.to_str()} cents"))
		} else {
			new = if cents < 0 { ..world, burned_cents: world.burned_cents - cents } else { ..world, minted_cents: world.minted_cents + cents }
			done = write(w, if cents < 0 "withdrawal" else "deposit", cents, { cents, out_kind: "", in_kind: "", symbol: Maybe.Nothing, memo, tx, now })
			Ok({ world: new, wallet: done.wallet, entry: done.entry, effects: List.prepend(done.effects, Effect.update("world", "world", new)) })
		}

	write : Wallet, Str, I64, Payment -> { wallet : Wallet, entry : Entry, effects : List(Effect) }
	write = |w, kind, cents, p| {
		wallet = { ..w, balance_cents: w.balance_cents + cents, entries: w.entries + 1 }
		id = "${w.id}/${wallet.entries.to_str()}"
		entry = { id, wallet: w.id, n: wallet.entries, ts_ms: p.now, kind, tx_id: p.tx, amount_cents: cents, balance_cents: wallet.balance_cents, symbol: p.symbol, memo: p.memo }
		{ wallet, entry, effects: [Effect.update("wallets", w.id, { balance_cents: wallet.balance_cents, entries: wallet.entries }), Effect.insert("entries", id, entry)] }
	}

	## An empty wallet.
	open : Str, Str -> Wallet
	open = |id, kind| { id, kind, balance_cents: 0, entries: 0 }

	is_amount : I64 -> Bool
	is_amount = |cents| cents >= 1 and cents <= max_cents

	## Units times a price; no wallet could pay more than `max_cents`.
	times : I64, I64 -> Try(I64, [TooMuch])
	times = |qty, cents| {
		total = qty.to_i128() * cents.to_i128()
		if total > max_cents.to_i128() Err(TooMuch) else Ok(total.to_i64_wrap())
	}

	## `n` * `part` / `whole`, rounded down, for amounts whose product may not fit.
	share : I64, I64, I64 -> I64
	share = |n, part, whole| (n.to_i128() * part.to_i128()).div_floor_by(whole.to_i128()).to_i64_wrap()

	# --- goods ---

	## The goods and holdings a decision has loaded, as they are after what it did so far.
	Stock : { goods : List(Good), holdings : List(Holding), effects : List(Effect) }

	stock : List(Good), List(Holding) -> Stock
	stock = |goods, holdings| { goods, holdings, effects: [] }

	## Units of `symbol` that `player` holds.
	held : Stock, Str, Str -> I64
	held = |s, player, symbol|
		match s.holdings.find_first(|h| h.id == holding_id(player, symbol)) {
			Ok(h) => h.qty
			Err(_) => 0
		}

	holding_id : Str, Str -> Str
	holding_id = |player, symbol| "${player}/${symbol}"

	## Issue units that did not exist to a player, who paid `cost` for them.
	issue : Stock, Str, Str, I64, I64 -> Stock
	issue = |s, player, symbol, qty, cost| {
		counted = count(s, symbol, qty, 0)
		id = holding_id(player, symbol)
		match s.holdings.find_first(|h| h.id == id) {
			Ok(before) => keep(counted, { ..before, qty: before.qty + qty, cost_cents: before.cost_cents + cost })
			Err(_) => {
				new = { id, player, symbol, qty, cost_cents: cost }
				{ ..counted, holdings: counted.holdings.append(new), effects: counted.effects.append(Effect.insert("holdings", id, new)) }
			}
		}
	}

	## Destroy units a player holds (`held` says they do), with their share of what they
	## cost, rounded down; the last unit takes the rest.
	take : Stock, Str, Str, I64 -> { stock : Stock, cost_cents : I64 }
	take = |s, player, symbol, qty| {
		counted = count(s, symbol, 0, qty)
		id = holding_id(player, symbol)
		match s.holdings.find_first(|h| h.id == id) {
			Err(_) => crash "took ${symbol} from ${player}, who holds none"
			Ok(h) =>
				if h.qty == qty {
					{ stock: { ..counted, holdings: counted.holdings.keep_if(|x| x.id != id), effects: counted.effects.append(Effect.delete("holdings", id)) }, cost_cents: h.cost_cents }
				} else {
					cost = share(h.cost_cents, qty, h.qty)
					{ stock: keep(counted, { ..h, qty: h.qty - qty, cost_cents: h.cost_cents - cost }), cost_cents: cost }
				}
		}
	}

	keep : Stock, Holding -> Stock
	keep = |s, new| {
		..s,
		holdings: s.holdings.map(|h| if h.id == new.id new else h),
		effects: s.effects.append(Effect.update("holdings", new.id, { qty: new.qty, cost_cents: new.cost_cents })),
	}

	count : Stock, Str, I64, I64 -> Stock
	count = |s, symbol, issued, consumed| {
		# Goods are never taken off the list, so it is there.
		before = s.goods.find_first(|g| g.id == symbol) ?? { id: symbol, name: "", unit: "", issued: 0, consumed: 0 }
		new = { ..before, issued: before.issued + issued, consumed: before.consumed + consumed }
		{ ..s, goods: s.goods.map(|g| if g.id == symbol new else g), effects: s.effects.append(Effect.update("goods", symbol, { issued: new.issued, consumed: new.consumed })) }
	}

	## A recipe's lines for so many runs: at most 1,000 times 1,000,000 units.
	scaled : List(Line), I64 -> List(Line)
	scaled = |lines, runs| lines.map(|l| { symbol: l.symbol, qty: l.qty * runs })

	## End a job: its outputs come into being, at the cost of what went in.
	deliver : Stock, Job -> Stock
	deliver = |s, job| {
		total = job.outputs.fold(0, |sum, l| sum + l.qty)
		each = if total == 0 0 else (job.cost_cents + job.inputs_cost_cents).div_floor_by(total)
		job.outputs.fold(s, |acc, l| issue(acc, job.trader_id, l.symbol, l.qty, each * l.qty))
	}

	# --- the outbox ---

	## Write a fact for the game, in the decision that makes it true, so neither exists
	## without the other. `event` is any record.
	tell = |box, kind, event, now| {
		latest = box.latest + 1
		oldest = latest - outbox_cap
		new : Outbox
		new = { cursor: box.cursor, latest, dropped: if oldest > box.cursor box.dropped + 1 else box.dropped }
		drop = if oldest > 0 [Effect.delete("facts", fact_id(oldest))] else []
		row = { id: fact_id(latest), seq: latest, kind, at_ms: now, event }
		{ box: new, effects: List.concat(drop, [Effect.update("outbox", "outbox", new), Effect.insert("facts", row.id, row)]) }
	}

	fact_id : I64 -> Str
	fact_id = |seq| {
		digits = seq.to_str()
		"${Str.repeat("0", 16 - digits.count_utf8_bytes())}${digits}"
	}

	## The number of the oldest fact there is.
	oldest_fact : Outbox -> I64
	oldest_fact = |box| if box.latest == 0 0 else if box.latest <= outbox_cap 1 else box.latest - outbox_cap + 1

	# --- text ---

	## `text` trimmed, when something is left and it is not longer than `max` bytes.
	clean : Str, U64 -> Maybe(Str)
	clean = |text, max| {
		t = text.trim()
		if t.is_empty() or t.count_utf8_bytes() > max Maybe.Nothing else Maybe.Given(t)
	}

	## A symbol or a recipe's name in upper case: letters, digits, `-` and `_`, at most
	## `max`; or "", which names nothing.
	code : Str, U64 -> Str
	code = |text, max| {
		t = text.trim().with_ascii_uppercased()
		bytes = t.to_utf8()
		if bytes.len() <= max and bytes.all(|b| (b >= 'A' and b <= 'Z') or (b >= '0' and b <= '9') or b == '-' or b == '_') t else ""
	}
}

expect Books.code(" iron-ore ", 12) == "IRON-ORE"
expect ["", "a b", "é", "toolongbyfar1"].all(|bad| Books.code(bad, 12) == "")
expect Books.times(3, 200) == Ok(600)
expect Books.times(Books.max_qty, Books.max_cents) == Err(TooMuch)
expect Books.fact_id(12) == "0000000000000012"

expect {
	p = { cents: 30, out_kind: "transfer_out", in_kind: "transfer_in", symbol: Maybe.Nothing, memo: Maybe.Nothing, tx: "tx_1", now: 5 }
	rich = { id: "a", kind: "player", balance_cents: 100, entries: 4 }
	moved = match Books.pay(rich, Books.open("b", "player"), p) {
		Ok(paid) => paid.from.balance_cents == 70 and paid.to.balance_cents == 30 and paid.sent.id == "a/5" and paid.received.id == "b/1" and paid.effects.len() == 4
		Err(_) => Bool.False
	}
	short = match Books.pay(rich, Books.open("b", "player"), { ..p, cents: 101 }) {
		Err(InsufficientFunds(why)) => why == "need 101 cents, a has 100"
		_ => Bool.False
	}
	moved and short
}

# Units keep what they cost: the last of them takes what rounding left.
expect {
	ore = { id: "ORE", name: "ore", unit: "unit", issued: 0, consumed: 0 }
	s = Books.issue(Books.issue(Books.stock([ore], []), "p", "ORE", 2, 5), "p", "ORE", 1, 5)
	one = Books.take(s, "p", "ORE", 2)
	rest = Books.take(one.stock, "p", "ORE", 1)
	Books.held(s, "p", "ORE") == 3 and one.cost_cents == 6 and rest.cost_cents == 4 and rest.stock.holdings == [] and rest.stock.goods.map(|g| g.issued - g.consumed) == [0]
}

# A full outbox drops its oldest fact, and counts it only when the game had not read it.
expect {
	full = { latest: 10_000, cursor: 0, dropped: 0 }
	unread = Books.tell(full, "listed", {}, 1)
	read = Books.tell({ ..full, cursor: 1 }, "listed", {}, 1)
	unread.box == { latest: 10_001, cursor: 0, dropped: 1 } and unread.effects.len() == 3 and read.box.dropped == 0 and Books.oldest_fact(read.box) == 2
}
