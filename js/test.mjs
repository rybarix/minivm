// Tests for minivm.mjs on the wasm build. Run with `zig build test-js`,
// which runs `node js/test.mjs <path to minivm.wasm>`.

import { test } from "node:test";
import assert from "node:assert/strict";
import { loadMiniVm, encodeModule, ins, MiniVmTrap, MiniVmError, GuestFunction } from "./minivm.mjs";

const wasmPath = process.argv[2];
if (!wasmPath) throw new Error("usage: node js/test.mjs <minivm.wasm> (or `zig build test-js`)");
const minivm = await loadMiniVm(wasmPath);
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

/** One function, no arguments, `returnCount` results. */
function program(code, { constants = [], imports = [], strings = [], locals = 0, maxOperands = 4, returnCount = 1 } = {}) {
  return encodeModule({
    code,
    constants,
    imports,
    strings,
    functions: [{ entryIp: 0, arity: 0, returnCount, locals, maxOperands }],
  });
}

// r = fetch([7]), return r[0] + r[1]
const fetchProgram = program(
  [
    ins("array_new", 1), ins("dup"), ins("push_const", 0), ins("array_push"), ins("call_import", 0),
    ins("store_local", 0), ins("load_local", 0), ins("push_const", 1), ins("array_get"),
    ins("load_local", 0), ins("push_const", 2), ins("array_get"), ins("add"), ins("ret"),
  ],
  { constants: [7, 0, 1], imports: [{ name: "app.fetch", arity: 1, returnCount: 1 }], locals: 1 },
);

test("a host function answers right away", async () => {
  const vm = minivm.createVm({
    host: { "app.add": (a, b) => a + b },
  });
  vm.load(program([ins("push_const", 0), ins("push_const", 1), ins("call_import", 0), ins("ret")], {
    constants: [2, 40],
    imports: [{ name: "app.add", arity: 2, returnCount: 1 }],
  }));
  assert.deepEqual(await vm.run(), [42]);
  vm.dispose();
});

test("an async host function suspends the guest until it resolves", async () => {
  const seen = [];
  const vm = minivm.createVm({
    host: {
      "app.fetch": async (request) => {
        seen.push(request); // arrays arrive copied out of the guest
        await sleep(5);
        return [request[0], 100]; // and go back in as a new guest array
      },
    },
  });
  vm.load(fetchProgram);
  assert.deepEqual(await vm.run(), [107]);
  assert.deepEqual(seen, [[7]]);
  vm.dispose();
});

test("many VMs wait on I/O at once", async () => {
  const delays = [30, 10, 20];
  const order = [];
  const vms = delays.map((ms, i) =>
    minivm.createVm({
      host: {
        "app.fetch": async (request) => {
          await sleep(ms);
          order.push(i);
          return [request[0], i * 1000];
        },
      },
    }),
  );
  for (const vm of vms) vm.load(fetchProgram);

  const results = await Promise.all(vms.map((vm) => vm.run()));
  assert.deepEqual(results, [[7], [1007], [2007]]);
  assert.deepEqual(order, [1, 2, 0]); // finished in delay order, not start order
  for (const vm of vms) vm.dispose();
});

test("a failure the guest handles is a value, not a trap", async () => {
  // ok, value = fetch(), return value if ok else -value
  const vm = minivm.createVm({ host: { "app.fetch": async () => [false, 404] } });
  vm.load(program(
    [
      ins("call_import", 0), ins("store_local", 1), ins("store_local", 0), // ok, value
      ins("load_local", 0), ins("if_false_goto", 2), ins("load_local", 1), ins("ret"),
      ins("push_const", 0), ins("load_local", 1), ins("sub"), ins("ret"), // 0 - value
    ],
    { constants: [0], imports: [{ name: "app.fetch", arity: 0, returnCount: 2 }], locals: 2 },
  ));
  assert.deepEqual(await vm.run(), [-404]);
  vm.dispose();
});

test("a throwing or rejecting host function ends the run with HostError", async () => {
  for (const fn of [
    () => { throw new Error("boom"); },
    async () => { await sleep(1); throw new Error("boom"); },
  ]) {
    const vm = minivm.createVm({ host: { "app.fetch": fn } });
    vm.load(fetchProgram);
    await assert.rejects(vm.run(), (e) => {
      assert.ok(e instanceof MiniVmTrap);
      assert.equal(e.trap, "HostError");
      assert.equal(e.ip, 4); // the call_import
      assert.equal(e.cause.message, "boom");
      return true;
    });
    vm.dispose();
  }
});

test("fuel stops an endless loop", async () => {
  const vm = minivm.createVm({ fuel: 1000 });
  vm.load(program([ins("goto", -1)], { returnCount: 0 }));
  await assert.rejects(vm.run(), (e) => e instanceof MiniVmTrap && e.trap === "OutOfFuel");
  assert.equal(vm.fuel, 0n);
  vm.dispose();
});

