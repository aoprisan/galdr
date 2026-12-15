platform ""
	requires {
		ops : List(Op)
	}
	exposes [Op, Query, Effect, Id]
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
		x64win: { inputs: ["host.lib", app, "msvc_runtime.lib", "advapi32.lib", "api-ms-win-crt-conio-l1-1-0.lib", "api-ms-win-crt-convert-l1-1-0.lib", "api-ms-win-crt-environment-l1-1-0.lib", "api-ms-win-crt-filesystem-l1-1-0.lib", "api-ms-win-crt-heap-l1-1-0.lib", "api-ms-win-crt-locale-l1-1-0.lib", "api-ms-win-crt-math-l1-1-0.lib", "api-ms-win-crt-multibyte-l1-1-0.lib", "api-ms-win-crt-private-l1-1-0.lib", "api-ms-win-crt-process-l1-1-0.lib", "api-ms-win-crt-runtime-l1-1-0.lib", "api-ms-win-crt-stdio-l1-1-0.lib", "api-ms-win-crt-string-l1-1-0.lib", "api-ms-win-crt-time-l1-1-0.lib", "api-ms-win-crt-utility-l1-1-0.lib", "kernel32.lib", "ntdll.lib", "shell32.lib", "user32.lib"] },
	}

import Op
import Query
import Effect
import Id
import JsonText

## Every op descriptor, plus contract problems, as JSON. Called once by the host at
## startup; the host refuses to serve while `problems` is not empty.
describe_for_host : {} -> Str
describe_for_host = |{}|
	JsonText.object(
		[
			("galdr", JsonText.str("0.1.0")),
			("agent_contract", JsonText.str("0.1")),
			("ops", JsonText.array(ops.map(Op.descriptor))),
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
