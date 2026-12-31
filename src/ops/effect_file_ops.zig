//! **Effect files through the ops** (docs/EFFECTS.md -> "Making one", "Looking
//! at one", "Baking a sheet"): what effects there are, a new one from a
//! sentence, from another or from its own text, a strip of pictures of one with
//! what stands out in them, and simulated smoke or fire as a sheet of frames.
//!
//! A refusal is an answer (`refused`), never an error. The pictures come from
//! `Session.renderer`, on a stage of their own (`effects/stage.zig`): the game
//! that is open is not touched and what plays in it goes on.
const std = @import("std");
const api = @import("api.zig");
const picture_errors = @import("picture_errors.zig");
const ops_mod = @import("ops.zig");
const effects = @import("../effects/effects.zig");
const words_mod = @import("../effects/words.zig");
const asset_path = @import("../assets/asset_path.zig");
const validate = @import("../project/validate.zig");
const asset_render_ops = @import("asset_render_ops.zig");
const png = @import("../image/png.zig");
const file_name = @import("../package/name.zig");
const log = @import("../util/log.zig").scoped(.effects);
const shell_word = @import("../util/shell_word.zig");

const Allocator = std.mem.Allocator;
const Session = ops_mod.Session;
const Stage = effects.stage.Stage;
const Definition = effects.Definition;
const library = effects.library;
const look_over = effects.look_over;

const strips_folder = ".zigame/captures/effects";
const sheets_folder = "assets/effects";

/// The most pictures one strip has.
pub const most_frames = 24;
/// Seconds the longest strip covers.
const most_seconds = 30;

fn refuse(result: anytype, comptime text: []const u8, args: anytype) error{OutOfMemory}!@TypeOf(result.*) {
    result.refused = try std.fmt.allocPrint(result.arena.allocator(), text, args);
    return result.*;
}

// ─── What there is ──────────────────────────────────────────────────────────

/// `effects` (the vtable entry).
pub fn opEffects(ctx: *anyopaque, allocator: Allocator, request: api.EffectsRequest) api.Error!api.EffectsReport {
    const session: *Session = @ptrCast(@alignCast(ctx));
    var result: api.EffectsReport = .{ .arena = try api.newArena(allocator) };
    errdefer api.freeArena(result.arena);
    const arena = result.arena.allocator();
    var known = library.Library.init(session.allocator, session.project.root);
    known.quiet = true;
    defer known.deinit();
    if (request.name.len > 0) {
        const name = nameFrom(request.name);
        const entry = known.getQuietly(name);
        // One that will not read is found wrong, not missing, by who asks that.
        if (entry == null and !(request.check and known.broken(name))) return refuse(&result, "{s}", .{try whyNone(arena, &known, session.project.root, name)});
        const rows = try arena.alloc(api.EffectRow, 1);
        rows[0] = if (entry) |one| try rowOf(arena, &known, name, one) else try brokenRow(arena, &known, name);
        result.rows = rows;
        if (entry) |one| result.text = try effects.format.stringify(arena, one.definition);
        if (request.check) result.findings = try findingsOf(session, arena, name);
        return result;
    }
    const files = try library.listFiles(session.allocator, session.project.root);
    defer library.freeNames(session.allocator, files);
    var rows: std.ArrayList(api.EffectRow) = .empty;
    for (files) |name| {
        try rows.append(arena, if (known.getQuietly(name)) |entry| try rowOf(arena, &known, name, entry) else try brokenRow(arena, &known, name));
    }
    ready: for (&effects.ready.all) |*ready| {
        for (files) |name| if (std.mem.eql(u8, name, ready.name)) continue :ready;
        const entry = known.getQuietly(ready.name) orelse continue;
        try rows.append(arena, try rowOf(arena, &known, ready.name, entry));
    }
    result.rows = rows.items;
    if (request.check) result.findings = try findingsOf(session, arena, null);
    return result;
}

/// What `zigame check` says of the effect files, or of `only` the one.
fn findingsOf(session: *Session, arena: Allocator, only: ?[]const u8) error{OutOfMemory}![]const api.Diagnostic {
    const found = try validate.validateEffects(session.allocator, &session.project, only);
    defer validate.freeDiagnostics(session.allocator, found);
    const own = try arena.alloc(api.Diagnostic, found.len);
    for (found, own) |*one, *copy| copy.* = .{
        .severity = one.severity,
        .message = try arena.dupe(u8, one.message),
        .path = if (one.path) |path| try arena.dupe(u8, path) else null,
        .line = one.line,
    };
    return own;
}

