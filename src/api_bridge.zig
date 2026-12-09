//! Generic bridge from the SDK scripting API registry (`engine.script.api/1`) to PocketPy.
//!
//! The provider never names a package or subsystem. It enumerates the registry, generates one
//! Python module per namespace (`zengy.<namespace>`, dots become underscores) whose functions all
//! forward to the single native entry point `_call(id, args)`, and converts values by the
//! descriptor types. A function registered after the runtime started appears the next time a
//! script is loaded; revoked functions fail with a Python exception instead of crashing.
//!
//! Python mapping: nil -> None, bool, int, float, str, vec2/3/4 -> tuple of floats, entity ->
//! int (raw handle bits), enum -> int (a class of named constants is generated), list -> list,
//! optional -> None or value, record -> dict keyed by field name.

const std = @import("std");
const scripting_host = @import("scripting_host");
const c = @import("pocketpy_c");

const api = scripting_host.api;

pub const ConvertError = error{ PyError, OutOfMemory };

/// Per-runtime bridge state, embedded in the Python runtime state.
pub const State = struct {
    allocator: std.mem.Allocator,
    vm_index: c_int,
    bridge: *scripting_host.ScriptEngineBridge,
    /// Registry revision whose modules are currently generated; 0 means never generated.
    installed_revision: u64 = 0,
    subscriptions: std.ArrayList(*SubscriptionCtx) = .empty,

    pub fn deinit(self: *State) void {
        for (self.subscriptions.items) |ctx| self.allocator.destroy(ctx);
        self.subscriptions.deinit(self.allocator);
    }
};

const SubscriptionCtx = struct { state: *State, callback_index: c_int };

fn stateFromModule() ?*State {
    const mod = c.py_getmodule("zengy");
    if (mod == null) return null;
    const item = c.py_getdict(mod, c.py_name("__api"));
    if (item == null) return null;
    const raw: usize = @intCast(c.py_toint(item));
    if (raw == 0) return null;
    return @ptrFromInt(raw);
}

// ------------------------------------------------------------------ Python -> Value

fn raise(comptime exception: anytype, comptime fmt: []const u8, args: anytype) ConvertError {
    var buf: [384]u8 = undefined;
    const text = std.fmt.bufPrintSentinel(&buf, fmt, args, 0) catch "invalid argument";
    _ = c.py_exception(exception, "%s", text.ptr);
    return error.PyError;
}

fn pyNumber(ref: c.py_Ref) ?f64 {
    if (c.py_isint(ref)) return @floatFromInt(c.py_toint(ref));
    if (c.py_isfloat(ref)) return c.py_tofloat(ref);
    return null;
}

fn sequenceLen(ref: c.py_Ref) ?c_int {
    if (c.py_istuple(ref)) return c.py_tuple_len(ref);
    if (c.py_islist(ref)) return c.py_list_len(ref);
    return null;
}

fn sequenceItem(ref: c.py_Ref, i: c_int) c.py_Ref {
    return if (c.py_istuple(ref)) c.py_tuple_getitem(ref, i) else c.py_list_getitem(ref, i);
}

fn pyToVec(comptime n: usize, ref: c.py_Ref) ConvertError![n]f32 {
    const len = sequenceLen(ref) orelse return raise(c.tp_TypeError, "expected a sequence of {d} numbers", .{n});
    if (len != n) return raise(c.tp_TypeError, "expected {d} numbers, got {d}", .{ n, len });
    var out: [n]f32 = undefined;
    for (0..n) |i| {
        const num = pyNumber(sequenceItem(ref, @intCast(i))) orelse return raise(c.tp_TypeError, "vector component {d} is not a number", .{i});
        out[i] = @floatCast(num);
    }
    return out;
}

