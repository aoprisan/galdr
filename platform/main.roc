platform ""
	requires {
		ops : List(Op)
	}
	exposes [Op, Query, Effect, Id, Check, Page]
	packages {}
	provides {
		"roc_describe": describe_for_host,
		"roc_load": load_for_host,
		"roc_decide": decide_for_host,
	}
	hosted {}
	targets: {
		inputs_dir: "targets/",
		x64mac: { inputs: ["libhost.a", app] },
		arm64mac: { inputs: ["libhost.a", app] },
		x64musl: { inputs: ["rcrt1.o", "libhost.a", app, "libc.a", "libzigc.a", "libcompiler_rt.a"] },
		x64v1musl: { inputs: ["rcrt1.o", "libhost.a", app, "libc.a", "libzigc.a", "libcompiler_rt.a"] },
		arm64musl: { inputs: ["rcrt1.o", "libhost.a", app, "libc.a", "libzigc.a", "libcompiler_rt.a"] },
		arm64v1musl: { inputs: ["rcrt1.o", "libhost.a", app, "libc.a", "libzigc.a", "libcompiler_rt.a"] },
	}

import Op
import Query
import Effect
import Id
import Check
import Page
import JsonText

## Every op descriptor, plus contract problems, as JSON. Called once by the host at
## startup; the host refuses to serve while `problems` is not empty.
describe_for_host : {} -> Str
describe_for_host = |{}|
	JsonText.object(
		[
			("galdr", JsonText.str("0.5.0")),
			("agent_contract", JsonText.str("0.3")),
			("ops", JsonText.array(ops.map(Op.descriptor))),
			("no_auto_approve", JsonText.array(ops.keep_if(Op.is_no_auto_approve).map(|op| JsonText.str(Op.name(op))))),
			("http", JsonText.array(ops.keep_oks(Op.http_json))),
			("context", JsonText.array(ops.keep_oks(Op.context_json))),
			("problems", JsonText.array(Op.check(ops).map(JsonText.str))),
		],
	)

## Op name, input JSON -> queries JSON, or error JSON.
load_for_host : Str, Str -> Str
load_for_host = |name, input|
	match find(name) {
		Ok(op) => Op.load(op, input)
		Err(NotFound) => unknown_op(name)
	}

## Op name, input JSON, loaded JSON -> decision JSON, or error JSON.
decide_for_host : Str, Str, Str -> Str
decide_for_host = |name, input, loaded|
	match find(name) {
		Ok(op) => Op.decide(op, input, loaded)
		Err(NotFound) => unknown_op(name)
	}

find : Str -> Try(Op, [NotFound])
find = |name| ops.find_first(|op| Op.name(op) == name)

unknown_op : Str -> Str
unknown_op = |name| JsonText.object([("ok", "false"), ("error", JsonText.object([("code", JsonText.str("unknown_op")), ("title", JsonText.str("No operation named ${name}"))]))])
