// minivm for JavaScript: runs guest programs in minivm.wasm, with host
// functions that may be async.
//
//   import { loadMiniVm } from "./minivm.mjs";
//   const minivm = await loadMiniVm()
//   const vm = minivm.createVm({ memory: 1 << 20, fuel: 1_000_000 })
//   vm.load(moduleBytes)
//   vm.setHost({ "app.fetch": async (url) => (await fetch(url)).status })
//   const [result] = await vm.run()
//
// A host function that returns a Promise suspends the guest. `run` awaits
// it and resumes the guest with its value, so many VMs can wait on I/O at
// once while Node keeps running.
//
// Values: null/undefined are nil, booleans are booleans, integers (numbers
// with no fraction, or BigInts) are integers, other numbers are floats
// (`{ float: 2 }` forces a float), strings are strings (as UTF-8, so a lone
// surrogate becomes U+FFFD). Guest maps come out as Maps, and Maps and plain
// objects (string keys, except `{ float: x }`) go in as maps. Keys that are
// distinct on one side but not the other (guest 1 and 1.0 are both JS 1, JS
// 1 and 1n are both guest 1) throw a TypeError instead of losing an entry.
// Arrays, strings and maps are copied in and out. Guest integers come back
// as numbers, or as BigInts beyond 2^53. A guest closure comes out as a
// GuestFunction, which JS can call later and pass back in:
//
//   vm.setHost({ "app.on": (name, fn) => handlers.set(name, fn) })
//   await vm.run()                                    registers handlers
//   await handlers.get("message").call({ text: "hi" })
//
// Runs share one heap until a reset, so a closure keeps its captured state
// from call to call. A GuestFunction holds one of the VM's pins (`pinCount`,
// 64 by default) until `release()` or until JS garbage-collects it. A trap
// resets the VM and kills every GuestFunction. Guest cells can't leave the
// VM: as a result, or as an argument to a host function (which ends the run
// with a HostError trap), they throw a TypeError.
//
// Each VM gets its own wasm instance, with its own memory, so a bug in one
// VM can't reach another. If anything escapes the wasm code (a panic is a
// wasm trap), the instance's state can't be trusted: the VM is "crashed",
// and every later use of it throws MiniVmError Crashed. Dispose it and
// create a new one.

const SLOT = 16;
const MAX_VALUES = 255; // most arguments a call can have
// Deepest guest value copied out. Copying recurses, so deeper would overflow
// the JS stack with a RangeError the guest chose the timing of.
const MAX_DEPTH = 1000;
const TAG = { nil: 0, integer: 1, float: 2, boolean: 3, array: 4, string: 5, map: 6, closure: 7, cell: 8 };
const STATES = ["ready", "running", "suspended", "finished", "trapped"];
const HOST_RETURNED = 0;
const HOST_SUSPENDED = 1;
const HOST_FAILED = 2;
const U64_MAX = 2n ** 64n - 1n;

// wasm32 hands pointers and u32/usize results to JS as signed i32s, so
// anything at or above 2 GiB comes out negative. `u32` reads them back.
const u32 = (n) => n >>> 0;

/** `n` as a u32 argument, or a RangeError naming `what`. */
function checkU32(n, what) {
  if (!Number.isInteger(n) || n < 0 || n > 0xffffffff) throw new RangeError(`${what} must be a u32, got ${n}`);
  return n;
}

export const opcodes = {
  halt: 0x00, nop: 0x01, add: 0x02, sub: 0x03, mul: 0x04, div: 0x05, mod: 0x06,
  band: 0x07, bor: 0x08, bxor: 0x09, goto: 0x0a, if_false_goto: 0x0b, call: 0x0c,
  ret: 0x0d, push_const: 0x0e, load_local: 0x0f, store_local: 0x10, eq: 0x11,
  ne: 0x12, lt: 0x13, le: 0x14, gt: 0x15, ge: 0x16, array_new: 0x17,
  len: 0x18, array_get: 0x19, array_set: 0x1a, array_push: 0x1b,
  array_pop: 0x1c, dup: 0x1d, drop: 0x1e, concat: 0x1f, call_import: 0x20, push_string: 0x21,
  map_new: 0x22, map_get: 0x23, map_set: 0x24, map_has: 0x25, map_delete: 0x26,
  make_closure: 0x27, call_closure: 0x28, load_capture: 0x29, cell_new: 0x2a, cell_get: 0x2b, cell_set: 0x2c,
};

