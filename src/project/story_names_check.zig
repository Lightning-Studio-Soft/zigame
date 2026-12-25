//! **What a story names, asked of whoever has to have it** (docs/STORY.md →
//! "Checking"). A row that names nobody does nothing at all, and the film that is
//! short of one of its people does not say why. A `Judge` looks at the files one
//! scene plays, against that scene.
//!
//! An entity nobody is called is a **warning**: a script may bring it. What no
//! script mends is an **error**: a field no component has, a clip the model
//! lacks, a variable nobody declared, a file that is not there. The nearest name
//! there is comes with it.
const std = @import("std");
const api = @import("../ops/api.zig");
const components = @import("../components/mod.zig");
const world_mod = @import("../ecs/world.zig");
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;
const prefab = @import("../scene/prefab.zig");
const serialization = @import("../scene/serialization.zig");
const asset_path = @import("../assets/asset_path.zig");
const layer_names = @import("../animation/layer_names.zig");
const layer_check = @import("layer_check.zig");
const story_check = @import("story_check.zig");
const story_files = @import("story_files.zig");
const Nearest = @import("../util/nearest_name.zig").Nearest;
const Condition = @import("../story/condition.zig").Condition;
const Deeds = @import("../story/deed.zig").Deeds;
const clip_track = @import("../story/clip_track.zig");
const facts = @import("../story/facts.zig");
const field_key = @import("../story/field_key.zig");
const quest_control = @import("../story/quest_control.zig");
const quest_file = @import("../story/quest_file.zig");
const talk_file = @import("../story/talk_file.zig");
const timeline_cast = @import("../story/timeline_cast.zig");
const timeline_control = @import("../story/timeline_control.zig");
const timeline_file = @import("../story/timeline_file.zig");
const timeline_plan = @import("../story/timeline_plan.zig");
const strings_mod = @import("../ui/strings.zig");

const Allocator = std.mem.Allocator;
const World = world_mod.World;
const Entity = world_mod.Entity;
const variables = components.variables_mod;
const Oom = error{OutOfMemory};

pub const Finding = struct { severity: api.Severity, path: []const u8, message: []const u8 };

/// Most findings told about one file: past these it has one thing wrong with it,
/// not fifty.
const max_told: usize = 40;

/// Somebody a row names, and the world they are in: the scene's, the one it is
/// loaded under, or that of the prefab they come from.
const Body = struct { world: *const World, entity: Entity };

