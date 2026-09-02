## Symbols

**COMPOSITE_CLONE_MAX_DEPTH**

Shared depth budget for Object and Array recursive clone/traversal, so
a mixed graph (array of objects of arrays...) is bounded once, not
double-budgeted per composite type. Also what stops a cyclic value
(obj.self = obj, arr[0] = arr) from overflowing the host's call stack.
