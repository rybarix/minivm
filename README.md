# minivm

minivm is runtime designed to execute untrusted/malicious bytecode securely.

minivm can be targeted by trusted or untrusted compilers.
The malicious bytecode must trap the VM without causing any harm to the host.

Think of running user code directly on your servers without bringing entire docker et al. with you.

## Dev

To run C bindings example:

`$ zig build test-c`

Zig version is new beginning.

## Design Philosophy

In no particular order.

- Assume malicious code being executed
- It is impossible to access any host owned data via pointers/references
- Limit CPU, Memory and IO acceess and capabilities
- Deny by default
- Host shouldn't need to use any other type of security mechanism in place (cgroups, etc.)
