//! PocketPy integration tests: ECS, events, errors, drawing and scripting APIs.

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const scripting_host = @import("scripting_host");
const scripting_python = @import("scripting_python");

test "PocketPy spawns entities, posts events, and isolates exceptions" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();

    const Catcher = struct {
        py_seen: bool = false,
        fn onEv(raw: ?*anyopaque, ev: engine.EventEnvelope) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (std.mem.eql(u8, ev.name, "py.event")) self.py_seen = true;
        }
    };
    var catcher = Catcher{};
    _ = try app.events.subscribe(1, "*", Catcher.onEv, &catcher);

    try app.registerModule(scripting_host.module());
    try app.registerModule(scripting_python.module());
    try app.initialize();

    const host = app.resources.get(scripting_host.ScriptingHost).?;

    const py_mod = try host.loadScript(0, "b.py",
        \\import zengy
        \\def run(arg):
        \\    zengy.log("python: " + arg)
        \\    zengy.spawn_entity()
        \\    zengy.post_event("py.event", arg)
        \\def fail(arg):
        \\    raise ValueError("intentional python error")
    );

    try testing.expect(host.invokeScript(py_mod, "run", "from_python").ok);

    // Python exception is isolated and does not crash host
    const py_err = host.invokeScript(py_mod, "fail", "");
    try testing.expect(!py_err.ok);

    try app.commands.apply(&app.world, &app.events);
    _ = app.events.drain();

    try testing.expectEqual(@as(usize, 1), app.world.entity_count);
    try testing.expect(catcher.py_seen);
}

test "PocketPy engine.draw_rect populates ScriptDrawQueue" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();

    try app.registerModule(scripting_host.module());
    try app.registerModule(scripting_python.module());
    try app.initialize();

    const h_entry = try app.services.getService("engine.script.host", 1);
    const host: *scripting_host.ScriptingHost = @ptrCast(@alignCast(@constCast(h_entry.api_ptr)));

    const rt: u16 = 0;
    const mod = try host.loadScript(rt, "draw_test.py",
        \\import zengy
        \\def draw(arg):
        \\    zengy.draw_rect(10, 20, 100, 50, 0.2, 0.4, 0.8, 1.0)
    );
    try testing.expect(host.invokeScript(mod, "draw", "").ok);

    const q = app.resources.get(scripting_host.ScriptDrawQueue).?;
    try testing.expectEqual(@as(usize, 1), q.rects.items.len);
    try testing.expectEqual(@as(f32, 10.0), q.rects.items[0].x);
    try testing.expectEqual(@as(f32, 100.0), q.rects.items[0].width);
}

test "import zengy, submodules (input, Key), is_alive, and 0-arg hooks work" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();

    try app.registerModule(scripting_host.module());
    try app.registerModule(scripting_python.module());
    try app.initialize();

    const h_entry = try app.services.getService("engine.script.host", 1);
    const host: *scripting_host.ScriptingHost = @ptrCast(@alignCast(@constCast(h_entry.api_ptr)));

    const mod = try host.loadScript(0, "zengy_api_test.py",
        \\import zengy
        \\from zengy import Key, input
        \\
        \\started = False
        \\
        \\def start():
        \\    global started
        \\    started = True
        \\    zengy.log("started via zengy", "warn")
        \\    ent = zengy.spawn_entity()
        \\    if not zengy.is_alive(ent):
        \\        raise RuntimeError("entity should be alive")
        \\    if Key.W != 26 or Key.A != 4 or Key.SPACE != 44:
        \\        raise RuntimeError("unexpected scancodes")
        \\    if input.is_key_down(Key.W):
        \\        raise RuntimeError("key should not be down")
        \\    zengy.draw_rect(1, 2, 3, 4)
        \\
        \\def check(arg):
        \\    if not started:
        \\        raise RuntimeError("start() did not run")
    );
    try testing.expect(host.invokeScript(mod, "start", "").ok);
    try testing.expect(host.invokeScript(mod, "check", "").ok);

    const q = app.resources.get(scripting_host.ScriptDrawQueue).?;
    try testing.expectEqual(@as(usize, 1), q.rects.items.len);
    try testing.expect(app.diagnostics.count() >= 1);
}

// ---------------------------------------------------------------- generic API bridge

const api = scripting_host.api;

const Mood = enum(u8) {
    calm,
    angry,
    pub const script_namespace = "stam";
};

const Reading = struct {
    current: f32,
    mood: Mood,
    pub const script_namespace = "stam";
};

fn heal(ctx: *api.CallContext, who: engine.EntityHandle, amount: f32, mood: Mood) !f32 {
    if (amount < 0) return ctx.fail(.handler_failed, "negative heal {d}", .{amount});
    _ = who;
    return if (mood == .angry) amount * 2 else amount;
}