test("the GC lets a guest allocate far more than its heap", async () => {
  // for (i = 0, i < 2000, i += 1) array_new(4) and drop it, then return i
  for (const gcStress of [false, true]) {
    const vm = minivm.createVm({ memory: 4096, gcStress });
    vm.load(program(
      [
        ins("push_const", 0), ins("store_local", 0),
        ins("load_local", 0), ins("push_const", 1), ins("lt"), ins("if_false_goto", 7),
        ins("array_new", 4), ins("drop"),
        ins("load_local", 0), ins("push_const", 2), ins("add"), ins("store_local", 0),
        ins("goto", -11),
        ins("load_local", 0), ins("ret"),
      ],
      { constants: [0, 2000, 1], locals: 1 },
    ));
    assert.deepEqual(await vm.run(), [2000]);
    assert.ok(vm.gcRuns > 0, `gcStress=${gcStress}: no collection ran`);
    vm.dispose();
  }
});

test("values cross the boundary intact", async () => {
  const identity = (x) => x;
  const vm = minivm.createVm({ host: { "app.identity": identity } });
  vm.load(program([ins("push_const", 0), ins("call_import", 0), ins("ret")], {
    constants: [2n ** 62n],
    imports: [{ name: "app.identity", arity: 1, returnCount: 1 }],
  }));
  assert.deepEqual(await vm.run(), [2n ** 62n]); // beyond 2^53: a BigInt
  vm.dispose();

  // Nested arrays and every scalar, through a host round trip.
  const nested = [1, -2.5, true, null, [3, [4]], []];
  const vm2 = minivm.createVm({ host: { "app.make": () => nested, "app.identity": (a) => a } });
  vm2.load(program([ins("call_import", 0), ins("call_import", 1), ins("len"), ins("ret")], {
    imports: [{ name: "app.make", arity: 0, returnCount: 1 }, { name: "app.identity", arity: 1, returnCount: 1 }],
  }));
  assert.deepEqual(await vm2.run(), [6]);
  vm2.dispose();
});

test("runs again, and refuses a second run while one is suspended", async () => {
  let release;
  const vm = minivm.createVm({ host: { "app.fetch": () => new Promise((r) => { release = r; }) } });
  vm.load(fetchProgram);

  const first = vm.run();
  await assert.rejects(vm.run(), (e) => e instanceof MiniVmError && e.code === "NotReady");
  release([1, 2]);
  assert.deepEqual(await first, [3]);

  vm.setHost({ "app.fetch": async () => [10, 20] });
  assert.deepEqual(await vm.run(), [30]); // a finished VM runs again
  vm.dispose();
});

test("a malformed module is rejected", () => {
  const vm = minivm.createVm();
  const bytes = fetchProgram.slice();
  bytes[0] = 0x58; // 'X'
  assert.throws(() => vm.load(bytes), (e) => e instanceof MiniVmError && e.code === "BadMagic");
  assert.throws(() => vm.load(fetchProgram.subarray(0, 30)), (e) => e.code === "Truncated");
  vm.dispose();
});

test("a suspended run owns the VM: reset and load are refused", async () => {
  let release;
  const vm = minivm.createVm({ host: { "app.fetch": () => new Promise((r) => { release = r; }) } });
  vm.load(fetchProgram);
  const first = vm.run();
  assert.throws(() => vm.reset(), (e) => e instanceof MiniVmError && e.code === "NotReady");
  assert.throws(() => vm.load(fetchProgram), (e) => e instanceof MiniVmError && e.code === "NotReady");
  release([1, 2]);
  assert.deepEqual(await first, [3]); // the run went on undisturbed
  vm.reset(); // and once it's over, both work
  vm.load(fetchProgram);
  vm.dispose();
});

test("a host function can't reset, load or dispose its own VM", async () => {
  for (const act of [(vm) => vm.reset(), (vm) => vm.load(fetchProgram), (vm) => vm.dispose()]) {
    const vm = minivm.createVm();
    vm.setHost({ "app.fetch": () => { act(vm); return [0, 0]; } });
    vm.load(fetchProgram);
    await assert.rejects(vm.run(), (e) => {
      assert.equal(e.trap, "HostError");
      assert.equal(e.cause.code, "NotReady");
      return true;
    });
    vm.dispose();
  }
});

test("dispose ends a suspended run, and disposing twice does nothing", async () => {
  let release;
  const vm = minivm.createVm({ host: { "app.fetch": () => new Promise((r) => { release = r; }) } });
  vm.load(fetchProgram);
  const run = vm.run();
  vm.dispose();
  vm.dispose();
  assert.equal(vm.state, "disposed");
  release([1, 2]);
  await assert.rejects(run, (e) => e instanceof MiniVmError && e.code === "Disposed");
  assert.throws(() => vm.load(fetchProgram), (e) => e.code === "Disposed");
});

