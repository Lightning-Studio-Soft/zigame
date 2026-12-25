//! `zigame check` for effects (docs/EFFECTS.md): every file under `effects/`
//! reads, and every picture it names opens, every model and sound is there;
//! every `Effect` in a scene, every `play_effect` row and every animation's
//! event names an effect that exists, and settings its file declares. An
//! effect that will not read plays nothing and says so only in the log.
//!
//! An **error** is what cannot play (a file that does not read, an effect or a
//! picture that is not there); a **warning** plays, but not as written (a
//! setting its file does not have).
const std = @import("std");
const components = @import("../components/mod.zig");
const world_mod = @import("../ecs/world.zig");
const project_mod = @import("project.zig");
const ops_api = @import("../ops/api.zig");
const asset_path = @import("../assets/asset_path.zig");
const effects = @import("../effects/effects.zig");
const picture = @import("../image/picture.zig");
const sfx = @import("../sound_design/sfx.zig");
const Nearest = @import("../util/nearest_name.zig").Nearest;
const file_name = @import("../package/name.zig");

const Allocator = std.mem.Allocator;
const World = world_mod.World;
const Project = project_mod.Project;
const Definition = effects.Definition;
const library = effects.library;
const picture_files = effects.picture_files;

/// What a sound the engine makes is written with: `made:explosion`.
pub const made_prefix = "made:";

/// Whether `clip`, as a file names it, is a sound the engine makes.
pub fn isMadeSound(clip: []const u8) bool {
    const name = if (std.mem.startsWith(u8, clip, asset_path.assets_dir ++ "/")) clip[asset_path.assets_dir.len + 1 ..] else clip;
    return std.mem.startsWith(u8, name, made_prefix) and effects.made_sounds.exists(name[made_prefix.len..]);
}

/// Whether something can play `name`: a file of the project or a ready one.
pub fn exists(project: *const Project, name: []const u8) bool {
    if (effects.ready.find(name) != null) return true;
    var buffer: [asset_path.max_path_len]u8 = undefined;
    const path = library.pathOf(name, &buffer) orelse return false;
    return project_mod.isSafeRelativePath(path) and project.exists(path);
}

/// The picture files opened so far: many effects are drawn with the same one,
/// and what is wrong with it is said where it is met first.
const Opened = struct {
    allocator: Allocator,
    paths: std.StringHashMapUnmanaged(void) = .empty,

    fn deinit(self: *Opened) void {
        var paths = self.paths.keyIterator();
        while (paths.next()) |path| self.allocator.free(path.*);
        self.paths.deinit(self.allocator);
    }

    fn isFirst(self: *Opened, path: []const u8) error{OutOfMemory}!bool {
        if (self.paths.contains(path)) return false;
        const key = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(key);
        try self.paths.put(self.allocator, key, {});
        return true;
    }
};

/// Check the effect files of the project: all of them, or `only` the one of
/// that name. `collector` has `add(severity, path, line, comptime fmt, args)`.
pub fn checkFiles(allocator: Allocator, collector: anytype, project: *const Project, only: ?[]const u8) error{OutOfMemory}!void {
    const names = try library.listFiles(allocator, project.root);
    defer library.freeNames(allocator, names);
    var opened: Opened = .{ .allocator = allocator };
    defer opened.deinit();
    for (names) |name| {
        if (only) |one| if (!std.mem.eql(u8, name, one)) continue;
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        var buffer: [asset_path.max_path_len]u8 = undefined;
        const path = library.pathOf(name, &buffer) orelse continue;
        if (file_name.reservedIn(path)) |part| try collector.add(.warn, path, null, "Windows keeps the name \"{s}\" for itself: no file can be called so there, and the effect is missing on every Windows computer", .{part});
        const definition = (try read(arena.allocator(), collector, project, path)) orelse continue;
        try checkNames(collector, project, &opened, path, definition);
        try checkPlayed(allocator, collector, project, path, name, definition);
        try checkHits(collector, path, definition);
        try checkRoom(arena.allocator(), collector, path, definition);
    }
}