fn brokenRow(arena: Allocator, known: *const library.Library, name: []const u8) error{OutOfMemory}!api.EffectRow {
    var buffer: [asset_path.max_path_len]u8 = undefined;
    return .{ .name = try arena.dupe(u8, name), .file = try arena.dupe(u8, library.pathOf(name, &buffer) orelse ""), .problem = try arena.dupe(u8, known.whyNot(name)) };
}

fn rowOf(arena: Allocator, known: *library.Library, name: []const u8, entry: *library.Entry) error{OutOfMemory}!api.EffectRow {
    const definition = entry.definition;
    const variant = try known.hold(entry, &.{});
    defer known.release(variant);
    var particles: u32 = 0;
    for (variant.compiled.emitters) |*emitter| particles += emitter.places;
    var settings: std.Io.Writer.Allocating = .init(arena);
    const writer = &settings.writer;
    for (definition.settings, 0..) |*setting, index| {
        writer.print("{s}{s}=", .{ if (index > 0) " " else "", setting.name.slice() }) catch return error.OutOfMemory;
        var hex: [9]u8 = undefined;
        if (setting.color) |color| {
            writer.writeAll(effects.curve.hexOf(color, &hex) orelse "a colour") catch return error.OutOfMemory;
        } else writer.print("{d}", .{setting.number orelse 1}) catch return error.OutOfMemory;
    }
    return .{
        .name = try arena.dupe(u8, name),
        .about = try arena.dupe(u8, definition.about.slice()),
        .file = try arena.dupe(u8, entry.path),
        .seconds = @round((if (definition.loop) definition.length else effects.played.wholeOf(known, entry).moves) / definition.speed * 100) / 100,
        .loops = definition.loop,
        .particles = particles,
        .settings = settings.written(),
    };
}

/// `effects/fire.effect.json`, `effects/fire` and `fire` are the same effect.
fn nameFrom(given: []const u8) []const u8 {
    if (library.nameOf(given)) |name| return name;
    return if (std.mem.startsWith(u8, given, library.folder ++ "/")) given[library.folder.len + 1 ..] else given;
}

/// Why nothing is called `name`, with the nearest that is.
fn whyNone(arena: Allocator, known: *const library.Library, root: []const u8, name: []const u8) error{OutOfMemory}![]const u8 {
    if (known.broken(name)) return std.fmt.allocPrint(arena, "effects/{s}.effect.json cannot be read: {s}", .{ name, known.whyNot(name) });
    var nearest = @import("../util/nearest_name.zig").Nearest.init(name);
    const files = try library.listFiles(arena, root);
    for (files) |file| nearest.consider(file);
    for (&effects.ready.all) |*ready| nearest.consider(ready.name);
    if (nearest.best) |best| return std.fmt.allocPrint(arena, "there is no effect called `{s}`; did you mean `{s}`?", .{ name, best });
    return std.fmt.allocPrint(arena, "there is no effect called `{s}`; `zigame effect <project> ls` lists them", .{name});
}

// ─── A strip of pictures ────────────────────────────────────────────────────