test("each VM has its own wasm memory", () => {
  const a = minivm.createVm();
  const b = minivm.createVm();
  assert.notEqual(a.rt.memory, b.rt.memory);
  a.dispose();
  b.dispose();
});

test("anything escaping the wasm code crashes that VM only", async () => {
  const add = program([ins("push_const", 0), ins("push_const", 1), ins("add"), ins("ret")], { constants: [2, 40] });
  const other = minivm.createVm();
  other.load(add);
  const vm = minivm.createVm({ host: { "app.fetch": () => [0, 0] } });
  vm.load(fetchProgram);
  const boom = new Error("boom");
  // What the wrapper does if its own code throws on the way out of wasm
  // (a stack overflow, say). The guest is mid-instruction when it unwinds.
  vm._hostCall = () => { throw boom; };
  await assert.rejects(vm.run(), (e) => e instanceof MiniVmError && e.code === "Crashed" && e.cause === boom);
  assert.equal(vm.state, "crashed");
  await assert.rejects(vm.run(), (e) => e instanceof MiniVmError && e.code === "Crashed");
  for (const use of [() => vm.load(add), () => vm.reset(), () => vm.fuel, () => vm.chargeFuel(1), () => vm.imports]) {
    assert.throws(use, (e) => e instanceof MiniVmError && e.code === "Crashed");
  }
  assert.deepEqual(await other.run(), [42]);
  vm.dispose();
  assert.equal(vm.state, "disposed");
  other.dispose();
});

test("a host function that crashes its VM stops the guest", async () => {
  const vm = minivm.createVm({
    host: {
      "app.fetch": () => {
        vm.rt.crash = new Error("simulated trap"); // as if a nested export call trapped
        return [0, 0];
      },
    },
  });
  vm.load(fetchProgram);
  await assert.rejects(vm.run(), (e) => e.code === "Crashed" && e.cause.message === "simulated trap");
  assert.equal(vm.state, "crashed");
  vm.dispose();
});

test("fuel is a u64: unlimited by default, checked when set", async () => {
  const vm = minivm.createVm();
  assert.equal(vm.fuel, 2n ** 64n - 1n);
  vm.fuel = 10;
  assert.equal(vm.fuel, 10n);
  vm.fuel = Infinity;
  assert.equal(vm.fuel, 2n ** 64n - 1n);
  for (const bad of [-1, 1.5, NaN, 2n ** 64n, "5"]) {
    assert.throws(() => { vm.fuel = bad; }, RangeError);
  }
  vm.dispose();
});

test("sizes must be u32s", () => {
  assert.throws(() => minivm.createVm({ memory: 2 ** 32 + 64 }), RangeError); // used to wrap to 64
  assert.throws(() => minivm.createVm({ stackSize: -1 }), RangeError);
  // The largest region: the buffer size saturates and the allocation fails.
  assert.throws(() => minivm.createVm({ memory: 2 ** 32 - 1 }), (e) => e.code === "OutOfMemory");
});

test("pointers above 2 GiB of wasm memory work", async () => {
  // A wasm32 pointer at or above 2^31 reaches JS as a negative i32. Once
  // the memory is past 2 GiB, the wrapper's own allocations (the module,
  // strings going in) land up there.
  const vm = minivm.createVm({ host: { "app.echo": (s) => s + "!" } });
  vm.rt.memory.grow(2 ** 15); // 2 GiB of 64 KiB pages
  const p = vm.rt.alloc(1);
  assert.ok(p >= 2 ** 31);
  vm.x.minivm_free(p, 1);
  // fn(s) { return echo(s) }
  vm.load(encodeModule({
    code: [ins("load_local", 0), ins("call_import", 0), ins("ret")],
    imports: [{ name: "app.echo", arity: 1, returnCount: 1 }],
    functions: [{ entryIp: 0, arity: 1, returnCount: 1, maxOperands: 1 }],
  }));
  assert.deepEqual(await vm.run(0, ["hi"]), ["hi!"]);
  vm.dispose();
});

test("arrays cross run as arguments and results", async () => {
  // fn(a, b) { return [b, a], len(a) }, run twice on the same heap
  for (const gcStress of [false, true]) {
    const vm = minivm.createVm({ memory: 4096, gcStress });
    vm.load(encodeModule({
      code: [
        ins("array_new", 2), ins("store_local", 2),
        ins("load_local", 2), ins("load_local", 1), ins("array_push"),
        ins("load_local", 2), ins("load_local", 0), ins("array_push"),
        ins("load_local", 2), ins("load_local", 0), ins("len"), ins("ret"),
      ],
      functions: [{ entryIp: 0, arity: 2, returnCount: 2, locals: 3, maxOperands: 3 }],
    }));
    for (let i = 0; i < 2; i++) {
      assert.deepEqual(await vm.run(0, [[1, [2.5, null]], "x".length]), [[1, [1, [2.5, null]]], 2]);
    }
    vm.dispose();
  }
});