/// Converts a Python object to a `Value` of descriptor type `t`. On mismatch a Python exception
/// is raised and `error.PyError` returned. Strings are copied into `arena`.
pub fn pyToValue(arena: std.mem.Allocator, ref: c.py_Ref, t: api.TypeDesc, depth: u8) ConvertError!api.Value {
    if (depth > 6) return raise(c.tp_ValueError, "value nesting is too deep", .{});
    switch (t) {
        .nil => {
            if (!c.py_isnone(ref)) return raise(c.tp_TypeError, "expected None", .{});
            return .nil;
        },
        .boolean => {
            if (!c.py_isbool(ref)) return raise(c.tp_TypeError, "expected bool", .{});
            return .{ .boolean = c.py_tobool(ref) };
        },
        .int => {
            if (!c.py_isint(ref)) return raise(c.tp_TypeError, "expected int", .{});
            return .{ .int = c.py_toint(ref) };
        },
        .float => {
            const num = pyNumber(ref) orelse return raise(c.tp_TypeError, "expected float", .{});
            return .{ .float = num };
        },
        .string => {
            if (!c.py_isstr(ref)) return raise(c.tp_TypeError, "expected str", .{});
            var n: c_int = 0;
            const p = c.py_tostrn(ref, &n);
            return .{ .string = try arena.dupe(u8, p[0..@intCast(n)]) };
        },
        .vec2 => return .{ .vec2 = try pyToVec(2, ref) },
        .vec3 => return .{ .vec3 = try pyToVec(3, ref) },
        .vec4 => return .{ .vec4 = try pyToVec(4, ref) },
        .entity => {
            if (!c.py_isint(ref)) return raise(c.tp_TypeError, "expected an entity handle (int)", .{});
            return .{ .entity = @bitCast(c.py_toint(ref)) };
        },
        .enumeration => {
            if (!c.py_isint(ref)) return raise(c.tp_TypeError, "expected an enum member (int)", .{});
            return .{ .enumeration = c.py_toint(ref) };
        },
        .optional => |inner| {
            if (c.py_isnone(ref)) return .nil;
            return pyToValue(arena, ref, inner.*, depth + 1);
        },
        .list => |inner| {
            const len = sequenceLen(ref) orelse return raise(c.tp_TypeError, "expected a list", .{});
            const out = try arena.alloc(api.Value, @intCast(len));
            for (out, 0..) |*slot, i| slot.* = try pyToValue(arena, sequenceItem(ref, @intCast(i)), inner.*, depth + 1);
            return .{ .list = out };
        },
        .record => |d| {
            if (!c.py_isdict(ref)) return raise(c.tp_TypeError, "expected a dict for {s}.{s}", .{ d.namespace, d.name });
            const out = try arena.alloc(api.Value, d.fields.len);
            for (d.fields, out) |field, *slot| {
                var key: [80]u8 = undefined;
                const key_z = std.fmt.bufPrintSentinel(&key, "{s}", .{field.name}, 0) catch return raise(c.tp_ValueError, "field name too long", .{});
                const found = c.py_dict_getitem_by_str(ref, key_z.ptr);
                if (found < 0) return error.PyError;
                if (found == 0) return raise(c.tp_TypeError, "{s}.{s} is missing field '{s}'", .{ d.namespace, d.name, field.name });
                var item: c.py_TValue = c.py_retval().*;
                slot.* = try pyToValue(arena, &item, field.type, depth + 1);
            }
            return .{ .record = out };
        },
        .any => return pyToAny(arena, ref, depth),
    }
}

fn pyToAny(arena: std.mem.Allocator, ref: c.py_Ref, depth: u8) ConvertError!api.Value {
    if (depth > 6) return raise(c.tp_ValueError, "value nesting is too deep", .{});
    if (c.py_isnone(ref)) return .nil;
    if (c.py_isbool(ref)) return .{ .boolean = c.py_tobool(ref) };
    if (c.py_isint(ref)) return .{ .int = c.py_toint(ref) };
    if (c.py_isfloat(ref)) return .{ .float = c.py_tofloat(ref) };
    if (c.py_isstr(ref)) return pyToValue(arena, ref, .string, depth);
    if (c.py_istuple(ref) or c.py_islist(ref)) {
        const len = sequenceLen(ref).?;
        // A short tuple of numbers is a vector, matching what reads return.
        if (c.py_istuple(ref) and len >= 2 and len <= 4) {
            var all_numbers = true;
            for (0..@intCast(len)) |i| {
                if (!c.py_isfloat(sequenceItem(ref, @intCast(i)))) all_numbers = false;
            }
            if (all_numbers) return switch (len) {
                2 => .{ .vec2 = try pyToVec(2, ref) },
                3 => .{ .vec3 = try pyToVec(3, ref) },
                else => .{ .vec4 = try pyToVec(4, ref) },
            };
        }
        const out = try arena.alloc(api.Value, @intCast(len));
        for (out, 0..) |*slot, i| slot.* = try pyToAny(arena, sequenceItem(ref, @intCast(i)), depth + 1);
        return .{ .list = out };
    }
    return raise(c.tp_TypeError, "unsupported value type for a dynamically typed argument", .{});
}

