//! The baseline JIT. It compiles a hot function to native code that runs
//! the same frames, on the same Lus stack, as the interpreter. The design
//! is described in `spec/design/jit.md`.
//!
//! This file holds the parts that are independent of the instruction set:
//! the settings, the hotness policy, the hand-over between the tiers, and
//! the lifetime of the code. `emit.zig` turns bytecode into instructions
//! through the assembler of the target (`a64.zig` or `x64.zig`), and
//! `mem.zig` manages executable memory. On WebAssembly `wasm.zig` turns
//! bytecode into a module that the host instantiates
//! (`spec/design/wasmjit.md`).

const std = @import("std");
const inv = @import("../vm/inv.zig");
const builtin = @import("builtin");
const build_options = @import("build_options");
const state = @import("../vm/state.zig");
const object = @import("../vm/object.zig");
const interp = @import("../vm/interp.zig");
const Thread = state.Thread;
const Global = state.Global;
const Proto = object.Proto;
const Error = state.Error;

/// True when this build has a JIT: the option is on and the target has a
/// backend and a way to map executable memory, or on WebAssembly a host
/// that instantiates modules.
pub const enabled = build_options.jit and switch (builtin.cpu.arch) {
    .aarch64 => switch (builtin.os.tag) {
        .macos, .ios, .linux, .freebsd, .windows => true,
        else => false,
    },
    .x86_64 => switch (builtin.os.tag) {
        .macos, .linux, .windows, .freebsd => true,
        else => false,
    },
    .riscv64, .loongarch64, .powerpc64le, .s390x => builtin.os.tag == .linux,
    .arm => builtin.os.tag == .linux,
    .wasm32 => builtin.os.tag == .wasi,
    else => false,
};

/// The calling convention of every routine that native code calls, and of
/// the entry sequence. Native code follows the System V convention on
/// x86-64, which on Windows makes Zig compile these routines, and the
/// calls into native code, with that convention too. The rest of the
/// runtime keeps the convention of the system.
pub const cc: std.builtin.CallingConvention = if (builtin.os.tag == .windows and builtin.cpu.arch == .x86_64)
    .{ .x86_64_sysv = .{} }
else
    .c;

/// The address in a 64-bit argument of a routine that `callWide` calls.
pub inline fn fromWide(comptime P: type, w: u64) P {
    return @ptrFromInt(@as(usize, @intCast(w)));
}

/// Whether the backend emits WebAssembly modules rather than machine code.
pub const is_wasm = builtin.cpu.arch == .wasm32;

/// Whether this build has the optimizing tier, which emits machine code.
pub const has_opt = enabled and !is_wasm;

const mem = @import("mem.zig");
const aot = @import("aot.zig");
const emit = @import("emit.zig");
const wasm = @import("wasm.zig");
pub const helpers = @import("helpers.zig");
/// The optimizing tier, which compiles what stays hot in baseline code.
pub const opt = @import("opt/opt.zig");

pub const default_threshold = 60;
/// Functions with more instructions than this stay in the interpreter,
/// which keeps every branch of a compiled function within reach.
const max_instructions = 30_000;

pub const Setting = enum { off, on, eager };

/// The executable memory of a build that maps none: WebAssembly, whose
/// host instantiates modules, and a build without the JIT. It hands out
/// no block.
pub const NoArena = struct {
    pub fn alloc(_: *NoArena, _: std.mem.Allocator, _: usize) ?[]u8 {
        return null;
    }
    pub fn release(_: *NoArena, _: std.mem.Allocator, _: []u8) void {}
    pub fn deinit(_: *NoArena, _: std.mem.Allocator) void {}
};

