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

## Every op descriptor as JSON. Called once by the host at startup.
## M1: a constant; M2 derives it from `ops`.
describe_for_host : {} -> Str
describe_for_host = |{}| "{\"galdr\":\"0.1.0\",\"agent_contract\":\"0.1\",\"ops\":[]}"

## Op name and input JSON -> queries JSON, or error JSON. Implemented in M2.
load_for_host : Str, Str -> Str
load_for_host = |_op, _input| not_implemented

## Op name, input JSON and loaded JSON -> decision JSON. Implemented in M2.
decide_for_host : Str, Str, Str -> Str
decide_for_host = |_op, _input, _loaded| not_implemented

not_implemented : Str
not_implemented = "{\"ok\":false,\"error\":{\"code\":\"internal\",\"title\":\"Not implemented yet\"}}"
