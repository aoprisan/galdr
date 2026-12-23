app [ops, sources, migrations] { pf: platform "../../platform/main.roc" }

## A game's economy with fehu-economy's API: players with wallets and inventories, a
## catalogue, recipes and jobs, budgets and rewards, and an outbox the game's server
## follows, in one program and one database file. The keys come from
## `economy call world.open`; see docs/economy.md.
##
## The rules are in Books.roc; here is what each op loads, may refuse and answers. The
## Roc counterpart of bifrost's examples/economy. `just economy-check` holds this server
## to the answers of the Rust one.

import pf.Op
import pf.Source
import pf.Migration
import pf.Query
import pf.Effect
import pf.Check
import pf.Id
import pf.Maybe
import Books

Decision(out, err) : Try({ output : out, effects : List(Effect) }, err)

## Who calls. Everybody else who has a credential is a player, by their id.
operator = "operator"

## The game's server: provisions players, pays rewards, moves goods for anyone.
game = "game"

## The refusals that are not 422, and what they are.
Refusal : [
	Forbidden,
	UnknownTrader,
	UnknownAccount,
	UnknownWallet,
	UnknownSymbol,
	UnknownRecipe,
	UnknownJob,
	UnknownBudget,
	UnknownRewardRule,
	NotInCatalog,
	BadRequest(Str),
	InvalidAmount,
	InvalidSymbol,
	SameAccount,
	SymbolTaken,
	JobFinished,
	TooMany,
]

refused : Refusal -> U16
refused = |why|
	match why {
		Forbidden => 403
		BadRequest(_) => 400
		InvalidAmount => 400
		InvalidSymbol => 400
		SameAccount => 400
		SymbolTaken => 409
		JobFinished => 409
		TooMany => 409
		_ => 404
	}

## `op` at a path, for whoever has a credential.
served : Op, [Get, Post, Put, Patch, Delete], Str, U16, List(Refusal) -> Op
served = |op, method, path, status, refusals| {
	routed = Op.http_status(Op.http(Op.auth(op, Required), method, path), status)
	keyed = match method {
		Get => routed
		_ => Op.http_key_optional(routed)
	}
	refusals.fold(keyed, |o, why| Op.http_error(o, why, refused(why)))
}

no_cursor : Try(Str, [None])
no_cursor = Err(None)

wallet_sums : Query
wallet_sums = Query.sums("wallets", "wallets", "kind", ["balance_cents", "entries"])

issuer_of : Str -> Str
issuer_of = |symbol| "issuer_${symbol}"

player_id : Str -> Str
player_id = |external_id| Id.derive("ply", external_id.trim())

sources : List(Source)
sources = []

migrations : List(Migration)
migrations = []