/// The state of the JIT in each global state. A build without the JIT
/// keeps the same fields, which the code shared by every build reads,
/// and maps no executable memory.
pub const State = struct {
    ready: bool = false,
    setting: Setting = .on,
    /// Set once the process may map no executable memory. Nothing new
    /// compiles, and code that is installed, such as code compiled ahead
    /// of time in place, still runs through samples and calls.
    no_compile: bool = false,
    /// Events (calls, loop iterations, returns) before a function compiles.
    threshold: u32 = default_threshold,
    /// Length of the current sampling period of the interpreter.
    period: u32 = 1,
    seed: u32 = 12345,
    arena: if (is_wasm or !enabled) NoArena else mem.Arena = .{},
    /// The calls of `run` that are on the machine stack.
    active: u32 = 0,
    /// The native code of collected functions, which is freed once no
    /// routine that native code called can still return into it.
    retired: std.ArrayList(Retired) = .empty,
    /// The functions whose native code called a routine that has not
    /// returned yet, innermost first. The collector marks them, because
    /// such a routine can pop the frame of its function and go on to run
    /// code that collects, and it then returns into that native code.
    step_roots: ?*StepRoot = null,
    /// Functions that have native code now.
    live: usize = 0,
    /// Functions compiled since the state started.
    compiled: usize = 0,
    /// The optimizing tier: its setting, the events in baseline code
    /// before it compiles, and its counters.
    opt: opt.Setting = if (has_opt) .on else .off,
    opt_threshold: u32 = opt.default_threshold,
    optimized: usize = 0,
    exits: usize = 0,
    /// Lists the intermediate representation of every compilation.
    opt_dump: bool = false,
    /// Set by `LUS_JIT_AOT=check:PATH` and `LUS_JIT_AOT=train:PATH`: both
    /// tiers compile in the form of code compiled ahead of time
    /// (`aot.zig`).
    aot: ?*aot.State = null,
    /// The code section of an executable compiled ahead of time, which
    /// installs functions as their modules load.
    aot_section: ?*aot.Section = null,
    /// The numbers of the bundled functions (`aot.idOf`).
    aot_ids: std.AutoHashMapUnmanaged(*Proto, u32) = .empty,
    /// Set by `LUS_AOT_REPORT`: the state prints at its close how much
    /// code compiled ahead of time it installed, and how much of it ran
    /// in place from the executable.
    aot_report: bool = false,
    /// Set by the step routine of a return that popped a lean frame:
    /// the address in native code where the caller continues, and the
    /// number of results. `dispatch` hands the address out once, so the
    /// caller goes on where a lean return would have taken it, which may
    /// be inside optimized code.
    resume_addr: usize = 0,
    resume_count: usize = 0,
    /// Bytes of tables that optimized code did not allocate since the
    /// last collection it asked for, and the count at which it asks.
    sunk: u64 = 0,
    sunk_limit: u64 = opt.sunk_step,
    /// Whether optimized code calls optimized code at its direct entry.
    direct: bool = true,
    /// The units that make direct calls.
    callers: std.ArrayList(*opt.Unit) = .empty,
    /// The lowest address of the native stack that a chain of direct
    /// calls may reach, and the native stack pointer that code leaving
    /// such a chain continues with.
    stack_floor: usize = 0,
    exit_sp: usize = 0,
    /// Bytes of native stack that a chain of direct calls may use below
    /// the entry into Lus code, or zero to let the stack of the thread
    /// decide.
    chain_budget: usize = 0,
    /// The lowest address that the chain of direct calls that runs now
    /// may reach. The call that starts a chain sets it.
    chain_limit: usize = 0,
};

/// The native code of one function.
pub const Code = extern struct {
    /// Address of the executable block. The entry sequence is at its
    /// start.
    base: usize,
    /// Offset in the block of the code for each instruction.
    offs: [*]u32,
    /// Bytes in the block.
    size: usize,
    /// Entries in `offs`.
    count: usize,
    /// Offsets of the call entry, of the call entry behind its counter,
    /// and of the tail entry, or zero.
    call_entry: usize = 0,
    call_entry_plain: usize = 0,
    tail_entry: usize = 0,
};