test("host functions bind by import name", async () => {
  const vm = minivm.createVm();
  vm.load(program([ins("call_import", 0), ins("call_import", 1), ins("sub"), ins("ret")], {
    imports: [{ name: "app.ten", arity: 0, returnCount: 1 }, { name: "app.three", arity: 0, returnCount: 1 }],
  }));
  assert.deepEqual(vm.imports, [
    { name: "app.ten", arity: 0, returnCount: 1 },
    { name: "app.three", arity: 0, returnCount: 1 },
  ]);

  // Order doesn't matter, extra functions are ignored, missing ones are named.
  vm.setHost({ "app.three": () => 3, "app.unused": () => 0 });
  await assert.rejects(vm.run(), (e) => e.code === "ImportMismatch" && /app\.ten/.test(e.message));
  vm.setHost({ "app.three": () => 3, "app.ten": () => 10 });
  assert.deepEqual(await vm.run(), [7]);

  // std. belongs to the VM: a host can't provide it, and a module can't
  // import a builtin the VM doesn't have.
  assert.throws(() => vm.setHost({ "std.string.len": () => 0 }), TypeError);
  for (const [name, code] of [["std.nope", "UnknownBuiltin"], ["nodots", "InvalidImport"], ["a.b-c", "InvalidImport"]]) {
    assert.throws(() => vm.load(program([ins("ret")], { returnCount: 0, imports: [{ name, arity: 0, returnCount: 0 }] })),
      (e) => e instanceof MiniVmError && e.code === code, name);
  }
  vm.dispose();
});

test("host functions charge fuel for their work", async () => {
  const vm = minivm.createVm();
  vm.setHost({ "app.work": (n) => (vm.chargeFuel(n), n) });
  vm.load(program([ins("push_const", 0), ins("call_import", 0), ins("ret")], {
    constants: [100],
    imports: [{ name: "app.work", arity: 1, returnCount: 1 }],
  }));
  vm.fuel = 103; // 3 instructions + 100
  assert.deepEqual(await vm.run(), [100]);
  assert.equal(vm.fuel, 0n);

  vm.fuel = 102;
  await assert.rejects(vm.run(), (e) => e instanceof MiniVmTrap && e.trap === "OutOfFuel" && e.ip === 2);
  assert.equal(vm.chargeFuel(1), false);
  vm.dispose();
});

test("builtins need no host function and mix with host ones", async () => {
  // return std.math.abs(app.get()) + len(std.array.slice(app.list(), 1, -1))
  const vm = minivm.createVm({ host: { "app.get": () => -40, "app.list": () => [1, 2, 3, 4] } });
  vm.load(program(
    [
      ins("call_import", 0), ins("call_import", 1),
      ins("call_import", 2), ins("push_const", 0), ins("push_const", 1), ins("call_import", 3), ins("len"),
      ins("add"), ins("ret"),
    ],
    {
      constants: [1, -1],
      imports: [
        { name: "app.get", arity: 0, returnCount: 1 },
        { name: "std.math.abs", arity: 1, returnCount: 1 },
        { name: "app.list", arity: 0, returnCount: 1 },
        { name: "std.array.slice", arity: 3, returnCount: 1 },
      ],
    },
  ));
  assert.deepEqual(await vm.run(), [42]);

  // A builtin's trap is the guest's own, not a HostError.
  vm.setHost({ "app.get": () => true, "app.list": () => [] });
  await assert.rejects(vm.run(), (e) => e instanceof MiniVmTrap && e.trap === "TypeMismatch" && e.ip === 1);

  // Wrong signature for a builtin: refused at load.
  assert.throws(() => vm.load(program([ins("ret")], {
    returnCount: 0,
    imports: [{ name: "std.math.abs", arity: 2, returnCount: 1 }],
  })), (e) => e.code === "UnknownBuiltin");
  vm.dispose();
});

test("strings cross the boundary as UTF-8", async () => {
  // greet(name) = "héllo, " + name + "!" + app.suffix(name), and its length
  const vm = minivm.createVm({ host: { "app.suffix": (name) => ` (${name.length})` } });
  vm.load(encodeModule({
    code: [
      ins("push_string", 0), ins("load_local", 0), ins("concat"), ins("push_string", 1), ins("concat"),
      ins("load_local", 0), ins("call_import", 0), ins("concat"),
      ins("dup"), ins("len"), ins("ret"),
    ],
    functions: [{ entryIp: 0, arity: 1, returnCount: 2, locals: 1, maxOperands: 3 }],
    imports: [{ name: "app.suffix", arity: 1, returnCount: 1 }],
    strings: ["héllo, ", "!"],
  }));
  const [greeting, length] = await vm.run(0, ["wörld 😀"]);
  assert.equal(greeting, "héllo, wörld 😀! (8)"); // the host saw .length 8: 😀 is 2 UTF-16 units
  assert.equal(length, 19); // the guest counts code points: 😀 is 1
  assert.equal(greeting.length, 20);

  // Strings inside arrays, both ways.
  const vm2 = minivm.createVm({ host: { "app.echo": (x) => x } });
  vm2.load(encodeModule({
    code: [ins("load_local", 0), ins("call_import", 0), ins("ret")],
    functions: [{ entryIp: 0, arity: 1, returnCount: 1, locals: 1, maxOperands: 1 }],
    imports: [{ name: "app.echo", arity: 1, returnCount: 1 }],
  }));
  assert.deepEqual(await vm2.run(0, [["a", ["ü", ""], 1]]), [["a", ["ü", ""], 1]]);
  vm.dispose();
  vm2.dispose();
});

