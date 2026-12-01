//! Binary chunks: `string.dump` serializes a function prototype and
//! `load` reads it back.
//!
//! The format is private to one runtime version. It starts with the
//! signature "\x1bLus", a format version byte and a check of the
//! instruction and number sizes. Each prototype then writes its scalar
//! fields, code, constants, upvalue descriptors, nested prototypes,
//! exception table and (unless stripped) its debug information.
//! Integers are little endian. Lengths are unsigned LEB128.

const std = @import("std");
const vm = struct {
    const value = @import("../vm/value.zig");
    const object = @import("../vm/object.zig");
    const state = @import("../vm/state.zig");
    const gc = @import("../vm/gc.zig");
    const numeric = @import("../vm/numeric.zig");
    const table = @import("../vm/table.zig");
};
const object = vm.object;
const Value = vm.value.Value;
const Global = vm.state.Global;
const Proto = object.Proto;
const String = object.String;
const Allocator = std.mem.Allocator;
const lazy = @import("../lib/lazy.zig");

pub const signature = "\x1bLus";
/// Bumped whenever the instruction set changes. Version 2 added the
/// immediate comparisons, version 4 renumbered the opcodes after the
/// generic loop instructions, version 5 added the read-only table and
/// vector constants of `<meta>` locals, and version 6 added the join shape
/// of query conjuncts. Version 7 added the flag of a `catch` with a
/// handler, which the unwinder calls. An older chunk calls its handler
/// with instructions of its own.
const format_version: u8 = 7;
/// The oldest version that loads. Versions 4 and 5 lack table and vector
/// constants and join conjuncts, and otherwise load the same way.
const oldest_version: u8 = 4;

/// `table` starts a graph of read-only tables: the number of tables, then
/// each table as its entry count and its key and value pairs. Inside the
/// graph, `tableref` names a table of the same graph by its number, which
/// keeps sharing and cycles.
/// `builtin` names one of the natives of `lib/lazy.zig` by its number.
const ConstTag = enum(u8) { nil, false, true, integer, float, string, bigint, decimal, enumeration, table, vector, tableref, builtin };

pub const DumpError = Allocator.Error || error{Unsupported};

/// Serializes `p` and everything it contains.
pub fn dump(gpa: Allocator, p: *Proto, strip: bool) DumpError![]u8 {
    var w: Writer = .{ .gpa = gpa, .strip = strip };
    errdefer w.buf.deinit(gpa);
    try w.bytes(signature);
    try w.byte(format_version);
    try w.byte(@sizeOf(u32));
    try w.byte(@sizeOf(i64));
    try w.byte(@sizeOf(f64));
    try w.proto(p);
    return w.buf.toOwnedSlice(gpa);
}

pub fn isBinary(src: []const u8) bool {
    return std.mem.startsWith(u8, src, signature);
}