/// Reads the settings from the environment the host gave the state.
/// `LUS_JIT` is `off`, `on`, `baseline`, `eager`, or `opt-eager`.
/// `baseline` and `eager` keep the optimizing tier off, and `opt-eager`
/// sends every function through both tiers at once.
/// `LUS_JIT_THRESHOLD` is the number of events before a function
/// compiles, and `LUS_JIT_OPT_THRESHOLD` the number of events in
/// baseline code before the optimizing tier compiles it.
/// `LUS_JIT_DIRECT=off` keeps optimized code from calling optimized
/// code directly, and a number gives a chain of direct calls that many
/// bytes of native stack, which the tests use to leave chains often.
fn setup(g: *Global) void {
    const js = &g.jit;
    js.ready = true;
    // A WebAssembly host that cannot instantiate modules leaves the state
    // interpreted.
    if (is_wasm and !wasm.available()) {
        js.setting = .off;
        return;
    }
    const env = g.environ orelse return;
    if (env.get("LUS_JIT")) |v| {
        if (std.mem.eql(u8, v, "off") or std.mem.eql(u8, v, "0")) {
            js.setting = .off;
            js.opt = .off;
        } else if (std.mem.eql(u8, v, "eager")) {
            js.setting = .eager;
            js.threshold = 1;
            js.opt = .off;
        } else if (std.mem.eql(u8, v, "baseline")) {
            js.opt = .off;
        } else if (std.mem.eql(u8, v, "opt-eager")) {
            js.setting = .eager;
            js.threshold = 1;
            js.opt = if (has_opt) .eager else .off;
            js.opt_threshold = 1;
        }
    }
    if (js.setting == .on) if (env.get("LUS_JIT_THRESHOLD")) |v| {
        js.threshold = @max(std.fmt.parseInt(u32, v, 10) catch default_threshold, 1);
    };
    if (js.opt == .on) if (env.get("LUS_JIT_OPT_THRESHOLD")) |v| {
        js.opt_threshold = @max(std.fmt.parseInt(u32, v, 10) catch opt.default_threshold, 1);
    };
    js.opt_dump = env.get("LUS_JIT_DUMP") != null;
    js.aot_report = env.get("LUS_AOT_REPORT") != null;
    // `LUS_JIT_NO_EXEC` refuses executable memory, as iOS does, so tests
    // on macOS show that code in place needs none.
    if (env.get("LUS_JIT_NO_EXEC") != null) mem.refuse_exec = true;
    js.no_compile = mem.refuse_exec;
    if (env.get("LUS_JIT_AOT")) |v| {
        js.aot = aot.State.fromEnv(g.gpa, v);
        if (js.aot != null) aot.noteImage();
        // A training run compiles every function it reaches to baseline
        // code, and optimizes after the usual thresholds, so its units
        // carry the predictions of a warmed program.
        if (js.aot) |st| if (st.mode == .train and js.setting != .off) {
            js.setting = .eager;
            js.threshold = 1;
        };
        if (js.aot) |st| if (st.mode == .reload) {
            js.aot_section = aot.Section.empty(g.gpa);
            // The functions of the bundled modules that loaded before the
            // JIT started already have their numbers.
            if (js.aot_section) |s| {
                var it = js.aot_ids.iterator();
                while (it.next()) |kv| s.ids.put(s.gpa, kv.value_ptr.*, kv.key_ptr.*) catch {};
            }
        };
    }
    if (env.get("LUS_JIT_DIRECT")) |v| {
        if (std.mem.eql(u8, v, "off") or std.mem.eql(u8, v, "0")) {
            js.direct = false;
        } else if (std.fmt.parseInt(usize, v, 10)) |bytes| {
            js.chain_budget = @max(bytes, 256);
        } else |_| {}
    }
}

/// Sets the JIT of a state from the host, in place of the environment.
/// The optimizing tier stays off until `configureOpt` turns it on.
pub fn configure(g: *Global, how: Setting, threshold: u32) void {
    if (!enabled) return;
    const js = &g.jit;
    js.ready = true;
    js.setting = if (is_wasm and !wasm.available()) .off else how;
    js.threshold = if (how == .eager) 1 else @max(threshold, 1);
    js.period = 1;
    js.opt = .off;
}

/// Sets the optimizing tier of a state from the host.
pub fn configureOpt(g: *Global, how: opt.Setting, threshold: u32) void {
    if (!has_opt) return;
    const js = &g.jit;
    js.opt = if (js.setting == .off) .off else how;
    js.opt_threshold = if (how == .eager) 1 else @max(threshold, 1);
}