/// `effect_strip` (the vtable entry).
pub fn opEffectStrip(ctx: *anyopaque, allocator: Allocator, request: api.EffectStripRequest) api.Error!api.EffectStrip {
    const session: *Session = @ptrCast(@alignCast(ctx));
    var result: api.EffectStrip = .{ .arena = try api.newArena(allocator) };
    errdefer api.freeArena(result.arena);
    const arena = result.arena.allocator();
    const name = nameFrom(request.name);
    const renderer = session.renderer orelse return refuse(&result, "there is nothing here to draw it with", .{});
    if (request.frames == 0 or request.frames > most_frames) return refuse(&result, "a strip has 1 to {d} pictures", .{most_frames});
    if (request.width < 16 or request.height < 16 or request.width > 1920 or request.height > 1920) return refuse(&result, "a picture is 16 to 1920 pixels a side", .{});
    const asked = std.meta.stringToEnum(enum { auto, day, dusk, night }, request.light) orelse return refuse(&result, "`light` is auto, day, dusk or night, not `{s}`", .{request.light});
    const motion = std.meta.stringToEnum(effects.stage.Motion, request.motion) orelse return refuse(&result, "`motion` is auto, still, swing or fly, not `{s}`", .{request.motion});
    const out = if (request.out.len > 0) request.out else try std.fmt.allocPrint(arena, "{s}/{s}{s}.png", .{ strips_folder, try flat(arena, name), if (request.simple) "-simple" else "" });
    if (!std.mem.startsWith(u8, out, ".zigame/") or !std.mem.endsWith(u8, out, ".png") or asset_path.escapesProject(out)) return refuse(&result, "a strip goes to a PNG under .zigame/, not {s}", .{out});

    var named: [effects.definition.max_settings + 4]effects.settings.Named = undefined;
    var why: effects.format.Diag = .{};
    const set = effects.settings.parseText(request.settings, &named, &why) catch return refuse(&result, "{s}", .{why.message()});

    // First without floor or wall, small and quick: where it is and how large.
    const bare = Stage.create(session.allocator, session.project.root, .bare, 0) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return refuse(&result, "the stage could not be set ({s})", .{@errorName(err)}),
    };
    defer bare.destroy();
    bare.system.simple = request.simple;
    const entry = bare.system.library.getQuietly(name) orelse return refuse(&result, "{s}", .{try whyNone(arena, &bare.system.library, session.project.root, name)});
    // A copy: it may play itself, and what is played is changed below.
    const definition = try effects.format.clone(arena, entry.definition);
    effects.settings.check(definition, set, &why) catch return refuse(&result, "{s}: {s}", .{ name, why.message() });
    const light: effects.stage.Light = switch (asked) {
        .auto => effects.stage.lightOf(&bare.system.library, entry, 0),
        .day => .day,
        .dusk => .dusk,
        .night => .night,
    };
    const whole = effects.played.wholeOf(&bare.system.library, entry);
    // A scorch lies there for a while after all is over: one look at it does.
    const lasting = if (definition.loop) entry.moves else whole.moves;
    const seconds = std.math.clamp(if (request.seconds > 0) request.seconds else lasting, 0.05, most_seconds);
    // What lies over the whole picture and what shakes it would hide where it is.
    const plain = try plainText(arena, definition);
    try plainPlayed(arena, &bare.system.library, definition, 1);
    _ = bare.system.library.put(plain_name, plain, &why) catch return refuse(&result, "{s}", .{why.message()});
    if (!bare.begin(plain_name, set, request.seed, motionOf(motion, definition), request.lift)) return refuse(&result, "it would not start", .{});

    // As large as a setting makes it.
    const reach = whole.reach * bare.playedSize();
    const frames = request.frames;
    const measured = try arena.alloc(look_over.Frame, frames);
    const moments = try arena.alloc(f32, frames);
    for (moments, 0..) |*at, index| at.* = momentOf(@intCast(index), frames, seconds, definition.loop);
    var middle: [3]f32 = .{ if (bare.motion == .fly) -1.5 else 0, bare.height, 0 };
    var away = std.math.clamp(Stage.holding(reach), 2.5, most_away);
    // Rain is looked at from within, from where a player would stand.
    const within = effects.stage.surrounds(definition);
    if (within) {
        middle = .{ 0, 1.9, 0 };
        away = 5.5;
    }
    bare.within = within;
    // From where all of it is in the picture, from nearer and nearer until it
    // is found, then as near as it may be.
    var framed = false;
    var over = false;
    for (0..most_looks) |_| {
        bare.aim(middle, away);
        if (!bare.begin(plain_name, set, request.seed, motionOf(motion, definition), request.lift)) return refuse(&result, "it would not start", .{});
        const box = (try measure(session, renderer, bare, measured, moments)) orelse {
            // Small beside how far it may fly: a dot nobody sees from there.
            if (within or away < 1.5) break;
            away *= 0.5;
            continue;
        };
        over = over or !bare.goes();
        if (within) break;
        // Cut off by the picture's edge: how large it is shows from farther.
        if (away < most_away and look_over.isCut(&box)) {
            away = @min(away * 1.7, most_away);
            framed = false;
            continue;
        }
        if (framed) break;
        // A few pixels only tell where it is: what it is shows from nearer.
        framed = @max(box[2] - box[0], box[3] - box[1]) > 0.25;
        // Nobody said how long to look: until nothing shows any more.
        if (framed and request.seconds <= 0 and !definition.loop) {
            const end = look_over.endOf(measured);
            for (moments, 0..) |*at, index| at.* = momentOf(@intCast(index), frames, end, false);
        }
        const high = Stage.seen(away);
        const wide = high * @as(f32, look_width) / look_height;
        const right = 0.5 * (box[0] + box[2]) - 0.5;
        const down = 0.5 * (box[1] + box[3]) - 0.5;
        // The camera stands a little to the side: near enough for a shift.
        middle = .{ middle[0] + right * wide, middle[1] - down * high, middle[2] };
        const fills = @max((box[2] - box[0]) * wide / (@as(f32, @floatFromInt(request.width)) / @as(f32, @floatFromInt(request.height))), (box[3] - box[1]) * high);
        away = std.math.clamp(away * fills * 1.3 / high, 1.2, most_away);
    }

    // Then on the stage, as large as asked for.
    const stage = Stage.create(session.allocator, session.project.root, light, reach) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return refuse(&result, "the stage could not be set ({s})", .{@errorName(err)}),
    };
    defer stage.destroy();
    stage.system.simple = request.simple;
    stage.within = within;
    stage.aim(middle, away);
    if (!stage.begin(name, set, request.seed, motion, request.lift)) return refuse(&result, "it would not start", .{});
    const tiles = try arena.alloc(asset_render_ops.Tile, frames);
    const rows = try arena.alloc(api.EffectStripFrame, frames);
    for (tiles, rows, measured, moments) |*tile, *row, *numbers, at| {
        stage.run(at);
        const pixels = renderer.render(arena, &stage.world, .game, request.width, request.height, stage.time) catch |err| return refuse(&result, "the picture could not be drawn ({s})", .{picture_errors.words(err)});
        tile.* = .{ .pixels = pixels, .label = try std.fmt.allocPrint(arena, "{d:.2}s", .{at}) };
        row.* = .{ .seconds = at, .covered = numbers.covered, .strong = numbers.strong, .blown = numbers.blown };
    }
    const sheet = try asset_render_ops.composeSheet(arena, tiles, request.width, request.height, asset_render_ops.sheet_max_side);
    const file = png.encodeRgba(arena, sheet.width, sheet.height, sheet.pixels) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return refuse(&result, "the PNG could not be written ({s})", .{@errorName(err)}),
    };
    session.project.writeFile(out, file) catch |err| return refuse(&result, "{s} could not be written ({s})", .{ out, @errorName(err) });
    result.path = try arena.dupe(u8, out);
    result.width = sheet.width;
    result.height = sheet.height;
    result.frames = rows;
    result.notes = try look_over.notes(arena, definition, measured, over);
    return result;
}