/** Fuel as a u64 BigInt. Infinity means no limit. */
function checkFuel(n) {
  if (n === Infinity) return U64_MAX;
  const b = typeof n === "bigint" ? n : Number.isInteger(n) ? BigInt(n) : undefined;
  if (b === undefined || b < 0n || b > U64_MAX) throw new RangeError(`fuel must be an integer in 0..2^64-1 or Infinity, got ${n}`);
  return b;
}

/** One instruction: the opcode in the low byte, a 24-bit operand above it
 * (jump offsets may be negative). */
export function ins(op, imm = 0) {
  const code = opcodes[op];
  if (code === undefined) throw new TypeError(`unknown opcode ${op}`);
  return (code | ((imm & 0xffffff) << 8)) >>> 0;
}

/** The guest trapped. `trap` is the trap's name, `ip` the instruction. */
export class MiniVmTrap extends Error {
  constructor(trap, ip, cause) {
    super(`guest trapped: ${trap} at ip ${ip}`, cause === undefined ? undefined : { cause });
    this.name = "MiniVmTrap";
    this.trap = trap;
    this.ip = ip;
  }
}

/** A call the VM rejected (a bad module, a run while one is suspended...). */
export class MiniVmError extends Error {
  constructor(code, message, cause) {
    super(message ?? code, cause === undefined ? undefined : { cause });
    this.name = "MiniVmError";
    this.code = code;
  }
}

/** Writes a module in minivm's binary format (src/vm/module.zig).
 * functions: { entryIp, arity, returnCount, locals, maxOperands, captures }
 * imports:   { name, arity, returnCount }, name like "app.fetch"
 * constants: null, booleans, integers, floats
 * strings:   JS strings, for push_string
 * code:      numbers from `ins` */
export function encodeModule({ code = [], functions = [], constants = [], imports = [], strings = [] }) {
  const names = imports.map((i) => new TextEncoder().encode(i.name));
  for (const n of names) {
    if (n.length > 255) throw new RangeError("import names are at most 255 bytes");
  }
  const namesLen = names.reduce((sum, n) => sum + n.length, 0);
  const texts = strings.map((s) => new TextEncoder().encode(s));
  const textsLen = texts.reduce((sum, t) => sum + 4 + t.length, 0);
  const len = 28 + imports.length * 3 + namesLen + functions.length * 12 + constants.length * SLOT + textsLen + code.length * 4;
  const bytes = new Uint8Array(len);
  const dv = new DataView(bytes.buffer);
  let at = 0;
  // Out-of-range fields throw instead of wrapping into a different module.
  const fits = (v, max) => {
    if (!Number.isInteger(v) || v < 0 || v > max) throw new RangeError(`${v} doesn't fit 0..${max}`);
    return v;
  };
  const u8 = (v) => { dv.setUint8(at, fits(v, 0xff)); at += 1; };
  const u16 = (v) => { dv.setUint16(at, fits(v, 0xffff), true); at += 2; };
  const u32 = (v) => { dv.setUint32(at, fits(v, 0xffffffff), true); at += 4; };

  bytes.set([0x4d, 0x56, 0x4d, 0x00]); // "MVM\0"
  at = 4;
  u16(1); // version
  u16(0);
  u32(imports.length);
  u32(functions.length);
  u32(constants.length);
  u32(code.length);
  u32(strings.length);
  imports.forEach((i, k) => {
    u8(i.arity); u8(i.returnCount); u8(names[k].length);
    bytes.set(names[k], at);
    at += names[k].length;
  });
  for (const f of functions) {
    u32(f.entryIp); u8(f.arity); u8(f.returnCount); u16(f.locals ?? f.arity); u16(f.maxOperands); u16(f.captures ?? 0);
  }
  for (const c of constants) {
    const { tag, bits } = scalarBits(c);
    if (tag === TAG.array) throw new TypeError("constants must be scalars");
    u8(tag);
    at += 7;
    dv.setBigUint64(at, bits, true);
    at += 8;
  }
  for (const t of texts) {
    u32(t.length);
    bytes.set(t, at);
    at += t.length;
  }
  for (const i of code) u32(i);
  return bytes;
}

/** An object literal or Object.create(null): goes into the guest as a map.
 * Except `{ float: x }`, which forces a float. */