/// The setting of the optimizing tier, for `debug.jit`.
pub fn optSetting(g: *Global) opt.Setting {
    if (!has_opt) return .off;
    if (!g.jit.ready) setup(g);
    return if (g.jit.setting == .off) .off else g.jit.opt;
}

/// How many pieces of optimized code the state compiled, and how often
/// optimized code left through a guard.
pub fn counters(g: *Global) [2]usize {
    if (!has_opt) return .{ 0, 0 };
    return .{ g.jit.optimized, g.jit.exits };
}

/// Whether the function has optimized code in use.
pub fn isOptimized(p: *Proto) bool {
    return has_opt and opt.isOptimized(p);
}

/// The setting of the state, for `debug.jit`.
pub fn setting(g: *Global) Setting {
    if (!enabled) return .off;
    if (!g.jit.ready) setup(g);
    return g.jit.setting;
}

/// Whether the state compiles functions, which decides the interpreter
/// loop it runs.
pub inline fn active(g: *Global) bool {
    if (!enabled) return false;
    if (!g.jit.ready) setup(g);
    return g.jit.setting != .off;
}

/// Whether the function has native code.
pub fn isCompiled(p: *const Proto) bool {
    return enabled and p.jit_code != null;
}

/// Called when the counter of a function reaches zero. Returns true when
/// the function has native code and the caller should hand its frame over.
pub noinline fn expire(l: *Thread, p: *Proto) bool {
    @branchHint(.cold);
    if (!enabled) return false;
    const g = l.g;
    if (!g.jit.ready) setup(g);
    switch (p.jit_state) {
        .compiled => {
            inv.assert(p.jit_code != null);
            p.hot = 1;
            return true;
        },
        .declined => {
            p.hot = 0;
            return false;
        },
        .fresh => {
            if (g.jit.setting == .off) {
                p.jit_state = .declined;
                p.hot = 0;
                return false;
            }
            if (g.jit.threshold > 1) {
                p.jit_state = .counting;
                p.hot = g.jit.threshold - 1;
                return false;
            }
        },
        .counting => {},
    }
    switch (compile(l, p)) {
        .done => {
            inv.assert(p.jit_code != null);
            p.jit_state = .compiled;
            p.hot = 1;
            return true;
        },
        // The host compiles the code in the background. The function
        // asks again after more events.
        .later => {
            p.jit_state = .counting;
            p.hot = @max(g.jit.threshold, default_threshold) *| 16;
            return false;
        },
        .failed => {},
    }
    p.jit_state = .declined;
    p.hot = 0;
    return false;
}

/// Charges a function for `weight` events at once.
pub noinline fn charge(l: *Thread, p: *Proto, weight: u64) bool {
    if (!enabled) return false;
    switch (p.jit_state) {
        .compiled => return true,
        .declined => return false,
        .fresh => {
            if (!l.g.jit.ready) setup(l.g);
            if (l.g.jit.setting != .off and l.g.jit.threshold > 1) {
                p.jit_state = .counting;
                p.hot = l.g.jit.threshold;
            }
        },
        .counting => {},
    }
    if (p.jit_state == .counting and p.hot > weight) {
        p.hot -= @intCast(weight);
        return false;
    }
    return expire(l, p);
}

/// Numeric loops with fewer iterations than this are not charged when
/// they start. The function around them reaches the threshold some other
/// way if it matters.
pub const loop_weight_min = 16;

pub const Sample = struct {
    /// Events until the next sample.
    budget: u32,
    /// The sampled function has native code.
    enter: bool,
};

/// The sampling budget of the interpreter ran out in the top frame.
/// The function is charged for the period, and the next period gets a
/// different length, so that a regular program cannot hide a function
/// from the samples.
pub noinline fn sample(l: *Thread) Sample {
    @branchHint(.cold);
    if (!enabled) return .{ .budget = std.math.maxInt(u32), .enter = false };
    const g = l.g;
    const p = l.frame().closure.?.proto;
    if (!g.jit.ready) setup(g);
    const js = &g.jit;
    if (js.setting == .off) return .{ .budget = std.math.maxInt(u32), .enter = false };
    const used = js.period;
    if (js.setting == .on and js.threshold > 1) {
        js.seed = js.seed *% 1103515245 +% 12345;
        js.period = 5 + ((js.seed >> 16) & 7);
    } else {
        js.period = 1;
    }
    return .{ .budget = js.period, .enter = charge(l, p, used) };
}