fn readings(ctx: *api.CallContext, count: u32) ![]const Reading {
    const out = try ctx.arena.alloc(Reading, count);
    for (out, 0..) |*r, i| r.* = .{ .current = @floatFromInt(i), .mood = .angry };
    return out;
}

fn describe(_: *api.CallContext, r: Reading) !f32 {
    return r.current;
}

fn greet(ctx: *api.CallContext, name: ?[]const u8) ![]const u8 {
    return std.fmt.allocPrint(ctx.arena, "hi {s}", .{name orelse "nobody"});
}

fn origin(_: *api.CallContext) ![3]f32 {
    return .{ 1, 2, 3 };
}

const stamina_functions = [_]api.FunctionDesc{
    api.functionFrom("stam", "heal", heal, .{ .param_names = &.{ "who", "amount", "mood" }, .access = .write, .doc = "Heals an entity." }),
    api.functionFrom("stam", "readings", readings, .{ .param_names = &.{"count"} }),
    api.functionFrom("stam", "describe", describe, .{ .param_names = &.{"reading"} }),
    api.functionFrom("stam", "greet", greet, .{ .param_names = &.{"name"} }),
    api.functionFrom("stam", "origin", origin, .{ .param_names = &.{} }),
};

const spent_payload = api.RecordDesc{
    .namespace = "stam",
    .name = "Spent",
    .fields = &.{ .{ .name = "amount", .type = .float }, .{ .name = "who", .type = .entity } },
};

fn decodeSpent(arena: std.mem.Allocator, payload: []const u8, entity: u64) anyerror!api.Value {
    const fields = try arena.alloc(api.Value, 2);
    fields[0] = .{ .float = try std.fmt.parseFloat(f64, payload) };
    fields[1] = .{ .entity = entity };
    return .{ .record = fields };
}

const stamina_owner: u64 = 8001;

fn registerStaminaPackage(app: *engine.App) !void {
    const registry = app.resources.get(api.ApiRegistry).?;
    const schema = try app.types.registerSchema("stam", "Stamina", 1, .blittable, &.{
        .{ .name = "current", .field_type = .f32_t },
        .{ .name = "max", .field_type = .f32_t },
    });
    _ = try app.world.registerDynamicComponent("stam.Stamina", schema.byte_size);
    try registry.register(stamina_owner, .{
        .enums = &.{api.enumDescOf(Mood)},
        .records = &.{ api.recordDescOf(Reading), &spent_payload },
        .components = &.{.{ .namespace = "stam", .name = "Stamina" }},
        .functions = &stamina_functions,
        .events = &.{.{ .namespace = "stam", .name = "spent", .payload = .{ .record = &spent_payload }, .decode = decodeSpent }},
    });
}

fn setupApp(app: *engine.App) !*scripting_host.ScriptingHost {
    try app.registerModule(scripting_host.module());
    try app.registerModule(scripting_python.module());
    try app.initialize();
    return app.resources.get(scripting_host.ScriptingHost).?;
}

test "a package registered after startup is reachable from Python without provider edits" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const host = try setupApp(&app);
    try registerStaminaPackage(&app);

    const who = try app.world.spawn();
    var source_buf: [1024]u8 = undefined;
    const source = try std.fmt.bufPrint(&source_buf,
        \\import zengy
        \\from zengy import stam
        \\WHO = {d}
        \\def check(arg):
        \\    assert stam.heal(WHO, 5, stam.Mood.angry) == 10.0
        \\    assert stam.heal(WHO, 3, 0) == 3.0
        \\    assert stam.greet() == "hi nobody"
        \\    assert stam.greet("bo") == "hi bo"
        \\    assert stam.origin() == (1.0, 2.0, 3.0)
        \\    rs = stam.readings(3)
        \\    assert len(rs) == 3
        \\    assert rs[2]["current"] == 2.0 and rs[2]["mood"] == stam.Mood.angry
        \\    assert stam.describe({{"current": 4.5, "mood": 0}}) == 4.5
        \\    assert stam.Mood.calm == 0 and stam.Mood.angry == 1
    , .{@as(i64, @bitCast(who.toU64()))});
    const mod = try host.loadScript(0, "pkg.py", source);
    const result = host.invokeScript(mod, "check", "");
    if (!result.ok) std.debug.print("python error: {s}\n", .{result.error_message});
    try testing.expect(result.ok);
}