// ------------------------------------------------------------------ Value -> Python

fn newString(out: c.py_OutRef, s: []const u8) void {
    c.py_newstrv(out, .{ .data = s.ptr, .size = @intCast(s.len) });
}

fn fillVec(out: c.py_OutRef, comptime n: usize, v: [n]f32) void {
    _ = c.py_newtuple(out, n);
    for (v, 0..) |x, i| c.py_newfloat(c.py_tuple_getitem(out, @intCast(i)), x);
}

/// Writes `value` (validated against `t` by the registry) into `out`.
pub fn valueToPy(out: c.py_OutRef, value: api.Value, t: api.TypeDesc) void {
    switch (value) {
        .nil => c.py_newnone(out),
        .boolean => |b| c.py_newbool(out, b),
        .int => |i| c.py_newint(out, i),
        .float => |f| c.py_newfloat(out, f),
        .string => |s| newString(out, s),
        .vec2 => |v| fillVec(out, 2, v),
        .vec3 => |v| fillVec(out, 3, v),
        .vec4 => |v| fillVec(out, 4, v),
        .entity => |e| c.py_newint(out, @bitCast(e)),
        .enumeration => |i| c.py_newint(out, i),
        .list => |items| {
            c.py_newlist(out);
            const inner: api.TypeDesc = switch (t) {
                .list => |l| l.*,
                else => .any,
            };
            const tmp = c.py_pushtmp();
            defer c.py_pop();
            for (items) |item| {
                valueToPy(tmp, item, inner);
                c.py_list_append(out, tmp);
            }
        },
        .record => |items| {
            c.py_newdict(out);
            const tmp = c.py_pushtmp();
            defer c.py_pop();
            switch (t) {
                .record => |d| for (d.fields, items) |field, item| {
                    valueToPy(tmp, item, field.type);
                    var key: [80]u8 = undefined;
                    const key_z = std.fmt.bufPrintSentinel(&key, "{s}", .{field.name}, 0) catch continue;
                    _ = c.py_dict_setitem_by_str(out, key_z.ptr, tmp);
                },
                else => {},
            }
        },
    }
}

// ------------------------------------------------------------------ native entry points

fn raiseApiError(state: *State, arena: std.mem.Allocator, err: api.ApiError) bool {
    _ = state;
    const exception: c.py_Type = switch (err.code) {
        .arity, .type_mismatch => c.tp_TypeError,
        .out_of_bounds, .stale_entity => c.tp_ValueError,
        else => c.tp_RuntimeError,
    };
    const text = std.fmt.allocPrintSentinel(arena, "{s}: {s} [{s}]", .{ err.function, err.message, @tagName(err.code) }, 0) catch "scripting API call failed";
    return c.py_exception(exception, "%s", text.ptr);
}

