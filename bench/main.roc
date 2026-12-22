app [ops, sources, migrations] { pf: platform "../platform/main.roc" }

## bifrost's benchmark app (its bench/main.zig) as Roc ops, for `just bench`.

import pf.Op
import pf.Source
import pf.Migration
import pf.Service
import pf.Query
import pf.Effect
import pf.Id

Item : { id : Str, owner : Str, n : I64, note : Str }

Decision(out, err) : Try({ output : out, effects : List(Effect) }, err)

## `bench/run.sh` answers it after a second.
slow = Service.http("slow.call", Post, "http://127.0.0.1:8098/", { ok: Bool.True })

ops : List(Op)
ops = [
	Op.define({
		name: "item.add",
		doc: "Add an item.",
		effects: [Write],
		idempotency: KeyRequired,
		checks: |_input| [],
		load: |_input| [],
		decide: add,
		errors: [],
		next: [],
	}),
	Op.define({
		name: "item.get",
		doc: "Read an item.",
		effects: [Read],
		idempotency: None,
		checks: |_input| [],
		load: |input| [Query.by_id("item", input.id)],
		decide: get,
		errors: [ItemNotFound],
		next: [],
	}),
	Op.define({
		name: "item.fill",
		doc: "Insert items i<from> and on, 20 per owner, about 100 bytes each.",
		effects: [Write],
		idempotency: KeyRequired,
		checks: |_input| [],
		load: |_input| [],
		decide: fill,
		errors: [],
		next: [],
	}),
	Op.index(
		Op.define({
			name: "item.page",
			doc: "An owner's items, 20 at most.",
			effects: [Read],
			idempotency: None,
			checks: |_input| [],
			load: |input| [Query.page("items", "item", { filter: [Query.eq("owner", input.owner)], order: Query.by_id_order, after: Err(MissingField), limit: 20 })],
			decide: page,
			errors: [],
			next: [],
		}),
		"item",
		["owner"],
	),
	Op.job(Op.define({
		name: "item.scan_job",
		doc: "Read every item, as a job.",
		effects: [Read],
		idempotency: None,
		checks: |_input| [],
		load: |_input| [Query.all("items", "item")],
		decide: scan,
		errors: [],
		next: [],
	})),
	Op.job(Op.calls(
		Op.define({
			name: "item.ship_job",
			doc: "Call the outside service, then count it on the item.",
			effects: [Write, External],
			idempotency: KeyRequired,
			checks: |_input| [],
			load: |input| [Query.by_id("item", input.id)],
			decide: ship,
			errors: [ItemNotFound],
			next: [],
		}),
		[slow],
	)),
]

item : Str, Str, Str -> Effect
item = |id, owner, note| {
	row : Item
	row = { id, owner, n: 0, note }
	Effect.insert("item", id, row)
}

add : { owner : Str }, { idempotency_key : Str } -> Decision({ id : Str }, Op.NoErrors)
add = |input, loaded| {
	id = Id.derive("itm", loaded.idempotency_key)
	Ok({ output: { id }, effects: [item(id, input.owner, "")] })
}

get : { id : Str }, { item : Try(Item, [NotFound]) } -> Decision({ n : I64 }, [ItemNotFound])
get = |_input, loaded| {
	i = loaded.item.map_err(|_| ItemNotFound)?
	Ok({ output: { n: i.n }, effects: [] })
}

fill : { from : U64, count : U64 }, {} -> Decision({}, Op.NoErrors)
fill = |input, _loaded| {
	var $effects = []
	var $i = input.from
	while $i < input.from + input.count {
		$effects = $effects.append(item("i${$i.to_str()}", "o${($i // 20).to_str()}", "forty bytes of text, more or less a line"))
		$i = $i + 1
	}
	Ok({ output: {}, effects: $effects })
}

page : { owner : Str }, { items : { rows : List(Item), next_cursor : Str } } -> Decision({ items : List(Item) }, Op.NoErrors)
page = |_input, loaded| Ok({ output: { items: loaded.items.rows }, effects: [] })

scan : {}, { items : List(Item) } -> Decision({ items : U64, n : I64 }, Op.NoErrors)
scan = |_input, loaded| {
	Ok({ output: { items: loaded.items.len(), n: loaded.items.fold(0, |n, i| n + i.n) }, effects: [] })
}

ship : { id : Str }, { item : Try(Item, [NotFound]), external ?: { slow_call : Try({ ok : Bool }, { status : U16, body : Str }) } } -> Decision({ n : I64 }, [ItemNotFound])
ship = |_input, loaded| {
	i = loaded.item.map_err(|_| ItemNotFound)?
	call = Effect.external("slow.call", { id: i.id })
	match loaded.?external {
		Err(_) => Ok({ output: { n: i.n + 1 }, effects: [call] })
		Ok(_) => Ok({ output: { n: i.n + 1 }, effects: [call, Effect.update("item", i.id, { n: i.n + 1 })] })
	}
}

sources : List(Source)
sources = []

migrations : List(Migration)
migrations = []