function isPlainObject(v) {
  if (v === null || typeof v !== "object" || Array.isArray(v)) return false;
  const proto = Object.getPrototypeOf(v);
  if (proto !== Object.prototype && proto !== null) return false;
  const keys = Object.keys(v);
  return !(keys.length === 1 && keys[0] === "float" && typeof v.float === "number");
}

/** A scalar's tag and 64-bit payload, or tag array for JS arrays. */
function scalarBits(v) {
  if (v === null || v === undefined) return { tag: TAG.nil, bits: 0n };
  if (typeof v === "boolean") return { tag: TAG.boolean, bits: v ? 1n : 0n };
  if (typeof v === "bigint") return { tag: TAG.integer, bits: BigInt.asUintN(64, v) };
  if (typeof v === "number" && Number.isSafeInteger(v)) return { tag: TAG.integer, bits: BigInt.asUintN(64, BigInt(v)) };
  const f = typeof v === "number" ? v : typeof v?.float === "number" ? v.float : undefined;
  if (f !== undefined) {
    const dv = new DataView(new ArrayBuffer(8));
    dv.setFloat64(0, f, true);
    return { tag: TAG.float, bits: dv.getBigUint64(0, true) };
  }
  if (Array.isArray(v)) return { tag: TAG.array, bits: 0n };
  throw new TypeError(`minivm can't hold ${typeof v} values`);
}

/** A guest closure, held by JS. Calling it runs the guest like `vm.run`,
 * and resolves to its results. Valid until `release()`, or until its VM is
 * reset (a trap does that), reloaded or disposed. */
export class GuestFunction {
  #vm; #handle; #epoch; #bits; #released = false;

  constructor(vm, handle, epoch, bits) {
    this.#vm = vm;
    this.#handle = handle;
    this.#epoch = epoch;
    this.#bits = bits;
  }

  /** Calls the closure with `args`. Like `vm.run`, it needs the VM to
   * itself: from inside a host function of a run in progress, it's refused. */
  call(...args) {
    return this.#vm.call(this, args);
  }