/// What waits for particles to land waits for good when they fly through
/// everything.
fn checkHits(collector: anytype, path: []const u8, definition: *const Definition) error{OutOfMemory}!void {
    for (definition.emitters) |*part| {
        const name = part.name.slice();
        if (part.plays) |*plays| if (plays.on == .hit and part.collide == .none) {
            try collector.add(.warn, path, null, "{s}: plays \"{s}\" where its particles land, and they fly through everything: give it a collide, or play it on death", .{ name, plays.effect.slice() });
        };
        const parent = if (part.parent) |*parent| parent else continue;
        const above = &definition.emitters[effects.settings.emitterNamed(definition, parent.emitter.slice()) orelse continue];
        if (parent.on == .hit and above.collide == .none) {
            try collector.add(.warn, path, null, "{s}: starts where the particles of {s} land, and those fly through everything: give {s} a collide", .{ name, above.name.slice(), above.name.slice() });
        }
    }
}

/// What its particles play is there, and is not the effect itself.
fn checkPlayed(allocator: Allocator, collector: anytype, project: *const Project, path: []const u8, own: []const u8, definition: *const Definition) error{OutOfMemory}!void {
    for (definition.emitters) |*part| {
        const plays = if (part.plays) |*plays| plays else continue;
        const name = plays.effect.slice();
        if (std.mem.eql(u8, name, own)) {
            try collector.add(.warn, path, null, "{s}: plays the effect it is in: that goes on {d} times and ends", .{ part.name.slice(), effects.played.most_deep });
        } else if (!exists(project, name)) try missing(allocator, collector, .err, project, path, part.name.slice(), "plays", name);
    }
}

fn read(arena: Allocator, collector: anytype, project: *const Project, path: []const u8) error{OutOfMemory}!?*Definition {
    const text = project.readFile(arena, path, effects.format.max_bytes) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        try collector.add(.err, path, null, "cannot read the effect ({s})", .{@errorName(err)});
        return null;
    };
    var why: effects.format.Diag = .{};
    return effects.format.parse(arena, text, &why) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidEffect => {
            try collector.add(.err, path, if (why.line > 0) why.line else null, "{s}", .{why.message()});
            return null;
        },
    };
}

/// One that wants more particles than there can be is never drawn.
fn checkRoom(arena: Allocator, collector: anytype, path: []const u8, definition: *const Definition) error{OutOfMemory}!void {
    const wanted = (try effects.compile.compile(arena, definition)).roomFor(definition);
    if (wanted <= effects.definition.max_gpu_particles) return;
    try collector.add(.warn, path, null, "it wants room for {d} particles at once, and all effects of a picture together have {d}: it is not drawn. Lower a rate, a burst or a life, or give `most`", .{ wanted, effects.definition.max_gpu_particles });
}

/// Everything outside the file that it names.
fn checkNames(collector: anytype, project: *const Project, opened: *Opened, path: []const u8, definition: *const Definition) error{OutOfMemory}!void {
    for (definition.emitters) |*part| {
        try checkPicture(collector, project, opened, .{ path, part.name.slice(), "sprite" }, part.sprite.slice(), true);
        if (part.normal.len > 0) try checkPicture(collector, project, opened, .{ path, part.name.slice(), "normal" }, part.normal.slice(), true);
        if (part.draw == .mesh) try checkModel(collector, project, path, part.name.slice(), "mesh", part.mesh.slice());
        if (part.shape.kind == .mesh and part.shape.mesh.len > 0) try checkModel(collector, project, path, part.name.slice(), "shape.mesh", part.shape.mesh.slice());
    }
    for (definition.beams) |*part| try checkPicture(collector, project, opened, .{ path, part.name.slice(), "sprite" }, part.sprite.slice(), false);
    for (definition.ribbons) |*part| try checkPicture(collector, project, opened, .{ path, part.name.slice(), "sprite" }, part.sprite.slice(), false);
    for (definition.decals) |*part| try checkPicture(collector, project, opened, .{ path, part.name.slice(), "sprite" }, part.sprite.slice(), false);
    for (definition.sounds) |*part| try checkSound(collector, project, path, part.name.slice(), part.clip.slice());
    for (definition.fluids) |*part| if (part.instead.len == 0) {
        try collector.add(.warn, path, null, "{s}: nothing is drawn where the box is not (far away, in a browser, when four boxes are live already): name an emitter in instead", .{part.name.slice()});
    };
}

/// Where a picture is named: the effect's file, the part and its field.
const Named = struct { []const u8, []const u8, []const u8 };

