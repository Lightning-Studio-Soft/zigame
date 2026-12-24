//! **Which debug-draw layers are on**:
//! seventeen switches over the picture — colliders, triggers,
//! character probes, the camera frustum, light and audio ranges, waypoints,
//! the physics contact points, the procedural worlds' chunks, a fight's boxes,
//! the physics kit's ragdoll motors and ropes, a crowd's flow field, cloth
//! garments + anatomical colliders, the bodies characters fall with, who a
//! network game tells of what, where its host judged a shot, and the ground
//! agents walk on.
//!
//! One value, spelled three ways, so every door says it the same:
//!
//! - a struct of bools (this type) — the Session's `debug_draw`, the editor's
//!   `editor.json`, the menu's rows;
//! - a comma list of names (`colliders,triggers`, `all`, `none`) — the CLI's
//!   `screenshot --debug` and the MCP tools;
//! - `Layer`, one name at a time, with the words the menu and the docs use.
//!
//! Pure and allocation-free: it is reached from `ops/api.zig`, which is in the
//! browser-clean tier (docs/WEB.md), so it imports nothing but `std`.
const std = @import("std");

/// One debug-draw layer, in the order the menu lists them.
pub const Layer = enum {
    colliders,
    triggers,
    probes,
    frustum,
    lights,
    audio,
    waypoints,
    contacts,
    chunks,
    hitboxes,
    motors,
    ropes,
    flow_field,
    cloth,
    bodies,
    told,
    shots,
    nav_mesh,

    /// What the menu row says.
    pub fn label(self: Layer) []const u8 {
        return switch (self) {
            .colliders => "Colliders",
            .triggers => "Triggers",
            .probes => "Character probes",
            .frustum => "Camera frustum",
            .lights => "Light ranges",
            .audio => "Audio ranges",
            .waypoints => "Waypoints",
            .contacts => "Contact points",
            .chunks => "Terrain chunks",
            .hitboxes => "Fighting boxes",
            .motors => "Ragdoll motors",
            .ropes => "Ropes",
            .flow_field => "Crowd flow field",
            .cloth => "Cloth",
            .bodies => "Character bodies",
            .told => "Who is told",
            .shots => "Judged shots",
            .nav_mesh => "Walkable ground",
        };
    }

    /// One line on what the layer draws — the menu's tooltip, the tool's
    /// description and the docs' table say the same thing.
    pub fn description(self: Layer) []const u8 {
        return switch (self) {
            .colliders => "every Collider, CharacterBody capsule and tile collider, coloured by collision layer; static ones dimmer, ones with no body (no RigidBody, or disabled) grey and dashed; every Joint's anchor, axis and target (orange) and every Vehicle's wheels",
            .triggers => "trigger bodies (RigidBody.is_trigger) dashed in their layer colour, and the boxes Trigger, Checkpoint, Switch, SceneLoader, SaveTrigger, Hitbox and Collectible notice things with, dashed amber; Buoyancy water boxes (blue) with their surface",
            .probes => "each CharacterBody's ground probe (green grounded, red in the air), the ground normal and its step height",
            .frustum => "what the scene's active Camera sees",
            .lights => "point light ranges, spot cones and the sun's direction",
            .audio => "spatial AudioSource min (solid) and max (dashed) distances; ReverbZone boxes and their fade",
            .waypoints => "Mover paths, their points and the one it is walking to; an oscillator's span",
            .contacts => "physics contact points (red) and their normals (yellow) from the last step",
            .chunks => "every streamed chunk of a Planet or TerrainVolume, coloured by level of detail (white the finest, blue the coarsest), dashed while still to be built",
            .hitboxes => "each Fighter's hurt boxes (green) and push box (yellow, dashed), and the hit (red) and throw (magenta) boxes its move puts out this frame (docs/FIGHTING.md)",
            .motors => "each ActiveRagdoll's driven joints (a ring each: green while the motors are on, grey and dashed when limp) and its balance target (a dashed line from the pelvis to a cross); each Grab's line to what it holds",
            .ropes => "each Rope's anchor and a line per link out to what it holds (the winch's slack dashed, a ring for the links wound in); before Play, a dashed grey line to where it will hold its target",
            .flow_field => "each Crowd's flow field: an arrow per cell toward its target (teal), blocked cells crossed (red) and target cells ringed (white)",
            .cloth => "each Cloth garment's wireframe (violet), its pinned anchors (gold) and each ClothCollider's shape (cyan)",
            .bodies => "each Ragdoll's body: left blue, right orange, middle white; limp, how far each joint bends",
            .told => "a network game: each Replicated thing boxed green when the player the camera follows (else the lowest slot) is told of it, dashed when not: grey too far, blue another room, red out of sight, violet for others; the Rooms, net.relevance's reach and the lines of sight (docs/NETWORKING.md)",
            .shots => "a host with net.fair_hits: each blow of the last three seconds as a line, green when it counted, orange when cover saved the target, red when that player did not see it there, grey when it met nobody; the target solid where they saw it, dashed white where the host had it",
            .nav_mesh => "the ground agents walk on, its edges and links, and each agent's way (amber waits, red is stuck)",
        };
    }
};