const Writer = struct {
    gpa: Allocator,
    buf: std.ArrayList(u8) = .empty,
    strip: bool,

    fn byte(w: *Writer, b: u8) !void {
        try w.buf.append(w.gpa, b);
    }
    fn bytes(w: *Writer, b: []const u8) !void {
        try w.buf.appendSlice(w.gpa, b);
    }
    fn uint(w: *Writer, v: u64) !void {
        var x = v;
        while (true) {
            const b: u8 = @intCast(x & 0x7f);
            x >>= 7;
            if (x == 0) return w.byte(b);
            try w.byte(b | 0x80);
        }
    }
    fn fixed(w: *Writer, comptime T: type, v: T) !void {
        var tmp: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(@Int(.unsigned, @bitSizeOf(T)), &tmp, @bitCast(v), .little);
        try w.bytes(&tmp);
    }
    fn str(w: *Writer, s: ?*String) !void {
        const v = s orelse return w.uint(0);
        try w.uint(v.len + 1);
        try w.bytes(v.bytes());
    }
    fn text(w: *Writer, s: []const u8) !void {
        try w.uint(s.len);
        try w.bytes(s);
    }

    fn proto(w: *Writer, p: *Proto) DumpError!void {
        try w.str(if (w.strip) null else p.source);
        try w.str(if (w.strip) null else p.name);
        try w.uint(p.line_defined);
        try w.uint(p.last_line_defined);
        try w.byte(p.num_params);
        try w.byte(@intFromBool(p.is_vararg));
        try w.byte(p.max_stack);
        try w.uint(p.code.len);
        for (p.code) |ins| try w.fixed(u32, ins);
        try w.uint(p.constants.len);
        for (p.constants) |k| try w.constant(k);
        try w.uint(p.upvals.len);
        for (p.upvals) |u| {
            try w.byte(@intFromBool(u.in_stack));
            try w.byte(u.index);
            try w.byte(@intFromBool(u.by_value));
            try w.str(if (w.strip) null else u.name);
        }
        try w.uint(p.protos.len);
        for (p.protos) |q| try w.proto(q);
        try w.uint(p.handlers.len);
        for (p.handlers) |h| {
            try w.uint(h.start_pc);
            try w.uint(h.end_pc);
            try w.uint(h.handler_pc);
            try w.byte(h.level);
            try w.byte(h.dest);
            try w.byte(@intFromBool(h.has_handler));
        }
        // Debug information.
        const lines: []const u32 = if (w.strip) &.{} else p.lines;
        try w.uint(lines.len);
        var prev: i64 = 0;
        for (lines) |ln| {
            // Lines change slowly, so store zigzag-encoded deltas.
            const d: i64 = @as(i64, ln) - prev;
            prev = ln;
            try w.uint(@bitCast((d << 1) ^ (d >> 63)));
        }
        const locvars: []const object.LocVar = if (w.strip) &.{} else p.locvars;
        try w.uint(locvars.len);
        for (locvars) |lv| {
            try w.str(lv.name);
            try w.uint(lv.start_pc);
            try w.uint(lv.end_pc);
            try w.byte(lv.reg);
        }
    }

    fn constant(w: *Writer, k: Value) DumpError!void {
        switch (k.tag) {
            .nil => try w.byte(@backingInt(ConstTag.nil)),
            .false => try w.byte(@backingInt(ConstTag.false)),
            .true => try w.byte(@backingInt(ConstTag.true)),
            .integer => {
                try w.byte(@backingInt(ConstTag.integer));
                try w.fixed(i64, k.asInt());
            },
            .float => {
                try w.byte(@backingInt(ConstTag.float));
                try w.fixed(f64, k.asFloat());
            },
            .string => {
                try w.byte(@backingInt(ConstTag.string));
                try w.str(k.as(String));
            },
            .bigint => {
                try w.byte(@backingInt(ConstTag.bigint));
                const s = vm.numeric.bigToString(w.gpa, k.as(vm.numeric.BigInt)) catch return error.OutOfMemory;
                defer w.gpa.free(s);
                try w.text(s);
            },
            .decimal => {
                try w.byte(@backingInt(ConstTag.decimal));
                const s = vm.numeric.decimalToString(w.gpa, k.as(vm.numeric.Decimal)) catch return error.OutOfMemory;
                defer w.gpa.free(s);
                try w.text(s);
            },
            .table => try w.tableGraph(k.as(object.Table)),
            .native => {
                const n = lazy.numberOf(k.as(vm.state.Native).func) orelse return error.Unsupported;
                try w.byte(@backingInt(ConstTag.builtin));
                try w.byte(n);
            },
            .closure => {
                // The one closure constant is the update of observed
                // variables, which the reader compiles again.
                const name = k.as(object.Closure).proto.name orelse return error.Unsupported;
                if (!std.mem.eql(u8, name.bytes(), lazy.run_proto_name)) return error.Unsupported;
                try w.byte(@backingInt(ConstTag.builtin));
                try w.byte(lazy.natives.len);
            },
            .vector => {
                const v = k.as(object.Vector);
                try w.byte(@backingInt(ConstTag.vector));
                try w.uint(v.bytes.items.len);
                try w.bytes(v.bytes.items);
            },
            .enum_value => {
                // An enum literal: its member names, loaded as a fresh enum.
                const e = k.as(object.EnumValue);
                try w.byte(@backingInt(ConstTag.enumeration));
                try w.uint(e.index);
                try w.uint(e.root.names.len);
                for (e.root.names) |n| try w.str(n);
            },
            else => return error.Unsupported,
        }
    }

    /// Writes a read-only table constant with every table it reaches.
    fn tableGraph(w: *Writer, root: *object.Table) DumpError!void {
        var ids: std.AutoArrayHashMapUnmanaged(*object.Table, void) = .empty;
        defer ids.deinit(w.gpa);
        try ids.put(w.gpa, root, {});
        var i: usize = 0;
        while (i < ids.count()) : (i += 1) {
            const t = ids.keys()[i];
            var key: Value = .nil;
            while (vm.table.next(t, key) catch null) |kv| {
                key = kv.key;
                if (kv.key.tag == .table) try ids.put(w.gpa, kv.key.as(object.Table), {});
                if (kv.val.tag == .table) try ids.put(w.gpa, kv.val.as(object.Table), {});
            }
        }
        try w.byte(@backingInt(ConstTag.table));
        try w.uint(ids.count());
        for (ids.keys()) |t| {
            var n: usize = 0;
            var key: Value = .nil;
            while (vm.table.next(t, key) catch null) |kv| : (n += 1) key = kv.key;
            try w.uint(n);
            key = .nil;
            while (vm.table.next(t, key) catch null) |kv| {
                key = kv.key;
                try w.graphValue(&ids, kv.key);
                try w.graphValue(&ids, kv.val);
            }
        }
    }

    fn graphValue(w: *Writer, ids: *std.AutoArrayHashMapUnmanaged(*object.Table, void), v: Value) DumpError!void {
        if (v.tag == .table) {
            try w.byte(@backingInt(ConstTag.tableref));
            try w.uint(ids.getIndex(v.as(object.Table)).?);
        } else try w.constant(v);
    }
};