fn checkPicture(collector: anytype, project: *const Project, opened: *Opened, named: Named, name: []const u8, particles: bool) error{OutOfMemory}!void {
    const path, const part, const field = named;
    if (effects.sprites.factsOf(name) != null) return;
    if (!effects.sprites.isFile(name)) {
        var nearest = Nearest.init(name);
        for (&effects.sprites.all) |*facts| nearest.consider(facts.name);
        if (nearest.best) |best| {
            try collector.add(.err, path, null, "{s}: {s} \"{s}\" is no built-in picture; did you mean \"{s}\"?", .{ part, field, name, best });
        } else {
            try collector.add(.err, path, null, "{s}: {s} \"{s}\" is no built-in picture and no file (a file has its folder and its ending: assets/spark.png)", .{ part, field, name });
        }
        return;
    }
    // A sheet somebody baked is a picture only a particle is drawn with.
    const sheet = effects.six_file.isSheet(name) and std.mem.eql(u8, field, "sprite") and particles;
    if (!sheet and !std.ascii.endsWithIgnoreCase(name, ".png")) {
        try collector.add(.err, path, null, "{s}: {s} \"{s}\" is not a PNG", .{ part, field, name });
    } else if (!project.exists(name)) {
        try collector.add(.err, path, null, "{s}: {s} \"{s}\" does not exist", .{ part, field, name });
    } else if (try opened.isFirst(name)) try openPicture(opened.allocator, collector, project, named, name);
}

/// That a picture opens as the card will open it, and that not most of it is
/// read to be thrown away.
fn openPicture(allocator: Allocator, collector: anytype, project: *const Project, named: Named, name: []const u8) error{OutOfMemory}!void {
    const path, const part, const field = named;
    const bytes = project.readFile(allocator, name, picture_files.most_bytes) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.StreamTooLong => collector.add(.err, path, null, "{s}: {s} \"{s}\" is larger than {d} MB, and is not read", .{ part, field, name, picture_files.most_bytes >> 20 }),
        else => collector.add(.err, path, null, "{s}: {s} \"{s}\" cannot be read ({s})", .{ part, field, name, @errorName(err) }),
    };
    defer allocator.free(bytes);
    const is_sheet = effects.six_file.isSheet(name);
    open(allocator, bytes, is_sheet) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return collector.add(.err, path, null, "{s}: {s} \"{s}\" is {s}", .{ part, field, name, picture_files.explain(bytes, err) });
    };
    if (is_sheet) return;
    const size = picture.sizeOf(bytes) catch return;
    if (@max(size[0], size[1]) <= 2 * picture_files.shown_side) return;
    try collector.add(.warn, path, null, "{s}: {s} \"{s}\" is {d} x {d} pixels, and an effect shows {d} a side at most: a smaller one looks the same and loads faster", .{ part, field, name, size[0], size[1], picture_files.shown_side });
}

fn open(allocator: Allocator, bytes: []const u8, is_sheet: bool) picture_files.Error!void {
    if (is_sheet) {
        var layers = try picture_files.openSheet(allocator, bytes);
        layers.deinit(allocator);
    } else {
        var image = try picture_files.open(allocator, bytes);
        image.deinit(allocator);
    }
}

const primitives = [_][]const u8{ "cube", "sphere", "plane", "cylinder", "cone", "torus" };

fn checkModel(collector: anytype, project: *const Project, path: []const u8, part: []const u8, field: []const u8, name: []const u8) error{OutOfMemory}!void {
    if (name.len == 0) {
        try collector.add(.err, path, null, "{s}: draw mesh needs {s}: cube, sphere or a model of the project", .{ part, field });
        return;
    }
    for (primitives) |primitive| if (std.mem.eql(u8, primitive, name)) return;
    const file = asset_path.parseRef(name).path;
    if (!project.exists(file)) try collector.add(.err, path, null, "{s}: {s} \"{s}\" does not exist", .{ part, field, name });
}