test("string builtins and comparisons", async () => {
  // [std.string.index_of(s, "ö"), std.string.slice(s, -2, 99), s == "wörld 😀", from_int(-7)]
  const vm = minivm.createVm();
  vm.load(encodeModule({
    code: [
      ins("load_local", 0), ins("push_string", 0), ins("call_import", 0),
      ins("load_local", 0), ins("push_const", 0), ins("push_const", 1), ins("call_import", 1),
      ins("load_local", 0), ins("push_string", 1), ins("eq"),
      ins("push_const", 2), ins("call_import", 2),
      ins("ret"),
    ],
    functions: [{ entryIp: 0, arity: 1, returnCount: 4, locals: 1, maxOperands: 6 }],
    constants: [-2, 99, -7],
    imports: [
      { name: "std.string.index_of", arity: 2, returnCount: 1 },
      { name: "std.string.slice", arity: 3, returnCount: 1 },
      { name: "std.string.from_int", arity: 1, returnCount: 1 },
    ],
    strings: ["ö", "wörld 😀"],
  }));
  assert.deepEqual(await vm.run(0, ["wörld 😀"]), [1, " 😀", true, "-7"]);
  vm.dispose();
});

test("maps cross the boundary: guest maps as Maps, Maps and objects as maps", async () => {
  // fn(m) { m["seen"] = true, return m, len(m), m["n"], keys(m) }
  const vm = minivm.createVm({ host: { "app.identity": (x) => x } });
  vm.load(encodeModule({
    code: [
      ins("load_local", 0), ins("push_string", 0), ins("push_const", 0), ins("map_set"),
      ins("load_local", 0), ins("call_import", 0),
      ins("load_local", 0), ins("len"),
      ins("load_local", 0), ins("push_string", 1), ins("map_get"),
      ins("load_local", 0), ins("call_import", 1),
      ins("ret"),
    ],
    functions: [{ entryIp: 0, arity: 1, returnCount: 4, locals: 1, maxOperands: 6 }],
    constants: [true],
    imports: [
      { name: "app.identity", arity: 1, returnCount: 1 },
      { name: "std.map.keys", arity: 1, returnCount: 1 },
    ],
    strings: ["seen", "n"],
  }));

  // A plain object goes in with string keys, and comes out as a Map.
  const [m, n, value, keys] = await vm.run(0, [{ n: 1, nested: { list: [1, "two"] } }]);
  assert.ok(m instanceof Map);
  assert.deepEqual([...m.keys()], ["n", "nested", "seen"]); // insertion order
  assert.deepEqual(m.get("nested"), new Map([["list", [1, "two"]]]));
  assert.equal(n, 3);
  assert.equal(value, 1);
  assert.deepEqual(keys, ["n", "nested", "seen"]);

  // A Map keeps its key types: 1 and "1" are different keys.
  const [m2] = await vm.run(0, [new Map([[1, "int"], ["1", "str"], [null, "nil"]])]);
  assert.deepEqual([...m2], [[1, "int"], ["1", "str"], [null, "nil"], ["seen", true]]);

  // { float: x } is still a float, and cycles are refused going in.
  const [m3] = await vm.run(0, [{ f: { float: 2 } }]);
  assert.equal(m3.get("f"), 2);
  const cyclic = {};
  cyclic.self = cyclic;
  await assert.rejects(vm.run(0, [cyclic]), /cyclic/);
  vm.dispose();
});

test("a guest map that contains itself comes out as a cycle", async () => {
  // m = {}, m["self"] = m, return m
  const vm = minivm.createVm();
  vm.load(encodeModule({
    code: [ins("map_new"), ins("store_local", 0), ins("load_local", 0), ins("push_string", 0), ins("load_local", 0), ins("map_set"), ins("load_local", 0), ins("ret")],
    functions: [{ entryIp: 0, arity: 0, returnCount: 1, locals: 1, maxOperands: 3 }],
    strings: ["self"],
  }));
  const [m] = await vm.run();
  assert.equal(m.get("self"), m);
  vm.dispose();
});

