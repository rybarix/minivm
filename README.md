# minivm

minivm is runtime designed to execute untrusted/malicious bytecode securely.

minivm can be targeted by trusted or untrusted compilers.
The malicious bytecode must trap the VM without causing any harm to the host.

Think of running user code directly on your servers without bringing entire docker et al. with you.

## Design Philosophy

In no particular order.

- Assume malicious code being executed
- It is impossible to access any host owned data via pointers/references
- Limit CPU, Memory and IO acceess and capabilities
- Deny by default
- Host shouldn't need to use any other type of security mechanism in place (cgroups, etc.)

## Current state

This is 2nd rewrite since I got the idea and there is 3rd rewrite in progress.

There is design for virtual FS that will provide access to the filesystem where host chooses what to expose safely
without bringing entire OS stack into the mix.

**Why not WASM?**

WASM needs similar guarantees as minivm in terms of memory safety but minivm wants to bring features about limiting the execution with CPU fuel, memory tracking backed-in into the runtime so host programs don't need additional dependencies to manage that.

## Learnings

Initial design started as variable-length bytecode but I realized really soon how much of a headache it is when you want to verify the bytecode jumps before running. Fixed instruction set is easier to write and easier to reason about because fetching the instruction is a simple array lookup.

What's still not decided is types and how many native types to support. The current design leans more towards JVM implementation where specialized instructions for each numeric type exists.

Current design aims to be flexible hence the `Value` type which is tagged union. We'll see how much performance cost this incurs. But having flexible _Value_ type allowed me to iterate more quickly.

## What's next?

There will be new version of minivm so we can start messing around building compilers for it and prototyping new languages.

Bindings generation, so it can be across multiple host languages.
