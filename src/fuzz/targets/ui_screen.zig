//! Fuzz target: a whole screen (`ui/*.json`), whatever its file says: shown in a window of
//! some shape, with tables behind its lists and a game behind its names, and worked by a
//! mouse, keys, a pad and somebody who types.
//!
//! Every box of it is one a painter can draw, its words are words, nothing anybody does
//! stops it, and what was kept of it from frame to frame is what a layout from nothing
//! finds.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const common = @import("common.zig");
const components = @import("../../components/mod.zig");
const event_bus = @import("../../components/event_bus.zig");
const registry_mod = @import("../../ecs/component_registry.zig");
const serialization = @import("../../scene/serialization.zig");
const ui = @import("../../ui/mod.zig");
const World = @import("../../ecs/world.zig").World;

const Allocator = std.mem.Allocator;
const Input = ui.interact.Input;
const Node = ui.Node;
const Rect = ui.Rect;

pub const target = fuzz.Target{
    .name = "ui_screen",
    .format = .json,
    .run = runScreen,
    .budget = .{ .base = 64 << 20 },
    .max_input_bytes = 32 * 1024,
    .dictionary = &common.scene_dictionary,
};

/// How many frames somebody works it for.
const frames: usize = 14;

/// The windows there are; the file's length says which it is shown in.
const windows = [_][2]u32{ .{ 1280, 720 }, .{ 320, 240 }, .{ 7680, 2160 }, .{ 540, 1200 }, .{ 800, 600 }, .{ 1, 1 } };

fn runScreen(allocator: Allocator, input: []const u8) anyerror!void {
    var registry = try common.builtinRegistry(allocator);
    defer registry.deinit();
    var instance = ui.Instance.init(allocator);
    defer instance.deinit();
    var diag = serialization.Diag{};
    try serialization.worldFromJsonDiag(allocator, &instance.world, &registry, input, &diag);
    instance.adopt();

    var tables = ui.data.Store.init(allocator);
    defer tables.deinit();
    try fillTables(allocator, &tables);
    var game = World.init(allocator);
    defer game.deinit();
    try fillGame(&game);
    var game_bus = event_bus.Bus.init(allocator);
    defer game_bus.deinit();
    var random = std.Random.DefaultPrng.init(std.hash.Wyhash.hash(0, input));
    var glass = Glass{
        .allocator = allocator,
        .registry = &registry,
        .instance = &instance,
        .tables = &tables,
        .game = &game,
        .game_bus = &game_bus,
        .theme = ui.theme.default(),
        .window = windows[input.len % windows.len],
        .random = random.random(),
        .input = input,
    };
    defer glass.painted.deinit(allocator);
    for (0..frames) |_| try glass.frame(true);
    // What glides comes to rest first.
    for (0..2) |_| try glass.frame(false);
    try glass.compareWithNew();
}

/// Things for a list of any screen here: `bag`, and what somebody said, `talk`.
fn fillTables(allocator: Allocator, tables: *ui.data.Store) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const things = try arena.alloc([]const ui.data.Field, 40);
    for (things, 0..) |*fields, index| {
        const many: f64 = @floatFromInt(index);
        fields.* = try arena.dupe(ui.data.Field, &.{
            .{ .name = "id", .value = .{ .number = many + 1 } },
            .{ .name = "name", .value = .{ .text = try std.fmt.allocPrint(arena, "Thing {d}", .{index * 7 % 40}) } },
            .{ .name = "count", .value = .{ .number = @mod(many, 5) } },
            .{ .name = "price", .value = .{ .number = many * 1234.5 } },
            .{ .name = "color", .value = .{ .text = if (index % 2 == 0) "accent" else "#c08040" } },
            .{ .name = "icon", .value = .{ .text = "gem" } },
        });
    }
    try (try tables.open("bag")).replace(things);
    const said = try arena.alloc([]const ui.data.Field, 12);
    for (said, 0..) |*fields, index| fields.* = try arena.dupe(ui.data.Field, &.{
        .{ .name = "at", .value = .{ .number = @floatFromInt(index * 61) } },
        .{ .name = "text", .value = .{ .text = if (index % 3 == 0) "\u{5e9}\u{5dc}\u{5d5}\u{5dd} 12 [b]x" else "a line that is longer than the room there is for it, so it goes on" } },
    });
    try (try tables.open("talk")).replace(said);
}

fn fillGame(game: *World) !void {
    const player = try game.createEntity();
    try game.setName(player, "Player");
    try game.setComponent(player, components.Health, .{});
    const about = try game.createEntity();
    var variables = components.Variables{ .var_count = 2 };
    variables.vars[0].setName("coins");
    variables.vars[0].number = 30;
    variables.vars[1].setName("loud");
    try game.setComponent(about, components.Variables, variables);
}