/// Whether native code should run the top frame of a thread that is about
/// to execute. A function entered at its first instruction counts a call.
pub inline fn entryCheck(l: *Thread) bool {
    if (!enabled) return false;
    const fr = l.frame();
    const cl = fr.closure orelse return false;
    const p = cl.proto;
    if (p.jit_code != null) return true;
    if (fr.pc != 0) return false;
    p.hot -%= 1;
    if (p.hot != 0) return false;
    return expire(l, p);
}

/// Whether the function of the top frame has native code.
pub inline fn hasCode(l: *Thread) bool {
    if (!enabled) return false;
    if (l.frames.items.len == 0) return false;
    const cl = l.frame().closure orelse return false;
    return cl.proto.jit_code != null;
}

/// Where native code continues: the address for the saved pc of the top
/// frame, and the base of that frame. A zero address sends the frame to
/// the interpreter.
pub const Target = extern struct {
    addr: usize,
    base: usize,
};

/// Finds the native code for the top frame. Native code calls this after
/// every step that changed the frame or the pc.
pub fn dispatch(l: *Thread) callconv(cc) Target {
    const fr = l.frame();
    const js = &l.g.jit;
    const none: Target = .{ .addr = 0, .base = 0 };
    if (js.resume_addr != 0) {
        const addr = js.resume_addr;
        js.resume_addr = 0;
        // With a hook set, the frame continues in the interpreter. The
        // general return has already placed the results.
        if (l.hook_mask != 0) return none;
        return .{ .addr = addr, .base = fr.base };
    }
    // A step may have set a hook, in a finalizer or a metamethod.
    if (l.hook_mask != 0) return none;
    const cl = fr.closure orelse return none;
    const p = cl.proto;
    if (p.jit_code == null) {
        // A call into a function without native code counts toward its
        // threshold, as it does in the interpreter.
        if (fr.pc != 0) return none;
        p.hot -%= 1;
        if (p.hot != 0 or !expire(l, p)) return none;
    }
    // A function entered at its first instruction runs its optimized
    // code when it has some, and counts toward getting some otherwise.
    if (has_opt and fr.pc == 0 and l.g.jit.opt != .off) {
        const addr = opt.entry(l, p);
        if (addr != 0) return .{ .addr = addr, .base = fr.base };
    }
    const code: *Code = @ptrCast(@alignCast(p.jit_code.?));
    // Native code resumes at an instruction of the function, inside its
    // block.
    inv.assert(fr.pc < code.count and code.offs[fr.pc] < code.size);
    return .{ .addr = code.base + code.offs[fr.pc], .base = fr.base };
}

const Enter = *const fn (l: *Thread, stop: usize, addr: usize, base: usize) callconv(cc) usize;

/// Runs frames in native code, starting with the top frame, until the
/// frame count drops to `stop` or a frame needs the interpreter.
pub fn run(l: *Thread, stop: usize) (Error || interp.YieldError || interp.LoopError)!void {
    if (!enabled) return error.SwitchLoop;
    if (is_wasm) return wasm.run(l, stop);
    const t = dispatch(l);
    if (t.addr == 0) return error.SwitchLoop;
    if (has_opt) setFloor(&l.g.jit, @frameAddress(), l.g.native_depth <= 1);
    const code: *Code = @ptrCast(@alignCast(l.frame().closure.?.proto.jit_code.?));
    const enter: Enter = @ptrFromInt(code.base);
    const g = l.g;
    g.jit.active += 1;
    defer {
        g.jit.active -= 1;
        if (g.jit.active == 0 and g.jit.retired.items.len != 0) flushRetired(g, true);
    }
    return switch (enter(l, stop, t.addr, t.base)) {
        interp.Step.done => {},
        interp.Step.failed => error.LusError,
        interp.Step.yielded => error.Yield,
        interp.Step.interpret => error.SwitchLoop,
        else => unreachable,
    };
}