const look_width = 320;
const look_height = 240;
/// Metres from which the largest effect is looked at.
const most_away: f32 = 200;
/// Times an effect is looked at before its strip is drawn: twice or three
/// times for most.
const most_looks = 9;
const plain_name = "zigame-look";

fn motionOf(asked: effects.stage.Motion, definition: *const Definition) effects.stage.Motion {
    return if (asked == .auto) effects.stage.motionFor(definition) else asked;
}

/// When picture `index` of `frames` is taken: the first soon after the start,
/// the last at the end. What goes on is looked at evenly; what bursts, does
/// most of it at once, and is looked at closer there.
fn momentOf(index: u32, frames: u32, seconds: f32, goes_on: bool) f32 {
    const first = @min(0.05, seconds * 0.5);
    if (frames < 2) return seconds * @as(f32, if (goes_on) 0.4 else 0.15);
    const share = @as(f32, @floatFromInt(index)) / @as(f32, @floatFromInt(frames - 1));
    return first + (seconds - first) * if (goes_on) share else std.math.pow(f32, share, 1.6);
}

fn notLookedAt(err: anyerror) api.Error {
    const told = picture_errors.of(err);
    return if (told == error.RenderFailed) error.NotSupported else told;
}

/// Small pictures of what `stage` plays from now on, measured; the box round
/// all of it.
fn measure(session: *Session, renderer: ops_mod.Renderer, stage: *Stage, out: []look_over.Frame, moments: []const f32) api.Error!?[4]f32 {
    const gpa = session.allocator;
    const playing = stage.world.effects;
    stage.world.effects = null;
    const empty = renderer.render(gpa, &stage.world, .game, look_width, look_height, 0) catch |err| return notLookedAt(err);
    defer gpa.free(empty);
    stage.world.effects = playing;
    for (out, 0..) |*frame, index| {
        stage.run(moments[index]);
        const pixels = renderer.render(gpa, &stage.world, .game, look_width, look_height, stage.time) catch |err| return notLookedAt(err);
        defer gpa.free(pixels);
        frame.* = try look_over.measure(gpa, empty, pixels, look_width, look_height);
        frame.seconds = stage.time;
    }
    return look_over.together(out);
}