fn checkSound(collector: anytype, project: *const Project, path: []const u8, part: []const u8, clip: []const u8) error{OutOfMemory}!void {
    if (clip.len == 0) {
        try collector.add(.warn, path, null, "{s}: a sound with no clip plays nothing", .{part});
        return;
    }
    if (std.mem.startsWith(u8, clip, made_prefix)) {
        const made = clip[made_prefix.len..];
        if (effects.made_sounds.exists(made)) return;
        var nearest = Nearest.init(made);
        for (@typeInfo(effects.made_sounds.Loop).@"enum".field_names) |name| nearest.consider(name);
        for (@typeInfo(sfx.Preset).@"enum".field_names) |name| nearest.consider(name);
        try collector.add(.err, path, null, "{s}: the engine makes no sound called \"{s}\"{s}{s}{s}", .{
            part,
            made,
            if (nearest.best != null) "; did you mean \"" else "",
            nearest.best orelse "",
            if (nearest.best != null) "\"?" else "",
        });
        return;
    }
    if (!project.exists(clip)) try collector.add(.err, path, null, "{s}: clip \"{s}\" does not exist", .{ part, clip });
}

/// Check every `Effect` of the scene `rel`.
pub fn check(allocator: Allocator, collector: anytype, project: *const Project, world: *const World, rel: []const u8) error{OutOfMemory}!void {
    const entities = world.entitiesWith(components.Effect);
    if (entities.len == 0) return;
    const known = collector.effectLibrary(project);
    for (entities) |entity| {
        const effect = world.getComponent(entity, components.Effect) orelse continue;
        var buffer: [96]u8 = undefined;
        const label = world.getName(entity) orelse std.fmt.bufPrint(&buffer, "entity {d}", .{entity}) catch "an entity";
        const name = effect.getEffect();
        if (name.len == 0) {
            try collector.add(.err, rel, null, "{s}: Effect plays nothing: set effect to a name (fire is effects/fire.effect.json, or the ready one)", .{label});
            continue;
        }
        if (!exists(project, name)) {
            try missing(allocator, collector, .err, project, rel, label, "Effect plays", name);
            continue;
        }
        // A file that does not read has said so for itself.
        const entry = known.getQuietly(name) orelse continue;
        try checkSettings(collector, rel, label, effect, entry.definition);
    }
}

/// The effect `name` that `event` of the state machine at `path` plays is there.
pub fn checkEvent(allocator: Allocator, collector: anytype, project: *const Project, path: []const u8, event: []const u8, name: []const u8) error{OutOfMemory}!void {
    if (!exists(project, name)) try missing(allocator, collector, .warn, project, path, event, "plays", name);
}

fn missing(allocator: Allocator, collector: anytype, severity: ops_api.Severity, project: *const Project, rel: []const u8, label: []const u8, comptime plays: []const u8, name: []const u8) error{OutOfMemory}!void {
    var nearest = Nearest.init(name);
    const files = try library.listFiles(allocator, project.root);
    defer library.freeNames(allocator, files);
    for (files) |file| nearest.consider(file);
    for (&effects.ready.all) |*own| nearest.consider(own.name);
    if (nearest.best) |best| {
        try collector.add(severity, rel, null, "{s}: " ++ plays ++ " \"{s}\", and there is no such effect; did you mean \"{s}\"?", .{ label, name, best });
    } else {
        try collector.add(severity, rel, null, "{s}: " ++ plays ++ " \"{s}\", and there is no effects/{s}.effect.json and no ready effect of that name", .{ label, name, name });
    }
}

fn checkSettings(collector: anytype, rel: []const u8, label: []const u8, effect: *const components.Effect, definition: *const Definition) error{OutOfMemory}!void {
    const name = effect.getEffect();
    if (effect.strength != 1 and effects.settings.indexOf(definition, "strength") == null) {
        try collector.add(.warn, rel, null, "{s}: Effect sets strength, and {s} has no such setting", .{ label, name });
    }
    if (effect.color[3] > 0 and effects.settings.indexOf(definition, "color") == null) {
        try collector.add(.warn, rel, null, "{s}: Effect sets color, and {s} has no such setting", .{ label, name });
    }
    for (effect.settingList()) |*row| {
        if (effects.settings.indexOf(definition, row.getName()) != null) continue;
        var nearest = Nearest.init(row.getName());
        for (definition.settings) |*setting| nearest.consider(setting.name.slice());
        try collector.add(.warn, rel, null, "{s}: {s} has no setting called \"{s}\"{s}{s}{s}", .{
            label,
            name,
            row.getName(),
            if (nearest.best != null) "; did you mean \"" else "",
            nearest.best orelse "",
            if (nearest.best != null) "\"?" else "",
        });
    }
}

test {
    _ = @import("effects_check_tests.zig");
}