ops : List(Op)
ops = [
	Op.operator(Op.define(
		{
			name: "world.open",
			doc: "Open the world with money in its treasury, and get the operator's and the game server's keys. On a world that is open, only makes new keys and withdraws the old ones.",
			effects: [Write],
			idempotency: KeyRequired,
			checks: |_| [],
			load: |_| [Query.by_id("world", "world")],
			decide: open_world,
			errors: [InvalidAmount, InsufficientFunds(""), BalanceCap("")],
			next: [],
		},
	)),
	served(Op.define(
		{
			name: "good.create",
			doc: "List a good, so it can be sold, made and held. Operator only.",
			effects: [Write],
			idempotency: KeyRequired,
			checks: |_| [],
			load: |input| [Query.by_id_as("good", "goods", Books.code(input.symbol, 12)), Query.by_id("outbox", "outbox")],
			decide: create_good,
			errors: [Forbidden, InvalidSymbol, SymbolTaken],
			next: [],
		},
	), Post, "/api/v1/economy/admin/goods", 201, [Forbidden, InvalidSymbol, SymbolTaken]),
	Op.http(Op.define(
		{
			name: "catalog.list",
			doc: "What the world sells, at what price, and how much of it is left (null: it never runs out).",
			effects: [Read],
			idempotency: None,
			checks: |_| [],
			load: |_| [Query.all("items", "catalog")],
			decide: list_catalog,
			errors: [],
			next: [],
		},
	), Get, "/api/v1/economy/catalog"),
	served(Op.define(
		{
			name: "catalog.set",
			doc: "Sell a good at a price, or change the price or how many units are left to sell; without `available` it never runs out. Operator only.",
			effects: [Write],
			idempotency: KeyRequired,
			checks: |_| [],
			load: |input| [Query.by_id_as("good", "goods", Books.code(input.symbol, 12)), Query.by_id_as("item", "catalog", Books.code(input.symbol, 12))],
			decide: set_item,
			errors: [Forbidden, UnknownSymbol, BadRequest("")],
			next: [{ error: UnknownSymbol, op: "good.create", why: "list the good first" }],
		},
	), Post, "/api/v1/economy/admin/catalog", 200, [Forbidden, UnknownSymbol, BadRequest("")]),
	served(Op.define(
		{
			name: "catalog.remove",
			doc: "Stop selling a good. What was sold stays with whoever holds it. Operator only.",
			effects: [Write],
			idempotency: KeyRequired,
			checks: |_| [],
			load: |input| [Query.by_id_as("item", "catalog", Books.code(input.symbol, 12))],
			decide: remove_item,
			errors: [Forbidden, NotInCatalog],
			next: [],
		},
	), Delete, "/api/v1/economy/admin/catalog/{symbol}", 200, [Forbidden, NotInCatalog]),
	served(Op.define(
		{
			name: "player.provision",
			doc: "Give a player of the game an account, a wallet and an inventory, all under one id, and the key that acts for them. Safe at every login: for a player who has one already it answers the same ids, `created` false and no key. The wallet starts empty. The game's server or the operator.",
			effects: [Write],
			idempotency: KeyRequired,
			checks: |_| [],
			load: |input| [Query.by_id_as("player", "players", player_id(input.external_id))],
			decide: provision,
			errors: [Forbidden, BadRequest("")],
			next: [],
		},
	), Post, "/api/v1/economy/players", 200, [Forbidden, BadRequest("")]),
	Op.index(served(Op.define(
		{
			name: "player.list",
			doc: "The players the game has provisioned, 100 at a time; or, with `external_id`, that one, or an empty list. The game's server or the operator.",
			effects: [Read],
			idempotency: None,
			checks: |_| [],
			load: |input| [Query.page("players", "players", { filter: [Query.eq_given("external_id", input.?external_id)], order: Query.by_id_order, after: input.?cursor, limit: 100 })],
			decide: list_players,
			errors: [Forbidden],
			next: [],
		},
	), Get, "/api/v1/economy/players", 200, [Forbidden]), "players", ["external_id"]),
	Op.index(served(Op.define(
		{
			name: "player.inventory",
			doc: "The goods a player holds, and what those units cost. The player, the game's server or the operator.",
			effects: [Read],
			idempotency: None,
			checks: |_| [],
			load: |input| [Query.by_id_as("player", "players", input.trader_id), Query.find("holdings", "holdings", "player", input.trader_id)],
			decide: inventory,
			errors: [Forbidden, UnknownTrader],
			next: [],
		},
	), Get, "/api/v1/economy/players/{trader_id}/inventory", 200, [Forbidden, UnknownTrader]), "holdings", ["player"]),
	served(Op.define(
		{
			name: "wallet.get",
			doc: "What a wallet holds. A player sees their own; the game's server and the operator see any (`treasury`, `venue`, `issuer_ORE`, a budget's or a player's).",
			effects: [Read],
			idempotency: None,
			checks: |_| [],
			load: |input| [Query.by_id_as("wallet", "wallets", input.wallet_id)],
			decide: get_wallet,
			errors: [Forbidden, UnknownWallet],
			next: [],
		},
	), Get, "/api/v1/economy/wallets/{wallet_id}", 200, [Forbidden, UnknownWallet]),
	Op.index(served(Op.define(
		{
			name: "wallet.transactions",
			doc: "What moved in and out of a wallet, newest first. `tx_id` is the same on both sides of a payment. For whoever may see the wallet.",
			effects: [Read],
			idempotency: None,
			checks: |input| [Check.when_present(input.?limit, |limit| Check.range("/limit", limit, 1, 500))],
			load: |input| [Query.by_id_as("wallet", "wallets", input.wallet_id), Query.page("entries", "entries", { filter: [Query.eq("wallet", input.wallet_id)], order: Query.desc("n"), after: input.?cursor, limit: input.?limit ?? 100 })],
			decide: transactions,
			errors: [Forbidden, UnknownWallet],
			next: [],
		},
	), Get, "/api/v1/economy/wallets/{wallet_id}/transactions", 200, [Forbidden, UnknownWallet]), "entries", ["wallet", "n"]),
	served(Op.define(
		{
			name: "wallet.sweep",
			doc: "Bring what a good's issuer or the venue took in back to the treasury: all of it, or `amount_cents`. Operator only.",
			effects: [Write],
			idempotency: KeyRequired,
			checks: |_| [],
			load: |input| [Query.by_id_as("wallet", "wallets", input.wallet_id), Query.by_id_as("treasury", "wallets", "treasury")],
			decide: sweep,
			errors: [Forbidden, UnknownWallet, NotTakings, InvalidAmount, InsufficientFunds(""), BalanceCap("")],
			next: [],
		},
	), Post, "/api/v1/economy/admin/wallets/{wallet_id}/sweep", 200, [Forbidden, UnknownWallet, InvalidAmount]),
	served(Op.define(
		{
			name: "account.deposit",
			doc: "Create money in a player's wallet. With `account.withdraw`, the only way the supply changes. Operator only.",
			effects: [Write],
			idempotency: KeyRequired,
			checks: |_| [],
			load: |input| [Query.by_id("world", "world"), Query.by_id_as("player", "players", input.account_id), Query.by_id_as("wallet", "wallets", input.account_id), Query.by_id("outbox", "outbox")],
			decide: deposit,
			errors: [Forbidden, UnknownAccount, InvalidAmount, InsufficientFunds(""), BalanceCap("")],
			next: [],
		},
	), Post, "/api/v1/economy/admin/accounts/{account_id}/deposit", 200, [Forbidden, UnknownAccount, InvalidAmount]),
	served(Op.define(
		{
			name: "account.withdraw",
			doc: "Destroy money from a player's wallet. Operator only.",
			effects: [Write],
			idempotency: KeyRequired,
			checks: |_| [],
			load: |input| [Query.by_id("world", "world"), Query.by_id_as("player", "players", input.account_id), Query.by_id_as("wallet", "wallets", input.account_id), Query.by_id("outbox", "outbox")],
			decide: withdraw,
			errors: [Forbidden, UnknownAccount, InvalidAmount, InsufficientFunds(""), BalanceCap("")],
			next: [],
		},
	), Post, "/api/v1/economy/admin/accounts/{account_id}/withdraw", 200, [Forbidden, UnknownAccount, InvalidAmount]),
	served(Op.define(
		{
			name: "transfer.create",
			doc: "Pay another player. The sender or the operator.",
			effects: [Write],
			idempotency: KeyRequired,
			checks: |_| [],
			load: |input| [Query.by_id_as("player", "players", input.from_account_id), Query.by_id_as("other", "players", input.to_account_id), Query.by_id_as("from", "wallets", input.from_account_id), Query.by_id_as("to", "wallets", input.to_account_id), Query.by_id("outbox", "outbox")],
			decide: transfer,
			errors: [Forbidden, UnknownTrader, UnknownAccount, InvalidAmount, SameAccount, InsufficientFunds(""), BalanceCap("")],
			next: [{ error: InsufficientFunds(""), op: "wallet.get", why: "see what there is to spend" }],
		},
	), Post, "/api/v1/economy/transfers", 201, [Forbidden, UnknownTrader, UnknownAccount, InvalidAmount, SameAccount]),
	served(Op.define(
		{
			name: "purchase.create",
			doc: "Buy units of a good at the catalogue's price: the money goes to the good's issuer, and units that did not exist go to the player. The player, the game's server or the operator.",
			effects: [Write],
			idempotency: KeyRequired,
			checks: |_| [],
			load: |input| [Query.by_id_as("player", "players", input.trader_id), Query.by_id_as("good", "goods", Books.code(input.symbol, 12)), Query.by_id_as("item", "catalog", Books.code(input.symbol, 12)), Query.by_id_as("wallet", "wallets", input.trader_id), Query.by_id_as("issuer", "wallets", issuer_of(Books.code(input.symbol, 12))), Query.by_id_as("holding", "holdings", Books.holding_id(input.trader_id, Books.code(input.symbol, 12))), Query.by_id("outbox", "outbox")],
			decide: purchase,
			errors: [Forbidden, UnknownTrader, UnknownSymbol, BadRequest(""), NotInCatalog, CatalogExhausted(""), InsufficientFunds(""), BalanceCap("")],
			next: [{ error: NotInCatalog, op: "catalog.list", why: "see what is for sale" }],
		},
	), Post, "/api/v1/economy/purchases", 201, [Forbidden, UnknownTrader, UnknownSymbol, BadRequest(""), NotInCatalog]),
	served(Op.define(
		{
			name: "goods.consume",
			doc: "Use up units a player holds. They cease to exist, and no money moves. The player, the game's server or the operator.",
			effects: [Write],
			idempotency: KeyRequired,
			checks: |_| [],
			load: |input| [Query.by_id_as("player", "players", input.trader_id), Query.by_id_as("good", "goods", Books.code(input.symbol, 12)), Query.by_id_as("holding", "holdings", Books.holding_id(input.trader_id, Books.code(input.symbol, 12))), Query.by_id("outbox", "outbox")],
			decide: consume,
			errors: [Forbidden, UnknownTrader, UnknownSymbol, BadRequest(""), InsufficientInventory("")],
			next: [{ error: InsufficientInventory(""), op: "player.inventory", why: "see what they hold" }],
		},
	), Post, "/api/v1/economy/consume", 200, [Forbidden, UnknownTrader, UnknownSymbol, BadRequest("")]),
	Op.http(Op.define(
		{
			name: "recipe.list",
			doc: "What can be made, of what, at what cost and how long it takes.",
			effects: [Read],
			idempotency: None,
			checks: |_| [],
			load: |_| [Query.all("recipes", "recipes")],
			decide: list_recipes,
			errors: [],
			next: [],
		},
	), Get, "/api/v1/economy/recipes"),
	served(Op.define(
		{
			name: "recipe.set",
			doc: "Write down how one thing is made of others: what goes in, what comes out, the cost, how long it takes, and what of the cost a cancelled job gets back (in hundredths of a percent). Writing it again changes only jobs started after. Operator only.",
			effects: [Write],
			idempotency: KeyRequired,
			checks: |_| [],
			load: |_| [Query.all("goods", "goods"), Query.all("recipes", "recipes")],
			decide: set_recipe,
			errors: [Forbidden, BadRequest(""), UnknownSymbol, TooMany],
			next: [{ error: UnknownSymbol, op: "good.create", why: "list the good first" }],
		},
	), Post, "/api/v1/economy/admin/recipes", 200, [Forbidden, BadRequest(""), UnknownSymbol, TooMany]),
	served(Op.define(
		{
			name: "recipe.remove",
			doc: "Forget a recipe. Jobs that run it still finish. Operator only.",
			effects: [Write],
			idempotency: KeyRequired,
			checks: |_| [],
			load: |input| [Query.by_id_as("recipe", "recipes", Books.code(input.id, 24))],
			decide: remove_recipe,
			errors: [Forbidden, UnknownRecipe],
			next: [],
		},
	), Delete, "/api/v1/economy/admin/recipes/{id}", 200, [Forbidden, UnknownRecipe]),
	served(Op.define(
		{
			name: "job.start",
			doc: "Make something by a recipe, `runs` times in one job. The inputs and the cost are taken now, the outputs arrive when it is due. It starts whole or not at all. The player or the operator.",
			effects: [Write],
			idempotency: KeyRequired,
			checks: |_| [],
			load: |input| [Query.by_id_as("player", "players", input.trader_id), Query.by_id_as("recipe", "recipes", Books.code(input.recipe, 24)), Query.by_id("world", "world"), Query.by_id_as("wallet", "wallets", input.trader_id), Query.by_id_as("venue", "wallets", "venue"), Query.refs("goods", "goods", "recipe", "goods"), Query.find("holdings", "holdings", "player", input.trader_id)],
			decide: start_job,
			errors: [Forbidden, UnknownTrader, UnknownRecipe, BadRequest(""), TooMany, InsufficientInventory(""), InsufficientFunds(""), BalanceCap("")],
			next: [{ error: UnknownRecipe, op: "recipe.list", why: "see what can be made" }, { error: InsufficientInventory(""), op: "player.inventory", why: "see what they hold" }],
		},
	), Post, "/api/v1/economy/jobs", 201, [Forbidden, UnknownTrader, UnknownRecipe, BadRequest(""), TooMany]),
	Op.index(served(Op.define(
		{
			name: "job.list",
			doc: "The caller's jobs, oldest first, finished ones included.",
			effects: [Read],
			idempotency: None,
			checks: |_| [],
			load: |input| [Query.page("jobs", "jobs", { filter: [Query.eq_caller("trader_id")], order: Query.asc("started_at_ms"), after: input.?cursor, limit: 200 })],
			decide: list_jobs,
			errors: [],
			next: [],
		},
	), Get, "/api/v1/economy/jobs", 200, []), "jobs", ["trader_id", "started_at_ms"]),
	served(Op.define(
		{
			name: "job.get",
			doc: "One job: what it took, what it makes, and when it is due. The player or the operator.",
			effects: [Read],
			idempotency: None,
			checks: |_| [],
			load: |input| [Query.by_id_as("job", "jobs", input.id), Query.refs("player", "players", "job", "trader_id")],
			decide: get_job,
			errors: [Forbidden, UnknownTrader, UnknownJob],
			next: [],
		},
	), Get, "/api/v1/economy/jobs/{id}", 200, [Forbidden, UnknownTrader, UnknownJob]),
	served(Op.define(
		{
			name: "job.cancel",
			doc: "Stop a job before it is due. The inputs are gone; of the cost comes back what its recipe said when it started, as far as the venue still holds it. The player or the operator.",
			effects: [Write],
			idempotency: KeyRequired,
			checks: |_| [],
			load: |input| [Query.by_id_as("job", "jobs", input.id), Query.refs("player", "players", "job", "trader_id"), Query.by_id("world", "world"), Query.refs("wallets", "wallets", "job", "wallets")],
			decide: cancel_job,
			errors: [Forbidden, UnknownTrader, UnknownJob, JobFinished, InsufficientFunds(""), BalanceCap("")],
			next: [],
		},
	), Post, "/api/v1/economy/jobs/{id}/cancel", 200, [Forbidden, UnknownTrader, UnknownJob, JobFinished]),
	Op.index(Op.every(Op.define(
		{
			name: "job.settle",
			doc: "Deliver the jobs that are due. The server calls it every second; nobody else can.",
			effects: [Write],
			idempotency: KeyRequired,
			checks: |_| [],
			load: |_| [
				# The rest waits a second, so that other calls get their turn.
				Query.page("due", "jobs", { filter: [Query.eq("status", "running"), Query.lte_now("due_at_ms")], order: Query.asc("due_at_ms"), after: no_cursor, limit: 200 }),
				Query.refs("goods", "goods", "due", "goods"),
				Query.refs("holdings", "holdings", "due", "holdings"),
				Query.by_id("world", "world"),
				Query.by_id("outbox", "outbox"),
			],
			decide: settle_jobs,
			errors: [],
			next: [],
		},
	), 1000), "jobs", ["status", "due_at_ms"]),
	served(Op.define(
		{
			name: "budget.list",
			doc: "The budgets with what is left in them, and the rules that say what each reward is worth. The game's server or the operator.",
			effects: [Read],
			idempotency: None,
			checks: |_| [],
			load: |_| [Query.all("budgets", "budgets"), Query.refs("wallets", "wallets", "budgets", "id"), Query.all("rules", "reward_rules")],
			decide: list_budgets,
			errors: [Forbidden],
			next: [],
		},
	), Get, "/api/v1/economy/budgets", 200, [Forbidden]),
	served(Op.define(
		{
			name: "budget.create",
			doc: "Set money of the treasury aside for rewards. When it is spent, no more rewards are paid from it. Operator only.",
			effects: [Write],
			idempotency: KeyRequired,
			checks: |_| [],
			load: |_| [Query.by_id_as("treasury", "wallets", "treasury")],
			decide: create_budget,
			errors: [Forbidden, BadRequest(""), InvalidAmount, InsufficientFunds(""), BalanceCap("")],
			next: [],
		},
	), Post, "/api/v1/economy/admin/budgets", 201, [Forbidden, BadRequest(""), InvalidAmount]),
	served(Op.define(
		{
			name: "budget.fund",
			doc: "Put more of the treasury's money into a budget. Operator only.",
			effects: [Write],
			idempotency: KeyRequired,
			checks: |_| [],
			load: |input| [Query.by_id_as("budget", "budgets", input.wallet_id), Query.by_id_as("wallet", "wallets", input.wallet_id), Query.by_id_as("treasury", "wallets", "treasury")],
			decide: fund_budget,
			errors: [Forbidden, UnknownBudget, InvalidAmount, InsufficientFunds(""), BalanceCap("")],
			next: [],
		},
	), Post, "/api/v1/economy/admin/budgets/{wallet_id}/fund", 200, [Forbidden, UnknownBudget, InvalidAmount]),
	served(Op.define(
		{
			name: "reward_rule.set",
			doc: "Say what a named reward is worth and which budget pays it. Operator only.",
			effects: [Write],
			idempotency: KeyRequired,
			checks: |_| [],
			load: |input| [Query.by_id_as("rule", "reward_rules", input.id.trim()), Query.by_id_as("budget", "budgets", input.budget)],
			decide: set_rule,
			errors: [Forbidden, BadRequest(""), UnknownBudget],
			next: [],
		},
	), Post, "/api/v1/economy/admin/rewards", 200, [Forbidden, BadRequest(""), UnknownBudget]),
	served(Op.define(
		{
			name: "reward_rule.remove",
			doc: "Stop paying a reward. What was paid stays paid. Operator only.",
			effects: [Write],
			idempotency: KeyRequired,
			checks: |_| [],
			load: |input| [Query.by_id_as("rule", "reward_rules", input.id)],
			decide: remove_rule,
			errors: [Forbidden, UnknownRewardRule],
			next: [],
		},
	), Delete, "/api/v1/economy/admin/rewards/{id}", 200, [Forbidden, UnknownRewardRule]),
	served(Op.define(
		{
			name: "reward.pay",
			doc: "Pay a player for something that happened in the game, once per `source`, the game's own name for it (`quest:42`): asked again, whatever the Idempotency-Key, it answers the first receipt with `duplicate` true and pays nothing. The game's server or the operator.",
			effects: [Write],
			idempotency: KeyRequired,
			checks: |_| [],
			load: |input| [Query.by_id_as("paid", "rewards", input.source.trim()), Query.by_id_as("rule", "reward_rules", input.rule), Query.by_id_as("player", "players", input.trader_id), Query.refs("wallet", "wallets", "player", "id"), Query.refs("budget", "budgets", "rule", "budget"), Query.refs("pot", "wallets", "rule", "budget"), Query.by_id("outbox", "outbox")],
			decide: pay_reward,
			errors: [Forbidden, BadRequest(""), UnknownRewardRule, UnknownTrader, BudgetExhausted, BalanceCap("")],
			next: [],
		},
	), Post, "/api/v1/economy/rewards", 200, [Forbidden, BadRequest(""), UnknownRewardRule, UnknownTrader]),
	Op.http(Op.define(
		{
			name: "supply.get",
			doc: "How much money exists and who holds it. `balanced` says that the wallets hold exactly what was minted less what was burned.",
			effects: [Read],
			idempotency: None,
			checks: |_| [],
			load: |_| [Query.by_id("world", "world"), wallet_sums],
			decide: get_supply,
			errors: [],
			next: [],
		},
	), Get, "/api/v1/economy/supply"),
	Op.trace(served(Op.define(
		{
			name: "world.reconcile",
			doc: "Check the books from the records: the money adds up, nobody owes, the entries come to what the wallets hold, and every unit of a good that was issued and not consumed is held by someone. Reads everything. Operator only.",
			effects: [Read],
			idempotency: None,
			checks: |_| [],
			load: |_| [
				Query.by_id("world", "world"),
				wallet_sums,
				Query.sums("entries", "entries", "", ["amount_cents"]),
				Query.page("debts", "wallets", { filter: [Query.lt("balance_cents", 0.I64)], order: Query.by_id_order, after: no_cursor, limit: 10 }),
				Query.sums("held", "holdings", "symbol", ["qty"]),
				Query.page("odd", "holdings", { filter: [Query.lt("qty", 1.I64)], order: Query.by_id_order, after: no_cursor, limit: 10 }),
				Query.all("goods", "goods"),
				Query.sums("jobs", "jobs", "status", []),
				Query.sums("budgets", "budgets", "", []),
			],
			decide: reconcile,
			errors: [Forbidden],
			next: [],
		},
	), Get, "/api/v1/economy/reconcile", 200, [Forbidden]), Errors),
	Op.index(served(Op.define(
		{
			name: "outbox.read",
			doc: "What happened, numbered from 1, for the game's server to follow: money made, moved and paid, goods bought and used up, jobs that finished. Reads on from `after`, or from what was acknowledged. `gap` says that facts after `after` were dropped before this read. The game's server or the operator.",
			effects: [Read],
			idempotency: None,
			checks: |input| [Check.when_present(input.?limit, |limit| Check.range("/limit", limit, 1, 1000))],
			load: |input| [
				Query.by_id("outbox", "outbox"),
				Query.page("facts", "facts", { filter: [match input.?after {
					Ok(after) => Query.gt("seq", after)
					Err(_) => Query.gt_loaded("seq", "outbox", "cursor")
				}], order: Query.asc("seq"), after: no_cursor, limit: input.?limit ?? 100 }),
			],
			decide: read_outbox,
			errors: [Forbidden],
			next: [],
		},
	), Get, "/api/v1/economy/outbox", 200, [Forbidden]), "facts", ["seq"]),
	served(Op.define(
		{
			name: "outbox.ack",
			doc: "Say that facts up to `through` are dealt with: `outbox.read` without `after` goes on behind them. Never goes back. The game's server or the operator.",
			effects: [Write],
			idempotency: KeyRequired,
			checks: |_| [],
			load: |_| [Query.by_id("outbox", "outbox")],
			decide: ack_outbox,
			errors: [Forbidden],
			next: [],
		},
	), Post, "/api/v1/economy/outbox/ack", 200, [Forbidden]),
]