/// The same for every effect the particles of `definition` play, in `known`.
fn plainPlayed(arena: Allocator, known: *library.Library, definition: *const Definition, depth: u32) error{OutOfMemory}!void {
    if (depth > effects.played.most_deep) return;
    var names: effects.played.Names = .of(definition);
    while (names.next()) |name| {
        const entry = known.getQuietly(name) orelse continue;
        // Its own is gone once another is put in its place.
        const own = try effects.format.clone(arena, entry.definition);
        try plainPlayed(arena, known, own, depth + 1);
        if (own.screens.len == 0 and own.shakes.len == 0) continue;
        var why: effects.format.Diag = .{};
        _ = known.put(name, try plainText(arena, own), &why) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory;
    }
}

/// `definition` without what covers or shakes the whole picture.
fn plainText(arena: Allocator, definition: *const Definition) error{OutOfMemory}![]const u8 {
    const plain = try effects.format.clone(arena, definition);
    plain.screens = &.{};
    plain.shakes = &.{};
    // A setting may drive what is gone now.
    var settings: std.ArrayList(effects.definition.Setting) = .empty;
    for (plain.settings) |setting| {
        var kept = setting;
        var drives: std.ArrayList(effects.definition.Path) = .empty;
        for (setting.drives) |path| {
            if (effects.settings.find(plain, path.slice())) |_| try drives.append(arena, path) else |_| {}
        }
        if (drives.items.len == 0 and !effects.settings.handsOn(plain)) continue;
        kept.drives = drives.items;
        try settings.append(arena, kept);
    }
    plain.settings = settings.items;
    return effects.format.stringify(arena, plain);
}

/// `name` as one word for a file: `traps/spikes` is `traps-spikes`.
fn flat(arena: Allocator, name: []const u8) error{OutOfMemory}![]const u8 {
    const out = try arena.dupe(u8, name);
    for (out) |*byte| if (!std.ascii.isAlphanumeric(byte.*) and byte.* != '-' and byte.* != '_') {
        byte.* = '-';
    };
    return out;
}

// ─── A new one ──────────────────────────────────────────────────────────────