/// Sets the lowest address that a chain of direct calls may take the
/// native stack to, for an entry into native code whose frame is at
/// `here`. When the stack of the thread is known and `here` lies in it,
/// a chain may use it down to a reserve that the runtime keeps for
/// leaving the chain. On any other stack, and when the setting names a
/// budget, the outermost entry into Lus code gives the chains a budget
/// below itself, and an entry that finds itself outside that budget
/// starts another one.
fn setFloor(js: *State, here: usize, outermost: bool) void {
    const b = stackBounds();
    if (js.chain_budget == 0 and b.low != 0 and here > b.low + 2 * opt.direct_stack_reserve and here <= b.high) {
        js.stack_floor = b.low + opt.direct_stack_reserve;
        return;
    }
    const budget = if (js.chain_budget != 0) js.chain_budget else opt.direct_stack_budget;
    if (outermost or js.stack_floor == 0 or here < js.stack_floor or here - js.stack_floor > budget) js.stack_floor = here -| budget;
}

const Bounds = struct { low: usize = 0, high: usize = 0 };

extern "c" fn pthread_get_stackaddr_np(thread: std.c.pthread_t) ?*anyopaque;
extern "c" fn pthread_get_stacksize_np(thread: std.c.pthread_t) usize;
extern "c" fn pthread_getattr_np(thread: std.c.pthread_t, attr: *std.c.pthread_attr_t) c_int;
extern "c" fn pthread_attr_getstack(attr: *const std.c.pthread_attr_t, addr: *?*anyopaque, size: *usize) c_int;
extern "c" fn pthread_attr_get_np(thread: std.c.pthread_t, attr: *std.c.pthread_attr_t) c_int;

threadlocal var thread_bounds: ?Bounds = null;

/// The native stack of the running thread, or zeros when the system
/// does not tell. A thread asks once.
extern "kernel32" fn GetCurrentThreadStackLimits(low: *usize, high: *usize) callconv(.winapi) void;

fn stackBounds() Bounds {
    if (thread_bounds) |b| return b;
    var b: Bounds = .{};
    if (builtin.os.tag == .windows) {
        // The limits span the whole reservation of the stack, which the
        // system commits a page at a time as the stack grows.
        var low: usize = 0;
        var high: usize = 0;
        GetCurrentThreadStackLimits(&low, &high);
        if (high > low) b = .{ .low = low, .high = high };
    } else if (builtin.link_libc) switch (builtin.os.tag) {
        .macos, .ios => {
            const self = std.c.pthread_self();
            const high = @intFromPtr(pthread_get_stackaddr_np(self));
            const size = pthread_get_stacksize_np(self);
            if (high > size and size != 0) b = .{ .low = high - size, .high = high };
        },
        .linux => {
            // The C library of a static 32-bit ARM build finds the stack
            // of the main thread by probing the pages below it with one
            // system call each. Under qemu-user that walk covers the
            // gigabyte of address space that the emulator reserves
            // there. The main thread of such a build therefore gives its
            // chains the budget below their entry (`setFloor`).
            const probed = builtin.cpu.arch == .arm and builtin.abi.isMusl() and std.os.linux.gettid() == std.os.linux.getpid();
            var attr: std.c.pthread_attr_t = undefined;
            if (!probed and pthread_getattr_np(std.c.pthread_self(), &attr) == 0) {
                var addr: ?*anyopaque = null;
                var size: usize = 0;
                if (pthread_attr_getstack(&attr, &addr, &size) == 0 and addr != null and size != 0) {
                    b = .{ .low = @intFromPtr(addr), .high = @intFromPtr(addr) + size };
                }
                _ = std.c.pthread_attr_destroy(&attr);
            }
            // The stack of a thread ends within the stack size limit below
            // its top. The C library reads the bounds of the main thread
            // from the memory map, and under an emulator that map can
            // include memory below the stack, such as its guard page.
            if (b.low != 0) {
                if (std.posix.getrlimit(.STACK)) |lim| {
                    if (lim.cur != 0 and lim.cur < b.high) b.low = @max(b.low, b.high - @as(usize, @intCast(lim.cur)));
                } else |_| {}
            }
        },
        .freebsd => {
            var attr: std.c.pthread_attr_t = undefined;
            if (std.c.pthread_attr_init(&attr) == .SUCCESS) {
                if (pthread_attr_get_np(std.c.pthread_self(), &attr) == 0) {
                    var addr: ?*anyopaque = null;
                    var size: usize = 0;
                    if (pthread_attr_getstack(&attr, &addr, &size) == 0 and addr != null and size != 0) {
                        b = .{ .low = @intFromPtr(addr), .high = @intFromPtr(addr) + size };
                    }
                }
                _ = std.c.pthread_attr_destroy(&attr);
            }
        },
        else => {},
    };
    thread_bounds = b;
    return b;
}