pub const Judge = struct {
    /// What is said is kept here.
    arena: Allocator,
    files: *story_files.Files,
    registry: *const ComponentRegistry,
    library: *prefab.Library,
    world: *const World,
    /// The scene's file.
    scene: []const u8,
    /// The start scene, when this one is loaded under it.
    under: ?*const World = null,
    models: layer_check.Loaded = .{},
    findings: std.ArrayList(Finding) = .empty,

    // The file looked at.
    path: []const u8 = "",
    told: usize = 0,
    /// What was said about it, once each.
    said: std.StringHashMapUnmanaged(void) = .empty,
    cast: timeline_cast.Cast = .{},
    /// Whom the time line brings itself.
    brought: []const *const timeline_file.Actor = &.{},

    pub fn deinit(self: *Judge) void {
        self.models.deinit();
    }

    fn begin(self: *Judge, path: []const u8, owner: Entity, names: *const timeline_plan.Names) Oom!void {
        self.path = try self.arena.dupe(u8, path);
        self.told = 0;
        self.said = .empty;
        self.brought = &.{};
        try self.cast.gather(self.arena, self.world, owner, names);
    }

    // ─── The files ───────────────────────────────────────────────────────────

    /// One file of the time line `plan`, played by `owner`.
    pub fn timeline(self: *Judge, path: []const u8, file: *const timeline_file.File, plan: *const timeline_plan.Plan, owner: Entity) Oom!void {
        try self.begin(path, owner, &plan.names);
        // The file's own too: a film that plays a part of it leaves out the others. Every
        // turn of one that loops brings the same.
        var brought: std.StringArrayHashMapUnmanaged(*const timeline_file.Actor) = .empty;
        for (plan.actors) |*placed| try self.bring(&brought, &placed.row);
        for (file.actors) |*row| try self.bring(&brought, row);
        self.brought = brought.values();
        var buffer: [96]u8 = undefined;
        for (file.actors) |*row| {
            const where = momentOf(&buffer, file, "actor", row.at);
            if (self.files.project.exists(row.prefab)) {
                const film = try self.comesBack(row.prefab, path) orelse continue;
                try self.tell(.err, row.prefab, "{s} is \"{s}\", which plays {s} as soon as it is there, and that brings this time line round again: somebody in it does not come", .{ where, row.prefab, film });
                continue;
            }
            const meant = try std.fmt.allocPrint(self.arena, "{s}/{s}.json", .{ prefab.folder, row.prefab });
            const nearest = if (self.files.project.exists(meant)) meant else null;
            try self.tell(.err, row.prefab, "{s} is \"{s}\", and there is no such prefab{s}", .{ where, row.prefab, try self.hint(nearest) });
        }
        for (file.shots) |*row| try self.shot(momentOf(&buffer, file, "shot", row.at), row);
        if (file.shots.len > 0) try self.filmer(owner);
        for (file.keys) |*row| {
            const where = momentOf(&buffer, file, "key", row.at);
            try self.key(where, row);
            if (liesFromTheStart(file, row)) try self.tell(.warn, row.entity, "{s} has \"{s}\" fall, and with no key before it they lie from the start: a track holds its first value until then, so give them \"animated\" at 0", .{ where, row.entity });
        }
        for (file.clips) |*row| {
            const where = momentOf(&buffer, file, "clip", row.at);
            const body = (try self.who(where, row.entity)) orelse continue;
            try self.clip(where, row.entity, body, row.layer, row.clip);
        }
        for (file.sounds) |*row| {
            const where = momentOf(&buffer, file, "sound", row.at);
            try self.sound(where, row.sound);
            _ = try self.who(where, row.entity);
        }
        for (file.music) |*row| try self.sound(momentOf(&buffer, file, "music", row.at), row.music);
        for (file.effects) |*row| {
            const where = momentOf(&buffer, file, "effect", row.at);
            const body = (try self.who(where, row.entity)) orelse continue;
            if (body.world.hasComponent(body.entity, components.ParticleEmitter) or body.world.hasComponent(body.entity, components.Effect)) continue;
            try self.tell(.err, row.entity, "{s}: \"{s}\" has no Effect or ParticleEmitter to turn on", .{ where, row.entity });
        }
        for (file.events) |*row| _ = try self.who(momentOf(&buffer, file, "event", row.at), row.entity);
        for (file.screens) |*row| try self.screen(momentOf(&buffer, file, "screen", row.at), row.screen);
        for (file.lines) |*row| {
            const where = momentOf(&buffer, file, "line", row.at);
            try self.words(where, row.who);
            try self.words(where, row.text);
            try self.sound(where, row.voice);
            _ = try self.who(where, row.entity);
        }
        for (file.talks) |*row| {
            if (!self.isUnknown(.talk, row.talk)) continue;
            try self.tell(.err, row.talk, "{s} is \"{s}\": nobody with a Talk is called that, and there is no such file", .{ momentOf(&buffer, file, "conversation", row.at), row.talk });
        }
    }

    fn bring(self: *Judge, brought: *std.StringArrayHashMapUnmanaged(*const timeline_file.Actor), row: *const timeline_file.Actor) Oom!void {
        try brought.put(self.arena, try std.mem.concat(self.arena, u8, &.{ row.name, "\x00", row.prefab }), row);
    }

    /// The time line a prefab plays that is the one at `path`, or brings somebody who
    /// plays it.
    fn comesBack(self: *Judge, actor: []const u8, path: []const u8) Oom!?[]const u8 {
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        var index: usize = 0;
        while (try self.playedBy(actor, index)) |film| : (index += 1) {
            if (try self.leadsTo(film, path, &seen)) return film;
        }
        return null;
    }

    fn leadsTo(self: *Judge, film: []const u8, path: []const u8, seen: *std.StringHashMapUnmanaged(void)) Oom!bool {
        if ((try seen.getOrPut(self.arena, film)).found_existing) return false;
        const plan = (try self.files.plan(film)).file orelse return false;
        for (plan.files) |file| if (std.mem.eql(u8, file, path)) return true;
        for (plan.actors) |*placed| {
            const actor = placed.row.prefab;
            if ((try seen.getOrPut(self.arena, actor)).found_existing) continue;
            var index: usize = 0;
            while (try self.playedBy(actor, index)) |inner| : (index += 1) if (try self.leadsTo(inner, path, seen)) return true;
        }
        return false;
    }

    fn playedBy(self: *Judge, actor: []const u8, index: usize) Oom!?[]const u8 {
        var diag: serialization.Diag = .{};
        const base = self.library.base(actor, &diag) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
        return timeline_control.playing(&base.world, index);
    }

    /// A conversation `owner` has.
    pub fn talk(self: *Judge, path: []const u8, script: *const talk_file.Script, owner: Entity) Oom!void {
        try self.begin(path, owner, &script.names);
        var buffer: [96]u8 = undefined;
        for (script.file.speakers, 0..) |*speaker, index| {
            const where = std.fmt.bufPrint(&buffer, "speakers[{d}]", .{index}) catch unreachable;
            try self.words(where, speaker.name);
            const body = (try self.who(where, speaker.entity)) orelse continue;
            for ([_][]const u8{ speaker.speaking, speaker.listening }) |name| {
                if (name.len > 0) try self.clip(where, speaker.entity, body, "", name);
            }
            if (speaker.speaking.len > 0 and speaker.listening.len == 0 and isLeftSpeaking(body)) {
                try self.tell(.warn, speaker.id, "{s} has no listening: \"{s}\" goes on with \"{s}\" while the others speak, and afterwards", .{ where, speaker.entity, speaker.speaking });
            }
        }
        for (script.file.lines, 0..) |*line, index| {
            const where = std.fmt.bufPrint(&buffer, "lines[{d}]", .{index}) catch unreachable;
            try self.condition(where, "if", &line.@"if");
            try self.deeds(where, &line.do);
            try self.words(where, line.say);
            try self.sound(where, line.voice);
            if (line.clip.len > 0) {
                const speaker = script.speakerOf(index);
                const name = if (speaker) |found| found.entity else "";
                if (name.len == 0) {
                    try self.tell(.err, where, "{s} plays the clip \"{s}\", and nobody in the scene says it: give it a who, and that speaker an entity", .{ where, line.clip });
                } else if (try self.find(name)) |body| try self.clip(where, name, body, "", line.clip);
            }
            if (line.shot) |*picture| try self.shot(where, picture);
            for (line.choices, 0..) |*choice, number| {
                var inner: [96]u8 = undefined;
                const at = std.fmt.bufPrint(&inner, "lines[{d}].choices[{d}]", .{ index, number }) catch unreachable;
                try self.condition(at, "if", &choice.@"if");
                try self.deeds(at, &choice.do);
                try self.words(at, choice.say);
            }
        }
    }

    /// A quest somebody can start in this scene.
    pub fn quest(self: *Judge, path: []const u8, plan: *const quest_file.Plan) Oom!void {
        const nobody: timeline_plan.Names = .{};
        try self.begin(path, world_mod.null_entity, &nobody);
        const file = &plan.file;
        try self.condition("", "when", &file.when);
        try self.condition("", "fail", &file.fail);
        try self.deeds("do", &file.do);
        try self.words("title", file.title);
        try self.words("text", file.text);
        var buffer: [96]u8 = undefined;
        for (file.steps, 0..) |*step, index| {
            const where = std.fmt.bufPrint(&buffer, "steps[{d}]", .{index}) catch unreachable;
            try self.condition(where, "when", &step.when);
            try self.condition(where, "fail", &step.fail);
            try self.deeds(where, &step.do);
            try self.words(where, step.text);
            if (step.count.len > 0) _ = try self.variable(where, step.count);
        }
    }

    // ─── What is on a row ────────────────────────────────────────────────────

    fn shot(self: *Judge, where: []const u8, row: *const timeline_file.Shot) Oom!void {
        for ([_][]const u8{ row.on, row.over, row.look_at, row.focus }) |name| _ = try self.who(where, name);
        for (row.frame) |name| _ = try self.who(where, name);
        if (row.camera.len == 0 or row.isGame()) return;
        const body = (try self.who(where, row.camera)) orelse return;
        if (body.world.hasComponent(body.entity, components.CameraComponent)) return;
        try self.tell(.err, row.camera, "{s} is what \"{s}\" sees, and it has no Camera", .{ where, row.camera });
    }

    /// Who plays a time line with shots is its camera, and goes where each of them
    /// is seen from, with everything that is on it.
    fn filmer(self: *Judge, owner: Entity) Oom!void {
        const name = self.world.getName(owner) orelse "the one that plays it";
        if (self.world.hasComponent(owner, components.CameraComponent)) {
            return self.tell(.warn, name, "\"{s}\" plays this and its Camera would be the film's, with none left to go back to: give the time line an entity of its own", .{name});
        }
        if (solidOf(self.world, owner)) |what| {
            return self.tell(.warn, name, "\"{s}\" plays this and is its camera, so its {s} goes where every shot is seen from: give the time line an entity of its own", .{ name, what });
        }
        for (self.world.getChildren(owner) orelse &.{}) |child| {
            if (solidOf(self.world, child) == null) continue;
            return self.tell(.warn, name, "\"{s}\" plays this and is its camera, and \"{s}\", its child, goes where every shot is seen from: give the time line an entity of its own", .{ name, self.world.getName(child) orelse "" });
        }
    }

    fn key(self: *Judge, where: []const u8, row: *const timeline_file.Key) Oom!void {
        const dot = std.mem.findScalar(u8, row.field, '.') orelse row.field.len;
        const component = row.field[0..dot];
        const name = row.field[@min(dot + 1, row.field.len)..];
        var about: [320]u8 = undefined;
        const track = std.fmt.bufPrint(&about, "{s} {s}", .{ row.entity, row.field }) catch row.field;
        var diag: field_key.Diag = .{};
        const place = field_key.find(self.registry, component, name, &diag) orelse
            return self.tell(.err, track, "{s} for \"{s}\": {s}", .{ where, row.entity, diag.message() });
        if (place.field) |field| {
            var buffer: [256]u8 = undefined;
            if (field_key.problem(&buffer, field, row.value)) |why| {
                try self.tell(.err, track, "{s} for \"{s}\": {s} {s}", .{ where, row.entity, row.field, why });
            } else if (field.field_type == .entity and row.value == .text) _ = try self.who(where, row.value.text);
        }
        const body = (try self.who(where, row.entity)) orelse return;
        const bytes = body.world.getComponentByMeta(body.entity, place.meta) orelse
            return self.tell(.err, track, "{s}: \"{s}\" has no {s}", .{ where, row.entity, component });
        if (field_key.slotOf(self.registry, place, bytes) != null) return;
        const nearest = try self.hint(field_key.nearestIn(self.registry, place, bytes));
        if (place.table) |table| return self.tell(.err, track, "{s} for \"{s}\": there is no row \"{s}\" in its {s}.{s}{s}", .{ where, row.entity, place.row, component, table.name, nearest });
        // What a script declares is known where its file was read.
        if (self.registry.extraFields(place.meta, bytes).len == 0) return;
        try self.tell(.err, track, "{s} for \"{s}\": its script declares no field \"{s}\"{s}", .{ where, row.entity, name, nearest });
    }

    /// A clip somebody plays, on the layer called so or, with none, on the whole of
    /// them.
    fn clip(self: *Judge, where: []const u8, name: []const u8, body: Body, layer: []const u8, wanted: []const u8) Oom!void {
        const world = body.world;
        var about: [320]u8 = undefined;
        const track = std.fmt.bufPrint(&about, "{s} {s} {s}", .{ name, layer, wanted }) catch wanted;
        if (layer.len == 0) if (world.getComponent(body.entity, components.SpriteAnimator)) |sprites| {
            var nearest = Nearest.init(wanted);
            for (sprites.list()) |*row| {
                if (std.mem.eql(u8, row.getName(), wanted)) return;
                nearest.consider(row.getName());
            }
            return self.tell(.err, track, "{s} plays \"{s}\", and the SpriteAnimator of \"{s}\" has no such clip{s}", .{ where, wanted, name, try self.hint(nearest.best) });
        };
        const player = if (layer.len > 0) blk: {
            const stack = world.getComponent(body.entity, components.AnimationLayers) orelse
                return self.tell(.err, track, "{s} plays on the layer \"{s}\", and \"{s}\" has no AnimationLayers", .{ where, layer, name });
            var nearest = Nearest.init(layer);
            for (stack.list()) |*row| {
                if (std.mem.eql(u8, row.getName(), layer)) break :blk body.entity;
                nearest.consider(row.getName());
            }
            return self.tell(.err, track, "{s} plays on the layer \"{s}\", which \"{s}\" does not have{s}", .{ where, layer, name, try self.hint(nearest.best) });
        } else clip_track.animatedBy(world, body.entity) orelse
            return self.tell(.err, track, "{s} plays \"{s}\", and \"{s}\" has no Animator, nor has a child of it", .{ where, wanted, name });
        const renderer = world.getComponent(player, components.MeshRenderer) orelse return;
        const mesh = asset_path.parseRef(renderer.getMesh()).path;
        if (asset_path.kindOf(mesh) != .gltf) return;
        // A model that will not load is told where the scene names it.
        const model = (try self.models.get(self.arena, self.files.project, mesh)) orelse return;
        if (layer_names.plays(world, player, model, wanted)) return;
        try self.tell(.err, track, "{s} plays \"{s}\", which is no clip of {s}{s}", .{ where, wanted, mesh, try self.hint(layer_names.nearestClip(model, wanted)) });
    }

    fn sound(self: *Judge, where: []const u8, file: []const u8) Oom!void {
        if (file.len == 0) return;
        if (asset_path.escapesProject(file)) return self.tell(.err, file, "{s}: \"{s}\" leaves the project (..)", .{ where, file });
        if (!self.files.project.exists(file)) try self.tell(.err, file, "{s}: there is no \"{s}\"", .{ where, file });
    }

    fn screen(self: *Judge, where: []const u8, name: []const u8) Oom!void {
        const list = components.screens_mod.find(self.world) orelse (if (self.under) |start| components.screens_mod.find(start) else null) orelse
            return self.tell(.err, name, "{s} is \"{s}\", and the scene has no Screens to list it", .{ where, name });
        if (list.find(name) != null) return;
        var nearest = Nearest.init(name);
        for (list.rows()) |*row| nearest.consider(row.getName());
        try self.tell(.err, name, "{s} is \"{s}\", which the scene's Screens does not list{s}", .{ where, name, try self.hint(nearest.best) });
    }

    /// Words as they are written; what strings.json has for a `@key` is judged with
    /// the screens (`story_check.checkKeys`).
    fn words(self: *Judge, where: []const u8, text: []const u8) Oom!void {
        if (strings_mod.keyOf(text) != null or !variables.hasBinding(text)) return;
        var shown: Shown = .{ .judge = self, .where = where };
        variables.forEachBinding(text, &shown, Shown.name);
        if (shown.failed) return error.OutOfMemory;
    }

    /// The `{names}` of one text.
    const Shown = struct {
        judge: *Judge,
        where: []const u8,
        failed: bool = false,

        fn name(self: *Shown, called: []const u8) void {
            _ = self.judge.variable(self.where, called) catch {
                self.failed = true;
            };
        }
    };

    // ─── What it asks and what it does ───────────────────────────────────────

    fn condition(self: *Judge, where: []const u8, comptime what: []const u8, asked: *const Condition) Oom!void {
        if (asked.isEmpty()) return;
        var buffer: [96]u8 = undefined;
        const at = std.fmt.bufPrint(&buffer, "{s}{s}" ++ what, .{ where, if (where.len > 0) "." else "" }) catch what;
        for (asked.tests) |*one| {
            if (std.mem.startsWith(u8, one.name, facts.quest_word)) {
                const is_whole = try self.questOf(at, one.name[facts.quest_word.len..]);
                if (!is_whole or one.op == .truthy or one.op == .falsy) continue;
                const word = switch (one.value) {
                    .text, .state => |text| text,
                    .number, .flag => "",
                };
                const is_state = std.meta.stringToEnum(enum { off, on, done, failed }, word) != null;
                if (is_state and (one.op == .same or one.op == .other)) continue;
                try self.tell(.err, one.name, "{s} compares {s} with something no quest is: write {s} == off, on, done or failed", .{ at, one.name, one.name });
                continue;
            }
            const row = (try self.variable(at, one.name)) orelse continue;
            const asks_for_words = switch (one.op) {
                .truthy, .falsy => continue,
                .less, .at_most, .more, .at_least => false,
                .same, .other => one.value == .text or one.value == .state,
            };
            if (asks_for_words == (row.kind == .text)) continue;
            try self.tell(.warn, one.name, "{s} compares \"{s}\" with a {s}, and it begins as a {s}: that never holds", .{
                at,
                one.name,
                @as([]const u8, if (asks_for_words) "word" else "number"),
                @as([]const u8, if (asks_for_words) "number" else "word"),
            });
        }
    }

    fn deeds(self: *Judge, where: []const u8, list: *const Deeds) Oom!void {
        for (list.list) |*deed| switch (deed.*) {
            .set => |set| {
                _ = try self.variable(where, set.name);
                if (set.value == .text and set.value.text.len > variables.max_text_len) {
                    try self.tell(.err, set.name, "{s} sets \"{s}\" to {d} letters; a variable holds {d}", .{ where, set.name, set.value.text.len, variables.max_text_len });
                }
            },
            .add => |add| {
                const row = (try self.variable(where, add.name)) orelse continue;
                if (row.kind == .text) try self.tell(.warn, add.name, "{s} adds to \"{s}\", which begins as a word", .{ where, add.name });
            },
            // Who hears it is known when it plays: a script may.
            .emit => {},
            .play, .stop, .skip => |name| if (self.isUnknown(.timeline, name)) {
                try self.tell(.err, name, "{s} names the time line \"{s}\": nobody with a Timeline is called that, and there is no such file", .{ where, name });
            },
            .start, .done, .fail => |name| _ = try self.questOf(where, quest_control.nameOf(name)),
        };
    }

    /// The quest a condition or a deed is about, `harbour` or `harbour.key`: whether
    /// it is the whole of one that is there.
    fn questOf(self: *Judge, where: []const u8, asked: []const u8) Oom!bool {
        const dot = std.mem.findScalar(u8, asked, '.');
        const name = asked[0 .. dot orelse asked.len];
        const held = try self.files.quest(name);
        if (held.missing) {
            var nearest = Nearest.init(name);
            for (try self.files.list(.quest)) |path| nearest.consider(quest_control.nameOf(path));
            try self.tell(.err, asked, "{s} is about the quest \"{s}\", and there is no {s}/{s}{s}{s}", .{ where, name, quest_file.folder, name, quest_file.extension, try self.hint(nearest.best) });
            return false;
        }
        const step = asked[(dot orelse return held.file != null) + 1 ..];
        // One that will not read is told by itself.
        const plan = held.file orelse return false;
        if (plan.find(step) != null) return false;
        var nearest = Nearest.init(step);
        for (plan.file.steps) |*row| nearest.consider(row.id);
        try self.tell(.err, asked, "{s} is about \"{s}\", a step the quest \"{s}\" does not have{s}", .{ where, step, name, try self.hint(nearest.best) });
        return false;
    }

    /// The variable called so, or null, which is told.
    fn variable(self: *Judge, where: []const u8, name: []const u8) Oom!?*const variables.Variable {
        const table = variables.tableConst(self.world) orelse (if (self.under) |start| variables.tableConst(start) else null) orelse {
            try self.tell(.err, name, "{s} names \"{s}\", and {s} declares no variables", .{ where, name, self.scene });
            return null;
        };
        if (table.get(name)) |row| return row;
        var nearest = Nearest.init(name);
        for (table.all()) |*row| nearest.consider(row.getName());
        try self.tell(.err, name, "{s} names \"{s}\", which {s} declares no variable for{s}", .{ where, name, self.scene, try self.hint(nearest.best) });
        return null;
    }

    // ─── Who is who ──────────────────────────────────────────────────────────

    /// The one a row names, or null: with no name, or with one nobody has, which is
    /// told once.
    fn who(self: *Judge, where: []const u8, name: []const u8) Oom!?Body {
        if (name.len == 0) return null;
        if (try self.find(name)) |body| return body;
        var nearest = Nearest.init(name);
        for (self.brought) |actor| {
            // Its prefab is not there, which is told already.
            if (std.mem.eql(u8, actor.name, name)) return null;
            nearest.consider(actor.name);
        }
        considerAll(&nearest, self.world);
        if (self.under) |start| considerAll(&nearest, start);
        try self.tell(.warn, name, "{s}: nobody in {s} is called \"{s}\"{s}", .{ where, self.scene, name, try self.hint(nearest.best) });
        return null;
    }

    /// Whom the running game would find: somebody the time line brings, then the
    /// scene, then the one it is loaded under.
    fn find(self: *Judge, name: []const u8) Oom!?Body {
        for (self.brought) |actor| {
            var diag: serialization.Diag = .{};
            const base = self.library.base(actor.prefab, &diag) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            if (std.mem.eql(u8, actor.name, name)) return .{ .world = &base.world, .entity = base.root };
            if (named(&base.world, name)) |entity| return .{ .world = &base.world, .entity = entity };
        }
        if (self.cast.find(name)) |entity| return .{ .world = self.world, .entity = entity };
        // A row that a film which plays a part of this one leaves out: the plan has no
        // such name, and the scene may have somebody all the same.
        if (named(self.world, name)) |entity| return .{ .world = self.world, .entity = entity };
        const start = self.under orelse return null;
        return .{ .world = start, .entity = named(start, name) orelse return null };
    }

    fn isUnknown(self: *const Judge, kind: story_files.Kind, name: []const u8) bool {
        if (!story_check.isUnknown(self.world, self.files.project, kind, name)) return false;
        const start = self.under orelse return true;
        return story_check.isUnknown(start, self.files.project, kind, name);
    }

    /// Say it, once for each thing it is about.
    fn tell(self: *Judge, severity: api.Severity, about: []const u8, comptime format: []const u8, args: anytype) Oom!void {
        if (self.told >= max_told) return;
        // Two things wrong with one name are two findings: their words differ.
        const subject = try std.mem.concat(self.arena, u8, &.{ format, "\x00", about });
        if ((try self.said.getOrPut(self.arena, subject)).found_existing) return;
        self.told += 1;
        const message = if (self.told < max_told) try std.fmt.allocPrint(self.arena, format, args) else "there is more wrong with it; put these right first";
        try self.findings.append(self.arena, .{ .severity = severity, .path = self.path, .message = message });
    }

    /// ` (did you mean "Gate"?)`, or nothing when no name comes near.
    fn hint(self: *Judge, nearest: ?[]const u8) Oom![]const u8 {
        return std.fmt.allocPrint(self.arena, " (did you mean \"{s}\"?)", .{nearest orelse return ""});
    }
};