/// `make_effect` (the vtable entry).
pub fn opMakeEffect(ctx: *anyopaque, allocator: Allocator, request: api.MakeEffectRequest) api.Error!api.MadeEffect {
    const session: *Session = @ptrCast(@alignCast(ctx));
    var result: api.MadeEffect = .{ .arena = try api.newArena(allocator) };
    errdefer api.freeArena(result.arena);
    const arena = result.arena.allocator();
    if (request.json.len > 0 and request.like.len > 0) return refuse(&result, "give `like` or the whole `json`, not both", .{});
    if (request.json.len == 0 and request.like.len == 0 and request.words.len == 0) return refuse(&result, "say in `words` what it looks like, or name the effect it is `like`", .{});

    var known = library.Library.init(session.allocator, session.project.root);
    known.quiet = true;
    defer known.deinit();
    var ready_ones = library.Library.init(session.allocator, "");
    defer ready_ones.deinit();
    var why: effects.format.Diag = .{};
    var made: *Definition = undefined;
    if (request.json.len > 0) {
        made = effects.format.parse(arena, request.json, &why) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidEffect => return refuse(&result, "{s}", .{why.message()}),
        };
        if (made.about.len == 0 and request.words.len > 0) made.about = aboutFrom(request.words);
    } else {
        var heard = try words_mod.read(arena, request.words);
        const like = if (request.like.len > 0) nameFrom(request.like) else heard.like orelse {
            var list: std.Io.Writer.Allocating = .init(arena);
            for (&effects.ready.all, 0..) |*ready, index| list.writer.print("{s}{s}", .{ if (index > 0) ", " else "", ready.name }) catch return error.OutOfMemory;
            const meant = if (effects.sentence.meant(heard.words)) |word| try std.fmt.allocPrint(arena, " (did you mean `{s}`?)", .{word}) else "";
            return refuse(&result, "none of the ready effects is near \"{s}\"{s}; name one with `like` ({s}), or give the whole file as `json`", .{ request.words, meant, list.written() });
        };
        // A sentence speaks of a ready effect, so the same words make the same
        // file every time; the project's own is named with `like`.
        const from = if (request.like.len > 0) &known else &ready_ones;
        const entry = from.getQuietly(like) orelse return refuse(&result, "{s}", .{try whyNone(arena, from, session.project.root, like)});
        made = try effects.format.clone(arena, entry.definition);
        result.like = try arena.dupe(u8, like);
        result.changes = try words_mod.apply(arena, made, &heard, like);
        result.unused = heard.unused;
        if (request.words.len > 0) made.about = aboutFrom(request.words);
    }
    if (request.settings.len > 0) {
        var named: [effects.definition.max_settings + 4]effects.settings.Named = undefined;
        const set = effects.settings.parseText(request.settings, &named, &why) catch return refuse(&result, "{s}", .{why.message()});
        words_mod.settle(made, set, &why) catch return refuse(&result, "{s}", .{why.message()});
    }
    effects.settings.validate(made, &why) catch return refuse(&result, "{s}", .{why.message()});

    const name = if (request.name.len > 0) nameFrom(request.name) else try freeName(session, arena, try words_mod.nameFor(arena, request.words, result.like));
    var buffer: [asset_path.max_path_len]u8 = undefined;
    const path = library.pathOf(name, &buffer) orelse return refuse(&result, "`{s}` is too long a name for an effect", .{name});
    if (!isFileName(name)) return refuse(&result, "`{s}` is not a name for an effect: letters, digits, `_`, `-`, and `/` for a folder", .{name});
    if (file_name.reservedIn(path)) |part| return refuse(&result, "`{s}` is a name Windows keeps for itself, and no file can be called so there; give another `name`", .{part});
    result.replaced = session.project.exists(path);
    if (result.replaced and !request.replace) return refuse(&result, "{s} is there already; give another `name`, or `replace`", .{path});
    result.instead_of_ready = !result.replaced and effects.ready.find(name) != null;
    // A file nobody can read would still stand in front of the ready one.
    const text = effects.format.stringifyReadable(arena, made, &why) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidEffect => return refuse(&result, "what came of it cannot be read again: {s}. Say that part another way, or give the whole file as `json`", .{why.message()}),
    };
    session.project.writeFile(path, text) catch |err| return switch (err) {
        error.ReadOnlyProject => refuse(&result, "this project is open read-only", .{}),
        error.NewerFile => refuse(&result, "a newer zigame wrote {s}, and it is left as it is; give another `name`", .{path}),
        else => refuse(&result, "{s} could not be written ({s})", .{ path, @errorName(err) }),
    };
    result.name = try arena.dupe(u8, name);
    result.path = try arena.dupe(u8, path);
    _ = session.effects.library.fileChanged(path);
    session.effects.followFiles();
    log.info("make_effect: {s}{s}{s}", .{ path, if (result.like.len > 0) " like " else "", result.like });
    if (request.checkpoint) result.commit = checkpoint(session, arena, try std.fmt.allocPrint(arena, "{s} effect {s}", .{ if (result.replaced) "Changed" else "Made", name }));
    var notes: std.ArrayList([]const u8) = .empty;
    // A picture that is not there leaves an empty strip, and this says why.
    for (try findingsOf(session, arena, name)) |*finding| try notes.append(arena, finding.message);
    if (request.strip and session.renderer != null) {
        const strip = try opEffectStrip(ctx, session.allocator, .{ .name = name });
        defer strip.deinit();
        result.strip = try arena.dupe(u8, strip.path);
        for (strip.notes) |note| try notes.append(arena, try arena.dupe(u8, note));
        if (strip.refused.len > 0) try notes.append(arena, try arena.dupe(u8, strip.refused));
    }
    result.notes = notes.items;
    return result;
}