/// `_call(function_id, args_tuple)`: the only native function generated modules use.
fn apiCall(argc: c_int, argv: c.py_StackRef) callconv(.c) bool {
    if (argc != 2 or !c.py_isint(&argv[0]) or !c.py_istuple(&argv[1])) {
        return c.py_exception(c.tp_TypeError, "internal: _call(id, args) expects an int and a tuple");
    }
    const state = stateFromModule() orelse return c.py_exception(c.tp_RuntimeError, "scripting API is not available");
    const id: u64 = @bitCast(c.py_toint(&argv[0]));

    var arena_state = std.heap.ArenaAllocator.init(state.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const entry = state.bridge.api.find(id) orelse return c.py_exception(c.tp_RuntimeError, "scripting API function was unregistered (its package was unloaded)");
    const function = switch (entry.payload) {
        .function => |d| d,
        else => return c.py_exception(c.tp_RuntimeError, "scripting API entry is not callable"),
    };

    const count: usize = @intCast(c.py_tuple_len(&argv[1]));
    const values = arena.alloc(api.Value, count) catch return c.py_exception(c.tp_RuntimeError, "out of memory");
    for (values, 0..) |*slot, i| {
        const expected: api.TypeDesc = if (i < function.params.len) function.params[i].type else .any;
        slot.* = pyToValue(arena, c.py_tuple_getitem(&argv[1], @intCast(i)), expected, 0) catch return false;
    }

    switch (state.bridge.callApi(arena, id, values, .update)) {
        .ok => |result| {
            valueToPy(c.py_retval(), result, function.returns);
            return true;
        },
        .err => |err| return raiseApiError(state, arena, err),
    }
}

fn onApiEvent(raw: ?*anyopaque, event_id: u64, value: api.Value) void {
    const ctx: *SubscriptionCtx = @ptrCast(@alignCast(raw.?));
    const state = ctx.state;
    const previous = c.py_currentvm();
    c.py_switchvm(state.vm_index);
    defer c.py_switchvm(previous);

    const mod = c.py_getmodule("zengy") orelse return;
    const callbacks = c.py_getdict(mod, c.py_name("__callbacks")) orelse return;
    const callback = c.py_list_getitem(callbacks, ctx.callback_index);

    const payload_type: api.TypeDesc = if (state.bridge.api.find(event_id)) |entry| switch (entry.payload) {
        .event => |d| d.payload,
        else => .any,
    } else .any;

    const arg = c.py_pushtmp();
    defer c.py_pop();
    valueToPy(arg, value, payload_type);
    if (!c.py_call(callback, 1, arg)) {
        const formatted = c.py_formatexc();
        defer c.py_clearexc(null);
        if (formatted != null) {
            defer std.c.free(@ptrCast(formatted));
            state.bridge.log(.err, std.mem.span(formatted)) catch {};
        }
    }
}

/// `_subscribe(event_name, callback)` -> subscription handle.
fn apiSubscribe(argc: c_int, argv: c.py_StackRef) callconv(.c) bool {
    if (argc != 2 or !c.py_isstr(&argv[0])) return c.py_exception(c.tp_TypeError, "subscribe(event_name, callback) expects a str and a callable");
    const state = stateFromModule() orelse return c.py_exception(c.tp_RuntimeError, "scripting API is not available");
    var n: c_int = 0;
    const p = c.py_tostrn(&argv[0], &n);
    const name = p[0..@intCast(n)];

    const mod = c.py_getmodule("zengy") orelse return false;
    const callbacks = c.py_getdict(mod, c.py_name("__callbacks")) orelse return false;
    const ctx = state.allocator.create(SubscriptionCtx) catch return c.py_exception(c.tp_RuntimeError, "out of memory");
    ctx.* = .{ .state = state, .callback_index = c.py_list_len(callbacks) };
    state.subscriptions.append(state.allocator, ctx) catch {
        state.allocator.destroy(ctx);
        return c.py_exception(c.tp_RuntimeError, "out of memory");
    };
    const handle = state.bridge.subscribeApiEvent(name, onApiEvent, ctx) catch {
        _ = state.subscriptions.pop();
        state.allocator.destroy(ctx);
        return c.py_exception(c.tp_RuntimeError, "unknown scripting event (not registered by any package)");
    };
    c.py_list_append(callbacks, &argv[1]);
    c.py_newint(c.py_retval(), @intCast(handle));
    return true;
}

/// `_unsubscribe(handle)` -> bool.
fn apiUnsubscribe(argc: c_int, argv: c.py_StackRef) callconv(.c) bool {
    if (argc != 1 or !c.py_isint(&argv[0])) return c.py_exception(c.tp_TypeError, "unsubscribe(handle) expects an int");
    const state = stateFromModule() orelse return false;
    const removed = state.bridge.api.unsubscribe(@intCast(c.py_toint(&argv[0])));
    c.py_newbool(c.py_retval(), removed);
    return true;
}

// ------------------------------------------------------------------ module generation

const python_keywords = [_][]const u8{
    "False", "None", "True", "and",    "as",       "assert", "async", "await", "break",  "class", "continue",
    "def",   "del",  "elif", "else",   "except",   "finally", "for",   "from",  "global", "if",    "import",
    "in",    "is",   "lambda", "nonlocal", "not", "or",     "pass",  "raise", "return", "try",   "while",
    "with",  "yield",
};

fn pyIdent(w: *std.Io.Writer, name: []const u8) !void {
    try w.writeAll(name);
    for (python_keywords) |kw| if (std.mem.eql(u8, kw, name)) return w.writeByte('_');
}

fn moduleName(namespace: []const u8, buf: []u8) []const u8 {
    var n: usize = 0;
    for (namespace) |ch| {
        if (n == buf.len) break;
        buf[n] = if (ch == '.') '_' else ch;
        n += 1;
    }
    return buf[0..n];
}

fn signedId(id: u64) i64 {
    return @bitCast(id);
}

fn collectNamespaces(allocator: std.mem.Allocator, entries: []const *const api.Entry) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(allocator);
    for (entries) |entry| {
        var seen = false;
        for (out.items) |ns| if (std.mem.eql(u8, ns, entry.namespace)) {
            seen = true;
            break;
        };
        if (!seen) try out.append(allocator, entry.namespace);
    }
    return out.toOwnedSlice(allocator);
}