test "API failures raise readable Python exceptions with function context" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const host = try setupApp(&app);
    try registerStaminaPackage(&app);

    const who = try app.world.spawn();
    var buf: [1536]u8 = undefined;
    const source = try std.fmt.bufPrint(&buf,
        \\from zengy import stam
        \\WHO = {d}
        \\def expect(fn, kind, needle):
        \\    try:
        \\        fn()
        \\    except Exception as e:
        \\        msg = str(e)
        \\        assert needle in msg, msg
        \\        return
        \\    raise AssertionError("no exception: " + needle)
        \\def check(arg):
        \\    expect(lambda: stam.heal(WHO, -1, 0), 0, "negative heal")
        \\    expect(lambda: stam.heal(WHO, "x", 0), 0, "expected float")
        \\    expect(lambda: stam.heal(WHO, 1, 9), 0, "not a member of stam.Mood")
        \\    expect(lambda: stam.heal(WHO), 0, "arguments")
        \\    expect(lambda: stam.heal(WHO + 100000, 1, 0), 0, "not alive")
        \\    expect(lambda: stam.readings(5000), 0, "invalid_result")
    , .{@as(i64, @bitCast(who.toU64()))});
    const mod = try host.loadScript(0, "err.py", source);
    const result = host.invokeScript(mod, "check", "");
    if (!result.ok) std.debug.print("python error: {s}\n", .{result.error_message});
    try testing.expect(result.ok);
}

test "generic component proxy reads and writes reflected fields; events reach Python callbacks" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const host = try setupApp(&app);
    try registerStaminaPackage(&app);

    const schema = app.types.schemas.get(engine.reflection.TypeRegistry.computeSchemaId("stam", "Stamina", 1)).?;
    const e = try app.world.spawn();
    const zero = try testing.allocator.alloc(u8, schema.byte_size);
    defer testing.allocator.free(zero);
    @memset(zero, 0);
    try app.world.setRaw(e, schema.component_type_id, zero);

    var buf: [1536]u8 = undefined;
    const source = try std.fmt.bufPrint(&buf,
        \\from zengy import stam
        \\E = {d}
        \\seen = []
        \\def start(arg):
        \\    s = stam.Stamina(E)
        \\    assert s.has()
        \\    s.set("current", 7.5)
        \\    assert s.get("current") == 7.5
        \\    stam.on_spent(lambda ev: seen.append(ev["amount"]))
        \\def check(arg):
        \\    assert seen == [2.5], seen
    , .{@as(i64, @bitCast(e.toU64()))});
    const mod = try host.loadScript(0, "comp.py", source);
    var r = host.invokeScript(mod, "start", "");
    if (!r.ok) std.debug.print("python error: {s}\n", .{r.error_message});
    try testing.expect(r.ok);

    try app.events.post(.{ .name = "stam.spent", .payload = "2.5", .entity_handle = e.toU64() });
    _ = app.events.drain();
    r = host.invokeScript(mod, "check", "");
    if (!r.ok) std.debug.print("python error: {s}\n", .{r.error_message});
    try testing.expect(r.ok);

    // Unloading the script revokes its subscription: the callback no longer fires.
    try testing.expect(host.unloadScript(mod));
    const registry = app.resources.get(api.ApiRegistry).?;
    try testing.expectEqual(@as(usize, 0), registry.subscriptionCount());
    try app.events.post(.{ .name = "stam.spent", .payload = "9", .entity_handle = e.toU64() });
    _ = app.events.drain();
}

test "unloading the package revokes Python access deterministically" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const host = try setupApp(&app);
    try registerStaminaPackage(&app);

    const mod = try host.loadScript(0, "revoke.py",
        \\from zengy import stam
        \\def call(arg):
        \\    return stam.greet("x")
        \\def probe(arg):
        \\    try:
        \\        stam.greet("x")
        \\    except Exception as e:
        \\        assert "unregistered" in str(e), str(e)
        \\        return
        \\    raise AssertionError("revoked function still callable")
    );
    try testing.expect(host.invokeScript(mod, "call", "").ok);
    const registry = app.resources.get(api.ApiRegistry).?;
    try testing.expect(registry.unregisterByOwner(stamina_owner) > 0);
    const r = host.invokeScript(mod, "probe", "");
    if (!r.ok) std.debug.print("python error: {s}\n", .{r.error_message});
    try testing.expect(r.ok);
}