test("map keys that only one side tells apart throw instead of losing an entry", async () => {
  // Going in: JS keeps 1 and 1n apart, the guest doesn't. Same for two float boxes.
  const vm = minivm.createVm();
  vm.load(encodeModule({
    code: [ins("load_local", 0), ins("len"), ins("ret")],
    functions: [{ entryIp: 0, arity: 1, returnCount: 1, locals: 1, maxOperands: 1 }],
  }));
  await assert.rejects(vm.run(0, [new Map([[1, "a"], [1n, "b"]])]), (e) => e instanceof TypeError && /collide in the guest/.test(e.message));
  await assert.rejects(vm.run(0, [new Map([[{ float: 1 }, "a"], [{ float: 1 }, "b"]])]), /collide in the guest/);
  assert.deepEqual(await vm.run(0, [new Map([[1, "a"], [{ float: 1 }, "b"]])]), [2]); // int and float: distinct in both

  // Coming out: guest 1 and 1.0 are different keys, JS can't tell them apart.
  // m = {}, m[1] = 1, m[1.0] = 2, return m
  vm.load(encodeModule({
    code: [
      ins("map_new"), ins("store_local", 0),
      ins("load_local", 0), ins("push_const", 0), ins("push_const", 0), ins("map_set"),
      ins("load_local", 0), ins("push_const", 1), ins("push_const", 1), ins("map_set"),
      ins("load_local", 0), ins("ret"),
    ],
    functions: [{ entryIp: 0, arity: 0, returnCount: 1, locals: 1, maxOperands: 3 }],
    constants: [1, { float: 1 }],
  }));
  await assert.rejects(vm.run(), (e) => e instanceof TypeError && /collide in JavaScript/.test(e.message));
  vm.dispose();
});

test("maps nest as keys and values, and the remaining collisions throw", async () => {
  const vm = minivm.createVm({ host: { "app.identity": (x) => x } });
  vm.load(encodeModule({
    code: [ins("load_local", 0), ins("call_import", 0), ins("ret")],
    functions: [{ entryIp: 0, arity: 1, returnCount: 1, locals: 1, maxOperands: 1 }],
    imports: [{ name: "app.identity", arity: 1, returnCount: 1 }],
  }));

  // Maps and arrays as keys and values, several levels deep, through a host
  // call and back: every conversion reuses the same scratch slots.
  const inner = new Map([["deep", [1, new Map([[2, "two"]])]]]);
  const keyArray = [1, 2];
  const input = new Map([[keyArray, inner], [inner, "map as key"], ["list", [new Map([["x", 1]]), []]]]);
  const [out] = await vm.run(0, [input]);
  const entries = [...out];
  assert.equal(entries.length, 3);
  assert.deepEqual(entries[0][0], [1, 2]); // a copy, so compare by value
  assert.deepEqual(entries[0][1], inner);
  assert.deepEqual(entries[1][0], inner);
  assert.equal(entries[1][1], "map as key");
  assert.deepEqual(out.get("list"), [new Map([["x", 1]]), []]);

  // Lone surrogates both become U+FFFD going in: a collision.
  await assert.rejects(vm.run(0, [new Map([["\uD800", 1], ["\uDC00", 2]])]), /collide in the guest/);
  vm.dispose();

  // Coming out: guest 0 and -0.0 are different keys, JS Map's aren't.
  const vm2 = minivm.createVm();
  vm2.load(encodeModule({
    code: [
      ins("map_new"), ins("store_local", 0),
      ins("load_local", 0), ins("push_const", 0), ins("push_const", 0), ins("map_set"),
      ins("load_local", 0), ins("push_const", 1), ins("push_const", 1), ins("map_set"),
      ins("load_local", 0), ins("ret"),
    ],
    functions: [{ entryIp: 0, arity: 0, returnCount: 1, locals: 1, maxOperands: 3 }],
    constants: [0, { float: -0 }],
  }));
  await assert.rejects(vm2.run(), /collide in JavaScript/);
  vm2.dispose();
});