pub const UndumpError = Allocator.Error || error{Malformed};

/// Reads a binary chunk produced by `dump`. Collection must be stopped by
/// the caller while the prototypes are built. `chunkname` names stripped
/// chunks.
pub fn undump(g: *Global, src: []const u8, chunkname: []const u8) UndumpError!*Proto {
    var r: Reader = .{ .g = g, .src = src };
    if (!isBinary(src)) return error.Malformed;
    r.pos = signature.len;
    const version = try r.byte();
    if (version < oldest_version or version > format_version) return error.Malformed;
    r.version = version;
    if (try r.byte() != @sizeOf(u32) or try r.byte() != @sizeOf(i64) or try r.byte() != @sizeOf(f64)) return error.Malformed;
    r.default_source = vm.state.newStringIn(g, chunkname) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidUtf8 => return error.Malformed,
    };
    const p = try r.proto();
    if (r.pos != src.len) return error.Malformed;
    return p;
}

/// The deepest nesting of functions that a chunk may hold. The parser
/// stops at 200 levels of syntax, so the compiler writes no more.
const max_nesting = 256;

const Reader = struct {
    g: *Global,
    src: []const u8,
    pos: usize = 0,
    default_source: ?*String = null,
    version: u8 = format_version,
    /// How many functions enclose the one being read.
    depth: u32 = 0,

    fn byte(r: *Reader) !u8 {
        if (r.pos >= r.src.len) return error.Malformed;
        r.pos += 1;
        return r.src[r.pos - 1];
    }
    fn take(r: *Reader, n: usize) ![]const u8 {
        if (n > r.src.len - r.pos) return error.Malformed;
        r.pos += n;
        return r.src[r.pos - n .. r.pos];
    }
    fn uint(r: *Reader) !u64 {
        var v: u64 = 0;
        var shift: u7 = 0;
        while (true) {
            const b = try r.byte();
            if (shift >= 64) return error.Malformed;
            v |= @as(u64, b & 0x7f) << @intCast(shift);
            if (b & 0x80 == 0) return v;
            shift += 7;
        }
    }
    fn len(r: *Reader) !usize {
        const n = try r.uint();
        if (n > r.src.len) return error.Malformed;
        return @intCast(n);
    }
    /// An unsigned number that a 32-bit field holds.
    fn int32(r: *Reader) !u32 {
        return std.math.cast(u32, try r.uint()) orelse error.Malformed;
    }
    fn fixed(r: *Reader, comptime T: type) !T {
        const b = try r.take(@sizeOf(T));
        return @bitCast(std.mem.readInt(@Int(.unsigned, @bitSizeOf(T)), b[0..@sizeOf(T)], .little));
    }
    fn str(r: *Reader) UndumpError!?*String {
        const n = try r.len();
        if (n == 0) return null;
        const b = try r.take(n - 1);
        return vm.state.newStringIn(r.g, b) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidUtf8 => return error.Malformed,
        };
    }

    fn proto(r: *Reader) UndumpError!*Proto {
        // Each nested function reads inside the call of its parent.
        if (r.depth >= max_nesting) return error.Malformed;
        r.depth += 1;
        defer r.depth -= 1;
        const g = r.g;
        const gpa = g.gpa;
        const p = try vm.gc.alloc(g, Proto, .proto, @sizeOf(Proto));
        p.* = .{ .hdr = p.hdr };
        p.source = (try r.str()) orelse r.default_source;
        p.name = try r.str();
        p.line_defined = try r.int32();
        p.last_line_defined = try r.int32();
        p.num_params = try r.byte();
        p.is_vararg = try r.byte() != 0;
        p.call.plain = !p.is_vararg;
        p.max_stack = try r.byte();
        const ncode = try r.len();
        p.code = try object.Proto.allocCode(gpa, ncode);
        for (p.code) |*ins| ins.* = try r.fixed(u32);
        try p.initIc(gpa);
        const nk = try r.len();
        p.constants = try gpa.alloc(Value, nk);
        p.link();
        @memset(p.constants, .nil);
        for (p.constants) |*k| k.* = try r.constant();
        const nup = try r.len();
        p.upvals = try gpa.alloc(object.UpvalDesc, nup);
        for (p.upvals) |*u| {
            u.* = .{ .in_stack = try r.byte() != 0, .index = try r.byte() };
            u.by_value = try r.byte() != 0;
            u.name = try r.str();
        }
        // Nested prototypes are collected objects of their own, so a
        // failure part way only has to free this list.
        const np = try r.len();
        const protos = try gpa.alloc(*Proto, np);
        var protos_owned = true;
        errdefer if (protos_owned) gpa.free(protos);
        for (protos) |*q| q.* = try r.proto();
        p.protos = protos;
        protos_owned = false;
        p.noteCloses();
        const nh = try r.len();
        p.handlers = try gpa.alloc(object.Handler, nh);
        for (p.handlers) |*h| h.* = .{
            .start_pc = try r.int32(),
            .end_pc = try r.int32(),
            .handler_pc = try r.int32(),
            .level = try r.byte(),
            .dest = try r.byte(),
            .has_handler = r.version >= 7 and try r.byte() != 0,
        };
        const nl = try r.len();
        p.lines = try gpa.alloc(u32, nl);
        var prev: i64 = 0;
        for (p.lines) |*ln| {
            const z = try r.uint();
            const d: i64 = @bitCast((z >> 1) ^ (0 -% (z & 1)));
            prev +|= d;
            ln.* = @intCast(std.math.clamp(prev, 0, std.math.maxInt(u32)));
        }
        const nlv = try r.len();
        p.locvars = try gpa.alloc(object.LocVar, nlv);
        for (p.locvars) |*lv| lv.* = .{
            .name = (try r.str()) orelse return error.Malformed,
            .start_pc = try r.int32(),
            .end_pc = try r.int32(),
            .reg = try r.byte(),
        };
        try verify(p);
        return p;
    }

    fn constant(r: *Reader) UndumpError!Value {
        const tag = std.enums.fromInt(ConstTag, try r.byte()) orelse return error.Malformed;
        const g = r.g;
        return switch (tag) {
            .nil => .nil,
            .false => .false,
            .true => .true,
            .integer => Value.int(try r.fixed(i64)),
            .float => Value.float(try r.fixed(f64)),
            .string => Value.obj(.string, (try r.str()) orelse return error.Malformed),
            .bigint => blk: {
                const s = try r.take(try r.len());
                const b = vm.numeric.parseBigLiteral(g, s) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.Malformed;
                break :blk Value.obj(.bigint, b);
            },
            .decimal => blk: {
                const s = try r.take(try r.len());
                const d = vm.numeric.parseDecimalLiteral(g, s) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.Malformed;
                break :blk Value.obj(.decimal, d);
            },
            .enumeration => blk: {
                const index = try r.len();
                const n = try r.len();
                if (n == 0 or index >= n) return error.Malformed;
                const root = try vm.gc.alloc(g, object.EnumRoot, .enum_root, @sizeOf(object.EnumRoot));
                root.names = try g.gpa.alloc(*String, n);
                root.values = try g.gpa.alloc(?*object.EnumValue, n);
                @memset(root.values, null);
                for (root.names) |*nm| nm.* = (try r.str()) orelse return error.Malformed;
                const v = try vm.gc.alloc(g, object.EnumValue, .enum_value, @sizeOf(object.EnumValue));
                v.root = root;
                v.index = @intCast(index);
                root.values[index] = v;
                break :blk Value.obj(.enum_value, v);
            },
            .vector => try r.vector(),
            .table => try r.tableGraph(),
            .tableref => return error.Malformed,
            .builtin => blk: {
                const n = try r.byte();
                if (n >= lazy.names.len) return error.Malformed;
                break :blk try lazy.get(g, n);
            },
        };
    }

    fn vector(r: *Reader) UndumpError!Value {
        const g = r.g;
        const data = try r.take(try r.len());
        const v = try vm.gc.alloc(g, object.Vector, .vector, @sizeOf(object.Vector));
        v.* = .{ .hdr = v.hdr };
        try v.bytes.appendSlice(g.gpa, data);
        v.hdr.spare8 = 1;
        return Value.obj(.vector, v);
    }

    fn tableGraph(r: *Reader) UndumpError!Value {
        const g = r.g;
        const n = try r.len();
        if (n == 0 or n > r.src.len - r.pos) return error.Malformed;
        const tables = try g.gpa.alloc(*object.Table, n);
        defer g.gpa.free(tables);
        for (tables) |*t| t.* = try vm.state.newTableIn(g, 0, 0);
        for (tables) |t| {
            const count = try r.len();
            var i: usize = 0;
            while (i < count) : (i += 1) {
                // A key gets the one form that every number equal to it
                // has, as a store into a table gives it.
                const k = vm.numeric.normalizeKey(g.main_thread, try r.graphValue(tables)) catch return error.OutOfMemory;
                const v = try r.graphValue(tables);
                if (k.isNil() or (k.tag == .float and std.math.isNan(k.asFloat()))) return error.Malformed;
                vm.table.set(g.gpa, t, k, v) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return error.Malformed,
                };
            }
        }
        for (tables) |t| t.setReadonly(true);
        return Value.obj(.table, tables[0]);
    }

    fn graphValue(r: *Reader, tables: []*object.Table) UndumpError!Value {
        if (r.pos < r.src.len and r.src[r.pos] == @backingInt(ConstTag.tableref)) {
            r.pos += 1;
            const id = try r.len();
            if (id >= tables.len) return error.Malformed;
            return Value.obj(.table, tables[id]);
        }
        const tag = if (r.pos < r.src.len) r.src[r.pos] else return error.Malformed;
        if (tag == @backingInt(ConstTag.table)) return error.Malformed;
        return r.constant();
    }
};