# --- who may ---

may : Str, List(Str) -> Try({}, [Forbidden])
may = |caller, who| if who.contains(caller) Ok({}) else Err(Forbidden)

## A row this op always finds: without it the database is not one of ours.
there : Try(row, _none), Str -> row
there = |found, what|
	match found {
		Ok(row) => row
		Err(_) => crash "the ${what} is missing"
	}

the_first : List(row), Str -> row
the_first = |rows, what|
	match rows.first() {
		Ok(row) => row
		Err(_) => crash "the ${what} is missing"
	}

amount : I64 -> Try(I64, [InvalidAmount])
amount = |cents| if Books.is_amount(cents) Ok(cents) else Err(InvalidAmount)

## A name for a payment and an id for what it made, from the caller and their key: a
## retry finds the same ones, and two callers who chose the same key do not meet.
made_by : Str, Str, { caller : Str, idempotency_key : Str } -> Str
made_by = |prefix, op, call| Id.derive(prefix, "${op}:${call.caller}:${call.idempotency_key}")

nothing : Maybe(Str)
nothing = Maybe.Nothing

memo_of : Try(Str, _none) -> Maybe(Str)
memo_of = |given|
	match given {
		Ok(text) => Books.clean(text, 140)
		Err(_) => Maybe.Nothing
	}

next_of : Str -> Maybe(Str)
next_of = |cursor| if cursor.is_empty() Maybe.Nothing else Maybe.Given(cursor)

WalletOut : { wallet : Str, kind : Str, status : Str, balance_cents : I64, reserved_cents : I64, available_cents : I64, account_id : Maybe(Str) }

wallet_out : Books.Wallet -> WalletOut
wallet_out = |w| {
	wallet: w.id,
	kind: w.kind,
	status: "active",
	balance_cents: w.balance_cents,
	reserved_cents: 0,
	available_cents: w.balance_cents,
	account_id: if w.kind == "player" Maybe.Given(w.id) else Maybe.Nothing,
}

# --- the world ---

Keys : { operator_key : Str, game_key : Str }