/// `name`, or `name_2`, `name_3`, ... when there is an effect of that name: a
/// file of the project, or a ready one, which the new one would take the place
/// of wherever the project plays it.
fn freeName(session: *Session, arena: Allocator, name: []const u8) error{OutOfMemory}![]const u8 {
    var buffer: [asset_path.max_path_len]u8 = undefined;
    if (effects.ready.find(name) == null and !session.project.exists(library.pathOf(name, &buffer) orelse return name)) return name;
    for (2..1000) |number| {
        const next = try std.fmt.allocPrint(arena, "{s}_{d}", .{ name, number });
        if (!session.project.exists(library.pathOf(next, &buffer) orelse return name)) return next;
    }
    return name;
}

fn isFileName(name: []const u8) bool {
    if (name.len == 0 or name[0] == '/' or name[name.len - 1] == '/' or std.mem.find(u8, name, "//") != null) return false;
    for (name) |byte| if (!std.ascii.isAlphanumeric(byte) and std.mem.findScalar(u8, "_-/", byte) == null) return false;
    return true;
}

fn aboutFrom(words: []const u8) effects.definition.Sentence {
    const Sentence = effects.definition.Sentence;
    var end = @min(words.len, Sentence.max_len);
    while (end > 0 and !std.unicode.utf8ValidateSlice(words[0..end])) end -= 1;
    return Sentence.of(words[0..end]) orelse .{};
}

fn checkpoint(session: *Session, arena: Allocator, caption: []const u8) []const u8 {
    const done = session.ops().checkpoint(session.allocator, .{ .summary = caption, .kind = .direct_edit }) catch |err| {
        log.warn("no checkpoint ({s}); the file is still there", .{@errorName(err)});
        return "";
    };
    defer Session.freeCheckpointResult(session.allocator, done);
    return arena.dupe(u8, done.commit) catch "";
}

// ─── A sheet from a box of smoke ────────────────────────────────────────────

/// `bake_effect` (the vtable entry).
pub fn opBakeEffect(ctx: *anyopaque, allocator: Allocator, request: api.BakeEffectRequest) api.Error!api.BakedEffect {
    const session: *Session = @ptrCast(@alignCast(ctx));
    var result: api.BakedEffect = .{ .arena = try api.newArena(allocator) };
    errdefer api.freeArena(result.arena);
    const arena = result.arena.allocator();
    const renderer = session.renderer orelse return refuse(&result, "there is nothing here to run it on", .{});
    const run = renderer.vtable.bakeFlow orelse return refuse(&result, "a sheet is baked in a terminal: `zigame effect <project> bake {f}`", .{shell_word.ofProject(request.name, "<effect>")});
    var known = library.Library.init(session.allocator, session.project.root);
    known.quiet = true;
    defer known.deinit();
    const name = nameFrom(request.name);
    const entry = known.getQuietly(name) orelse return refuse(&result, "{s}", .{try whyNone(arena, &known, session.project.root, name)});
    const definition = entry.definition;
    if (definition.fluids.len == 0) return refuse(&result, "`{s}` has no `fluids`: there is no smoke or fire in it to bake", .{name});
    const part = for (definition.fluids) |*fluid| {
        if (request.fluid.len == 0 and definition.fluids.len == 1) break fluid;
        if (fluid.name.eql(request.fluid)) break fluid;
    } else return refuse(&result, "`{s}` has {d} fluids; name one of them with `fluid`", .{ name, definition.fluids.len });
    const flow = effects.flow.Flow.of(part);
    // An effect that goes on is one turn of it, begun once it is at its best;
    // one that ends is all of it.
    const lasts = if (part.lasts > 0) part.lasts else definition.length;
    const from = if (request.from > 0) request.from else definition.warm;
    const rest = if (definition.loop) lasts else @max(lasts - from, 0.1);
    const how: effects.bake.How = .{
        .columns = request.columns,
        .rows = request.rows,
        .side = request.side,
        .from = from,
        .seconds = if (request.seconds > 0) request.seconds else rest,
        .seam = if (definition.loop) request.columns *| request.rows / 5 else 0,
        // `thick` is by the metre, a sheet's by the width of the box.
        .look = .{ .thick = part.thick * flow.size()[0] },
        .floor = flow.floor,
    };
    how.check() catch return refuse(&result, "a sheet has 1 to 16 frames across and down, each 8 to 512 pixels and at most 4096 in all, and covers up to 60 seconds", .{});
    const six_file = effects.six_file;
    const out = if (request.out.len > 0) request.out else try std.fmt.allocPrint(arena, "{s}/{s}-{s}{s}", .{ sheets_folder, try flat(arena, name), part.name.slice(), six_file.small_ending });
    if (!six_file.isSheet(out) or asset_path.escapesProject(out)) return refuse(&result, "a sheet's file ends in `{s}` (or `{s}`, exact and larger) and lies in the project, not {s}", .{ six_file.small_ending, six_file.exact_ending, out });
    const sheet = run(renderer.ctx, arena, &flow, &how) catch |err| return switch (err) {
        error.CardRefused => refuse(&result, "the sheet could not be baked, and no file was written: the graphics card refused a part of the work. Most often its memory is full: close other programs that use it, and bake again", .{}),
        else => refuse(&result, "the sheet could not be baked ({s})", .{@errorName(err)}),
    };
    const file = six_file.encode(arena, out, &sheet) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.BadSize => return refuse(&result, "a picture of {d}x{d} cannot be written", .{ sheet.width, sheet.height }),
    };
    session.project.writeFile(out, file) catch |err| return switch (err) {
        error.ReadOnlyProject => refuse(&result, "this project is open read-only", .{}),
        else => refuse(&result, "{s} could not be written ({s})", .{ out, @errorName(err) }),
    };
    renderer.invalidateAsset(out);
    result.path = try arena.dupe(u8, out);
    result.bytes = file.len;
    result.emitter = try emitterText(arena, part, &flow, &how, out);
    var notes: std.ArrayList([]const u8) = .empty;
    if (sheet.cut) try notes.append(arena, "the smoke reaches a wall of its box and is cut off there: make the box larger or the source smaller");
    if (sheet.filled < 0.15) try notes.append(arena, try std.fmt.allocPrint(arena, "it fills {d:.0} % of a frame at most: a smaller box gives it more pixels", .{sheet.filled * 100}));
    result.notes = notes.items;
    if (request.checkpoint) _ = checkpoint(session, arena, try std.fmt.allocPrint(arena, "Baked {s}", .{out}));
    return result;
}

