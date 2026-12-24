//! **The engine's own story screens** (docs/UI.md → "The talk screen"): what the
//! conversation's (`talk_ops.zig`) and the quests' (`quest_ops.zig`) have in
//! common. Each is a file beside the engine's code, in the game's own theme. A
//! game that lists a screen of the same name gets that one put up instead, and
//! the widgets it names as the engine's are filled, of any kind. Nothing on one is
//! part of the game's state.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const serialization = @import("../scene/serialization.zig");
const ui = @import("../ui/mod.zig");
const engine_screens = @import("engine_screens.zig");
const quest_ops = @import("quest_ops.zig");
const screen_ops = @import("screen_ops.zig");
const talk_ops = @import("talk_ops.zig");
const log = @import("../util/log.zig").scoped(.story);

const Entity = world_mod.Entity;
const World = world_mod.World;
const Session = ops_mod.Session;

/// One of them.
pub const Own = struct {
    /// What every door calls it.
    name: []const u8,
    /// What it is called where a file path would be.
    path: []const u8,
    json: []const u8,

    /// Whether `name` means the engine's in this scene: the game lists none of
    /// its own by that name.
    pub fn isMeant(self: *const Own, session: *const Session, name: []const u8) bool {
        if (!std.mem.eql(u8, name, self.name)) return false;
        const listed = components.screens_mod.find(&session.world) orelse return true;
        return listed.find(name) == null;
    }

    /// Whether this is the engine's, not a game's own.
    pub fn isIt(self: *const Own, instance: *const ui.Instance) bool {
        return std.mem.eql(u8, instance.path(), self.path);
    }

    /// Put it up: the game's own when it lists one that loads, else the engine's, over
    /// whatever takes no input (a HUD) and under every menu. It asks for none of the
    /// places the game's screens have: who has the players' keys is seen.
    pub fn put(self: *const Own, session: *Session) error{OutOfMemory}!*ui.Instance {
        if (!self.isMeant(session, self.name)) {
            if (screen_ops.showFile(session, self.name, true)) {
                if (session.screens.find(self.name)) |instance| return instance;
            } else |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                log.warn("the game's own screen \"{s}\" does not load: the engine's is up in its place", .{self.name});
            }
        }
        const instance = try session.screens.pushByItself(self.name, self.path);
        errdefer _ = session.screens.remove(self.name);
        self.load(session, instance) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => unreachable,
        };
        for (session.screens.shown()) |other| {
            if (other == instance or other.captures_input or other.layer != instance.layer) continue;
            instance.order = @max(instance.order, other.order);
        }
        session.screens.sort();
        return instance;
    }

    /// Take it down again. The engine's own goes without a `screen_hidden`, as it came
    /// without a `screen_shown`: what is on is said by `talk_start` and `talk_end`, and
    /// by the quests' events. A game's own says both.
    pub fn takeDown(self: *const Own, session: *Session) void {
        const instance = session.screens.find(self.name) orelse return;
        if (self.isIt(instance)) {
            _ = session.screens.remove(self.name);
        } else {
            _ = screen_ops.hideScreenNamed(session, self.name);
        }
    }

    /// The engine's in a world of its own, for measuring (`zigame screen <p>
    /// layout <name>`); the caller closes it as any scratch screen.
    pub fn scratch(self: *const Own, session: *Session) api.Error!*ui.Instance {
        const instance = try session.allocator.create(ui.Instance);
        errdefer session.allocator.destroy(instance);
        instance.* = .init(session.allocator);
        errdefer instance.deinit();
        instance.setPath(self.path);
        try self.load(session, instance);
        return instance;
    }

    fn load(self: *const Own, session: *Session, instance: *ui.Instance) api.Error!void {
        var diag = serialization.Diag{};
        serialization.worldFromJsonDiag(session.allocator, &instance.world, &session.registry, self.json, &diag) catch |err| {
            log.err("the {s} screen: {s}", .{ self.name, if (diag.message().len > 0) diag.message() else @errorName(err) });
            return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidJson;
        };
        instance.adopt();
        instance.setName(self.name);
    }
};

