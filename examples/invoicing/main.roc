app [ops] { pf: platform "../../platform/main.roc" }

import pf.Op

ops : List(Op)
ops = [
	Op.define({
		name: "invoice.create",
		doc: "Create a draft invoice for an existing customer. Amounts are integer cents.",
	}),
]

expect ops.len() == 1
