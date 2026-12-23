platform ""
	requires {
		ops : List(Op),
		sources : List(Source),
		migrations : List(Migration),
	}
	exposes [Any, Check, Effect, Id, Maybe, Migration, Op, Page, Query, Service, Source]
	packages {}
	provides {
		"roc_describe": describe_for_host,
		"roc_load": load_for_host,
		"roc_decide": decide_for_host,
		"roc_ingest_load": ingest_load_for_host,
		"roc_ingest": ingest_for_host,
		"roc_migrate": migrate_for_host,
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
		x64mingw: { inputs: ["crt2.obj", "host.lib", app, "libmingw32.lib", "zigc.lib", "compiler_rt.lib", "api-ms-win-crt-conio-l1-1-0.lib", "api-ms-win-crt-convert-l1-1-0.lib", "api-ms-win-crt-environment-l1-1-0.lib", "api-ms-win-crt-filesystem-l1-1-0.lib", "api-ms-win-crt-heap-l1-1-0.lib", "api-ms-win-crt-locale-l1-1-0.lib", "api-ms-win-crt-math-l1-1-0.lib", "api-ms-win-crt-multibyte-l1-1-0.lib", "api-ms-win-crt-private-l1-1-0.lib", "api-ms-win-crt-process-l1-1-0.lib", "api-ms-win-crt-runtime-l1-1-0.lib", "api-ms-win-crt-stdio-l1-1-0.lib", "api-ms-win-crt-string-l1-1-0.lib", "api-ms-win-crt-time-l1-1-0.lib", "api-ms-win-crt-utility-l1-1-0.lib", "advapi32.lib", "crypt32.lib", "kernel32.lib", "ntdll.lib", "shell32.lib", "user32.lib", "ws2_32.lib"] },
	}

import Op
import Query
import Effect
import Id
import Check
import Page
import Source
import Service
import Migration
import Any
import Maybe
import JsonText

## Every op descriptor, plus contract problems, as JSON. Called once by the host at
## startup; the host refuses to serve while `problems` is not empty.
describe_for_host : {} -> Str
describe_for_host = |{}|
	JsonText.object([
		("galdr", JsonText.str("0.8.1")),
		("agent_contract", JsonText.str("0.3")),
		("ops", JsonText.array(ops.map(Op.descriptor))),
		("no_auto_approve", JsonText.array(ops.keep_if(Op.is_no_auto_approve).map(|op| JsonText.str(Op.name(op))))),
		("operator", JsonText.array(ops.keep_if(Op.is_operator).map(|op| JsonText.str(Op.name(op))))),
		("http", JsonText.array(ops.keep_oks(Op.http_json))),
		("context", JsonText.array(ops.keep_oks(Op.context_json))),
		("live", JsonText.array(ops.keep_oks(Op.live_json))),
		("every", JsonText.array(ops.keep_oks(Op.every_json))),
		("trace", JsonText.array(ops.keep_oks(Op.trace_json))),
		("calls", JsonText.array(ops.keep_oks(Op.calls_json))),
		("renames", JsonText.array(ops.keep_oks(Op.renames_json))),
		("indexes", JsonText.array(List.join(ops.map(Op.indexes_json)))),
		("sources", JsonText.array(sources.map(Source.descriptor))),
		("migrations", JsonText.array(migrations.map(Migration.descriptor))),
		("problems", JsonText.array(List.concat(Op.check(ops), Source.check(sources)).map(JsonText.str))),
	])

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

## Source name, event JSON -> queries JSON, or error JSON.
ingest_load_for_host : Str, Str -> Str
ingest_load_for_host = |name, event|
	match sources.find_first(|s| Source.name(s) == name) {
		Ok(source) => Source.load(source, event)
		Err(NotFound) => unknown_source(name)
	}

## Source name, event JSON, loaded JSON -> effects JSON, or error JSON.
ingest_for_host : Str, Str, Str -> Str
ingest_for_host = |name, event, loaded|
	match sources.find_first(|s| Source.name(s) == name) {
		Ok(source) => Source.ingest(source, event, loaded)
		Err(NotFound) => unknown_source(name)
	}

## Migration name, stored row JSON -> the new row, none to delete it, or error JSON.
migrate_for_host : Str, Str -> Str
migrate_for_host = |name, row|
	match migrations.find_first(|m| Migration.name(m) == name) {
		Ok(m) => Migration.change(m, row)
		Err(NotFound) => JsonText.object([("ok", "false"), ("error", JsonText.object([("title", JsonText.str("No migration named ${name}"))]))])
	}

unknown_source : Str -> Str
unknown_source = |name| JsonText.object([("ok", "false"), ("error", JsonText.object([("code", JsonText.str("unknown_source")), ("title", JsonText.str("No source named ${name}"))]))])

find : Str -> Try(Op, [NotFound])
find = |name| ops.find_first(|op| Op.name(op) == name)

unknown_op : Str -> Str
unknown_op = |name| JsonText.object([("ok", "false"), ("error", JsonText.object([("code", JsonText.str("unknown_op")), ("title", JsonText.str("No operation named ${name}"))]))])