/// The screen in its window, and whoever works it.
const Glass = struct {
    allocator: Allocator,
    registry: *const registry_mod.ComponentRegistry,
    instance: *ui.Instance,
    tables: *ui.data.Store,
    game: *World,
    game_bus: *event_bus.Bus,
    theme: ui.Theme,
    window: [2]u32,
    environment: u64 = 1,
    random: std.Random,
    /// The file, for whoever reads what was found.
    input: []const u8,
    pointer: ?[2]f32 = null,
    is_held: bool = false,
    nodes: []const Node = &.{},
    painted: std.ArrayList(Node) = .empty,

    fn sources(self: *const Glass) ui.bindings.Sources {
        return .{
            .game = self.game,
            .registry = self.registry,
            .time = 12.5,
            .own = .{ .world = &self.instance.world, .view = &self.instance.view, .tables = self.tables },
        };
    }

    fn scale(self: *const Glass) f32 {
        return ui.layout.scaleOf(&self.theme, self.window[0], self.window[1]);
    }

    /// The boxes as they are now, the way the Session asks for them.
    fn layOut(self: *Glass) !void {
        var names = ui.names.Names{ .sources = self.sources() };
        names.own = names.sources.own;
        ui.bindings.resolve(&self.instance.world, names.sources);
        self.nodes = try ui.kept.nodes(self.allocator, &self.instance.world, .{
            .width = self.window[0],
            .height = self.window[1],
            .theme = &self.theme,
            .focus = self.instance.focus,
            .measure = ui.layout.syntheticMeasure(),
            .view = &self.instance.view,
            .data = self.tables,
            .outside = names.outside(),
            .environment = self.environment,
        }, true);
    }

    fn frame(self: *Glass, is_worked: bool) !void {
        const instance = self.instance;
        ui.stack.beginFrame(instance);
        _ = instance.view.step();
        if (instance.view.motions.step(&instance.world)) instance.view.touch();
        try self.layOut();
        var keys = ui.typing.Keys{};
        const input = self.hands(&keys, is_worked);
        var outcome = ui.stack.Outcome{ .hooks = .{ .tables = self.tables, .sources = self.sources() } };
        ui.stack.handleInput(instance, self.nodes, input, self.registry, self.game, self.game_bus, &outcome);
        self.game_bus.beginFrame();
        try self.layOut();
        try self.check();
    }

    /// What one frame's hands do: most often something with the pointer, over something.
    fn hands(self: *Glass, keys: *ui.typing.Keys, is_worked: bool) Input {
        const random = self.random;
        var input = Input{
            .scale = self.scale(),
            .room = .{ @floatFromInt(self.window[0]), @floatFromInt(self.window[1]) },
            .tables = self.tables,
        };
        if (!is_worked) {
            self.is_held = false;
            input.pointer = self.pointer;
            return input;
        }
        const way: i8 = if (random.boolean()) 1 else -1;
        switch (random.uintLessThan(u8, 16)) {
            0, 1 => self.point(&input),
            2, 3, 4 => {
                self.point(&input);
                input.click = true;
                self.is_held = random.boolean();
            },
            5 => self.is_held = false,
            6 => input.wheel = @floatFromInt(@as(i32, way) * 3),
            7 => input.menu_click = true,
            8, 9 => {
                const walks = [_]*bool{ &input.up, &input.down, &input.left, &input.right };
                walks[random.uintLessThan(usize, walks.len)].* = true;
                input.is_arrows = true;
            },
            10 => input.accept = true,
            11 => input.back = true,
            12 => {
                input.stick = .{ @floatFromInt(way), 1 };
                input.lean = .{ 0.5, @floatFromInt(way) };
                input.is_pad = true;
            },
            13 => switch (random.uintLessThan(u8, 3)) {
                0 => input.page = way,
                1 => input.edge = way,
                else => input.tab = way,
            },
            14 => switch (random.uintLessThan(u8, 4)) {
                0 => input.menu = true,
                1 => input.pin = true,
                2 => input.pin_click = true,
                else => input.grab = true,
            },
            else => {},
        }
        input.held = self.is_held or input.click;
        input.pointer = self.pointer;
        if (self.instance.view.typing != ui.stack.null_entity) {
            const all = comptime std.enums.values(ui.typing.Key);
            if (random.boolean()) keys.pressed.insert(all[random.uintLessThan(usize, all.len)]);
            keys.shift = random.boolean();
            keys.control = random.uintLessThan(u8, 4) == 0;
            keys.text = ([_][]const u8{ "", "a", "7", "1e30", "nan", "\u{5e9}\u{5dc}", "e\u{301}" })[random.uintLessThan(usize, 7)];
            input.typed = keys;
        }
        return input;
    }

    /// The pointer goes to the middle of something, or right to its edge.
    fn point(self: *Glass, input: *Input) void {
        const random = self.random;
        input.pointer_moved = true;
        self.pointer = if (self.nodes.len == 0) .{ 0, 0 } else blk: {
            const rect = self.nodes[random.uintLessThan(usize, self.nodes.len)].rect;
            const across: f32 = if (random.boolean()) 0.5 else 0.99;
            break :blk .{ rect.x + rect.w * across, rect.y + rect.h * 0.5 };
        };
    }

    /// What is there can be drawn, as it stands and as its movements have it now.
    fn check(self: *Glass) !void {
        const view = &self.instance.view;
        for (self.nodes, 0..) |*node, index| {
            if (node.parent) |parent| if (parent >= index) return self.wrong("ui_screen: a box comes before the one it is in", node);
            try self.checkNode(node);
        }
        self.painted.clearRetainingCapacity();
        try self.painted.appendSlice(self.allocator, self.nodes);
        ui.motion_paint.apply(&self.instance.world, &view.motions, self.nodes, self.painted.items, self.scale());
        for (self.painted.items) |*node| {
            try self.checkNode(node);
            try self.checkRect(node, node.drawn.of(node.rect));
        }
    }

    fn checkNode(self: *const Glass, node: *const Node) !void {
        for ([_]Rect{ node.rect, node.clip orelse .{}, node.fill_rect, node.mark_rect }) |rect| try self.checkRect(node, rect);
        if (!std.math.isFinite(node.content.x + node.content.y + node.content.w + node.content.h)) return self.wrong("ui_screen: what is in a box has no place", node);
        for ([_]f32{ node.border, node.radius, node.text_size, node.outline, node.shadow, node.glow, node.glow_strength, node.fill, node.dim, node.thickness, node.cut, node.image_slice, node.image_inset, node.most }) |number| {
            if (!std.math.isFinite(number) or number < 0) return self.wrong("ui_screen: a box has a number nobody can draw", node);
        }
        for ([_]ui.layout.Color{ node.color, node.border_color, node.text_color, node.outline_color, node.glow_color }) |color| for (color) |lane| {
            if (!(lane >= 0 and lane <= 1)) return self.wrong("ui_screen: a box has a colour there is none of", node);
        };
        if (node.fill > 1 or !std.math.isFinite(node.value)) return self.wrong("ui_screen: a bar is fuller than full, or holds no number", node);
        if (!std.unicode.utf8ValidateSlice(node.text)) return self.wrong("ui_screen: what a box says is no text", node);
        for (node.runs) |run| {
            if (!std.math.isFinite(run.x) or !std.math.isFinite(run.y)) return self.wrong("ui_screen: a line of words is nowhere", node);
            if (!std.unicode.utf8ValidateSlice(run.text)) return self.wrong("ui_screen: a line was cut inside a letter", node);
        }
    }

    fn checkRect(self: *const Glass, node: *const Node, rect: Rect) !void {
        for ([_]f32{ rect.x, rect.y, rect.w, rect.h }) |number| {
            if (!std.math.isFinite(number)) return self.wrong("ui_screen: a box has no place", node);
        }
        if (rect.w < 0 or rect.h < 0) return self.wrong("ui_screen: a box is less than nothing wide", node);
    }

    fn wrong(self: *const Glass, comptime what: []const u8, node: *const Node) error{FuzzOracle} {
        std.debug.print("\nfuzz oracle: \"{s}\" ({t}, {t}) in a window of {d}x{d}: {any}, its words {d}\n", .{ node.name, node.kind, node.part, self.window[0], self.window[1], node.rect, node.text_size });
        return common.oracle(what, self.input, "");
    }

    /// The same screen laid out with nothing kept has every box where it is.
    fn compareWithNew(self: *Glass) !void {
        // How tall rows are that nobody has seen is a guess, which a new layout makes anew.
        for (self.instance.view.kept) |held| if (held) |kept| for (kept.shapes.values()) |shape| {
            if (shape.heights.items.len != 0) return;
        };
        try self.layOut();
        self.painted.clearRetainingCapacity();
        const Seen = struct { rect: Rect, words: u64 };
        const before = try self.allocator.alloc(Seen, self.nodes.len);
        defer self.allocator.free(before);
        for (self.nodes, before) |*node, *seen| seen.* = .{ .rect = node.rect, .words = std.hash.Wyhash.hash(0, node.text) };
        self.environment += 1;
        try self.layOut();
        if (self.nodes.len != before.len) return common.oracle("ui_screen: a layout from nothing has other boxes than the one that was kept", self.input, "");
        for (self.nodes, before) |*node, seen| {
            if (std.meta.eql(node.rect, seen.rect) and seen.words == std.hash.Wyhash.hash(0, node.text)) continue;
            return self.wrong("ui_screen: a layout from nothing has this elsewhere, or saying something else", node);
        }
    }
};