open_world : { treasury_cents ?: I64 }, { world : Try(Books.World, [NotFound]), idempotency_key : Str, now_ms : I64, external ?: Keys } -> Decision({ operator_key : Str, game_key : Str, minted_cents : I64 }, [InvalidAmount, InsufficientFunds(Str), BalanceCap(Str)])
open_world = |input, loaded| {
	keys = loaded.?external ?? { operator_key: "", game_key: "" }
	issue = [Effect.issue_credential_as("operator_key", operator), Effect.issue_credential_as("game_key", game)]
	match loaded.world {
		Ok(world) => Ok({ output: { operator_key: keys.operator_key, game_key: keys.game_key, minted_cents: world.minted_cents }, effects: List.concat(issue, [Effect.revoke_credentials(operator), Effect.revoke_credentials(game)]) })
		Err(_) => {
			cents = amount(input.?treasury_cents ?? 100_000_000_000)?
			empty : Books.World
			empty = { minted_cents: 0, burned_cents: 0, running: 0 }
			outbox : Books.Outbox
			outbox = { latest: 0, cursor: 0, dropped: 0 }
			treasury = Books.open("treasury", "treasury")
			minted = Books.mint(empty, treasury, cents, Maybe.Given("genesis"), Id.derive("tx", "genesis:${loaded.idempotency_key}"), loaded.now_ms)?
			rows = [
				Effect.insert("world", "world", empty),
				Effect.insert("outbox", "outbox", outbox),
				Effect.insert("wallets", "treasury", treasury),
				Effect.insert("wallets", "venue", Books.open("venue", "venue")),
			]
			Ok({ output: { operator_key: keys.operator_key, game_key: keys.game_key, minted_cents: cents }, effects: List.join([issue, rows, minted.effects]) })
		}
	}
}

WalletSum : { kind : Str, rows : I64, balance_cents : I64, entries : I64 }

Supply : {
	minted_cents : I64,
	burned_cents : I64,
	outstanding_cents : I64,
	circulating_cents : I64,
	balanced : Bool,
	treasury_cents : I64,
	venue_cents : I64,
	issuer_cents : I64,
	player_cents : I64,
	budget_cents : I64,
	wallets : I64,
}

supply_of : Try(Books.World, [NotFound]), List(WalletSum) -> Supply
supply_of = |found, sums| {
	world = found ?? { minted_cents: 0, burned_cents: 0, running: 0 }
	outstanding = world.minted_cents - world.burned_cents
	circulating = sums.fold(0, |sum, s| sum + s.balance_cents)
	of = |kind| sums.keep_if(|s| s.kind == kind).fold(0, |sum, s| sum + s.balance_cents)
	{
		minted_cents: world.minted_cents,
		burned_cents: world.burned_cents,
		outstanding_cents: outstanding,
		circulating_cents: circulating,
		balanced: circulating == outstanding,
		treasury_cents: of("treasury"),
		venue_cents: of("venue"),
		issuer_cents: of("issuer"),
		player_cents: of("player"),
		budget_cents: of("budget"),
		wallets: sums.fold(0, |sum, s| sum + s.rows),
	}
}

get_supply : {}, { world : Try(Books.World, [NotFound]), wallets : List(WalletSum) } -> Decision(Supply, Op.NoErrors)
get_supply = |_, loaded| Ok({ output: supply_of(loaded.world, loaded.wallets), effects: [] })

ReconcileLoaded : {
	caller : Str,
	world : Try(Books.World, [NotFound]),
	wallets : List(WalletSum),
	entries : List({ rows : I64, amount_cents : I64 }),
	debts : { rows : List(Books.Wallet) },
	held : List({ symbol : Str, qty : I64 }),
	odd : { rows : List({ id : Str }) },
	goods : List(Books.Good),
	jobs : List({ status : Str, rows : I64 }),
	budgets : List({ rows : I64 }),
}

Reconciled : {
	valid : Bool,
	wallets_checked : I64,
	players_checked : I64,
	goods_checked : U64,
	jobs_running : I64,
	budgets_checked : I64,
	minted_cents : I64,
	burned_cents : I64,
	outstanding_cents : I64,
	circulating_cents : I64,
	issues : List(Str),
}

reconcile : {}, ReconcileLoaded -> Decision(Reconciled, [Forbidden])
reconcile = |_, loaded| {
	may(loaded.caller, [operator])?
	s = supply_of(loaded.world, loaded.wallets)
	entries = loaded.wallets.fold(0, |sum, w| sum + w.entries)
	written = loaded.entries.fold({ rows: 0, amount_cents: 0 }, |sum, e| { rows: sum.rows + e.rows, amount_cents: sum.amount_cents + e.amount_cents })
	running = loaded.jobs.keep_if(|j| j.status == "running").fold(0, |sum, j| sum + j.rows)
	counted = match loaded.world {
		Ok(w) => w.running
		Err(_) => 0
	}
	goods = loaded.goods.join_map(
		|g| {
			held = loaded.held.keep_if(|h| h.symbol == g.id).fold(0, |sum, h| sum + h.qty)
			if held == g.issued - g.consumed [] else ["${g.id}: ${held.to_str()} held, ${(g.issued - g.consumed).to_str()} outstanding"]
		},
	)
	issues = List.join(
		[
			if s.balanced [] else ["wallets hold ${s.circulating_cents.to_str()} cents, ${s.outstanding_cents.to_str()} are outstanding"],
			if written.rows == entries and written.amount_cents == s.circulating_cents [] else ["${written.rows.to_str()} entries come to ${written.amount_cents.to_str()} cents, wallets count ${entries.to_str()} and hold ${s.circulating_cents.to_str()}"],
			loaded.debts.rows.map(|w| "${w.id} owes ${(0 - w.balance_cents).to_str()} cents"),
			loaded.odd.rows.map(|h| "${h.id} is not a holding"),
			goods,
			if running == counted [] else ["${running.to_str()} jobs run, ${counted.to_str()} are counted"],
		],
	)
	output = {
		valid: issues.is_empty(),
		wallets_checked: s.wallets,
		players_checked: loaded.wallets.keep_if(|w| w.kind == "player").fold(0, |sum, w| sum + w.rows),
		goods_checked: loaded.goods.len(),
		jobs_running: running,
		budgets_checked: loaded.budgets.fold(0, |sum, b| sum + b.rows),
		minted_cents: s.minted_cents,
		burned_cents: s.burned_cents,
		outstanding_cents: s.outstanding_cents,
		circulating_cents: s.circulating_cents,
		issues,
	}
	Ok({ output, effects: [] })
}

# --- goods and the catalogue ---

GoodOut : { symbol : Str, name : Str, unit : Str }

create_good : { symbol : Str, name ?: Str, unit ?: Str }, { caller : Str, good : Try(Books.Good, [NotFound]), outbox : Try(Books.Outbox, [NotFound]), now_ms : I64 } -> Decision(GoodOut, [Forbidden, InvalidSymbol, SymbolTaken])
create_good = |input, loaded| {
	may(loaded.caller, [operator])?
	symbol = Books.code(input.symbol, 12)
	if symbol.is_empty() {
		Err(InvalidSymbol)
	} else if loaded.good.is_ok() {
		Err(SymbolTaken)
	} else {
		name = Maybe.with_default(Books.clean(input.?name ?? "", 64), symbol)
		unit = Maybe.with_default(Books.clean(input.?unit ?? "", 16), "unit")
		row : Books.Good
		row = { id: symbol, name, unit, issued: 0, consumed: 0 }
		output = { symbol, name, unit }
		told = Books.tell(there(loaded.outbox, "outbox"), "listed", output, loaded.now_ms)
		rows = [Effect.insert("goods", symbol, row), Effect.insert("wallets", issuer_of(symbol), Books.open(issuer_of(symbol), "issuer"))]
		Ok({ output, effects: List.concat(rows, told.effects) })
	}
}

ItemOut : { symbol : Str, price_cents : I64, available : Maybe(I64), issued : I64, note : Maybe(Str) }

item_out : Books.Item -> ItemOut
item_out = |i| { symbol: i.id, price_cents: i.price_cents, available: i.available, issued: i.issued, note: i.note }

list_catalog : {}, { items : List(Books.Item) } -> Decision({ items : List(ItemOut) }, Op.NoErrors)
list_catalog = |_, loaded| Ok({ output: { items: loaded.items.map(item_out) }, effects: [] })

set_item : { symbol : Str, price_cents : I64, available ?: Maybe(I64), note ?: Str }, { caller : Str, good : Try(Books.Good, [NotFound]), item : Try(Books.Item, [NotFound]) } -> Decision(ItemOut, [Forbidden, UnknownSymbol, BadRequest(Str)])
set_item = |input, loaded| {
	may(loaded.caller, [operator])?
	available = input.?available ?? Maybe.Nothing
	if !Books.is_amount(input.price_cents) {
		Err(BadRequest("a price is one cent or more"))
	} else if Maybe.with_default(available, 0) < 0 {
		Err(BadRequest("available is zero or more"))
	} else {
		good = loaded.good.map_err(|_| UnknownSymbol)?
		row : Books.Item
		row = {
			id: good.id,
			price_cents: input.price_cents,
			available,
			issued: match loaded.item {
				Ok(before) => before.issued
				Err(_) => 0
			},
			note: memo_of(input.?note),
		}
		Ok({ output: item_out(row), effects: [if loaded.item.is_ok() Effect.update("catalog", row.id, row) else Effect.insert("catalog", row.id, row)] })
	}
}

remove_item : { symbol : Str }, { caller : Str, item : Try(Books.Item, [NotFound]) } -> Decision(ItemOut, [Forbidden, NotInCatalog])
remove_item = |_, loaded| {
	may(loaded.caller, [operator])?
	item = loaded.item.map_err(|_| NotInCatalog)?
	Ok({ output: item_out(item), effects: [Effect.delete("catalog", item.id)] })
}