test "reload keeps the old module on a Python syntax error and carries declared state" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const host = try setupApp(&app);

    const v1 = try host.loadScript(0, "r.py",
        \\counter = 4
        \\def update(arg):
        \\    global counter
        \\    counter += 1
        \\def export_state():
        \\    return "4"
    );
    try testing.expect(host.invokeScript(v1, "update", "").ok);

    const broken = host.reloadScript(v1, "r.py", "def update(:", .{});
    try testing.expectEqual(scripting_host.ReloadStage.load, broken.failed.stage);
    try testing.expect(host.invokeScript(v1, "update", "").ok);

    const missing = host.reloadScript(v1, "r.py", "def render(arg): pass", .{ .entry_points = &.{"update"} });
    try testing.expectEqual(scripting_host.ReloadStage.entry_point, missing.failed.stage);

    const mismatch = host.reloadScript(v1, "r.py",
        \\def update(arg): pass
        \\def import_state(schema, data):
        \\    raise ValueError("unknown schema " + schema)
    , .{ .state_schema = "v9" });
    try testing.expectEqual(scripting_host.ReloadStage.state_schema, mismatch.failed.stage);

    const ok = host.reloadScript(v1, "r.py",
        \\restored = None
        \\def update(arg):
        \\    assert restored == "4", restored
        \\def import_state(schema, data):
        \\    global restored
        \\    assert schema == "v1"
        \\    restored = data
    , .{ .entry_points = &.{"update"}, .state_schema = "v1" });
    const v2 = ok.ok;
    try testing.expect(host.invokeScript(v2, "update", "").ok);
    try testing.expect(!host.invokeScript(v1, "update", "").ok);
}

test "generated typings match the registry, are deterministic and cover external packages" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    _ = try setupApp(&app);
    try registerStaminaPackage(&app);
    const registry = app.resources.get(api.ApiRegistry).?;

    const first = try scripting_python.generateTypings(testing.allocator, registry);
    defer scripting_python.freeTypings(testing.allocator, first);
    const second = try scripting_python.generateTypings(testing.allocator, registry);
    defer scripting_python.freeTypings(testing.allocator, second);
    try testing.expectEqual(first.len, second.len);
    for (first, second) |a, b| {
        try testing.expectEqualStrings(a.path, b.path);
        try testing.expectEqualStrings(a.content, b.content);
    }

    var stam: ?[]const u8 = null;
    for (first) |f| if (std.mem.eql(u8, f.path, "zengy/stam.pyi")) {
        stam = f.content;
    };
    const text = stam.?;
    try testing.expect(std.mem.indexOf(u8, text, "class Mood:") != null);
    try testing.expect(std.mem.indexOf(u8, text, "angry: int  # 1") != null);
    try testing.expect(std.mem.indexOf(u8, text, "class Reading(TypedDict):") != null);
    try testing.expect(std.mem.indexOf(u8, text, "def heal(who: int, amount: float, mood: int) -> float:") != null);
    try testing.expect(std.mem.indexOf(u8, text, "def greet(name: str | None = None) -> str: ...") != null);
    try testing.expect(std.mem.indexOf(u8, text, "def readings(count: int) -> list[Reading]: ...") != null);
    try testing.expect(std.mem.indexOf(u8, text, "def origin() -> tuple[float, float, float]: ...") != null);
    try testing.expect(std.mem.indexOf(u8, text, "class Stamina:") != null);
    try testing.expect(std.mem.indexOf(u8, text, "def on_spent(callback: Callable[[Spent], None]) -> int:") != null);
    // The built-in namespace is described by the same mechanism.
    var has_engine = false;
    for (first) |f| if (std.mem.eql(u8, f.path, "zengy/engine.pyi")) {
        has_engine = true;
    };
    try testing.expect(has_engine);
    // Hand-bound natives ship as static stubs from the same command.
    var has_core = false;
    for (first) |f| if (std.mem.eql(u8, f.path, "zengy/__init__.pyi")) {
        has_core = true;
    };
    try testing.expect(has_core);
}

test "the host collects typings through the provider hook, so the CLI needs no Python knowledge" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const host = try setupApp(&app);
    try registerStaminaPackage(&app);

    const out = try host.generateTypings(testing.allocator);
    defer host.freeTypings(testing.allocator, out);
    try testing.expectEqual(@as(usize, 1), out.len);
    try testing.expectEqualStrings("python", out[0].language_id);
    var found = false;
    for (out[0].files) |f| if (std.mem.eql(u8, f.path, "zengy/stam.pyi")) {
        found = true;
    };
    try testing.expect(found);
}

test "thousands of API calls from Python do not leak" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const host = try setupApp(&app);
    try registerStaminaPackage(&app);
    const mod = try host.loadScript(0, "loop.py",
        \\from zengy import stam
        \\def run(arg):
        \\    for i in range(3000):
        \\        stam.greet("x")
        \\        stam.readings(8)
        \\        stam.origin()
    );
    try testing.expect(host.invokeScript(mod, "run", "").ok);
}