/// Whether `row` has somebody fall later on and no key says that they stand before that.
fn liesFromTheStart(file: *const timeline_file.File, row: *const timeline_file.Key) bool {
    if (!(row.at > 0) or row.value != .text or !std.mem.eql(u8, row.field, "Ragdoll.state") or !std.mem.eql(u8, row.value.text, "limp")) return false;
    for (file.keys) |*other| {
        if (other.at < row.at and std.mem.eql(u8, other.entity, row.entity) and std.mem.eql(u8, other.field, row.field)) return false;
    }
    return true;
}

/// `the clip at 2.5 s`, or at its frame in a file that counts them.
fn momentOf(buffer: *[96]u8, file: *const timeline_file.File, comptime what: []const u8, at: f64) []const u8 {
    if (file.fps) |rate| return std.fmt.bufPrint(buffer, "the " ++ what ++ " at frame {d}", .{@round(at * rate)}) catch what;
    return std.fmt.bufPrint(buffer, "the " ++ what ++ " at {d} s", .{at}) catch what;
}

/// What of `entity` is seen, or is run into.
fn solidOf(world: *const World, entity: Entity) ?[]const u8 {
    if (world.hasComponent(entity, components.MeshRenderer)) return "MeshRenderer";
    if (world.hasComponent(entity, components.Sprite)) return "Sprite";
    if (world.hasComponent(entity, components.CharacterBody)) return "CharacterBody";
    if (world.hasComponent(entity, components.RigidBody)) return "RigidBody";
    return null;
}

/// Whether somebody goes on with the clip they spoke with: a character with no
/// machine that would take it back.
fn isLeftSpeaking(body: Body) bool {
    if (body.world.hasComponent(body.entity, components.SpriteAnimator)) return true;
    const player = clip_track.animatedBy(body.world, body.entity) orelse return false;
    return !body.world.hasComponent(player, components.AnimationStates);
}

/// The lowest id among those called `name`.
fn named(world: *const World, name: []const u8) ?Entity {
    var found: ?Entity = null;
    var walk = world.names.iter();
    while (walk.next()) |entry| {
        if (!std.mem.eql(u8, entry.component.slice(), name)) continue;
        if (found == null or entry.entity < found.?) found = entry.entity;
    }
    return found;
}

fn considerAll(nearest: *Nearest, world: *const World) void {
    var walk = world.names.iter();
    while (walk.next()) |entry| nearest.consider(entry.component.slice());
}