/// Seconds from one puff of a sheet that goes round to the next, each of which
/// lasts for two such turns: one comes as the other goes, and together they are
/// as thick and as bright as one. (The curve is steeper than straight lines:
/// two that are half there hide less than one.)
const turn_seconds: f32 = 0.8;
const half_come: f32 = 0.65;

/// An emitter that plays the sheet at `path` where the box stood.
fn emitterText(arena: Allocator, part: *const effects.definition.Fluid, flow: *const effects.flow.Flow, how: *const effects.bake.How, path: []const u8) error{OutOfMemory}![]const u8 {
    const size = flow.size();
    const def = effects.definition;
    const goes_on = how.seam > 0;
    const seen = part.color;
    const gone: def.Color = .{ seen[0], seen[1], seen[2], 0 };
    const half: def.Color = .{ seen[0], seen[1], seen[2], seen[3] * half_come };
    const burns = for (part.pours) |*pour| {
        if (pour.fuel > 0) break true;
    } else false;
    var emitter: def.Emitter = .{
        .name = def.Name.of(if (burns) "flames" else "puffs").?,
        .rate = if (goes_on) 1 / turn_seconds else 0,
        .burst = .one(if (goes_on) 0 else 1),
        .life = .one(if (goes_on) 2 * turn_seconds else how.seconds),
        // The box stays where the effect is, and leans in the wind.
        .space = .effect,
        .drift = part.drift,
        .sprite = def.Path.of(path) orelse .{},
        .sheet = .{ .columns = how.columns, .rows = how.rows, .play = if (goes_on) .loop else .once, .fps = @round(@as(f32, @floatFromInt(how.frames())) / how.seconds) },
        .size = .one(@max(size[0], size[1])),
        .aspect = size[0] / size[1],
        .offset = .{ part.offset[0], part.offset[1] + 0.5 * size[1], part.offset[2] },
        .color = if (goes_on) .even(&.{ gone, half, seen, half, gone }) else .flat(seen),
        .lit = if (part.lit) 1 else 0,
        .heat = if (burns) part.flame else null,
        .soft = part.soft,
    };
    if (burns) emitter.glow = part.glow;
    var text: std.Io.Writer.Allocating = .init(arena);
    effects.format.writeAny(def.Emitter, &text.writer, &emitter) catch return error.OutOfMemory;
    return text.written();
}

test {
    _ = @import("effect_file_ops_tests.zig");
}