# --- players ---

PlayerOut : { external_id : Str, user_id : Str, account_id : Str, trader_id : Str, wallet_id : Str, created_at_ms : I64, created : Bool, api_key : Maybe(Str) }

player_out : Books.Player -> PlayerOut
player_out = |p| { external_id: p.external_id, user_id: p.id, account_id: p.id, trader_id: p.id, wallet_id: p.id, created_at_ms: p.created_at_ms, created: Bool.False, api_key: Maybe.Nothing }

provision : { external_id : Str, name ?: Str }, { caller : Str, player : Try(Books.Player, [NotFound]), now_ms : I64, external ?: { credential_issue : Str } } -> Decision(PlayerOut, [Forbidden, BadRequest(Str)])
provision = |input, loaded| {
	may(loaded.caller, [operator, game])?
	external_id = Maybe.with_default(Books.clean(input.external_id, 128), "")
	match loaded.player {
		_ if external_id.is_empty() => Err(BadRequest("an external_id is 1 to 128 characters"))
		Ok(known) if known.external_id == external_id => Ok({ output: player_out(known), effects: [] })
		# Two names with one hash: never seen, but nobody gets somebody else's wallet.
		Ok(_) => Err(BadRequest("choose another external_id"))
		Err(_) => {
			id = player_id(external_id)
			row = { id, external_id, name: Books.clean(input.?name ?? "", 64), created_at_ms: loaded.now_ms }
			key = match loaded.?external {
				Ok(issued) => issued.credential_issue
				Err(_) => ""
			}
			player : Books.Player
			player = { id, external_id, created_at_ms: loaded.now_ms }
			output = { ..player_out(player), created: Bool.True, api_key: Maybe.Given(key) }
			Ok({ output, effects: [Effect.issue_credential(id), Effect.insert("players", id, row), Effect.insert("wallets", id, Books.open(id, "player"))] })
		}
	}
}

list_players : { external_id ?: Str, cursor ?: Str }, { caller : Str, players : { rows : List(Books.Player), next_cursor : Str } } -> Decision({ players : List(PlayerOut), next_cursor : Maybe(Str) }, [Forbidden])
list_players = |_, loaded| {
	may(loaded.caller, [operator, game])?
	Ok({ output: { players: loaded.players.rows.map(player_out), next_cursor: next_of(loaded.players.next_cursor) }, effects: [] })
}

HoldingOut : { symbol : Str, qty : I64, reserved_shares : I64, free_shares : I64, cost_cents : I64 }

inventory : { trader_id : Str }, { caller : Str, player : Try(Books.Player, [NotFound]), holdings : List(Books.Holding) } -> Decision({ trader_id : Str, inventory : List(HoldingOut) }, [Forbidden, UnknownTrader])
inventory = |input, loaded| {
	may(loaded.caller, [input.trader_id, operator, game])?
	player = loaded.player.map_err(|_| UnknownTrader)?
	items = loaded.holdings.map(|h| { symbol: h.symbol, qty: h.qty, reserved_shares: 0, free_shares: h.qty, cost_cents: h.cost_cents })
	Ok({ output: { trader_id: player.id, inventory: items }, effects: [] })
}

# --- wallets ---

get_wallet : { wallet_id : Str }, { caller : Str, wallet : Try(Books.Wallet, [NotFound]) } -> Decision(WalletOut, [Forbidden, UnknownWallet])
get_wallet = |input, loaded| {
	may(loaded.caller, [input.wallet_id, operator, game])?
	wallet = loaded.wallet.map_err(|_| UnknownWallet)?
	Ok({ output: wallet_out(wallet), effects: [] })
}

transactions : { wallet_id : Str, limit ?: U64, cursor ?: Str }, { caller : Str, wallet : Try(Books.Wallet, [NotFound]), entries : { rows : List(Books.Entry), next_cursor : Str } } -> Decision({ wallet : WalletOut, entries : List(Books.Entry), next_cursor : Maybe(Str) }, [Forbidden, UnknownWallet])
transactions = |input, loaded| {
	may(loaded.caller, [input.wallet_id, operator, game])?
	wallet = loaded.wallet.map_err(|_| UnknownWallet)?
	Ok({ output: { wallet: wallet_out(wallet), entries: loaded.entries.rows, next_cursor: next_of(loaded.entries.next_cursor) }, effects: [] })
}

sweep : { wallet_id : Str, amount_cents ?: I64 }, { caller : Str, idempotency_key : Str, now_ms : I64, wallet : Try(Books.Wallet, [NotFound]), treasury : Try(Books.Wallet, [NotFound]) } -> Decision({ wallet : WalletOut, swept_cents : I64, treasury_cents : I64 }, [Forbidden, UnknownWallet, NotTakings, InvalidAmount, InsufficientFunds(Str), BalanceCap(Str)])
sweep = |input, loaded| {
	may(loaded.caller, [operator])?
	from = loaded.wallet.map_err(|_| UnknownWallet)?
	if from.kind != "issuer" and from.kind != "venue" {
		Err(NotTakings)
	} else {
		cents = amount(input.?amount_cents ?? from.balance_cents)?
		tx = made_by("tx", "wallet.sweep", { caller: loaded.caller, idempotency_key: loaded.idempotency_key })
		paid = Books.pay(from, there(loaded.treasury, "treasury"), { cents, out_kind: "transfer", in_kind: "transfer", symbol: nothing, memo: Maybe.Given("sweep: ${from.id}"), tx, now: loaded.now_ms })?
		Ok({ output: { wallet: wallet_out(paid.from), swept_cents: cents, treasury_cents: paid.to.balance_cents }, effects: paid.effects })
	}
}

MintIn : { account_id : Str, amount_cents : I64, memo ?: Str }
MintLoaded : { caller : Str, idempotency_key : Str, now_ms : I64, world : Try(Books.World, [NotFound]), player : Try(Books.Player, [NotFound]), wallet : Try(Books.Wallet, [NotFound]), outbox : Try(Books.Outbox, [NotFound]) }
MintOut : Decision({ account : WalletOut, entries : List(Books.Entry) }, [Forbidden, UnknownAccount, InvalidAmount, InsufficientFunds(Str), BalanceCap(Str)])

deposit : MintIn, MintLoaded -> MintOut
deposit = |input, loaded| mint(input, loaded, 1, "minted")

withdraw : MintIn, MintLoaded -> MintOut
withdraw = |input, loaded| mint(input, loaded, -1, "burned")

mint : MintIn, MintLoaded, I64, Str -> MintOut
mint = |input, loaded, sign, kind| {
	may(loaded.caller, [operator])?
	cents = amount(input.amount_cents)?
	player = loaded.player.map_err(|_| UnknownAccount)?
	tx = made_by("tx", kind, { caller: loaded.caller, idempotency_key: loaded.idempotency_key })
	done = Books.mint(there(loaded.world, "world"), there(loaded.wallet, "wallet"), sign * cents, memo_of(input.?memo), tx, loaded.now_ms)?
	told = Books.tell(there(loaded.outbox, "outbox"), kind, { account_id: player.id, entry: done.entry }, loaded.now_ms)
	Ok({ output: { account: wallet_out(done.wallet), entries: [done.entry] }, effects: List.concat(done.effects, told.effects) })
}

TransferLoaded : { caller : Str, idempotency_key : Str, now_ms : I64, player : Try(Books.Player, [NotFound]), other : Try(Books.Player, [NotFound]), from : Try(Books.Wallet, [NotFound]), to : Try(Books.Wallet, [NotFound]), outbox : Try(Books.Outbox, [NotFound]) }

transfer : { from_account_id : Str, to_account_id : Str, amount_cents : I64, memo ?: Str }, TransferLoaded -> Decision({ from : WalletOut, sent : Books.Entry, received : Books.Entry, to_account_id : Str }, [Forbidden, UnknownTrader, UnknownAccount, InvalidAmount, SameAccount, InsufficientFunds(Str), BalanceCap(Str)])
transfer = |input, loaded| {
	may(loaded.caller, [input.from_account_id, operator])?
	sender = loaded.player.map_err(|_| UnknownTrader)?
	cents = amount(input.amount_cents)?
	if input.to_account_id == sender.id {
		Err(SameAccount)
	} else {
		other = loaded.other.map_err(|_| UnknownAccount)?
		memo = memo_of(input.?memo)
		tx = made_by("tx", "transfer.create", { caller: loaded.caller, idempotency_key: loaded.idempotency_key })
		paid = Books.pay(there(loaded.from, "wallet"), there(loaded.to, "wallet"), { cents, out_kind: "transfer_out", in_kind: "transfer_in", symbol: nothing, memo, tx, now: loaded.now_ms })?
		told = Books.tell(there(loaded.outbox, "outbox"), "transferred", { from_account_id: sender.id, to_account_id: other.id, amount_cents: cents, tx_id: tx, memo }, loaded.now_ms)
		Ok({ output: { from: wallet_out(paid.from), sent: paid.sent, received: paid.received, to_account_id: other.id }, effects: List.concat(paid.effects, told.effects) })
	}
}

# --- buying and using up ---

PurchaseLoaded : {
	caller : Str,
	idempotency_key : Str,
	now_ms : I64,
	player : Try(Books.Player, [NotFound]),
	good : Try(Books.Good, [NotFound]),
	item : Try(Books.Item, [NotFound]),
	wallet : Try(Books.Wallet, [NotFound]),
	issuer : Try(Books.Wallet, [NotFound]),
	holding : Try(Books.Holding, [NotFound]),
	outbox : Try(Books.Outbox, [NotFound]),
}

