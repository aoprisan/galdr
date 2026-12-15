## An operation: the single declaration every agent-facing artifact is generated from.
## M1 placeholder; M2 makes `define` generic over input, output and error types.
Op := { name : Str, doc : Str }.{
	define : { name : Str, doc : Str } -> Op
	define = |decl| { name: decl.name, doc: decl.doc }
}