  /** Frees the closure's pin. The guest may still hold the closure, but JS
   * can't call it anymore. Releasing again does nothing. */
  release() {
    if (this.#released) return;
    this.#released = true;
    pins.unregister(this);
    this.#vm.unpin(this.#handle, this.#epoch);
  }

  get released() {
    return this.#released || !this.#vm.owns(this.#epoch);
  }

  /** The closure's payload, for passing it to `vm`, or a MiniVmError. */
  bitsFor(vm) {
    if (vm !== this.#vm) throw new TypeError("a GuestFunction only works with its own VM");
    if (this.released) throw new MiniVmError("InvalidPin", "the GuestFunction was released, or its VM reset or reloaded");
    return this.#bits;
  }
}

// A GuestFunction JS forgot frees its pin.
const pins = new FinalizationRegistry(({ vm, handle, epoch }) => vm.unpin(handle, epoch));

/** Loads minivm.wasm from a path, URL or bytes (by default, the file next to
 * this one). It's compiled once, and each VM instantiates it. */
export async function loadMiniVm(wasm = new URL("./minivm.wasm", import.meta.url)) {
  let bytes = wasm;
  if (!(wasm instanceof Uint8Array || wasm instanceof ArrayBuffer)) {
    const { readFile } = await import("node:fs/promises");
    bytes = await readFile(wasm);
  }
  const module = await WebAssembly.compile(bytes);
  return { createVm: (options) => new Runtime(module).createVm(options) };
}

/** One wasm instance, which holds one VM. */
class Runtime {
  constructor(module) {
    this.vm = null; // set once created
    this.crash = null; // what escaped the wasm code, once something has
    const instance = new WebAssembly.Instance(module, {
      env: {
        minivm_host_call: (ctx, vm, index, args, nargs, results, nresults) => {
          const out = this.vm !== null && u32(vm) === this.vm.ptr
            ? this.vm._hostCall(index, u32(args), nargs, u32(results), nresults)
            : HOST_FAILED;
          // The host function crashed the instance (say, through chargeFuel).
          // Unwind the guest instead of letting it run on.
          if (this.crash !== null) throw this.crash;
          return out;
        },
      },
    });
    this.memory = instance.exports.memory;
    // Every export, guarded: nothing runs on a crashed instance.
    this.x = {};
    for (const [name, f] of Object.entries(instance.exports)) {
      if (typeof f !== "function") continue;
      this.x[name] = (...args) => {
        this.alive();
        try {
          return f(...args);
        } catch (e) {
          this.crash ??= e;
          throw this.crashed();
        }
      };
    }
  }

  alive() {
    if (this.crash !== null) throw this.crashed();
  }

  crashed() {
    return new MiniVmError("Crashed", "the VM crashed, dispose it and create a new one", this.crash);
  }

  // Views go stale when wasm memory grows: always make fresh ones.
  dv() { return new DataView(this.memory.buffer); }
  u8() { return new Uint8Array(this.memory.buffer); }

  alloc(len) {
    const ptr = u32(this.x.minivm_alloc(len));
    if (ptr === 0) throw new MiniVmError("OutOfMemory", "out of wasm memory");
    return ptr;
  }

  errorName(code) {
    return this.cString(u32(this.x.minivm_error_name(code)));
  }

  cString(ptr) {
    const u8 = this.u8();
    let end = ptr;
    while (u8[end] !== 0) end++;
    return new TextDecoder().decode(u8.subarray(ptr, end));
  }

  createVm({ memory = 1 << 20, stackSize = 0, frameCount = 0, gcWorklistSize = 0, pinCount = 0, fuel, gcStress = false, host = {} } = {}) {
    checkU32(memory, "memory");
    checkU32(stackSize, "stackSize");
    checkU32(frameCount, "frameCount");
    checkU32(gcWorklistSize, "gcWorklistSize");
    checkU32(pinCount, "pinCount");
    if (fuel !== undefined) fuel = checkFuel(fuel);

    // Arguments and results, plus two slots for API calls in between. It
    // holds the config while the VM is set up.
    const scratchLen = (MAX_VALUES + 4) * SLOT;
    const scratch = this.alloc(scratchLen);
    const dv = this.dv();
    dv.setUint32(scratch, stackSize, true);
    dv.setUint32(scratch + 4, frameCount, true);
    dv.setUint32(scratch + 8, gcWorklistSize, true);
    dv.setUint32(scratch + 12, pinCount, true);
    const size = u32(this.x.minivm_buffer_size(scratch, memory));
    // Nothing to free on failure: the instance goes with it.
    const buffer = this.alloc(size); // throws for a size that saturated
    const ptr = u32(this.x.minivm_create(buffer, size, scratch));
    if (ptr === 0) throw new MiniVmError("OutOfMemory", "buffer too small");
    const vm = new MiniVm(this, ptr, scratch);
    this.vm = vm;
    if (fuel !== undefined) this.x.minivm_set_fuel(ptr, fuel);
    if (gcStress) this.x.minivm_set_gc_stress(ptr, 1);
    vm.setHost(host);
    return vm;
  }
}

class MiniVm {
  constructor(rt, ptr, scratch) {
    this.rt = rt;
    this.x = rt.x;
    this.ptr = ptr;
    this.scratch = scratch; // MAX_VALUES slots for arguments and results
    this.tmp = scratch + MAX_VALUES * SLOT; // 4 slots for API calls
    this.hostByName = {}; // what setHost got
    this.host = []; // the same functions, by import index
    this.pending = null; // { promise, nresults } while suspended
    this.hostError = undefined; // what the last failed host function threw
    this.active = false; // a run is in progress (running or suspended)
    this.epoch = 0; // bumped when the heap and pins are wiped
  }

  /** Whether pins from `epoch` are still this VM's. After a trap they
   * aren't: the next run resets. */
  owns(epoch) {
    return this.ptr !== 0 && this.rt.crash === null && epoch === this.epoch && this.state !== "trapped";
  }

  /** Frees a pin, unless the VM wiped it already. */
  unpin(handle, epoch) {
    if (this.owns(epoch)) this.x.minivm_unpin(this.ptr, handle);
  }

  /** Throws unless the VM is alive and no run is in progress. A run owns
   * the VM from start to end, even while it awaits a host Promise. */
  idle() {
    this.alive();
    if (this.active) throw new MiniVmError("NotReady", "a run is in progress");
  }

  alive() {
    if (this.ptr === 0) throw new MiniVmError("Disposed", "the VM was disposed");
    this.rt.alive();
  }

  /** Installs a module (Uint8Array). Throws MiniVmError if it's malformed,
   * which leaves the VM without a program. */
  load(bytes) {
    this.idle();
    const len = Math.max(bytes.length, 1);
    const p = this.rt.alloc(len);
    let code;
    try {
      this.rt.u8().set(bytes, p);
      code = this.x.minivm_load(this.ptr, p, bytes.length);
      this.epoch++;
    } finally {
      this.x.minivm_free(p, len);
    }
    this.bind();
    if (code !== 0) throw new MiniVmError(this.rt.errorName(code));
  }

  /** The host functions, by import name: { "app.fetch": fn, ... }. Each
   * gets the guest's arguments and returns its result (one value), its
   * results (an array, when the import returns 0 or 2+ values), or a
   * Promise of them. Throwing, or a rejected Promise, ends the run with a
   * HostError trap. For failures the guest should handle, return a value
   * instead, e.g. [ok, value]. Names starting with "std." belong to the VM.
   * Functions the loaded module doesn't import are ignored. */
  setHost(functions) {
    for (const [name, fn] of Object.entries(functions)) {
      if (name.startsWith("std.")) throw new TypeError(`${name}: the std namespace belongs to the VM`);
      if (typeof fn !== "function") throw new TypeError(`${name} isn't a function`);
    }
    this.hostByName = functions;
    this.bind();
  }

  /** The loaded module's imports: [{ name, arity, returnCount }]. */
  get imports() {
    this.alive();
    const out = [];
    const sig = this.tmp; // two u32s
    for (let i = 0; i < u32(this.x.minivm_import_count(this.ptr)); i++) {
      const name = this.rt.cString(u32(this.x.minivm_import(this.ptr, i, sig, sig + 4)));
      const dv = this.rt.dv();
      out.push({ name, arity: dv.getUint32(sig, true), returnCount: dv.getUint32(sig + 4, true) });
    }
    return out;
  }

  /** For host functions: takes `amount` fuel for work done on the guest's
   * behalf. False if there wasn't that much: the fuel is then 0, the run
   * traps with OutOfFuel before its next instruction, and the host may stop
   * its work early. */
  chargeFuel(amount) {
    this.alive();
    return this.x.minivm_charge_fuel(this.ptr, checkFuel(amount)) === 0;
  }

  /** Lines up the host functions with the loaded module's imports. std.
   * imports are the VM's builtins and never reach the host. */
  bind() {
    this.imported = this.imports;
    this.host = this.imported.map(({ name }) => Object.hasOwn(this.hostByName, name) ? this.hostByName[name] : undefined);
  }

  /** Imports the host must provide but doesn't. */
  missingHostFunctions() {
    return this.imported.filter((imp, i) => !imp.name.startsWith("std.") && this.host[i] === undefined).map((imp) => imp.name);
  }

  /** "ready", "running", "suspended", "finished", "trapped", "crashed" or
   * "disposed". */
  get state() {
    if (this.ptr === 0) return "disposed";
    if (this.rt.crash !== null) return "crashed";
    return STATES[this.x.minivm_state(this.ptr)];
  }
  /** Instructions left, a BigInt (2n ** 64n - 1n when unlimited). */
  get fuel() { this.alive(); return BigInt.asUintN(64, this.x.minivm_get_fuel(this.ptr)); }
  /** A number, a BigInt, or Infinity for no limit. */
  set fuel(n) { this.alive(); this.x.minivm_set_fuel(this.ptr, checkFuel(n)); }
  get gcRuns() { this.alive(); return Number(BigInt.asUintN(64, this.x.minivm_gc_runs(this.ptr))); }
  get heapSize() { this.alive(); return u32(this.x.minivm_heap_size(this.ptr)); }

  /** Back to ready with an empty heap. Every GuestFunction dies. `run` and
   * `call` do this themselves after a trap. Refused while a run is in
   * progress. */
  reset() {
    this.idle();
    this.x.minivm_reset(this.ptr);
    this.epoch++;
    this.pending = null;
  }

  /** Lets go of the VM's wasm instance, and with it its memory. The VM
   * can't be used afterwards, and disposing again does nothing. A suspended
   * run ends: it rejects with MiniVmError Disposed once its host Promise
   * settles. Refused from inside a host function, where the guest still
   * runs on this memory. A crashed VM can always be disposed. */
  dispose() {
    if (this.ptr === 0) return;
    if (this.state === "running") throw new MiniVmError("NotReady", "can't dispose a VM from its own host function");
    this.rt.vm = null;
    this.ptr = 0;
    this.pending = null;
  }

  /** Runs function `entry` with `args` and resolves to its results.
   * Arrays are copied in and out, like for host functions. Rejects with
   * MiniVmTrap if the guest traps. The heap carries over from the last
   * run, unless that one trapped. */
  async run(entry = 0, args = []) {
    checkU32(entry, "entry");
    return this.start(args, () => this.x.minivm_run(this.ptr, entry, this.scratch, args.length));
  }

  /** Calls a GuestFunction of this VM, like `run` calls a function.
   * `fn.call(...args)` does the same. */
  async call(fn, args = []) {
    if (!(fn instanceof GuestFunction)) throw new TypeError("call takes a GuestFunction");
    fn.bitsFor(this); // released or dead: refused before anything is built
    return this.start(args, () => {
      this.writeSlot(this.tmp, TAG.closure, fn.bitsFor(this));
      return this.x.minivm_call_closure(this.ptr, this.tmp, this.scratch, args.length);
    });
  }

  /** Starts a run with `args` (`begin` makes the call) and drives it to
   * its end. */
  async start(args, begin) {
    this.idle();
    const missing = this.missingHostFunctions();
    if (missing.length > 0) throw new MiniVmError("ImportMismatch", `no host function for ${missing.join(", ")}`);
    if (this.state === "trapped") this.reset();
    if (args.length > MAX_VALUES) throw new MiniVmError("ArityMismatch");
    this.hostError = undefined;
    // Built in the heap of the idle VM, and rooted once the run starts.
    // The host API never collects: if the heap is full, it may be garbage
    // from earlier runs, so collect and build them again.
    let slots;
    try {
      slots = args.map((v) => this.toGuest(v, new Set()));
    } catch (e) {
      if (!(e instanceof MiniVmError && e.code === "HeapExhausted")) throw e;
      this.check(this.x.minivm_collect(this.ptr));
      slots = args.map((v) => this.toGuest(v, new Set()));
    }
    slots.forEach(({ tag, bits }, i) => this.writeSlot(this.scratch + i * SLOT, tag, bits));
    this.active = true;
    try {
      return await this.drive(begin());
    } finally {
      this.active = false;
    }
  }

  /** Answers host Promises until the run ends, then returns its results. */
  async drive(state) {
    this.throwIfRejected(false);
    while (STATES[state] === "suspended") {
      const { promise, nresults } = this.pending;
      this.pending = null;
      let out, failed = false;
      try {
        out = await promise;
      } catch (e) {
        this.hostError = e;
        failed = true;
      }
      this.alive(); // dispose() during the await ends the run
      if (failed) {
        state = this.x.minivm_abort_host_call(this.ptr);
        break;
      }
      try {
        this.writeResults(this.scratch, out, nresults);
      } catch (e) {
        this.hostError = e;
        state = this.x.minivm_abort_host_call(this.ptr);
        break;
      }
      state = this.x.minivm_resume(this.ptr, this.scratch, nresults);
      this.throwIfRejected(true);
    }

    if (STATES[state] === "trapped") {
      const name = this.rt.errorName(this.x.minivm_error(this.ptr));
      throw new MiniVmTrap(name, u32(this.x.minivm_trap_ip(this.ptr)), this.hostError);
    }
    const results = [];
    const copies = new Map(); // shared, or 255 results could copy one string 255 times
    for (let i = 0; i < this.x.minivm_result_count(this.ptr); i++) {
      this.check(this.x.minivm_result(this.ptr, i, this.tmp));
      results.push(this.readValue(this.tmp, copies));
    }
    return results;
  }

  /** A call the VM refused (it ran nothing, the state didn't change). A
   * refused resume would leave this run suspended forever, so it's ended. */
  throwIfRejected(isResume) {
    const code = this.x.minivm_error(this.ptr);
    if (code === 0 || this.state === "trapped") return;
    if (isResume) this.x.minivm_abort_host_call(this.ptr);
    throw new MiniVmError(this.rt.errorName(code));
  }

  // --- called from wasm while the guest runs ---

  _hostCall(index, argsPtr, nargs, resultsPtr, nresults) {
    try {
      const fn = this.host[index]; // run checked that there is one
      const args = [];
      const copies = new Map();
      for (let i = 0; i < nargs; i++) args.push(this.readValue(argsPtr + i * SLOT, copies));
      const out = fn(...args);
      if (typeof out?.then === "function") {
        this.pending = { promise: out, nresults };
        return HOST_SUSPENDED;
      }
      this.writeResults(resultsPtr, out, nresults);
      return HOST_RETURNED;
    } catch (e) {
      this.hostError = e;
      return HOST_FAILED;
    }
  }

  // --- values ---

  check(code) {
    if (code !== 0) throw new MiniVmError(this.rt.errorName(code));
  }

  writeSlot(ptr, tag, bits) {
    const dv = this.rt.dv();
    dv.setUint8(ptr, tag);
    for (let i = 1; i < 8; i++) dv.setUint8(ptr + i, 0);
    dv.setBigUint64(ptr + 8, bits, true);
  }

  /** A host function's return value as `n` results at `ptr`. */
  writeResults(ptr, out, n) {
    const values = n === 1 ? [out] : out ?? [];
    if (!Array.isArray(values) || values.length !== n) {
      throw new TypeError(`host function must return ${n} values`);
    }
    // Convert first (that may build guest arrays), then write all.
    const slots = values.map((v) => this.toGuest(v, new Set()));
    slots.forEach(({ tag, bits }, i) => this.writeSlot(ptr + i * SLOT, tag, bits));
  }

  /** A JS string as a new guest string. */
  stringToGuest(text) {
    const bytes = new TextEncoder().encode(text);
    const len = Math.max(bytes.length, 1);
    const p = this.rt.alloc(len);
    try {
      this.rt.u8().set(bytes, p);
      this.check(this.x.minivm_string_new(this.ptr, p, bytes.length, this.tmp));
    } finally {
      this.x.minivm_free(p, len);
    }
    return { tag: TAG.string, bits: this.rt.dv().getBigUint64(this.tmp + 8, true) };
  }

  /** A JS value as a guest value. Arrays and strings are built in the
   * guest heap. */
  toGuest(v, seen) {
    if (typeof v === "string") return this.stringToGuest(v);
    if (v instanceof GuestFunction) return { tag: TAG.closure, bits: v.bitsFor(this) };
    if (v instanceof Map || isPlainObject(v)) return this.mapToGuest(v, seen);
    const s = scalarBits(v);
    if (s.tag !== TAG.array) return s;
    if (seen.has(v)) throw new TypeError("cyclic arrays can't be copied into the guest");
    seen.add(v);
    this.check(this.x.minivm_array_new(this.ptr, v.length, this.tmp));
    const handle = Number(this.rt.dv().getBigUint64(this.tmp + 8, true)); // a u32
    for (const item of v) {
      const { tag, bits } = this.toGuest(item, seen);
      this.writeSlot(this.tmp + SLOT, tag, bits);
      this.check(this.x.minivm_array_push(this.ptr, handle, this.tmp + SLOT));
    }
    seen.delete(v);
    return { tag: TAG.array, bits: BigInt(handle) };
  }

  /** A JS Map, or a plain object's own enumerable string keys, as a new
   * guest map. */
  mapToGuest(v, seen) {
    if (seen.has(v)) throw new TypeError("cyclic maps can't be copied into the guest");
    seen.add(v);
    this.check(this.x.minivm_map_new(this.ptr, this.tmp));
    const handle = Number(this.rt.dv().getBigUint64(this.tmp + 8, true)); // a u32
    for (const [key, value] of v instanceof Map ? v : Object.entries(v)) {
      // Both converted before either is written: converting uses tmp too.
      const k = this.toGuest(key, seen);
      const val = this.toGuest(value, seen);
      this.writeSlot(this.tmp, k.tag, k.bits);
      this.writeSlot(this.tmp + SLOT, val.tag, val.bits);
      const foundAt = this.tmp + 3 * SLOT;
      this.check(this.x.minivm_map_get(this.ptr, handle, this.tmp, this.tmp + 2 * SLOT, foundAt));
      if (this.rt.dv().getInt32(foundAt, true) !== 0) {
        throw new TypeError(`map keys collide in the guest: ${String(key)} matches an earlier key`);
      }
      this.check(this.x.minivm_map_set(this.ptr, handle, this.tmp, this.tmp + SLOT));
    }
    seen.delete(v);
    return { tag: TAG.map, bits: BigInt(handle) };
  }

  /** The guest value at `ptr` as a JS value. Arrays, strings and maps are
   * copied out. */
  readValue(ptr, copies, depth = 0) {
    const dv = this.rt.dv();
    return this.fromGuest(dv.getUint8(ptr), dv.getBigUint64(ptr + 8, true), copies, depth);
  }

  /** A guest value, as its tag and 64-bit payload, as a JS value. `copies`
   * maps each heap value copied so far to its copy, so a value the guest
   * refers to many times is copied once: the output stays proportional to
   * the guest's heap. */
  fromGuest(tag, bits, copies, depth = 0) {
    if (depth > MAX_DEPTH) throw new MiniVmError("NestingTooDeep", `guest values nest deeper than ${MAX_DEPTH}`);
    switch (tag) {
      case TAG.nil: return null;
      case TAG.boolean: return bits !== 0n;
      case TAG.float: {
        const dv = new DataView(new ArrayBuffer(8));
        dv.setBigUint64(0, bits, true);
        return dv.getFloat64(0, true);
      }
      case TAG.integer: {
        const i = BigInt.asIntN(64, bits);
        return i >= BigInt(Number.MIN_SAFE_INTEGER) && i <= BigInt(Number.MAX_SAFE_INTEGER) ? Number(i) : i;
      }
      case TAG.map: {
        const handle = Number(bits);
        if (copies.has(handle)) return copies.get(handle);
        const out = new Map();
        copies.set(handle, out);
        // tmp: the key, the value, then the cursor and `found`. The cursor
        // lives in JS: converting an entry may iterate another map.
        const keyAt = this.tmp, valueAt = this.tmp + SLOT, cursorAt = this.tmp + 2 * SLOT, foundAt = cursorAt + 4;
        let cursor = 0;
        for (;;) {
          this.rt.dv().setUint32(cursorAt, cursor, true);
          this.check(this.x.minivm_map_next(this.ptr, handle, cursorAt, keyAt, valueAt, foundAt));
          const dv = this.rt.dv();
          if (dv.getInt32(foundAt, true) === 0) break;
          cursor = dv.getUint32(cursorAt, true);
          const k = [dv.getUint8(keyAt), dv.getBigUint64(keyAt + 8, true)];
          const v = [dv.getUint8(valueAt), dv.getBigUint64(valueAt + 8, true)];
          const key = this.fromGuest(k[0], k[1], copies, depth + 1);
          if (out.has(key)) throw new TypeError(`map keys collide in JavaScript: guest keys ${String(key)} (integer and float)`);
          out.set(key, this.fromGuest(v[0], v[1], copies, depth + 1));
        }
        return out;
      }
      case TAG.closure: {
        const key = `closure ${bits}`; // not an array or map handle
        if (copies.has(key)) return copies.get(key);
        this.writeSlot(this.tmp, tag, bits);
        this.check(this.x.minivm_pin(this.ptr, this.tmp, this.tmp + SLOT));
        const handle = this.rt.dv().getUint32(this.tmp + SLOT, true);
        const fn = new GuestFunction(this, handle, this.epoch, bits);
        pins.register(fn, { vm: this, handle, epoch: this.epoch }, fn);
        copies.set(key, fn);
        return fn;
      }
      case TAG.cell:
        // A box only closures use: JS has nothing to do with it.
        throw new TypeError("a guest cell can't leave the VM");
      case TAG.string: {
        // Strings are immutable, so one decoded copy serves every reference.
        const handle = Number(bits);
        if (copies.has(handle)) return copies.get(handle);
        this.check(this.x.minivm_string_bytes(this.ptr, handle, this.tmp, this.tmp + 4));
        const dv2 = this.rt.dv();
        const at = dv2.getUint32(this.tmp, true);
        const out = new TextDecoder().decode(this.rt.u8().subarray(at, at + dv2.getUint32(this.tmp + 4, true)));
        copies.set(handle, out);
        return out;
      }
      case TAG.array: {
        const handle = Number(bits);
        if (copies.has(handle)) return copies.get(handle); // cycles come out as cycles
        const out = [];
        copies.set(handle, out);
        this.check(this.x.minivm_array_len(this.ptr, handle, this.tmp));
        const len = this.rt.dv().getUint32(this.tmp, true);
        for (let i = 0; i < len; i++) {
          this.check(this.x.minivm_array_get(this.ptr, handle, i, this.tmp));
          out.push(this.readValue(this.tmp, copies, depth + 1));
        }
        return out;
      }
    }
    throw new MiniVmError("IllegalRef", `unknown value tag ${tag}`);
  }
}