/// The operand checks of `verify` against one prototype.
const Check = struct {
    p: *Proto,

    /// The register `r` is inside the frame.
    fn reg(ck: Check, r: u32) error{Malformed}!void {
        if (r >= ck.p.max_stack) return error.Malformed;
    }
    fn regs(ck: Check, rs: []const u8) error{Malformed}!void {
        for (rs) |r| try ck.reg(r);
    }
    /// The `n` registers from `first` are inside the frame. A range of
    /// no registers may start at the end of the frame.
    fn range(ck: Check, first: u32, n: u32) error{Malformed}!void {
        if (first + n > ck.p.max_stack) return error.Malformed;
    }
    fn constant(ck: Check, k: u32) error{Malformed}!void {
        if (k >= ck.p.constants.len) return error.Malformed;
    }
    /// The constant `k` is a string, as the name of a field is.
    fn name(ck: Check, k: u32) error{Malformed}!void {
        try ck.constant(k);
        if (ck.p.constants[k].tag != .string) return error.Malformed;
    }
    fn upval(ck: Check, u: u32) error{Malformed}!void {
        if (u >= ck.p.upvals.len) return error.Malformed;
    }
};

/// Rejects structurally broken prototypes: unknown opcodes, jumps and
/// handlers outside the code, a function whose last instruction falls
/// off its end, and an operand that names a register outside the frame,
/// a constant, an upvalue, or a prototype outside its table, or a field
/// name that is no string. The types of the values in the registers are
/// unchecked. A binary chunk remains trusted input, which only a host
/// grants the permission to load, so this guards against corruption and
/// leaves a crafted chunk to that permission.
fn verify(p: *Proto) error{Malformed}!void {
    const opc = @import("opcodes.zig");
    if (p.code.len == 0) return error.Malformed;
    if (p.lines.len != 0 and p.lines.len != p.code.len) return error.Malformed;
    const ck: Check = .{ .p = p };
    for (p.code, 0..) |ins, i| {
        if (!opc.isCode(@truncate(ins))) return error.Malformed;
        const a = opc.a(ins);
        const b = opc.b(ins);
        const c = opc.c(ins);
        switch (opc.op(ins)) {
            .move, .unm, .not, .len, .bnot, .addi, .getindex, .eq, .lt, .le, .testset, .getctx, .setctx => try ck.regs(&.{ a, b }),
            .loadk, .newenum, .query => {
                try ck.reg(a);
                try ck.constant(opc.bx(ins));
            },
            .loadi, .loadf, .loadfalse, .loadtrue, .newtable, .lti, .lei, .gti, .gei, .test_, .testnil, .ret1, .varargtab, .tbc, .catchcheck => try ck.reg(a),
            .loadnil => try ck.range(a, @as(u32, b) + 1),
            .getupval, .setupval => {
                try ck.reg(a);
                try ck.upval(b);
            },
            .gettabup => {
                try ck.reg(a);
                try ck.upval(b);
                try ck.name(c);
            },
            .settabup, .globaldef => {
                try ck.upval(a);
                try ck.name(b);
                try ck.reg(c);
            },
            .gettable, .settable, .add, .sub, .mul, .div, .mod, .pow, .idiv, .band, .bor, .bxor, .shl, .shr => try ck.regs(&.{ a, b, c }),
            .getfield => {
                try ck.regs(&.{ a, b });
                try ck.name(c);
            },
            .setfield, .globaldefr => {
                try ck.regs(&.{ a, c });
                try ck.name(b);
            },
            .setindex => try ck.regs(&.{ a, c }),
            .self => {
                try ck.range(a, 2);
                try ck.reg(b);
                try ck.name(c);
            },
            .addk, .subk, .mulk, .divk, .modk, .powk, .idivk => {
                try ck.regs(&.{ a, b });
                try ck.constant(c);
            },
            .concat, .interp => try ck.range(a, @max(b, 1)),
            .eqk => {
                try ck.reg(a);
                try ck.constant(b);
            },
            // A count of zero stands for the values up to the top of the
            // stack, which the instruction before left there.
            .call => {
                try ck.range(a, @max(b, 1));
                if (c > 1) try ck.range(a, c - 1);
            },
            .tailcall => try ck.range(a, @max(b, 1)),
            .ret => try ck.range(a, if (b > 1) b - 1 else 0),
            .vararg => try ck.range(a, if (c > 1) c - 1 else 0),
            .forprep, .forloop, .tforprep => try ck.range(a, 4),
            .tforcall => try ck.range(a, @max(7, 4 + @as(u32, c))),
            .tforloop => try ck.range(a, 5),
            .setlist => {
                try ck.range(a, @as(u32, b) + 1);
                if (i + 1 >= p.code.len or opc.op(p.code[i + 1]) != .extraarg) return error.Malformed;
            },
            .closure => {
                try ck.reg(a);
                if (opc.bx(ins) >= p.protos.len) return error.Malformed;
            },
            .close, .settop => try ck.range(a, 0),
            .moverange => {
                try ck.range(a, 0);
                try ck.range(b, 0);
            },
            .slice => {
                try ck.reg(a);
                try ck.range(b, 3);
            },
            // The operand of the `setlist` before it, which skips it.
            .extraarg => if (i == 0 or opc.op(p.code[i - 1]) != .setlist) return error.Malformed,
            .jmp, .ret0, .varargprep => {},
        }
    }
    // A closure takes each upvalue from a register or from an upvalue of
    // the function that creates it.
    for (p.protos) |q| {
        for (q.upvals) |u| {
            if (u.in_stack) try ck.reg(u.index) else try ck.upval(u.index);
        }
    }
    if (p.num_params > p.max_stack) return error.Malformed;
    // A fused instruction is followed by its second instruction.
    for (p.code, 0..) |ins, i| {
        if (opc.fusedWith(opc.code(ins))) |second| {
            if (i + 1 >= p.code.len or opc.code(p.code[i + 1]) != second) return error.Malformed;
        }
    }
    for (p.handlers) |h| {
        if (h.start_pc > h.end_pc or h.end_pc > p.code.len or h.handler_pc >= p.code.len) return error.Malformed;
        // The unwinder stores into these registers.
        if (h.dest >= p.max_stack or h.level > p.max_stack) return error.Malformed;
        if (h.has_handler and h.dest == 0) return error.Malformed;
    }
    // Every jump lands on an instruction, and the last instruction leaves
    // the function or jumps, so the interpreter never runs past the code.
    const n: i64 = @intCast(p.code.len);
    for (p.code, 0..) |ins, i| {
        const pc: i64 = @intCast(i);
        const target: ?i64 = switch (opc.op(ins)) {
            .jmp => pc + 1 + opc.sj(ins),
            .eq, .lt, .le, .eqk, .lti, .lei, .gti, .gei, .test_, .testset, .testnil => pc + 2,
            .forprep => pc + @as(i64, opc.bx(ins)) + 2,
            .forloop, .tforloop => pc + 1 - @as(i64, opc.bx(ins)),
            .tforprep => pc + 1 + @as(i64, opc.bx(ins)),
            .setlist => pc + 2,
            else => null,
        };
        if (target) |t| if (t < 0 or t >= n) return error.Malformed;
    }
    switch (opc.op(p.code[p.code.len - 1])) {
        .ret, .ret0, .ret1, .tailcall, .jmp => {},
        else => return error.Malformed,
    }
}