/// The outcome of compiling a function.
pub const Outcome = enum { done, failed, later };

const compile = if (is_wasm) wasm.compile else compileNative;

/// Whether this build compiles native code. The runtime of executables
/// compiled ahead of time runs the code its executable carries and
/// compiles none (`aot.md`).
pub const can_compile = build_options.jit_compile;

fn compileNative(l: *Thread, p: *Proto) Outcome {
    if (comptime !can_compile) return .failed;
    return if (compileMachine(l, p)) .done else .failed;
}

fn compileMachine(l: *Thread, p: *Proto) bool {
    const g = l.g;
    const gpa = g.gpa;
    if (p.code.len > max_instructions or g.jit.no_compile) return false;
    var e = emit.Emitter.init(gpa, l, p);
    defer e.deinit();
    const offs = gpa.alloc(u32, p.code.len + 1) catch return false;
    if (!e.run(offs)) {
        gpa.free(offs);
        return false;
    }
    e.reportAot();
    if (g.jit.aot) |st| if (e.a.unrelocated == 0) {
        st.keep(g, p, e.a.relocs.items);
        aot.reloadBaseline(l, e.a.buf.items, e.a.relocs.items);
    };
    const bytes = e.bytes();
    const code = gpa.create(Code) catch {
        gpa.free(offs);
        return false;
    };
    const block = g.jit.arena.alloc(gpa, bytes.len) orelse {
        gpa.free(offs);
        gpa.destroy(code);
        // Without executable memory nothing will ever compile.
        g.jit.no_compile = true;
        return false;
    };
    mem.install(block, bytes);
    code.* = .{
        .base = @intFromPtr(block.ptr),
        .offs = offs.ptr,
        .size = block.len,
        .count = offs.len,
        .call_entry = e.call_entry,
        .call_entry_plain = e.call_entry_plain,
        .tail_entry = e.tail_entry,
    };
    p.opt_hot = g.jit.opt_threshold;
    p.jit_code = code;
    p.jit_entry = if (e.call_entry != 0) code.base + e.call_entry else 0;
    p.jit_tail = if (e.tail_entry != 0) code.base + e.tail_entry else 0;
    p.call.plain = false;
    g.jit.live += 1;
    g.jit.compiled += 1;
    return true;
}

/// Native code that waits for the last call of `run` to return.
pub const Retired = union(enum) {
    code: *Code,
    unit: if (has_opt) *opt.Unit else void,
};

fn destroyCode(g: *Global, code: *Code) void {
    g.jit.arena.release(g.gpa, @as([*]u8, @ptrFromInt(code.base))[0..code.size]);
    g.gpa.free(code.offs[0..code.count]);
    g.gpa.destroy(code);
}

/// One entry of `Jit.step_roots`, which lives in the stack frame of the
/// routine that native code called.
pub const StepRoot = struct {
    prev: ?*StepRoot,
    closure: ?*object.Closure,
};