Receipt : { trader_id : Str, symbol : Str, qty : I64, unit_price_cents : I64, total_cents : I64, tx_id : Str, position_qty : I64, units_outstanding : I64, available : Maybe(I64) }

purchase : { trader_id : Str, symbol : Str, qty : I64 }, PurchaseLoaded -> Decision(Receipt, [Forbidden, UnknownTrader, UnknownSymbol, BadRequest(Str), NotInCatalog, CatalogExhausted(Str), InsufficientFunds(Str), BalanceCap(Str)])
purchase = |input, loaded| {
	may(loaded.caller, [input.trader_id, operator, game])?
	player = loaded.player.map_err(|_| UnknownTrader)?
	good = loaded.good.map_err(|_| UnknownSymbol)?
	qty = if input.qty < 1 Err(BadRequest("buy one unit or more")) else Ok(input.qty)
	units = qty?
	item = loaded.item.map_err(|_| NotInCatalog)?
	left = match item.available {
		Given(n) => if units > n Err(CatalogExhausted("${n.to_str()} left")) else Ok(Maybe.Given(n - units))
		Nothing => Ok(Maybe.Nothing)
	}
	available = left?
	# No wallet holds more than `max_cents`, so nobody can pay more than that either.
	total = Books.times(units, item.price_cents).map_err(|_| InsufficientFunds("no wallet holds that much"))?
	tx = made_by("tx", "purchase.create", { caller: loaded.caller, idempotency_key: loaded.idempotency_key })
	paid = Books.pay(there(loaded.wallet, "wallet"), there(loaded.issuer, "issuer"), { cents: total, out_kind: "purchase", in_kind: "purchase", symbol: Maybe.Given(good.id), memo: Maybe.Given("${units.to_str()} x ${good.id}"), tx, now: loaded.now_ms })?
	stock = Books.issue(Books.stock([good], [].append_if_ok(loaded.holding)), player.id, good.id, units, total)
	receipt = {
		trader_id: player.id,
		symbol: good.id,
		qty: units,
		unit_price_cents: item.price_cents,
		total_cents: total,
		tx_id: tx,
		position_qty: Books.held(stock, player.id, good.id),
		units_outstanding: good.issued + units - good.consumed,
		available,
	}
	told = Books.tell(there(loaded.outbox, "outbox"), "purchased", receipt, loaded.now_ms)
	Ok({ output: receipt, effects: List.join([paid.effects, stock.effects, [Effect.update("catalog", item.id, { issued: item.issued + units, available })], told.effects]) })
}

ConsumeLoaded : { caller : Str, now_ms : I64, player : Try(Books.Player, [NotFound]), good : Try(Books.Good, [NotFound]), holding : Try(Books.Holding, [NotFound]), outbox : Try(Books.Outbox, [NotFound]) }

consume : { trader_id : Str, symbol : Str, qty : I64 }, ConsumeLoaded -> Decision({ trader_id : Str, symbol : Str, qty : I64, position_qty : I64, units_outstanding : I64 }, [Forbidden, UnknownTrader, UnknownSymbol, BadRequest(Str), InsufficientInventory(Str)])
consume = |input, loaded| {
	may(loaded.caller, [input.trader_id, operator, game])?
	player = loaded.player.map_err(|_| UnknownTrader)?
	good = loaded.good.map_err(|_| UnknownSymbol)?
	stock = Books.stock([good], [].append_if_ok(loaded.holding))
	held = Books.held(stock, player.id, good.id)
	if input.qty < 1 {
		Err(BadRequest("use one unit or more"))
	} else if held < input.qty {
		Err(InsufficientInventory("need ${input.qty.to_str()} ${good.id}, they hold ${held.to_str()}"))
	} else {
		taken = Books.take(stock, player.id, good.id, input.qty)
		output = { trader_id: player.id, symbol: good.id, qty: input.qty, position_qty: held - input.qty, units_outstanding: good.issued - good.consumed - input.qty }
		told = Books.tell(there(loaded.outbox, "outbox"), "consumed", output, loaded.now_ms)
		Ok({ output, effects: List.concat(taken.stock.effects, told.effects) })
	}
}

# --- recipes ---

list_recipes : {}, { recipes : List(Books.Recipe) } -> Decision({ recipes : List(Books.Recipe) }, Op.NoErrors)
list_recipes = |_, loaded| Ok({ output: { recipes: loaded.recipes }, effects: [] })

RecipeIn : { id : Str, inputs ?: List(Books.Line), outputs : List(Books.Line), cost_cents ?: I64, duration_secs : I64, refund_bps ?: I64, note ?: Str }

set_recipe : RecipeIn, { caller : Str, goods : List(Books.Good), recipes : List(Books.Recipe) } -> Decision(Books.Recipe, [Forbidden, BadRequest(Str), UnknownSymbol, TooMany])
set_recipe = |input, loaded| {
	may(loaded.caller, [operator])?
	id = Books.code(input.id, 24)
	cost_cents = input.?cost_cents ?? 0
	refund_bps = input.?refund_bps ?? 0
	wrong = [
		(id.is_empty(), "a recipe id is 1 to 24 letters, digits, '-' and '_'"),
		(input.outputs.is_empty(), "a recipe makes at least one thing"),
		(cost_cents < 0 or cost_cents > Books.max_cents, "a recipe costs nothing or more"),
		(input.duration_secs < 0 or input.duration_secs > Books.max_duration_secs, "a recipe takes at most 30 days"),
		(refund_bps < 0 or refund_bps > Books.whole_bps, "a refund is at most the whole cost (10000 bps)"),
	]
	first_wrong = match wrong.find_first(|(is_wrong, _)| is_wrong) {
		Ok((_, why)) => Err(BadRequest(why))
		Err(_) => Ok({})
	}
	first_wrong?
	inputs = lines(input.?inputs ?? [], loaded.goods)?
	outputs = lines(input.outputs, loaded.goods)?
	before = loaded.recipes.find_first(|r| r.id == id)
	if before.is_err() and loaded.recipes.len() >= 256 {
		Err(TooMany)
	} else {
		version = match before {
			Ok(r) => r.version + 1
			Err(_) => 1
		}
		output : Books.Recipe
		output = { id, version, inputs, outputs, cost_cents, duration_secs: input.duration_secs, refund_bps, note: memo_of(input.?note) }
		row = if before.is_ok() Effect.update("recipes", id, output) else Effect.insert("recipes", id, output)
		# What `job.start` follows with `Query.refs`; not part of what a recipe is.
		links = Effect.update("recipes", id, { goods: inputs.map(|l| l.symbol) })
		Ok({ output, effects: [row, links] })
	}
}

## One side of a recipe, its symbols in upper case and each of them listed.
lines : List(Books.Line), List(Books.Good) -> Try(List(Books.Line), [BadRequest(Str), UnknownSymbol])
lines = |given, goods| {
	named = given.map(|l| { symbol: Books.code(l.symbol, 12), qty: l.qty })
	if given.len() > 8 {
		Err(BadRequest("a recipe names at most 8 inputs and 8 outputs"))
	} else if named.any(|l| l.qty < 1 or l.qty > Books.max_qty) {
		Err(BadRequest("a recipe line is 1 to 1000000 units"))
	} else if named.any(|l| !goods.any(|g| g.id == l.symbol)) {
		Err(UnknownSymbol)
	} else if named.any(|l| named.keep_if(|x| x.symbol == l.symbol).len() > 1) {
		Err(BadRequest("name each good once on each side"))
	} else {
		Ok(named)
	}
}

remove_recipe : { id : Str }, { caller : Str, recipe : Try(Books.Recipe, [NotFound]) } -> Decision(Books.Recipe, [Forbidden, UnknownRecipe])
remove_recipe = |_, loaded| {
	may(loaded.caller, [operator])?
	recipe = loaded.recipe.map_err(|_| UnknownRecipe)?
	Ok({ output: recipe, effects: [Effect.delete("recipes", recipe.id)] })
}

# --- jobs ---

StartLoaded : {
	caller : Str,
	idempotency_key : Str,
	now_ms : I64,
	player : Try(Books.Player, [NotFound]),
	recipe : Try(Books.Recipe, [NotFound]),
	world : Try(Books.World, [NotFound]),
	wallet : Try(Books.Wallet, [NotFound]),
	venue : Try(Books.Wallet, [NotFound]),
	goods : List(Books.Good),
	holdings : List(Books.Holding),
}