test("closures: a counter in a cell, and closures stay inside the guest", async () => {
  // c = closure(counter, [cell(0)]), return c(), c()
  // counter(self): v = cell.get() + 1, cell.set(v), return v
  const vm = minivm.createVm();
  vm.load(encodeModule({
    code: [
      ins("push_const", 0), ins("cell_new"), ins("make_closure", 1), ins("store_local", 0),
      ins("load_local", 0), ins("call_closure", 0),
      ins("load_local", 0), ins("call_closure", 0),
      ins("ret"),
      // counter, at 9
      ins("load_capture", 0), ins("cell_get"), ins("push_const", 1), ins("add"), ins("store_local", 1),
      ins("load_capture", 0), ins("load_local", 1), ins("cell_set"),
      ins("load_local", 1), ins("ret"),
    ],
    functions: [
      { entryIp: 0, arity: 0, returnCount: 2, locals: 1, maxOperands: 3 },
      { entryIp: 9, arity: 1, returnCount: 1, locals: 2, maxOperands: 3, captures: 1 },
    ],
    constants: [0, 1],
  }));
  assert.deepEqual(await vm.run(), [1, 2]);

  // Returning a cell: refused with a clear error.
  vm.load(encodeModule({
    code: [ins("push_const", 0), ins("cell_new"), ins("ret")],
    functions: [{ entryIp: 0, arity: 0, returnCount: 1, locals: 0, maxOperands: 1 }],
    constants: [0],
  }));
  await assert.rejects(vm.run(), (e) => e instanceof TypeError && /cell can't leave/.test(e.message));

  // Passing a cell to a host function: the host never sees it, and the run
  // ends with HostError.
  let called = false;
  vm.setHost({ "app.take": () => { called = true; } });
  vm.load(encodeModule({
    code: [ins("push_const", 0), ins("cell_new"), ins("call_import", 0), ins("ret")],
    functions: [{ entryIp: 0, arity: 0, returnCount: 0, locals: 0, maxOperands: 1 }],
    constants: [0],
    imports: [{ name: "app.take", arity: 1, returnCount: 0 }],
  }));
  await assert.rejects(vm.run(), (e) => {
    assert.ok(e instanceof MiniVmTrap);
    assert.equal(e.trap, "HostError");
    assert.ok(e.cause instanceof TypeError);
    return true;
  });
  assert.equal(called, false);

  // Fields that don't fit the format throw instead of wrapping.
  assert.throws(() => encodeModule({ functions: [{ entryIp: 0, arity: 1, returnCount: 0, maxOperands: 0, captures: 70000 }] }), RangeError);
  vm.dispose();
});

// main: app.on("tick", counter closure), app.on("echo", echo closure)
// counter(self, step): cell += step, return cell
// echo(self, x): return x
// garbage(): allocates, so runs collect
const handlerModule = encodeModule({
  code: [
    ins("push_string", 0), ins("push_const", 0), ins("cell_new"), ins("make_closure", 1), ins("call_import", 0),
    ins("push_string", 1), ins("make_closure", 2), ins("call_import", 0), ins("ret"),
    // counter, at 9
    ins("load_capture", 0), ins("cell_get"), ins("load_local", 1), ins("add"), ins("store_local", 2),
    ins("load_capture", 0), ins("load_local", 2), ins("cell_set"), ins("load_local", 2), ins("ret"),
    // echo, at 19
    ins("load_local", 1), ins("ret"),
    // garbage, at 21
    ins("array_new", 64), ins("drop"), ins("ret"),
    // trap, at 24: 1 / 0
    ins("push_const", 1), ins("push_const", 0), ins("div"), ins("ret"),
  ],
  functions: [
    { entryIp: 0, arity: 0, returnCount: 0, locals: 0, maxOperands: 3 },
    { entryIp: 9, arity: 2, returnCount: 1, locals: 3, maxOperands: 3, captures: 1 },
    { entryIp: 19, arity: 2, returnCount: 1, locals: 2, maxOperands: 1 },
    { entryIp: 21, arity: 0, returnCount: 0, locals: 0, maxOperands: 1 },
    { entryIp: 24, arity: 0, returnCount: 1, locals: 0, maxOperands: 2 },
  ],
  constants: [0, 1],
  strings: ["tick", "echo"],
  imports: [{ name: "app.on", arity: 2, returnCount: 0 }],
});

function handlerVm(options = {}) {
  const handlers = new Map();
  const vm = minivm.createVm({ memory: 8192, ...options, host: { "app.on": (name, fn) => { handlers.set(name, fn); } } });
  vm.load(handlerModule);
  return { vm, handlers };
}

test("guest functions: the host keeps handlers and calls them later", async () => {
  for (const gcStress of [false, true]) {
    const { vm, handlers } = handlerVm({ gcStress });
    await vm.run();
    const tick = handlers.get("tick");
    assert.ok(tick instanceof GuestFunction);
    assert.deepEqual(await tick.call(1), [1]);
    await vm.run(3); // garbage, then collections
    assert.deepEqual(await tick.call(10), [11]); // the cell lived on
    assert.deepEqual(await vm.call(tick, [100]), [111]);
    if (gcStress) assert.ok(vm.gcRuns > 0);

    // A GuestFunction goes back in as the closure it is.
    const echo = handlers.get("echo");
    const [same] = await echo.call(tick);
    assert.ok(same instanceof GuestFunction && same !== tick);
    assert.deepEqual(await same.call(1), [112]);
    vm.dispose();
  }
});

test("guest functions: release, reset, reload and traps end them", async () => {
  const { vm, handlers } = handlerVm();
  await vm.run();
  const tick = handlers.get("tick");
  tick.release();
  tick.release(); // twice does nothing
  assert.ok(tick.released);
  await assert.rejects(tick.call(1), (e) => e instanceof MiniVmError && e.code === "InvalidPin");

  await vm.run();
  const echo = handlers.get("echo");
  await assert.rejects(vm.run(4), (e) => e instanceof MiniVmTrap && e.trap === "ArithmeticError");
  assert.ok(echo.released); // the trap reset the heap
  await assert.rejects(echo.call(1), (e) => e instanceof MiniVmError && e.code === "InvalidPin");

  await vm.run();
  const again = handlers.get("echo");
  vm.reset();
  await assert.rejects(again.call(1), (e) => e.code === "InvalidPin");
  await vm.run();
  const loaded = handlers.get("echo");
  vm.load(handlerModule);
  await assert.rejects(loaded.call(1), (e) => e.code === "InvalidPin");

  // Not its VM, not a GuestFunction, wrong arity.
  const other = handlerVm();
  await other.vm.run();
  await assert.rejects(vm.call(other.handlers.get("echo"), [1]), TypeError);
  await assert.rejects(vm.call(() => {}, []), TypeError);
  await vm.run();
  await assert.rejects(handlers.get("echo").call(), (e) => e instanceof MiniVmError && e.code === "ArityMismatch");
  other.vm.dispose();
  vm.dispose();
});

test("guest functions: each holds a pin until released", async () => {
  const { vm, handlers } = handlerVm({ pinCount: 3 });
  await vm.run(); // pins 2
  await assert.rejects(vm.run(), (e) => e instanceof MiniVmTrap && e.trap === "HostError" && e.cause.code === "PinsFull");
  await vm.run(); // the trap reset the VM, so the pins are free again
  handlers.get("tick").release();
  handlers.get("echo").release();
  await vm.run(); // fits, since those two were released
  vm.dispose();
});

test("arguments built by the host collect old garbage when the heap is full", async () => {
  // Only the host allocates here: without collecting between runs, the
  // strings of earlier runs would fill the heap.
  const vm = minivm.createVm({ memory: 4096 });
  vm.load(encodeModule({
    code: [ins("load_local", 0), ins("len"), ins("ret")],
    functions: [{ entryIp: 0, arity: 1, returnCount: 1, locals: 1, maxOperands: 1 }],
  }));
  for (let i = 0; i < 40; i++) {
    assert.deepEqual(await vm.run(0, ["x".repeat(500)]), [500]);
  }
  assert.ok(vm.gcRuns > 0);
  vm.dispose();
});

/** A module whose function 0 returns `n` arrays nested in each other. */
function nestedModule(n) {
  return encodeModule({
    code: [
      ins("array_new", 0), ins("store_local", 0), ins("push_const", 0), ins("store_local", 1),
      ins("load_local", 1), ins("push_const", 1), ins("lt"), ins("if_false_goto", 10), // while i < n
      ins("array_new", 1), ins("dup"), ins("load_local", 0), ins("array_push"), ins("store_local", 0), // a = [a]
      ins("load_local", 1), ins("push_const", 2), ins("add"), ins("store_local", 1), ins("goto", -14),
      ins("load_local", 0), ins("ret"),
    ],
    functions: [{ entryIp: 0, arity: 0, returnCount: 1, locals: 2, maxOperands: 3 }],
    constants: [0, n, 1],
  });
}

test("a string the guest refers to many times is copied out once", async () => {
  // push_string makes a new string each time, so share it through a local.
  const vm = minivm.createVm({ memory: 1 << 20 });
  const shared = encodeModule({
    code: [
      ins("push_string", 0), ins("store_local", 2),
      ins("array_new", 0), ins("store_local", 0), ins("push_const", 0), ins("store_local", 1),
      ins("load_local", 1), ins("push_const", 1), ins("lt"), ins("if_false_goto", 8),
      ins("load_local", 0), ins("load_local", 2), ins("array_push"),
      ins("load_local", 1), ins("push_const", 2), ins("add"), ins("store_local", 1), ins("goto", -12),
      ins("load_local", 0), ins("ret"),
    ],
    functions: [{ entryIp: 0, arity: 0, returnCount: 1, locals: 3, maxOperands: 3 }],
    constants: [0, 2000, 1],
    strings: ["x".repeat(100_000)],
  });
  vm.load(shared);
  const before = process.memoryUsage();
  const [out] = await vm.run();
  const after = process.memoryUsage();
  assert.equal(out.length, 2000);
  assert.ok(out.every((s) => s.length === 100_000));
  // 2000 copies would be about 200 MB. One is 100 KB.
  const grew = (after.heapUsed + after.external) - (before.heapUsed + before.external);
  assert.ok(grew < 50 * 2 ** 20, `JS memory grew ${grew} bytes`);
  vm.dispose();
});

test("guest values nested too deep to copy out are refused", async () => {
  const vm = minivm.createVm({ memory: 1 << 20 });
  vm.load(nestedModule(500));
  let [v] = await vm.run();
  let depth = 0;
  while (v.length > 0) { v = v[0]; depth++; }
  assert.equal(depth, 500);

  vm.load(nestedModule(5000));
  await assert.rejects(vm.run(), (e) => e instanceof MiniVmError && e.code === "NestingTooDeep");
  vm.dispose();
});