/// Keeps the function of the top frame alive while a routine that its
/// native code called runs. The caller is a live function, so this is
/// also a point where the queued code of collected functions is free.
pub fn rootStep(l: *Thread, node: *StepRoot) void {
    const js = &l.g.jit;
    if (js.retired.items.len != 0) flushRetired(l.g, js.active <= 1 and js.step_roots == null);
    node.* = .{ .prev = js.step_roots, .closure = l.frames.items[l.frames.items.len - 1].closure };
    js.step_roots = node;
}

pub fn unrootStep(l: *Thread, node: *StepRoot) void {
    inv.assert(l.g.jit.step_roots == node);
    l.g.jit.step_roots = node.prev;
}

/// Frees native code now, or queues it while a call of `run` is on the
/// machine stack. Code that cannot be queued stays mapped until the state
/// closes.
pub fn retire(g: *Global, r: Retired) void {
    if (g.jit.active != 0) {
        g.jit.retired.append(g.gpa, r) catch {};
        return;
    }
    destroyRetired(g, r);
}

fn destroyRetired(g: *Global, r: Retired) void {
    switch (r) {
        .code => |c| destroyCode(g, c),
        .unit => |u| if (has_opt) opt.destroyUnit(g, u),
    }
}

/// Frees the queued code. Baseline code is only returned into by the
/// routines that root their function, so it is free at every call of one.
/// Optimized code also runs routines of its own and calls other optimized
/// code without a frame, so it waits until `units` says that nothing
/// native is pending.
fn flushRetired(g: *Global, units: bool) void {
    const items = g.jit.retired.items;
    var kept: usize = 0;
    for (items) |r| {
        if (r == .unit and !units) {
            items[kept] = r;
            kept += 1;
        } else destroyRetired(g, r);
    }
    g.jit.retired.shrinkRetainingCapacity(kept);
}

/// Frees the native code of a function that is being collected.
pub fn freeProto(g: *Global, p: *Proto) void {
    if (!enabled) return;
    if (!is_wasm) if (g.jit.aot_section) |s| s.forgetProto(g, p, aot.idOf(g, p));
    if (has_opt) opt.freeProto(g, p);
    if (is_wasm) {
        if (p.jit_code == null) return;
        wasm.release(p);
        p.jit_code = null;
        p.call.plain = !p.is_vararg;
        inv.assert(g.jit.live > 0);
        g.jit.live -= 1;
        return;
    }
    if (g.jit.aot) |st| st.forget(p);
    _ = g.jit.aot_ids.remove(p);
    const code: *Code = @ptrCast(@alignCast(p.jit_code orelse return));
    retire(g, .{ .code = code });
    p.jit_code = null;
    p.jit_entry = 0;
    p.jit_tail = 0;
    p.call.plain = !p.is_vararg;
    inv.assert(g.jit.live > 0);
    g.jit.live -= 1;
}

/// Reads the settings of the state, once.
pub fn ensureSetup(g: *Global) void {
    if (!g.jit.ready) setup(g);
}

/// Prints what `LUS_AOT_REPORT` asks for, as the program exits.
pub fn reportAot(g: *Global) void {
    if (!enabled or is_wasm) return;
    if (!g.jit.ready) setup(g);
    if (!g.jit.aot_report) return;
    if (g.jit.aot_section) |s| s.report();
}

/// Releases the executable memory of a state that is closing.
pub fn deinit(g: *Global) void {
    if (!enabled or is_wasm) return;
    g.jit.active = 0;
    flushRetired(g, true);
    g.jit.retired.deinit(g.gpa);
    g.jit.callers.deinit(g.gpa);
    g.jit.arena.deinit(g.gpa);
    if (g.jit.aot) |st| st.destroy();
    if (g.jit.aot_section) |s| s.destroy();
    g.jit.aot_ids.deinit(g.gpa);
}

test {
    _ = @import("a64.zig");
    _ = @import("x64.zig");
    _ = @import("rv64.zig");
    _ = @import("la64.zig");
    _ = @import("ppc64.zig");
    _ = @import("s390x.zig");
    _ = @import("a32.zig");
    _ = @import("reloc.zig");
    _ = @import("aot.zig");
    _ = @import("winunwind.zig");
    if (enabled) {
        _ = mem;
        _ = emit;
        _ = @import("tests.zig");
    }
}