start_job : { trader_id : Str, recipe : Str, runs ?: I64 }, StartLoaded -> Decision(Books.Job, [Forbidden, UnknownTrader, UnknownRecipe, BadRequest(Str), TooMany, InsufficientInventory(Str), InsufficientFunds(Str), BalanceCap(Str)])
start_job = |input, loaded| {
	may(loaded.caller, [input.trader_id, operator])?
	player = loaded.player.map_err(|_| UnknownTrader)?
	runs = input.?runs ?? 1
	in_range = if runs < 1 or runs > Books.max_runs Err(BadRequest("a job runs its recipe 1 to 1000 times")) else Ok({})
	in_range?
	recipe = loaded.recipe.map_err(|_| UnknownRecipe)?
	world = there(loaded.world, "world")
	room = if world.running >= Books.max_running Err(TooMany) else Ok({})
	room?
	cost = Books.times(runs, recipe.cost_cents).map_err(|_| BadRequest("that many runs cost more than a wallet holds"))?
	call = { caller: loaded.caller, idempotency_key: loaded.idempotency_key }
	tx = made_by("tx", "job.start", call)
	paid = if cost == 0 {
		Ok([])
	} else {
		payment = { cents: cost, out_kind: "job_cost", in_kind: "job_cost", symbol: nothing, memo: Maybe.Given("job: ${recipe.id} x ${runs.to_str()}"), tx, now: loaded.now_ms }
		Books.pay(there(loaded.wallet, "wallet"), there(loaded.venue, "venue"), payment).map_ok(|p| p.effects)
	}
	payment_effects = paid?
	inputs = Books.scaled(recipe.inputs, runs)
	stock = Books.stock(loaded.goods, loaded.holdings)
	enough = match inputs.find_first(|l| Books.held(stock, player.id, l.symbol) < l.qty) {
		Ok(l) => Err(InsufficientInventory("need ${l.qty.to_str()} ${l.symbol}, they hold ${Books.held(stock, player.id, l.symbol).to_str()}"))
		Err(_) => Ok({})
	}
	enough?
	used = inputs.fold(
		{ stock, cost_cents: 0 },
		|acc, l| {
			taken = Books.take(acc.stock, player.id, l.symbol, l.qty)
			{ stock: taken.stock, cost_cents: acc.cost_cents + taken.cost_cents }
		},
	)
	outputs = Books.scaled(recipe.outputs, runs)
	job : Books.Job
	job = {
		id: made_by("job", "job.start", call),
		recipe: recipe.id,
		recipe_version: recipe.version,
		runs,
		trader_id: player.id,
		account_id: player.id,
		inputs,
		outputs,
		cost_cents: cost,
		tx_id: if cost == 0 Maybe.Nothing else Maybe.Given(tx),
		inputs_cost_cents: used.cost_cents,
		started_at_ms: loaded.now_ms,
		due_at_ms: loaded.now_ms + recipe.duration_secs * 1000,
		finished_at_ms: Maybe.Nothing,
		status: "running",
		refund_bps: recipe.refund_bps,
		refunded_cents: 0,
	}
	# What `job.settle` and `job.cancel` follow with `Query.refs`.
	links = { wallets: [player.id, "venue"], goods: outputs.map(|l| l.symbol), holdings: outputs.map(|l| Books.holding_id(player.id, l.symbol)) }
	Ok({ output: job, effects: List.join([payment_effects, used.stock.effects, [Effect.insert("jobs", job.id, job), Effect.update("jobs", job.id, links), Effect.update("world", "world", { running: world.running + 1 })]]) })
}

list_jobs : { cursor ?: Str }, { jobs : { rows : List(Books.Job), next_cursor : Str } } -> Decision({ jobs : List(Books.Job), next_cursor : Maybe(Str) }, Op.NoErrors)
list_jobs = |_, loaded| Ok({ output: { jobs: loaded.jobs.rows, next_cursor: next_of(loaded.jobs.next_cursor) }, effects: [] })

## The job, for its player or the operator.
own_job : Str, Try(Books.Job, [NotFound]), List(Books.Player) -> Try(Books.Job, [Forbidden, UnknownTrader, UnknownJob])
own_job = |caller, found, player| {
	job = found.map_err(|_| UnknownJob)?
	may(caller, [job.trader_id, operator])?
	if player.is_empty() Err(UnknownTrader) else Ok(job)
}

get_job : { id : Str }, { caller : Str, job : Try(Books.Job, [NotFound]), player : List(Books.Player) } -> Decision(Books.Job, [Forbidden, UnknownTrader, UnknownJob])
get_job = |_, loaded| {
	job = own_job(loaded.caller, loaded.job, loaded.player)?
	Ok({ output: job, effects: [] })
}

CancelLoaded : { caller : Str, idempotency_key : Str, now_ms : I64, job : Try(Books.Job, [NotFound]), player : List(Books.Player), world : Try(Books.World, [NotFound]), wallets : List(Books.Wallet) }

cancel_job : { id : Str }, CancelLoaded -> Decision(Books.Job, [Forbidden, UnknownTrader, UnknownJob, JobFinished, InsufficientFunds(Str), BalanceCap(Str)])
cancel_job = |_, loaded| {
	job = own_job(loaded.caller, loaded.job, loaded.player)?
	if job.status != "running" {
		Err(JobFinished)
	} else {
		# The venue pays, the player gets: two different wallets.
		venue = the_first(loaded.wallets.keep_if(|w| w.id == "venue"), "venue")
		wallet = the_first(loaded.wallets.keep_if(|w| w.id == job.account_id), "wallet")
		promised = Books.share(job.cost_cents, job.refund_bps, Books.whole_bps)
		refund = if promised < venue.balance_cents promised else venue.balance_cents
		tx = made_by("tx", "job.cancel", { caller: loaded.caller, idempotency_key: loaded.idempotency_key })
		paid = if refund == 0 {
			Ok([])
		} else {
			payment = { cents: refund, out_kind: "job_refund", in_kind: "job_refund", symbol: nothing, memo: Maybe.Given("${job.id} cancelled"), tx, now: loaded.now_ms }
			Books.pay(venue, wallet, payment).map_ok(|p| p.effects)
		}
		payment_effects = paid?
		ended = { status: "cancelled", finished_at_ms: Maybe.Given(loaded.now_ms), refunded_cents: refund }
		running = there(loaded.world, "world").running - 1
		Ok(
			{
				output: { ..job, status: ended.status, finished_at_ms: ended.finished_at_ms, refunded_cents: refund },
				effects: payment_effects.concat([Effect.update("jobs", job.id, ended), Effect.update("world", "world", { running: running })]),
			},
		)
	}
}

SettleLoaded : { now_ms : I64, due : { rows : List(Books.Job) }, goods : List(Books.Good), holdings : List(Books.Holding), world : Try(Books.World, [NotFound]), outbox : Try(Books.Outbox, [NotFound]) }

settle_jobs : {}, SettleLoaded -> Decision({ delivered : U64 }, Op.NoErrors)
settle_jobs = |_, loaded| {
	now = loaded.now_ms
	delivered = loaded.due.rows.len()
	if delivered == 0 {
		Ok({ output: { delivered: delivered }, effects: [] })
	} else {
		done = loaded.due.rows.fold(
			{ stock: Books.stock(loaded.goods, loaded.holdings), outbox: there(loaded.outbox, "outbox"), effects: [], running: there(loaded.world, "world").running },
			|acc, job| {
				ended : Maybe(I64)
				ended = Maybe.Given(now)
				told = Books.tell(acc.outbox, "job_done", { job_id: job.id, trader_id: job.trader_id, recipe: job.recipe, delivered: job.outputs, at_ms: now }, now)
				{
					stock: Books.deliver(acc.stock, job),
					outbox: told.box,
					effects: acc.effects.append(Effect.update("jobs", job.id, { status: "done", finished_at_ms: ended })).concat(told.effects),
					running: acc.running - 1,
				}
			},
		)
		Ok({ output: { delivered: delivered }, effects: List.join([done.stock.effects, done.effects, [Effect.update("world", "world", { running: done.running })]]) })
	}
}

# --- budgets and rewards ---

BudgetOut : { wallet : Str, name : Str, created_at_ms : I64, balance_cents : I64, paid_cents : I64, paid_count : I64 }

budget_out : Books.Budget, I64 -> BudgetOut
budget_out = |b, balance_cents| { wallet: b.id, name: b.name, created_at_ms: b.created_at_ms, balance_cents, paid_cents: b.paid_cents, paid_count: b.paid_count }

list_budgets : {}, { caller : Str, budgets : List(Books.Budget), wallets : List(Books.Wallet), rules : List(Books.Rule) } -> Decision({ budgets : List(BudgetOut), rules : List(Books.Rule) }, [Forbidden])
list_budgets = |_, loaded| {
	may(loaded.caller, [operator, game])?
	balance = |id|
		match loaded.wallets.find_first(|w| w.id == id) {
			Ok(w) => w.balance_cents
			Err(_) => 0
		}
	Ok({ output: { budgets: loaded.budgets.map(|b| budget_out(b, balance(b.id))), rules: loaded.rules }, effects: [] })
}

create_budget : { name : Str, cash_cents ?: I64 }, { caller : Str, idempotency_key : Str, now_ms : I64, treasury : Try(Books.Wallet, [NotFound]) } -> Decision(BudgetOut, [Forbidden, BadRequest(Str), InvalidAmount, InsufficientFunds(Str), BalanceCap(Str)])
create_budget = |input, loaded| {
	may(loaded.caller, [operator])?
	name = Maybe.with_default(Books.clean(input.name, 64), "")
	cents = input.?cash_cents ?? 0
	if name.is_empty() {
		Err(BadRequest("name the budget in 1 to 64 characters"))
	} else if cents < 0 or cents > Books.max_cents {
		Err(InvalidAmount)
	} else {
		call = { caller: loaded.caller, idempotency_key: loaded.idempotency_key }
		id = made_by("bud", "budget.create", call)
		budget : Books.Budget
		budget = { id, name, created_at_ms: loaded.now_ms, paid_cents: 0, paid_count: 0 }
		wallet = Books.open(id, "budget")
		funded = if cents == 0 Ok([]) else fund(there(loaded.treasury, "treasury"), wallet, name, cents, made_by("tx", "budget.create", call), loaded.now_ms).map_ok(|p| p.effects)
		payment_effects = funded?
		Ok({ output: budget_out(budget, cents), effects: [Effect.insert("wallets", id, wallet), Effect.insert("budgets", id, budget)].concat(payment_effects) })
	}
}

fund : Books.Wallet, Books.Wallet, Str, I64, Str, I64 -> Try(Books.Paid, [InsufficientFunds(Str), BalanceCap(Str)])
fund = |treasury, pot, name, cents, tx, now| Books.pay(treasury, pot, { cents, out_kind: "transfer", in_kind: "transfer", symbol: nothing, memo: Maybe.Given("budget: ${name}"), tx, now })