fn writeParamList(w: *std.Io.Writer, params: []const api.ParamDesc) !void {
    for (params, 0..) |p, i| {
        if (i != 0) try w.writeAll(", ");
        try pyIdent(w, p.name);
        if (p.optional) try w.writeAll("=None");
    }
}

fn writeArgTuple(w: *std.Io.Writer, params: []const api.ParamDesc) !void {
    if (params.len == 0) return w.writeAll("()");
    try w.writeAll("(");
    for (params) |p| {
        try pyIdent(w, p.name);
        try w.writeAll(", ");
    }
    try w.writeAll(")");
}

fn generateNamespaceSource(allocator: std.mem.Allocator, namespace: []const u8, entries: []const *const api.Entry) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    const w = &aw.writer;
    const get_id = signedId(api.stableId("engine.get_field"));
    const set_id = signedId(api.stableId("engine.set_field"));
    const has_id = signedId(api.stableId("engine.has_component"));

    for (entries) |entry| {
        if (!std.mem.eql(u8, entry.namespace, namespace)) continue;
        switch (entry.payload) {
            .enumeration => |d| {
                try w.print("class {s}:\n", .{d.name});
                for (d.members) |m| {
                    try w.writeAll("    ");
                    try pyIdent(w, m.name);
                    try w.print(" = {d}\n", .{m.value});
                }
            },
            .component => |d| {
                try w.print(
                    \\class {0s}:
                    \\    NAME = "{1s}"
                    \\    def __init__(self, entity):
                    \\        self.entity = entity
                    \\    def has(self):
                    \\        return _call({2d}, (self.entity, "{1s}"))
                    \\    def get(self, field):
                    \\        return _call({3d}, (self.entity, "{1s}", field))
                    \\    def set(self, field, value):
                    \\        _call({4d}, (self.entity, "{1s}", field, value))
                    \\
                , .{ d.name, entry.qualified, has_id, get_id, set_id });
            },
            .function => |d| {
                try w.writeAll("def ");
                switch (d.role) {
                    .function => try pyIdent(w, d.name),
                    .method => {
                        try w.print("{s}_", .{d.receiver.?});
                        try pyIdent(w, d.name);
                    },
                    .property_get => try w.print("get_{s}_{s}", .{ d.receiver.?, d.name }),
                    .property_set => try w.print("set_{s}_{s}", .{ d.receiver.?, d.name }),
                }
                try w.writeAll("(");
                try writeParamList(w, d.params);
                try w.print("):\n    return _call({d}, ", .{signedId(entry.id)});
                try writeArgTuple(w, d.params);
                try w.writeAll(")\n");
            },
            .event => |d| {
                try w.print("def on_{s}(callback):\n    return _subscribe(\"{s}\", callback)\n", .{ d.name, entry.qualified });
            },
            .record => {},
        }
    }
    return aw.toOwnedSlice();
}