/// `#rrggbb`, or `#rrggbbaa` for four.
pub fn hexOf(buffer: *[9]u8, colour: []const f32) []const u8 {
    buffer[0] = '#';
    for (colour, 0..) |share, lane| {
        const byte: u8 = @intFromFloat(@round(std.math.clamp(share, 0, 1) * 255));
        _ = std.fmt.bufPrint(buffer[1 + lane * 2 ..][0..2], "{x:0>2}", .{byte}) catch unreachable;
    }
    return buffer[0 .. 1 + colour.len * 2];
}

/// Whether a screen is one of the engine's own stories', which come up by
/// themselves; a game's own that stands in for one is the game's.
pub fn isIt(instance: *const ui.Instance) bool {
    return boxNameOf(instance) != null;
}

fn boxNameOf(instance: *const ui.Instance) ?[]const u8 {
    if (talk_ops.screen.isIt(instance)) return talk_ops.box_widget;
    return if (quest_ops.screen.isIt(instance)) quest_ops.box_widget else null;
}

/// The box of the engine's own that has to stand in the window as a whole, however much
/// it says, or null: the letters of its screen go by that (`ui.enlarge.standing`).
pub fn boxOf(instance: *const ui.Instance) ?Entity {
    return engine_screens.find(&instance.world, boxNameOf(instance) orelse return null);
}

/// The named widgets of one screen. One it does not have is left out.
pub const Parts = struct {
    world: *World,

    pub fn find(self: *const Parts, name: []const u8) ?Entity {
        return engine_screens.find(self.world, name);
    }

    pub fn show(self: *Parts, name: []const u8, shown: bool) void {
        engine_screens.setShown(self.world, self.find(name) orelse return, shown);
    }

    pub fn say(self: *Parts, name: []const u8, words: []const u8) void {
        engine_screens.setWords(self.world, self.find(name) orelse return, words);
    }

    /// The words of a row: on the widget itself, or on the one of its own that is
    /// there for them.
    pub fn sayIn(self: *Parts, widget: []const u8, words: []const u8) void {
        var buffer: [32]u8 = undefined;
        const own = std.fmt.bufPrint(&buffer, "{s}Words", .{widget}) catch unreachable;
        self.say(if (self.find(own) != null) own else widget, words);
    }

    /// A text in a colour of its own, a role or `#rrggbbaa`.
    pub fn paint(self: *Parts, name: []const u8, colour: []const u8) void {
        const text = self.world.getComponentMut(self.find(name) orelse return, components.Text) orelse return;
        if (!std.mem.eql(u8, text.getColor(), colour)) components.ui_common.setString(&text.color, &text.color_len, colour);
    }

    pub fn fillBar(self: *Parts, name: []const u8, share: f32) void {
        const bar = self.world.getComponentMut(self.find(name) orelse return, components.Bar) orelse return;
        bar.value = bar.min + (bar.max - bar.min) * std.math.clamp(share, 0, 1);
        bar.resolved = true;
    }

    pub fn get(self: *const Parts, comptime Kind: type, name: []const u8) ?*const Kind {
        return self.world.getComponent(self.find(name) orelse return null, Kind);
    }

    fn sizeOf(self: *Parts, comptime Kind: type, entity: Entity, wanted: [2]f32) void {
        const known = self.world.getComponent(entity, Kind) orelse return;
        if (known.size[0] == wanted[0] and known.size[1] == wanted[1]) return;
        const widget = self.world.getComponentMut(entity, Kind).?;
        widget.size[0] = wanted[0];
        widget.size[1] = wanted[1];
    }

    /// How big a widget is at the least, in its own units.
    pub fn size(self: *Parts, name: []const u8, wanted: [2]f32) void {
        const entity = self.find(name) orelse return;
        inline for (.{ components.Panel, components.Text }) |Kind| self.sizeOf(Kind, entity, wanted);
    }
};