fund_budget : { wallet_id : Str, amount_cents : I64 }, { caller : Str, idempotency_key : Str, now_ms : I64, budget : Try(Books.Budget, [NotFound]), wallet : Try(Books.Wallet, [NotFound]), treasury : Try(Books.Wallet, [NotFound]) } -> Decision(BudgetOut, [Forbidden, UnknownBudget, InvalidAmount, InsufficientFunds(Str), BalanceCap(Str)])
fund_budget = |input, loaded| {
	may(loaded.caller, [operator])?
	cents = amount(input.amount_cents)?
	budget = loaded.budget.map_err(|_| UnknownBudget)?
	tx = made_by("tx", "budget.fund", { caller: loaded.caller, idempotency_key: loaded.idempotency_key })
	paid = fund(there(loaded.treasury, "treasury"), there(loaded.wallet, "wallet"), budget.name, cents, tx, loaded.now_ms)?
	Ok({ output: budget_out(budget, paid.to.balance_cents), effects: paid.effects })
}

set_rule : { id : Str, budget : Str, amount_cents : I64, note ?: Str }, { caller : Str, rule : Try(Books.Rule, [NotFound]), budget : Try(Books.Budget, [NotFound]) } -> Decision(Books.Rule, [Forbidden, BadRequest(Str), UnknownBudget])
set_rule = |input, loaded| {
	may(loaded.caller, [operator])?
	id = Maybe.with_default(Books.clean(input.id, 64), "")
	if id.is_empty() {
		Err(BadRequest("a rule's id is 1 to 64 characters"))
	} else if !Books.is_amount(input.amount_cents) {
		Err(BadRequest("a reward is one cent or more"))
	} else {
		budget = loaded.budget.map_err(|_| UnknownBudget)?
		before = loaded.rule ?? { id, version: 0, budget: "", amount_cents: 0, note: Maybe.Nothing, paid_cents: 0, paid_count: 0 }
		rule : Books.Rule
		rule = { id, version: before.version + 1, budget: budget.id, amount_cents: input.amount_cents, note: memo_of(input.?note), paid_cents: before.paid_cents, paid_count: before.paid_count }
		Ok({ output: rule, effects: [if loaded.rule.is_ok() Effect.update("reward_rules", id, rule) else Effect.insert("reward_rules", id, rule)] })
	}
}

remove_rule : { id : Str }, { caller : Str, rule : Try(Books.Rule, [NotFound]) } -> Decision(Books.Rule, [Forbidden, UnknownRewardRule])
remove_rule = |_, loaded| {
	may(loaded.caller, [operator])?
	rule = loaded.rule.map_err(|_| UnknownRewardRule)?
	Ok({ output: rule, effects: [Effect.delete("reward_rules", rule.id)] })
}

RewardLoaded : {
	caller : Str,
	idempotency_key : Str,
	now_ms : I64,
	paid : Try(Books.Reward, [NotFound]),
	rule : Try(Books.Rule, [NotFound]),
	player : Try(Books.Player, [NotFound]),
	wallet : List(Books.Wallet),
	budget : List(Books.Budget),
	pot : List(Books.Wallet),
	outbox : Try(Books.Outbox, [NotFound]),
}

RewardOut : { rule : Str, source : Str, trader_id : Str, account_id : Str, budget : Str, amount_cents : I64, tx_id : Str, balance_cents : I64, at_ms : I64, duplicate : Bool }

reward_out : Books.Reward, Bool -> RewardOut
reward_out = |r, duplicate| { rule: r.rule, source: r.id, trader_id: r.trader_id, account_id: r.trader_id, budget: r.budget, amount_cents: r.amount_cents, tx_id: r.tx_id, balance_cents: r.balance_cents, at_ms: r.at_ms, duplicate }

pay_reward : { rule : Str, trader_id : Str, source : Str }, RewardLoaded -> Decision(RewardOut, [Forbidden, BadRequest(Str), UnknownRewardRule, UnknownTrader, BudgetExhausted, BalanceCap(Str)])
pay_reward = |input, loaded| {
	may(loaded.caller, [operator, game])?
	source = Maybe.with_default(Books.clean(input.source, 128), "")
	match loaded.paid {
		_ if source.is_empty() => Err(BadRequest("a source is 1 to 128 characters"))
		Ok(before) => Ok({ output: reward_out(before, Bool.True), effects: [] })
		Err(_) => {
			rule = loaded.rule.map_err(|_| UnknownRewardRule)?
			player = loaded.player.map_err(|_| UnknownTrader)?
			budget = the_first(loaded.budget, "budget")
			cents = rule.amount_cents
			tx = made_by("tx", "reward.pay", { caller: loaded.caller, idempotency_key: loaded.idempotency_key })
			paid = Books.pay(the_first(loaded.pot, "budget's wallet"), the_first(loaded.wallet, "wallet"), { cents, out_kind: "reward", in_kind: "reward", symbol: nothing, memo: Maybe.Given("reward ${rule.id}: ${source}"), tx, now: loaded.now_ms }).map_err(
				|why|
					match why {
						InsufficientFunds(_) => BudgetExhausted
						BalanceCap(detail) => BalanceCap(detail)
					},
			)?
			reward : Books.Reward
			reward = { id: source, rule: rule.id, trader_id: player.id, budget: budget.id, amount_cents: cents, tx_id: tx, balance_cents: paid.to.balance_cents, at_ms: loaded.now_ms }
			output = reward_out(reward, Bool.False)
			told = Books.tell(there(loaded.outbox, "outbox"), "reward_paid", output, loaded.now_ms)
			rows = [
				Effect.update("budgets", budget.id, { paid_cents: budget.paid_cents + cents, paid_count: budget.paid_count + 1 }),
				Effect.update("reward_rules", rule.id, { paid_cents: rule.paid_cents + cents, paid_count: rule.paid_count + 1 }),
				Effect.insert("rewards", source, reward),
			]
			Ok({ output, effects: List.join([paid.effects, rows, told.effects]) })
		}
	}
}

# --- the outbox ---

OutboxOut : { events : List(Books.Fact), next : I64, cursor : I64, oldest : I64, latest : I64, pending : I64, dropped : I64, gap : Bool, cap : I64 }

read_outbox : { after ?: I64, limit ?: U64 }, { caller : Str, outbox : Try(Books.Outbox, [NotFound]), facts : { rows : List(Books.Fact) } } -> Decision(OutboxOut, [Forbidden])
read_outbox = |input, loaded| {
	may(loaded.caller, [operator, game])?
	box = there(loaded.outbox, "outbox")
	after = input.?after ?? box.cursor
	events = loaded.facts.rows
	next = match events.last() {
		Ok(fact) => fact.seq
		Err(_) => after
	}
	oldest = Books.oldest_fact(box)
	Ok({ output: { events, next, cursor: box.cursor, oldest, latest: box.latest, pending: I64.max(0, box.latest - next), dropped: box.dropped, gap: after + 1 < oldest, cap: Books.outbox_cap }, effects: [] })
}

ack_outbox : { through : I64 }, { caller : Str, outbox : Try(Books.Outbox, [NotFound]) } -> Decision({ cursor : I64, oldest : I64, latest : I64, pending : I64, dropped : I64, cap : I64 }, [Forbidden])
ack_outbox = |input, loaded| {
	may(loaded.caller, [operator, game])?
	box = there(loaded.outbox, "outbox")
	cursor = I64.max(box.cursor, I64.min(input.through, box.latest))
	Ok(
		{
			output: { cursor, oldest: Books.oldest_fact(box), latest: box.latest, pending: box.latest - cursor, dropped: box.dropped, cap: Books.outbox_cap },
			effects: if cursor > box.cursor [Effect.update("outbox", "outbox", { cursor: cursor })] else [],
		},
	)
}

# Tests

expect Op.check(ops) == []

op_named : Str -> Op
op_named = |name|
	match ops.find_first(|op| Op.name(op) == name) {
		Ok(op) => op
		Err(_) => crash "no op ${name}"
	}

decided : Str, Str, Str -> Str
decided = |name, input, loaded| Op.decide(op_named(name), input, loaded)

## What `purchase.create` loads: 3 left, and a wallet with 1000 cents.
buying : Str
buying = {
	wallet = |id, kind, cents| "{\"Ok\":{\"id\":\"${id}\",\"kind\":\"${kind}\",\"balance_cents\":${cents},\"entries\":0}}"
	"{\"caller\":\"ply_1\",\"idempotency_key\":\"k\",\"now_ms\":5,\"player\":{\"Ok\":{\"id\":\"ply_1\",\"external_id\":\"a\",\"created_at_ms\":1}},\"good\":{\"Ok\":{\"id\":\"IRON\",\"name\":\"Iron\",\"unit\":\"bar\",\"issued\":7,\"consumed\":0}},\"item\":{\"Ok\":{\"id\":\"IRON\",\"price_cents\":400,\"available\":3,\"issued\":7,\"note\":null}},\"wallet\":${wallet("ply_1", "player", "1000")},\"issuer\":${wallet("issuer_IRON", "issuer", "0")},\"holding\":{\"Err\":\"NotFound\"},\"outbox\":{\"Ok\":{\"latest\":0,\"cursor\":0,\"dropped\":0}}}"
}

expect decided("purchase.create", "{\"trader_id\":\"ply_1\",\"symbol\":\"iron\",\"qty\":2}", buying).contains("\"total_cents\":800")
expect decided("purchase.create", "{\"trader_id\":\"ply_1\",\"symbol\":\"iron\",\"qty\":3}", buying).contains("insufficient_funds")
expect decided("purchase.create", "{\"trader_id\":\"ply_1\",\"symbol\":\"iron\",\"qty\":4}", buying).contains("catalog_exhausted")
expect decided("purchase.create", "{\"trader_id\":\"ply_2\",\"symbol\":\"iron\",\"qty\":1}", buying).contains("forbidden")