/// Generates (or refreshes) one Python module per registered namespace. Names are added to the
/// existing module so scripts that already imported it can still resolve earlier definitions.
pub fn refresh(state: *State, zengy_mod: c.py_Ref) !void {
    const registry = state.bridge.api;
    if (state.installed_revision == registry.revision) return;

    var arena_state = std.heap.ArenaAllocator.init(state.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const entries = try registry.snapshot(arena);
    const namespaces = try collectNamespaces(arena, entries);
    for (namespaces) |namespace| {
        var name_buf: [160]u8 = undefined;
        const short = moduleName(namespace, &name_buf);
        const full = try std.fmt.allocPrintSentinel(arena, "zengy.{s}", .{short}, 0);
        const attr = try arena.dupeSentinel(u8, short, 0);

        var mod = c.py_getmodule(full.ptr);
        if (mod == null) {
            mod = c.py_newmodule(full.ptr);
            c.py_bindfunc(mod, "_call", apiCall);
            c.py_bindfunc(mod, "_subscribe", apiSubscribe);
            c.py_bindfunc(mod, "_unsubscribe", apiUnsubscribe);
            c.py_setdict(zengy_mod, c.py_name(attr.ptr), mod);
        }
        const source = try generateNamespaceSource(arena, namespace, entries);
        const source_z = try arena.dupeSentinel(u8, source, 0);
        const file_z = try std.fmt.allocPrintSentinel(arena, "<zengy.{s}>", .{short}, 0);
        if (!c.py_exec(source_z.ptr, file_z.ptr, c.EXEC_MODE, mod)) {
            const formatted = c.py_formatexc();
            defer c.py_clearexc(null);
            if (formatted != null) {
                defer std.c.free(@ptrCast(formatted));
                state.bridge.log(.err, std.mem.span(formatted)) catch {};
            }
            return error.ApiModuleGenerationFailed;
        }
    }
    state.installed_revision = registry.revision;
}

/// Initial per-VM setup: stores the state pointer and callback table in the `zengy` module.
pub fn install(state: *State, zengy_mod: c.py_Ref) !void {
    var tv: c.py_TValue = undefined;
    c.py_newint(&tv, @intCast(@intFromPtr(state)));
    c.py_setdict(zengy_mod, c.py_name("__api"), &tv);
    c.py_newlist(&tv);
    c.py_setdict(zengy_mod, c.py_name("__callbacks"), &tv);
    try refresh(state, zengy_mod);
}

// ------------------------------------------------------------------ typings (.pyi)

pub const TypingFile = scripting_host.TypingFile;

fn writePyType(w: *std.Io.Writer, t: api.TypeDesc) !void {
    switch (t) {
        .nil => try w.writeAll("None"),
        .boolean => try w.writeAll("bool"),
        .int, .entity, .enumeration => try w.writeAll("int"),
        .float => try w.writeAll("float"),
        .string => try w.writeAll("str"),
        .vec2 => try w.writeAll("tuple[float, float]"),
        .vec3 => try w.writeAll("tuple[float, float, float]"),
        .vec4 => try w.writeAll("tuple[float, float, float, float]"),
        .any => try w.writeAll("Any"),
        .list => |inner| {
            try w.writeAll("list[");
            try writePyType(w, inner.*);
            try w.writeAll("]");
        },
        .optional => |inner| {
            try writePyType(w, inner.*);
            try w.writeAll(" | None");
        },
        .record => |d| try w.writeAll(d.name),
    }
}

fn writeDoc(w: *std.Io.Writer, indent: []const u8, doc: []const u8) !void {
    if (doc.len == 0) return;
    try w.print("{s}\"\"\"{s}\"\"\"\n", .{ indent, doc });
}

fn generateStub(allocator: std.mem.Allocator, namespace: []const u8, entries: []const *const api.Entry) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    const w = &aw.writer;
    try w.print("# Generated from the registered scripting API of namespace '{s}'. Do not edit.\n", .{namespace});
    try w.writeAll("from __future__ import annotations\n\nfrom typing import Any, Callable, TypedDict\n\n");

    for (entries) |entry| {
        if (!std.mem.eql(u8, entry.namespace, namespace)) continue;
        switch (entry.payload) {
            .enumeration => |d| {
                try w.print("class {s}:\n", .{d.name});
                try writeDoc(w, "    ", d.doc);
                for (d.members) |m| {
                    try w.writeAll("    ");
                    try pyIdent(w, m.name);
                    try w.print(": int  # {d}\n", .{m.value});
                }
                try w.writeAll("\n");
            },
            .record => |d| {
                try w.print("class {s}(TypedDict):\n", .{d.name});
                try writeDoc(w, "    ", d.doc);
                for (d.fields) |f| {
                    try w.print("    {s}: ", .{f.name});
                    try writePyType(w, f.type);
                    try w.writeAll("\n");
                }
                try w.writeAll("\n");
            },
            .component => |d| {
                try w.print("class {s}:\n", .{d.name});
                try writeDoc(w, "    ", d.doc);
                try w.print("    NAME: str\n    entity: int\n    def __init__(self, entity: int) -> None: ...\n    def has(self) -> bool: ...\n    def get(self, field: str) -> Any: ...\n    def set(self, field: str, value: Any) -> None: ...\n\n", .{});
            },
            .function => |d| {
                try w.writeAll("def ");
                switch (d.role) {
                    .function => try pyIdent(w, d.name),
                    .method => {
                        try w.print("{s}_", .{d.receiver.?});
                        try pyIdent(w, d.name);
                    },
                    .property_get => try w.print("get_{s}_{s}", .{ d.receiver.?, d.name }),
                    .property_set => try w.print("set_{s}_{s}", .{ d.receiver.?, d.name }),
                }
                try w.writeAll("(");
                for (d.params, 0..) |p, i| {
                    if (i != 0) try w.writeAll(", ");
                    try pyIdent(w, p.name);
                    try w.writeAll(": ");
                    try writePyType(w, p.type);
                    if (p.optional) try w.writeAll(" = None");
                }
                try w.writeAll(") -> ");
                try writePyType(w, d.returns);
                if (d.doc.len == 0) {
                    try w.writeAll(": ...\n\n");
                } else {
                    try w.writeAll(":\n");
                    try writeDoc(w, "    ", d.doc);
                    try w.writeAll("    ...\n\n");
                }
            },
            .event => |d| {
                try w.print("def on_{s}(callback: Callable[[", .{d.name});
                try writePyType(w, d.payload);
                try w.writeAll("], None]) -> int:\n");
                try writeDoc(w, "    ", d.doc);
                try w.writeAll("    ...\n\n");
            },
        }
    }
    return aw.toOwnedSlice();
}