/// How many layers there are.
pub const layer_count: usize = std.meta.tags(Layer).len;

/// Longest `format` answer: every name and a comma between each pair.
pub const max_list_len: usize = blk: {
    var total: usize = 0;
    for (std.meta.tags(Layer)) |layer| total += @tagName(layer).len + 1;
    break :blk total;
};

pub const Toggles = struct {
    colliders: bool = false,
    triggers: bool = false,
    probes: bool = false,
    frustum: bool = false,
    lights: bool = false,
    audio: bool = false,
    waypoints: bool = false,
    contacts: bool = false,
    chunks: bool = false,
    hitboxes: bool = false,
    motors: bool = false,
    ropes: bool = false,
    flow_field: bool = false,
    cloth: bool = false,
    bodies: bool = false,
    told: bool = false,
    shots: bool = false,
    nav_mesh: bool = false,

    /// Every layer on.
    pub const all: Toggles = .{
        .colliders = true,
        .triggers = true,
        .probes = true,
        .frustum = true,
        .lights = true,
        .audio = true,
        .waypoints = true,
        .contacts = true,
        .chunks = true,
        .hitboxes = true,
        .motors = true,
        .ropes = true,
        .flow_field = true,
        .cloth = true,
        .bodies = true,
        .told = true,
        .shots = true,
        .nav_mesh = true,
    };

    /// Nothing on — the default everywhere, so a host that never heard of
    /// debug draw renders exactly what it always did.
    pub const none: Toggles = .{};

    pub fn get(self: Toggles, layer: Layer) bool {
        return switch (layer) {
            inline else => |tag| @field(self, @tagName(tag)),
        };
    }

    pub fn set(self: *Toggles, layer: Layer, on: bool) void {
        switch (layer) {
            inline else => |tag| @field(self, @tagName(tag)) = on,
        }
    }

    /// Anything on at all — what decides whether a frame builds any geometry.
    pub fn any(self: Toggles) bool {
        return self.count() > 0;
    }

    pub fn count(self: Toggles) usize {
        var total: usize = 0;
        for (std.meta.tags(Layer)) |layer| {
            if (self.get(layer)) total += 1;
        }
        return total;
    }

    /// `self` with every layer of `other` switched on too.
    pub fn with(self: Toggles, other: Toggles) Toggles {
        var result = self;
        for (std.meta.tags(Layer)) |layer| {
            if (other.get(layer)) result.set(layer, true);
        }
        return result;
    }

    /// `self` with every layer of `other` switched off.
    pub fn without(self: Toggles, other: Toggles) Toggles {
        var result = self;
        for (std.meta.tags(Layer)) |layer| {
            if (other.get(layer)) result.set(layer, false);
        }
        return result;
    }

    pub fn eql(self: Toggles, other: Toggles) bool {
        return std.meta.eql(self, other);
    }

    pub const ParseError = error{UnknownLayer};

    /// Read a comma list: `colliders,triggers`, `all`, `none` or empty.
    /// Spaces around a name are fine and so is a repeated name; an unknown one
    /// is `error.UnknownLayer` with the offending word in `bad` (when given),
    /// so a door can say which word it did not know.
    pub fn parse(text: []const u8, bad: ?*[]const u8) ParseError!Toggles {
        var result: Toggles = .{};
        var names = std.mem.splitScalar(u8, text, ',');
        while (names.next()) |raw| {
            const name = std.mem.trim(u8, raw, " \t\r\n");
            if (name.len == 0) continue;
            if (std.ascii.eqlIgnoreCase(name, "none")) continue;
            if (std.ascii.eqlIgnoreCase(name, "all")) {
                result = all;
                continue;
            }
            const layer = layerNamed(name) orelse {
                if (bad) |out| out.* = name;
                return error.UnknownLayer;
            };
            result.set(layer, true);
        }
        return result;
    }

    /// The comma list for this set, in menu order, or `none`. Fits in
    /// `max_list_len` bytes.
    pub fn format(self: Toggles, buffer: []u8) []const u8 {
        var length: usize = 0;
        for (std.meta.tags(Layer)) |layer| {
            if (!self.get(layer)) continue;
            const name = @tagName(layer);
            const separator: usize = if (length > 0) 1 else 0;
            if (length + separator + name.len > buffer.len) break;
            if (separator == 1) {
                buffer[length] = ',';
                length += 1;
            }
            @memcpy(buffer[length..][0..name.len], name);
            length += name.len;
        }
        if (length == 0) {
            const word = "none";
            const fits = @min(word.len, buffer.len);
            @memcpy(buffer[0..fits], word[0..fits]);
            return buffer[0..fits];
        }
        return buffer[0..length];
    }
};

/// The layer a name spells (case-insensitive), or null.
pub fn layerNamed(name: []const u8) ?Layer {
    for (std.meta.tags(Layer)) |layer| {
        if (std.ascii.eqlIgnoreCase(name, @tagName(layer))) return layer;
    }
    return null;
}

test {
    _ = @import("toggles_tests.zig");
}
