//! **A screen with tables behind it, for the tests of this folder**: a world, what
//! the player is doing with it and the rows its lists show, laid out the way the
//! Session does (`kept.nodes`), with no Session.
const std = @import("std");
const components = @import("../components/mod.zig");
const event_bus = @import("../components/event_bus.zig");
const theme_mod = @import("theme.zig");
const layout = @import("layout.zig");
const stack = @import("stack.zig");
const interact = @import("interact.zig");
const kept_mod = @import("kept.zig");
const motion_paint = @import("motion_paint.zig");
const data = @import("data.zig");
const words = @import("words.zig");

const allocator = std.testing.allocator;

pub const Page = struct {
    /// The screen as the Session holds one: its world, its focus, its view.
    instance: stack.Instance,
    root: u32,
    store: data.Store,
    theme: theme_mod.Theme,
    width: u32,
    height: u32,
    environment: u64 = 0,
    edges: layout.Edges = .{},
    outside: ?words.Outside = null,
    /// The last layout.
    nodes: []const layout.Node = &.{},

    pub fn init(width: u32, height: u32) !Page {
        var instance = stack.Instance.init(allocator);
        errdefer instance.deinit();
        const root = try instance.world.createEntity();
        try instance.world.setName(root, "Screen");
        try instance.world.setComponent(root, components.Screen, .{});
        return .{ .instance = instance, .root = root, .store = .init(allocator), .theme = theme_mod.default(), .width = width, .height = height };
    }

    pub fn deinit(self: *Page) void {
        self.instance.deinit();
        self.store.deinit();
    }

    /// A widget called `name` under `parent`.
    pub fn add(self: *Page, name: []const u8, parent: u32, widget: anytype) !u32 {
        const world = &self.instance.world;
        const entity = try world.createEntity();
        try world.setName(entity, name);
        try world.setParent(entity, parent);
        try world.setComponent(entity, @TypeOf(widget), widget);
        return entity;
    }

    /// A list at the top left, `wide` by `tall`, showing the table `items`.
    pub fn list(self: *Page, name: []const u8, items: []const u8, wide: f32, tall: f32) !u32 {
        var made = components.List{ .anchor = .top_left, .pivot = .top_left, .size = .{ wide, tall, 0, 0 } };
        made.setItems(items);
        return self.add(name, self.root, made);
    }

    /// A line of words that fills its row.
    pub fn line(self: *Page, name: []const u8, parent: u32, text: []const u8, tall: f32) !u32 {
        var made = components.Text{ .size = .{ 100, tall, 0, 0 }, .height_mode = .pixels, .text_align = .left, .wrap = false };
        made.setText(text);
        return self.add(name, parent, made);
    }

    /// `count` things for sale in the table `name`: `id`, `name`, `price`, `level`.
    pub fn fill(self: *Page, name: []const u8, count: usize) !*data.Set {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const given = try arena.allocator().alloc([]const data.Field, count);
        for (given, 0..) |*fields, index| fields.* = try thing(arena.allocator(), index);
        const set = try self.store.open(name);
        try set.replace(given);
        return set;
    }

    pub fn thing(arena: std.mem.Allocator, index: usize) ![]const data.Field {
        const fields = try arena.alloc(data.Field, 4);
        fields[0] = .{ .name = "id", .value = .{ .number = @floatFromInt(index + 1) } };
        fields[1] = .{ .name = "name", .value = .{ .text = try std.fmt.allocPrint(arena, "Thing {d}", .{index + 1}) } };
        fields[2] = .{ .name = "price", .value = .{ .number = @floatFromInt((index * 7919) % 1000) } };
        fields[3] = .{ .name = "level", .value = .{ .number = @floatFromInt(index % 60) } };
        return fields;
    }

    pub fn layOut(self: *Page) ![]const layout.Node {
        self.nodes = try kept_mod.nodes(allocator, &self.instance.world, .{
            .width = self.width,
            .height = self.height,
            .edges = self.edges,
            .theme = &self.theme,
            .focus = self.instance.focus,
            .view = &self.instance.view,
            .data = &self.store,
            .environment = self.environment,
            .outside = self.outside,
        }, true);
        return self.nodes;
    }

    /// One frame of a person's hands on it, and what that pressed, chose and
    /// focused. `nodes` is then what the painter draws.
    pub fn frame(self: *Page, input: stack.Input) ![]const event_bus.Event {
        self.instance.bus.beginFrame();
        _ = self.instance.view.step();
        if (self.instance.view.motions.step(&self.instance.world)) self.instance.view.touch();
        _ = try self.layOut();
        var given = input;
        given.tables = &self.store;
        given.scale = layout.scaleOf(&self.theme, self.width, self.height);
        given.room = .{ @floatFromInt(self.width), @floatFromInt(self.height) };
        interact.apply(&self.instance, self.nodes, given);
        _ = try self.layOut();
        return self.instance.bus.queue.items;
    }

    /// What a painter is given: the last layout's nodes, copied into `out`, where their
    /// movements have them now.
    pub fn paint(self: *Page, out: *std.ArrayList(layout.Node)) !void {
        out.clearRetainingCapacity();
        try out.appendSlice(allocator, self.nodes);
        motion_paint.apply(&self.instance.world, &self.instance.view.motions, self.nodes, out.items, layout.scaleOf(&self.theme, self.width, self.height));
    }

    /// How the first node called `name` is painted.
    pub fn drawn(self: *Page, name: []const u8) !layout.Node {
        var out: std.ArrayList(layout.Node) = .empty;
        defer out.deinit(allocator);
        try self.paint(&out);
        for (out.items) |found| if (std.mem.eql(u8, found.name, name)) return found;
        std.debug.print("no node called \"{s}\"\n", .{name});
        return error.NoSuchNode;
    }

    /// `count` frames of hands at rest.
    pub fn wait(self: *Page, count: usize) !void {
        for (0..count) |_| _ = try self.frame(.{});
    }

    /// The first node called `name`.
    pub fn node(self: *Page, name: []const u8) !layout.Node {
        for (self.nodes) |found| if (std.mem.eql(u8, found.name, name)) return found;
        std.debug.print("no node called \"{s}\"\n", .{name});
        return error.NoSuchNode;
    }

    /// The box behind the row at `position` of the first list, or null when it is
    /// not laid out.
    pub fn row(self: *Page, position: usize) ?layout.Node {
        for (self.nodes) |found| if (found.part == .row and found.row_index == position) return found;
        return null;
    }

    /// How many nodes are this piece.
    pub fn pieces(self: *Page, part: layout.Part) usize {
        var many: usize = 0;
        for (self.nodes) |found| if (found.part == part) {
            many += 1;
        };
        return many;
    }

    /// What the rows in sight say, one after the other, from the widget called
    /// `name`.
    pub fn said(self: *Page, name: []const u8, buffer: []u8) []const u8 {
        var writer: std.Io.Writer = .fixed(buffer);
        for (self.nodes) |found| {
            if (!std.mem.eql(u8, found.name, name)) continue;
            if (writer.end != 0) writer.writeAll(" | ") catch break;
            writer.writeAll(found.text) catch break;
        }
        return writer.buffered();
    }
};