/// Hand-bound natives that are not described by registry descriptors (`zengy.log`, `zengy.input`,
/// `zengy.Key`). They ship with the provider so one command yields complete stubs.
const static_stubs = [_]struct { path: []const u8, content: []const u8 }{
    .{ .path = "zengy/__init__.pyi", .content = @embedFile("stubs/core.pyi") },
    .{ .path = "zengy/input.pyi", .content = @embedFile("stubs/input.pyi") },
    .{ .path = "zengy/Key.pyi", .content = @embedFile("stubs/Key.pyi") },
};

/// Generates one `.pyi` stub per registered namespace from the same descriptors the bridge
/// validates against. Output is deterministic (sorted by qualified name). Free with `freeTypings`.
pub fn generateTypings(allocator: std.mem.Allocator, registry: *const api.ApiRegistry) ![]TypingFile {
    const entries = try registry.snapshot(allocator);
    defer allocator.free(entries);
    const namespaces = try collectNamespaces(allocator, entries);
    defer allocator.free(namespaces);

    var files: std.ArrayList(TypingFile) = .empty;
    errdefer {
        for (files.items) |f| {
            allocator.free(f.path);
            allocator.free(f.content);
        }
        files.deinit(allocator);
    }
    for (namespaces) |namespace| {
        var name_buf: [160]u8 = undefined;
        const short = moduleName(namespace, &name_buf);
        const path = try std.fmt.allocPrint(allocator, "zengy/{s}.pyi", .{short});
        errdefer allocator.free(path);
        const content = try generateStub(allocator, namespace, entries);
        errdefer allocator.free(content);
        try files.append(allocator, .{ .path = path, .content = content });
    }
    for (static_stubs) |stub| {
        for (files.items) |existing| {
            if (std.mem.eql(u8, existing.path, stub.path)) return error.TypingPathConflict;
        }
        const path = try allocator.dupe(u8, stub.path);
        errdefer allocator.free(path);
        const content = try allocator.dupe(u8, stub.content);
        errdefer allocator.free(content);
        try files.append(allocator, .{ .path = path, .content = content });
    }
    std.mem.sort(TypingFile, files.items, {}, struct {
        fn less(_: void, a: TypingFile, b: TypingFile) bool {
            return std.mem.lessThan(u8, a.path, b.path);
        }
    }.less);
    return files.toOwnedSlice(allocator);
}

pub fn freeTypings(allocator: std.mem.Allocator, files: []const TypingFile) void {
    for (files) |f| {
        allocator.free(f.path);
        allocator.free(f.content);
    }
    allocator.free(files);
}
