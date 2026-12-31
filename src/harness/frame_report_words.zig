//! The sentences of the frame report (`frame_report.zig`): what each thing
//! costs, and what to do about it. A coding agent and a person read the same
//! words, so each names the entity or the file, the number, the reason, and in
//! the next step the setting to change.
const std = @import("std");
const bench = @import("bench.zig");
const perf = @import("perf.zig");
const parts = @import("parts.zig");
const report = @import("frame_report.zig");

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Text = error{OutOfMemory}![]const u8;
const print = std.fmt.allocPrint;

pub const nothing_measured = "Nothing was measured yet.";
pub const measure_first = "Play the game and ask again, or ask for a run: `frames` 300 is five seconds of it.";
pub const nothing_to_do = "Nothing has to be done.";

/// What to say of a game that is fast enough on this computer.
pub fn forSlower(arena: Allocator, next: []const u8) Text {
    return print(arena, "Nothing has to be done here. For a slower computer: {s}", .{next});
}

/// Milliseconds as they are read: 19.8, 1.2, 0.42.
pub const Ms = struct {
    value: f64,

    pub fn format(self: Ms, writer: *Writer) Writer.Error!void {
        if (self.value >= 0.995) return writer.print("{d:.1}", .{self.value});
        return writer.print("{d:.2}", .{self.value});
    }
};

pub fn ms(value: f64) Ms {
    return .{ .value = value };
}

/// A count with its thousands apart: 240,000.
pub const Count = struct {
    value: u64,

    pub fn format(self: Count, writer: *Writer) Writer.Error!void {
        var digits: [20]u8 = undefined;
        const text = std.fmt.bufPrint(&digits, "{d}", .{self.value}) catch unreachable; // 20 digits hold any u64
        for (text, 0..) |digit, index| {
            if (index != 0 and (text.len - index) % 3 == 0) try writer.writeByte(',');
            try writer.writeByte(digit);
        }
    }
};

pub fn count(value: u64) Count {
    return .{ .value = value };
}

/// Room as it is read: 341 MB, 3.4 MB.
pub const Megabytes = struct {
    bytes: u64,

    pub fn format(self: Megabytes, writer: *Writer) Writer.Error!void {
        const value = @as(f64, @floatFromInt(self.bytes)) / (1024.0 * 1024.0);
        if (value >= 9.95) return writer.print("{d:.0} MB", .{value});
        return writer.print("{d:.1} MB", .{value});
    }
};

pub fn megabytes(bytes: u64) Megabytes {
    return .{ .bytes = bytes };
}

/// "about " before a number that is a share of a bigger one.
fn about(how: report.How) []const u8 {
    return if (how == .share) "about " else "";
}

fn plural(number: u64) []const u8 {
    return if (number == 1) "" else "s";
}

/// A sentence for a place that is not read as Markdown: without the marks
/// around its field names.
pub fn plain(arena: Allocator, text: []const u8) []const u8 {
    const out = arena.alloc(u8, text.len) catch return text;
    var len: usize = 0;
    for (text) |character| {
        if (character == '`') continue;
        out[len] = character;
        len += 1;
    }
    return out[0..len];
}

/// Pictures a second the budget leaves room for.
pub fn rateOf(budget_ms: f64) f64 {
    return @round(1000.0 / budget_ms);
}

/// What a frame is, at a budget that has several steps of the game in it.
fn frameOf(arena: Allocator, facts: *const report.Facts) Text {
    if (facts.steps_a_frame <= 1) return "a frame takes";
    return print(arena, "a frame, which is {d} steps of the game, takes", .{facts.steps_a_frame});
}

pub fn verdict(arena: Allocator, facts: *const report.Facts, cpu_ms: f64, over: bool, over_memory: bool) Text {
    const gpu_ms = facts.gpu_ms orelse 0;
    const frame = try frameOf(arena, facts);
    if (over) {
        const budget = facts.budget_ms;
        const room = if (over_memory) try print(arena, " It also holds {f}, over the project's budget of {f}.", .{ megabytes(facts.memory_bytes), megabytes(facts.memory_budget_bytes.?) }) else "";
        if (cpu_ms > budget and gpu_ms > budget) return print(arena, "Too slow: {s} {f} ms on the GPU and {f} ms on the CPU, and {d} pictures a second leave {f} ms.{s}", .{ frame, ms(gpu_ms), ms(cpu_ms), rateOf(budget), ms(budget), room });
        const side = if (gpu_ms > cpu_ms) "GPU" else "CPU";
        return print(arena, "Too slow: {s} {f} ms on the {s}, and {d} pictures a second leave {f} ms.{s}", .{ frame, ms(@max(cpu_ms, gpu_ms)), side, rateOf(budget), ms(budget), room });
    }
    if (over_memory) return print(arena, "Too much memory: the game holds {f}, and the project's budget is {f}.", .{ megabytes(facts.memory_bytes), megabytes(facts.memory_budget_bytes.?) });
    const gpu = facts.gpu_ms orelse return print(arena, "Fast enough on the CPU: {s} {f} ms of the {f} ms that {d} pictures a second leave. The GPU was not timed.", .{ frame, ms(cpu_ms), ms(facts.budget_ms), rateOf(facts.budget_ms) });
    return print(arena, "Fast enough: {s} {f} ms on the CPU and {f} ms on the GPU, and {d} pictures a second leave {f} ms.", .{ frame, ms(cpu_ms), ms(gpu), rateOf(facts.budget_ms), ms(facts.budget_ms) });
}

// ------------------------------------------------- the computer's other work

/// Whether other programs took enough of a frame to be told: a tenth of it,
/// and half a millisecond.
pub fn othersMatter(others_ms: f64, frame_ms: f64) bool {
    return others_ms >= 0.5 and others_ms >= frame_ms / 10;
}

/// The verdict on a game that is fast enough by itself.
pub fn heldUp(arena: Allocator, facts: *const report.Facts, cpu_ms: f64) Text {
    return print(arena, "Slowed down by other programs: {s} {f} ms on the CPU, and {d} pictures a second leave {f} ms.", .{ try frameOf(arena, facts), ms(cpu_ms), rateOf(facts.budget_ms), ms(facts.budget_ms) });
}

pub fn othersWhat(arena: Allocator, others_ms: f64, cpu_ms: f64) Text {
    return print(arena, "Other programs had the processor for {f} ms of a frame while the game was ready to go on: its own part is {f} ms.", .{ ms(others_ms), ms(@max(cpu_ms - others_ms, 0)) });
}

pub const others_next = "Nothing in the game: close what else is working on this computer, or ask for a run (`frames` 300), which leaves their time out.";

// ---------------------------------------------------------------- who

/// "Statue", or "the 12 copies of Statue".
fn whoText(arena: Allocator, who: *const report.Named) Text {
    if (who.copies <= 1) return who.name;
    return print(arena, "the {f} copies of {s}", .{ count(who.copies), who.name });
}

/// The same at the start of a sentence.
fn whoFirst(arena: Allocator, who: *const report.Named) Text {
    if (who.copies <= 1) return who.name;
    return print(arena, "The {f} copies of {s}", .{ count(who.copies), who.name });
}

/// The same in a table: "Statue x 12".
pub fn whoShort(arena: Allocator, who: *const report.Named) Text {
    if (who.copies <= 1) return who.name;
    return print(arena, "{s} x {f}", .{ who.name, count(who.copies) });
}

// ------------------------------------------------------------- scripts

pub fn scriptWhat(arena: Allocator, script: *const report.Script) Text {
    const start = if (script.who.copies > 1)
        try print(arena, "The script {s} takes {f} ms a frame: {f} entities run it, {s} the longest ({f} ms).", .{ script.path, ms(script.ms), count(script.who.copies), script.who.name, ms(script.dearest_ms) })
    else if (script.who.name.len != 0)
        try print(arena, "The script {s} on {s} takes {f} ms a frame.", .{ script.path, script.who.name, ms(script.ms) })
    else
        try print(arena, "The script {s} takes {f} ms a frame.", .{ script.path, ms(script.ms) });
    const line = script.line orelse return start;
    const share = @round(line.share * 100);
    if (std.mem.eql(u8, line.path, script.path)) return print(arena, "{s} {d}% of it is on line {d}.", .{ start, share, line.line });
    return print(arena, "{s} {d}% of it is in {s}, on line {d}.", .{ start, share, line.path, line.line });
}

/// `of_run`: it looked for the line already, and the script did nothing then.
pub fn scriptNext(arena: Allocator, script: *const report.Script, of_run: bool) Text {
    const line = script.line orelse return if (of_run)
        print(arena, "Do less in {s} every frame: keep an answer that does not change, or do a part of the work each frame.", .{script.path})
    else
        print(arena, "Do less in {s} every frame. To learn which line takes the time, ask again as it plays or run `zigame perf`.", .{script.path});
    return print(arena, "Open {s}:{d} and do less there every frame: keep an answer that does not change, or do a part of the work each frame.", .{ line.path, line.line });
}

pub fn scriptNote(arena: Allocator, script: *const report.Script) Text {
    const line = if (script.line) |line| try print(arena, ", line {d} of {s}", .{ line.line, line.path }) else "";
    if (script.who.copies > 1) return print(arena, "{f} entities, {s} {f} ms{s}", .{ count(script.who.copies), script.who.name, ms(script.dearest_ms), line });
    return print(arena, "{s}{s}", .{ script.who.name, line });
}

/// The files the report has no room for.
pub fn otherScriptsWhat(arena: Allocator, others: *const report.OtherScripts) Text {
    if (others.files == 1) return print(arena, "One script file more takes {f} ms a frame.", .{ms(others.ms)});
    return print(arena, "{f} script files more take {f} ms a frame together, and none of them more than {f} ms.", .{ count(others.files), ms(others.ms), ms(others.most_ms) });
}

pub const other_scripts_next = "No one of them is dear: have fewer entities with a script at work at once, or let each do its work every few frames.";

pub fn moreFiles(arena: Allocator, files: u32) Text {
    return print(arena, "{f} more file{s}", .{ count(files), plural(files) });
}

/// What the clock saw of the scripts and no file has.
pub fn unfiledWhat(arena: Allocator, unfiled_ms: f64, scripts_ms: f64) Text {
    return print(arena, "Of the {f} ms the scripts take a frame, {f} ms is in no file's own calls: what it is was not measured.", .{ ms(scripts_ms), ms(unfiled_ms) });
}

pub const unfiled_next = "Take the Script off the entities that need none and ask again: every one of them, and every event, is looked at in each frame.";
pub const unfiled_row = "in no file's own calls";

// ------------------------------------------------- what is a part of a system

/// What a part is called at the start of a sentence, and in a row.
pub fn partTitle(kind: parts.Kind) []const u8 {
    return switch (kind) {
        .native => "the native code",
        .fights => "the fights",
        .ground => "making the ground",
        .movers => "the Movers",
        .navigation => "the NavAgents and the ground under them",
        .texts => "filling in the texts",
        .saving => "writing the saved game",
        .cloth => "the cloth",
        .ripples => "the ripples on the water",
        .effects => "the effects",
        .spinners => "the Spinners",
        .drawn_particles => "drawing the particles",
        .drawn_effects => "drawing the effects",
        .waves => "the waves of the water",
        .drawn_ground => "drawing the ground",
        .drawn_cloth => "drawing the cloth",
        .poses => "posing the models",
        .sprites => "the sprites",
        .drawn_crowds => "drawing the crowds",
        .decals => "the decals",
        .probes => "the reflection probes",
        .air => "the air and the full sky",
        .bounced_light => "light that bounces",
        .loading => "bringing in textures and models",
    };
}

/// The same with a native system's own name.
pub fn partName(arena: Allocator, kind: parts.Kind, name: []const u8) Text {
    if (kind != .native or name.len == 0) return partTitle(kind);
    return print(arena, "the native system {s}", .{name});
}

pub fn partRow(arena: Allocator, part: *const report.Part) Text {
    const name = try partName(arena, part.kind, part.name);
    return if (std.mem.startsWith(u8, name, "the ")) name["the ".len..] else name;
}

/// What a part works on, one and many.
fn partNouns(kind: parts.Kind) ?[2][]const u8 {
    return switch (kind) {
        .fights => .{ "FightStage", "FightStages" },
        .movers => .{ "Mover", "Movers" },
        .navigation => .{ "NavAgent", "NavAgents" },
        .cloth => .{ "Cloth", "Cloths" },
        .ripples => .{ "Water", "Waters" },
        .effects, .drawn_effects => .{ "effect", "effects" },
        .spinners => .{ "Spinner", "Spinners" },
        .drawn_particles => .{ "particle", "particles" },
        .waves => .{ "point", "points" },
        .drawn_cloth => .{ "Cloth", "Cloths" },
        .poses => .{ "model", "models" },
        .sprites => .{ "sprite or tile", "sprites and tiles" },
        .drawn_crowds => .{ "unit", "units" },
        .decals => .{ "Decal", "Decals" },
        .probes => .{ "`realtime` ReflectionProbe", "`realtime` ReflectionProbes" },
        .air => .{ "Environment", "Environments" },
        .native, .ground, .drawn_ground, .texts, .saving, .bounced_light, .loading => null,
    };
}

pub fn copiesOf(named: []const report.Named) u32 {
    var all: u32 = 0;
    for (named) |*who| all +|= who.copies;
    return all;
}

/// "412 Movers", or whose ground it is.
pub fn partNote(arena: Allocator, part: *const report.Part) Text {
    if (part.named.len == 0) return "";
    const all = copiesOf(part.named);
    const noun = partNouns(part.kind) orelse return if (all == 1) whoShort(arena, &part.named[0]) else print(arena, "one of {f}", .{count(all)});
    return print(arena, "{f} {s}", .{ count(all), if (all == 1) noun[0] else noun[1] });
}

pub fn partWhat(arena: Allocator, part: *const report.Part) Text {
    const name = try partName(arena, part.kind, part.name);
    const takes = switch (part.kind) {
        .fights, .movers, .navigation, .ripples, .effects, .spinners, .waves, .sprites, .decals, .probes, .air => "take",
        .native, .ground, .texts, .saving, .cloth, .drawn_particles, .drawn_effects, .drawn_ground, .drawn_cloth, .poses, .drawn_crowds, .bounced_light, .loading => "takes",
    };
    // The graphics card may have a time for the same thing.
    const of_picture = if (part.kind.system() == .render) " of the CPU" else "";
    const start = try print(arena, "{c}{s} {s} {f} ms{s} a frame", .{ std.ascii.toUpper(name[0]), name[1..], takes, ms(part.ms), of_picture });
    if (part.kind == .loading) return loadingWhat(arena, start, &(part.textures orelse .{}));
    // Whose light it is says nothing: a scene has one Environment.
    if (part.named.len == 0 or part.kind == .bounced_light) return print(arena, "{s}.", .{start});
    const all = copiesOf(part.named);
    const noun = partNouns(part.kind) orelse return if (all == 1)
        print(arena, "{s}: that of {s}.", .{ start, part.named[0].name })
    else
        print(arena, "{s}: there are {f} grounds, and which of them takes the most was not measured.", .{ start, count(all) });
    return worksOn(arena, start, noun, part.named);
}

/// What comes in, and whether there is room for all of it.
fn loadingWhat(arena: Allocator, start: []const u8, textures: *const perf.TextureUse) Text {
    if (textures.isFull()) return print(arena, "{s}: the scene asks for {f} of textures and their budget is {f}, so they come and go.", .{ start, megabytes(textures.fixed_bytes + textures.wanted_bytes), megabytes(textures.budget_bytes) });
    if (textures.loading == 0) return print(arena, "{s}.", .{start});
    return print(arena, "{s}: {f} texture{s} {s} on the way, {f}.", .{ start, count(textures.loading), plural(textures.loading), if (textures.loading == 1) "is" else "are", megabytes(textures.loading_bytes) });
}

fn loadingNext(arena: Allocator, textures: *const perf.TextureUse) Text {
    if (textures.isFull()) return print(arena, "Raise `rendering.textures.budget_mb` in project.json ({d} now) if the graphics card has the room, or make the textures smaller: what has no room is read again when the camera comes back to it.", .{textures.budget_bytes >> 20});
    if (textures.budget_bytes != 0 and !textures.streaming) return "Turn `rendering.textures.streaming` on in project.json: a texture then comes in level by level, and no larger than the picture shows it.";
    return "Make the largest textures and models smaller (`zigame perf --memory` names them): each is sent to the graphics card as the camera comes near.";
}

/// Of a frame that stood out for it: what comes from now on is of no use then.
pub const loading_ahead = "Have what is read there in the scene from the start, or make it smaller: the larger a texture or a model is, the longer it takes to bring in.";

/// "…: 412 of these, the most of X (400)."
fn worksOn(arena: Allocator, start: []const u8, noun: [2][]const u8, named: []const report.Named) Text {
    const all = copiesOf(named);
    const note = try print(arena, "{f} {s}", .{ count(all), if (all == 1) noun[0] else noun[1] });
    if (named[0].copies == all) return print(arena, "{s}: {s}, all of {s}.", .{ start, note, named[0].name });
    return print(arena, "{s}: {s}, the most of {s} ({f}).", .{ start, note, named[0].name, count(named[0].copies) });
}

pub fn partNext(arena: Allocator, part: *const report.Part) Text {
    const who = if (part.most()) |most| most.name else "";
    return switch (part.kind) {
        .native => print(arena, "Do less in {s} every frame (`src/root.zig` lists it), or a part of the work each frame.", .{try partName(arena, part.kind, part.name)}),
        .fights => "Take out the FightStages nobody looks at: each one is worked on every frame.",
        .ground => if (who.len == 0)
            "Lower `resolution` on what makes the ground: less of it is made as the game moves over it."
        else
            print(arena, "Lower `resolution` on {s}, and `lod_distance` where it has one: less ground is made as the game moves over it.", .{who}),
        .movers => "Take out the Movers that are done or far away: each one is worked on every frame.",
        .navigation => "Give the NavAgents one size of body, set `enabled` to false on those far away, and let no large thing come and go in their way all the time: every size has ground of its own, and it is built again where the level changes.",
        .texts => "Show fewer texts with values in them (`{…}`): each one is filled in again every frame.",
        .saving => "Save where nobody is playing: on a pause screen, or behind a fade.",
        .cloth => if (who.len == 0)
            "Lower `cols`, `rows` or `substeps` on the Cloths, or set `enabled` to false while nobody sees them."
        else
            print(arena, "Lower `cols`, `rows` or `substeps` on the Cloth of {s}, or set its `enabled` to false while nobody sees it.", .{who}),
        .ripples => if (who.len == 0)
            "Set `ripples` to 0 on the Waters nobody wades in: each one near the camera is worked on while something moves in it."
        else
            print(arena, "Set `ripples` to 0 on {s} where nobody wades in it: it is worked on while something moves in it.", .{who}),
        .effects => if (who.len == 0)
            "Play fewer effects at once: each one is worked on every frame, seen or not."
        else
            print(arena, "Play fewer of {s} at once: each one is worked on every frame, seen or not.", .{who}),
        .spinners => "Take out the Spinners that are far away: each one is turned every frame.",
        .drawn_particles => if (part.named.len == 0)
            "Have fewer ParticleEmitters: each one is made ready for every picture."
        else if (who.len == 0)
            "Lower `rate` or `max_particles` on the ParticleEmitters, or set `simulation` to gpu: then the graphics card moves and draws them."
        else
            print(arena, "Lower `rate` or `max_particles` on the ParticleEmitter of {s}, or set its `simulation` to gpu: then the graphics card moves and draws them.", .{who}),
        .drawn_effects => if (who.len == 0)
            "Have fewer effects in the picture at once, or a smaller `far` in their files: past it one is not drawn."
        else
            print(arena, "Have fewer of {s} in the picture at once, or a smaller `far` in its file: past it one is not drawn.", .{who}),
        .waves => if (who.len == 0)
            "Lower `resolution` on the Waters: half of it is a quarter of the points."
        else
            print(arena, "Lower `resolution` on the Water of {s}: half of it is a quarter of the points.", .{who}),
        .drawn_ground => if (who.len == 0)
            "Lower `density` or `draw_distance` in the TerrainScatters, and `detail` or `lod_distance` on what makes the ground: fewer pieces are in each picture."
        else
            print(arena, "Lower `density` or `draw_distance` in the TerrainScatter of {s} where it has one, else its `detail` or `lod_distance`: fewer pieces are in each picture.", .{who}),
        .drawn_cloth => if (who.len == 0)
            "Lower `cols` or `rows` on the Cloths: all of each one is sent again for every picture it is in."
        else
            print(arena, "Lower `cols` or `rows` on the Cloth of {s}: all of it is sent again for every picture it is in.", .{who}),
        .poses => if (who.len == 0)
            "Hide the animated models that are far away (a Lod with `cull_distance`), or give them fewer bones: each one is posed again for every picture it is in."
        else
            print(arena, "Hide {s} while far away (a Lod with `cull_distance`), or give the model fewer bones: each one is posed again for every picture it is in.", .{who}),
        .sprites => if (who.len == 0)
            "Have fewer of them in the picture: take out what is far away or done, or bring the camera nearer."
        else
            print(arena, "Have less of {s} in the picture: take out what is far away or done, or bring the camera nearer.", .{who}),
        .drawn_crowds => if (who.len == 0)
            "Lower `capacity` on the Crowds: every unit is sent for each picture."
        else
            print(arena, "Lower `capacity` on the Crowd of {s}: every unit is sent for each picture.", .{who}),
        .decals => if (who.len == 0)
            "Take out the Decals that are old or far away: each one is sorted and sent for every picture."
        else
            print(arena, "Take out the Decals of {s} that are old or far away: each one is sorted and sent for every picture.", .{who}),
        .air => if (who.len == 0)
            "Have fewer FogVolumes, and leave `atmosphere_density` and `atmosphere_height` alone while the game runs: a new number makes the sky's tables again."
        else
            print(arena, "Have fewer FogVolumes, and leave `atmosphere_density` and `atmosphere_height` on the Environment of {s} alone while the game runs: a new number makes the sky's tables again.", .{who}),
        .probes => if (who.len == 0)
            "Turn `realtime` off on the ReflectionProbes: with it, each takes six pictures of the scene for every one you see."
        else
            print(arena, "Turn `realtime` off on the ReflectionProbe of {s}: with it, it takes six pictures of the scene for every one you see.", .{who}),
        .bounced_light => if (who.len == 0)
            "Have fewer things move at once, or set `bounced_light` on the Environment to `low` or `off`: what moves is looked up again for every picture."
        else
            print(arena, "Have fewer things move at once, or set `bounced_light` on the Environment of {s} to `low` or `off`: what moves is looked up again for every picture.", .{who}),
        .loading => loadingNext(arena, &(part.textures orelse .{})),
    };
}

// ------------------------------------------------------------- systems

/// What a system works on, one and many.
fn nouns(system: bench.System) [2][]const u8 {
    return switch (system) {
        .physics => .{ "body awake", "bodies awake" },
        .behaviours => .{ "entity with a built-in behaviour", "entities with a built-in behaviour" },
        .scripts => .{ "script running", "scripts running" },
        .animation => .{ "animated model", "animated models" },
        .particles => .{ "particle alive", "particles alive" },
        .audio => .{ "sound playing", "sounds playing" },
        .render => .{ "draw", "draws" },
        .ui => .{ "thing on the screens", "things on the screens" },
        .crowd => .{ "walker", "walkers" },
    };
}

/// The Labels in the world, in the row where a screen has its name.
pub const scene_labels = "the scene's Labels";

fn titleOf(system: bench.System) []const u8 {
    return switch (system) {
        .physics => "Physics",
        .behaviours => "The built-in behaviours",
        .scripts => "The scripts",
        .animation => "Animation",
        .particles => "The particles",
        .audio => "Sound",
        .render => "Drawing",
        .ui => "The game's screens",
        .crowd => "The crowds",
    };
}

fn takesOf(system: bench.System) []const u8 {
    return switch (system) {
        .behaviours, .scripts, .particles, .ui, .crowd => "take",
        .physics, .animation, .audio, .render => "takes",
    };
}

pub fn countNote(arena: Allocator, system: bench.System, number: u32) Text {
    const noun = nouns(system);
    return print(arena, "{f} {s}", .{ count(number), if (number == 1) noun[0] else noun[1] });
}

/// The note beside its row.
pub fn systemNote(arena: Allocator, system: *const report.System) Text {
    const note = if (system.count == 0) "" else try countNote(arena, system.system, system.count);
    if (system.draw_ms <= 0) return note;
    return print(arena, "{s}{s}{f} ms of it to draw them", .{ note, if (note.len == 0) "" else ", ", ms(system.draw_ms) });
}

/// `own_ms`: what it takes without the parts that are told for themselves.
pub fn systemWhat(arena: Allocator, system: *const report.System, own_ms: f64) Text {
    const drawing = if (system.draw_ms <= 0) "" else try print(arena, ", {f} ms of it to draw them", .{ms(system.draw_ms)});
    const start = try print(arena, "{s} {s} {f} ms a frame{s}", .{ titleOf(system.system), takesOf(system.system), ms(own_ms), drawing });
    if (system.count == 0) return print(arena, "{s}.", .{start});
    if (system.named.len == 0) return print(arena, "{s}: {s}.", .{ start, try countNote(arena, system.system, system.count) });
    if (system.system == .behaviours) return behavioursWhat(arena, start, system.named);
    const told = try worksOn(arena, start, nouns(system.system), system.named);
    if (!isOneOfFew(system)) return told;
    return print(arena, "{s} {s} takes so long was not measured.", .{ told, if (system.count == 1) "What of it" else "Which of them" });
}

/// Fewer things than this on the screens are not too many of them.
const many_things = 50;

/// The screens take long, and not for how much there is on them.
fn isOneOfFew(system: *const report.System) bool {
    return system.system == .ui and system.count < many_things and system.ms + system.draw_ms >= long_drawing_ms;
}

/// How many kinds of behaviours a sentence counts.
const kinds_told = 3;

/// The behaviours are one walk after the other over everything that has one:
/// who has which is known, and which of them takes long is not.
fn behavioursWhat(arena: Allocator, start: []const u8, named: []const report.Named) Text {
    var list: std.ArrayList(u8) = .empty;
    const told = named[0..@min(named.len, kinds_told)];
    for (told, 0..) |*kind, index| {
        const before = if (index == 0) "" else if (index + 1 == named.len) " and " else ", ";
        const noun = if (index != 0) "" else if (kind.copies == 1) " entity" else " entities";
        try list.print(arena, "{s}{f}{s} with a {s}", .{ before, count(kind.copies), noun, kind.name });
    }
    if (named.len > told.len) try list.print(arena, " and {f} with others", .{count(copiesOf(named[told.len..]))});
    if (named.len == 1) return print(arena, "{s}: {s}.", .{ start, list.items });
    return print(arena, "{s}: {s}. Which of them takes the most was not measured.", .{ start, list.items });
}

pub fn systemNext(arena: Allocator, system: *const report.System) Text {
    const name = if (system.most()) |most| most.name else "";
    return switch (system.system) {
        .physics => if (name.len == 0)
            "Let bodies come to rest, give what never moves a Collider without a RigidBody, and use `box` or `sphere` shapes for small things."
        else
            print(arena, "Have fewer of {s} awake: let them come to rest, remove those out of sight, and give them a `box` or `sphere` Collider.", .{name}),
        .animation => if (name.len == 0)
            "Set `playing` to false on the Animator of models that are far away or out of sight."
        else
            print(arena, "Set `playing` to false on the Animator of {s} while it is far away or out of sight.", .{name}),
        .particles => if (name.len == 0)
            "Lower `rate` or `max_particles` on the ParticleEmitters, or set `simulation` to gpu."
        else
            print(arena, "Lower `rate` or `max_particles` on the ParticleEmitter of {s}, or set its `simulation` to gpu.", .{name}),
        .crowd => if (name.len == 0)
            "Lower `tick_rate` or `capacity` on the Crowds."
        else
            print(arena, "Lower `tick_rate` or `capacity` on the Crowd of {s}.", .{name}),
        .audio => "Play fewer sounds at once.",
        .ui => if (isOneOfFew(system))
            "Hide a part of what is on the screens and ask again (`visible` off on a Panel, a Text or a Label): what makes it quicker is what to make simpler."
        else if (name.len == 0)
            "Show fewer things at once: put long lists in a `List`, which has only the rows in sight, and close screens nobody sees."
        else if (std.mem.eql(u8, name, scene_labels))
            "Show fewer Labels at once: turn `visible` off on those that are far away or say nothing."
        else
            print(arena, "Show fewer things at once on {s}: put long lists in a `List`, which has only the rows in sight, and close screens nobody sees.", .{name}),
        .behaviours => "Remove the entities that are done or far away: each one with a behaviour is worked on every frame.",
        .scripts => "Do less in the scripts every frame; `zigame perf` names the file and the line.",
        .render => "Draw fewer things.",
    };
}

// ------------------------------------------------------------- drawing

pub fn drawsNote(arena: Allocator, draws: u32) Text {
    return countNote(arena, .render, draws);
}

/// From this much on it is worth finding out what takes so long.
const long_drawing_ms = 2;
/// Fewer lights than this are not what a picture is made of.
const many_lights = 16;
/// What is told beside the picture, and is this much of it, is said not to be
/// in it.
const told_share = 0.1;

/// `draw_ms`: without the game's screens and all that is timed for itself.
/// `many`: the model whose copies it goes to. Null: what it goes to is not
/// known. `apart`: the scatter whose copies are drawn one by one.
pub fn drawingWhat(arena: Allocator, facts: *const report.Facts, draw_ms: f64, many: ?*const report.Drawn, apart: ?*const report.Apart) Text {
    const rest = if (report.drawnParts(facts) >= draw_ms * told_share) "the rest of " else "";
    const start = try print(arena, "Making {s}the picture takes {f} ms of the CPU a frame", .{ rest, ms(draw_ms) });
    const unknown = if (many == null and apart == null and draw_ms >= long_drawing_ms) " Which of the models or the lights takes so long was not measured." else "";
    if (facts.draw_calls == 0) return print(arena, "{s}.{s}", .{ start, unknown });
    var shadows: u32 = 0;
    var lights: u32 = 0;
    for (facts.lights) |*light| {
        shadows +|= light.shadow_pictures;
        lights +|= light.who.copies;
    }
    var made_of: [3][]const u8 = undefined;
    var len: usize = 0;
    made_of[len] = try drawsNote(arena, facts.draw_calls);
    len += 1;
    if (lights >= many_lights) {
        made_of[len] = try print(arena, "{f} lights", .{count(lights)});
        len += 1;
    }
    if (shadows != 0) {
        made_of[len] = try print(arena, "{f} picture{s} for shadows", .{ count(shadows), plural(shadows) });
        len += 1;
    }
    var list: std.ArrayList(u8) = .empty;
    for (made_of[0..len], 0..) |text, index| try list.print(arena, "{s}{s}", .{ if (index == 0) "" else if (index + 1 == len) " and " else ", ", text });
    if (apart) |copies| return print(arena, "{s}: {s}. The {f} copies of {s} are drawn one by one, because {s}.", .{ start, list.items, count(copies.who.copies), copies.who.name, copies.why });
    const group = many orelse return print(arena, "{s}: {s}.{s}", .{ start, list.items, unknown });
    return print(arena, "{s}: {s}, the most of {s} ({f}).", .{ start, list.items, group.who.name, count(group.who.copies) });
}

pub fn drawingNext(arena: Allocator, draw_ms: f64, many: ?*const report.Drawn) Text {
    if (many) |group| return print(arena, "Draw fewer of {s}: hide those far away (a Lod with `cull_distance`), or make one model of several that never move.", .{group.who.name});
    if (draw_ms < long_drawing_ms) return "Draw fewer things: hide what is far away (a Lod with `cull_distance`).";
    return "Leave a part of the scene out and ask again (`visible` off on a MeshRenderer, `intensity` 0 on a Light): what makes it quicker is what to have less of.";
}

// -------------------------------------------------------------- lights

/// "The light Street 12", or "The 40 lights named Street".
fn lightFirst(arena: Allocator, who: *const report.Named) Text {
    if (who.copies <= 1) return print(arena, "The light {s}", .{who.name});
    return print(arena, "The {f} lights named {s}", .{ count(who.copies), who.name });
}

/// Whether a light costs more for the pictures of its shadow than for what it
/// adds to every pixel. One nobody put out was timed by its shadow alone.
fn shadowLeads(light: *const report.Light) bool {
    return light.shadow_pictures != 0 and (light.how != .without or light.shadow_ms >= light.ms / 2);
}

pub fn lightWhat(arena: Allocator, light: *const report.Light) Text {
    const many = light.who.copies > 1;
    const start = try print(arena, "{s} {s} {s}{f} ms of the GPU a frame", .{ try lightFirst(arena, &light.who), if (many) "take" else "takes", about(light.how), ms(light.ms) });
    if (light.shadow_pictures == 0) {
        if (light.kind == .sun) return print(arena, "{s}.", .{start});
        return print(arena, "{s}: {s} {d:.0} m far.", .{ start, if (many) "each reaches" else "it reaches", light.range });
    }
    if (!shadowLeads(light)) return print(arena, "{s}: lighting each pixel {s}, and {f} ms to draw {s}.", .{ start, if (many) "they reach" else "it reaches", ms(light.shadow_ms), if (many) "their shadows" else "its shadow" });
    if (light.shadow_kept) return print(arena, "{s}: {s} kept from frame to frame, and {f} picture{s} of {s} had to be drawn again in the last one, where something moved.", .{
        start,
        if (many) "their shadows are" else "its shadow is",
        count(light.shadow_pictures),
        plural(light.shadow_pictures),
        if (many) "them" else "it",
    });
    const again = try print(arena, "{s}: {s} drawn again every frame, {f} picture{s}", .{ start, if (many) "their shadows are" else "its shadow is", count(light.shadow_pictures), plural(light.shadow_pictures) });
    if (light.shadow_triangles == 0) return print(arena, "{s} with nothing in {s}.", .{ again, if (light.shadow_pictures == 1) "it" else "them" });
    const caster = if (light.caster) |who| try print(arena, ", the most of {s}", .{who.name}) else "";
    return print(arena, "{s} with {f} triangles in all{s}.", .{ again, count(light.shadow_triangles), caster });
}

pub fn lightNext(arena: Allocator, light: *const report.Light) Text {
    const name = light.who.name;
    const many = light.who.copies > 1;
    if (!shadowLeads(light)) return switch (light.kind) {
        .sun => if (light.shadow_pictures != 0)
            print(arena, "Draw less over each other where {s} shines, or turn `cast_shadows` off on its Light: the shadow is looked up for each pixel too.", .{name})
        else
            print(arena, "Set `intensity` to 0 on {s}'s Light if the scene does not need it.", .{name}),
        else => if (many)
            print(arena, "Lower `range` on the Lights named {s}, or have fewer of them, so each pixel is lit by fewer.", .{name})
        else
            print(arena, "Lower `range` on {s}'s Light, so it lights fewer pixels.", .{name}),
    };
    if (light.shadow_kept) return if (many)
        print(arena, "Let the Lights named {s} stand still, or turn `cast_shadows` off on the small things that move near them: what stands still costs nothing.", .{name})
    else
        print(arena, "Let {s} stand still, or turn `cast_shadows` off on the small things that move in its light: what stands still costs nothing.", .{name});
    if (light.shadow_triangles == 0) return if (many)
        print(arena, "Turn `cast_shadows` off on the Lights named {s}: nothing near them casts a shadow.", .{name})
    else
        print(arena, "Turn `cast_shadows` off on {s}'s Light: nothing near it casts a shadow.", .{name});
    return switch (light.kind) {
        .sun => if (light.shadow_pictures > 1)
            print(arena, "Lower `shadow_cascades` on {s}'s Light ({d} now), or turn `cast_shadows` off on the MeshRenderer of small things.", .{ name, light.shadow_pictures })
        else if (light.caster) |caster|
            print(arena, "Turn `cast_shadows` off on the MeshRenderer of {s}, or give it a simpler model.", .{caster.name})
        else
            "Turn `cast_shadows` off on the MeshRenderer of small things.",
        .point => if (many)
            print(arena, "Turn `cast_shadows` off on the Lights named {s} except the nearest, or make them spot lights: one picture each, not six.", .{name})
        else
            print(arena, "Turn `cast_shadows` off on {s}'s Light, or make it a spot light: one picture, not six.", .{name}),
        .spot => if (many)
            print(arena, "Turn `cast_shadows` off on the Lights named {s} except the nearest.", .{name})
        else
            print(arena, "Turn `cast_shadows` off on {s}'s Light, or on the MeshRenderer of small things near it.", .{name}),
    };
}

pub fn lightNote(arena: Allocator, light: *const report.Light) Text {
    if (light.shadow_kept) {
        if (light.shadow_shared) return print(arena, "{s}, its shadow is kept, and drawn with the other lamps' in `{s}`", .{ @tagName(light.kind), lamp_shadows_pass });
        if (light.shadow_pictures == 0) return print(arena, "{s}, its shadow is kept and not drawn again", .{@tagName(light.kind)});
        return print(arena, "{s}, {f} shadow picture{s} drawn again", .{ @tagName(light.kind), count(light.shadow_pictures), plural(light.shadow_pictures) });
    }
    if (light.shadow_pictures == 0) return print(arena, "{s}, no shadow", .{@tagName(light.kind)});
    return print(arena, "{s}, {f} shadow picture{s}, {f} triangles", .{ @tagName(light.kind), count(light.shadow_pictures), plural(light.shadow_pictures), count(light.shadow_triangles) });
}

// -------------------------------------------------------------- models

/// "8192 x 8192", or how much of that is on the graphics card.
fn sizeText(arena: Allocator, texture: *const report.Texture) Text {
    const here = texture.here orelse return print(arena, "{d} x {d}", .{ texture.width, texture.height });
    return print(arena, "{d} x {d} of its {d} x {d}", .{ here[0], here[1], texture.width, texture.height });
}

/// Where its look is set.
fn lookText(arena: Allocator, drawn: *const report.Drawn) Text {
    return if (drawn.of_file) print(arena, "in {s}", .{drawn.material}) else print(arena, "on the Material of {s}", .{drawn.who.name});
}

pub fn drawnWhat(arena: Allocator, drawn: *const report.Drawn, blamed: report.Kind, texture: ?*const report.Texture) Text {
    const many = drawn.who.copies > 1;
    const takes = if (many) "take" else "takes";
    switch (blamed) {
        .depth => return print(arena, "The depth in the surface of {s} takes {f} ms of the GPU a frame: each pixel follows its ray through the heights, step by step.", .{ try whoText(arena, &drawn.who), ms(drawn.depth_ms) }),
        .wear => return print(arena, "The SurfaceWear on {s} takes {f} ms of the GPU a frame: where it gathers is worked out for each pixel, however little there is of it.", .{ try whoText(arena, &drawn.who), ms(drawn.wear_ms) }),
        .texture => {
            const size = if (texture) |found|
                try print(arena, ": {s} pixels{s}", .{ try sizeText(arena, found), if (found.mipmaps) "" else ", read without mipmaps" })
            else
                "";
            return print(arena, "The texture {s} on {s} takes {f} ms of the GPU a frame{s}.", .{ drawn.texture, try whoText(arena, &drawn.who), ms(drawn.texture_ms), size });
        },
        .material => if (drawn.see_through)
            return print(arena, "The see-through material of {s} takes {f} ms of the GPU a frame: {s} drawn over what is behind it.", .{ try whoText(arena, &drawn.who), ms(drawn.material_ms), if (many) "each is" else "it is" })
        else
            return print(arena, "The material of {s} takes {f} ms of the GPU a frame: with a plain one the picture is that much quicker.", .{ try whoText(arena, &drawn.who), ms(drawn.material_ms) }),
        else => {},
    }
    const start = try print(arena, "{s} {s} {s}{f} ms of the GPU a frame", .{ try whoFirst(arena, &drawn.who), takes, about(drawn.how), ms(drawn.ms) });
    if (drawn.triangles == 0) return print(arena, "{s}.", .{start});
    if (drawn.see_through) return print(arena, "{s}: {f} see-through triangles of {s}, each drawn over what is behind it.", .{ start, count(drawn.triangles), drawn.mesh });
    return print(arena, "{s}: {f} triangles of {s}.", .{ start, count(drawn.triangles), drawn.mesh });
}

/// What is worked out for each pixel of a surface beside the light. Empty:
/// nothing.
fn surfaceText(drawn: *const report.Drawn) []const u8 {
    if (drawn.deep) return if (drawn.worn) "the `depth` in its Material and its SurfaceWear" else "the `depth` in its Material";
    return if (drawn.worn) "its SurfaceWear" else "";
}

/// Of a game as it plays nobody knows how much of a thing's time that is.
fn askForRun(arena: Allocator, drawn: *const report.Drawn) Text {
    return print(arena, "Ask for a run (`zigame perf <dir> --frames 120`, or `get_perf` with `frames`): it says how much of that is {s}.", .{surfaceText(drawn)});
}

pub fn drawnNext(arena: Allocator, drawn: *const report.Drawn, blamed: report.Kind, texture: ?*const report.Texture, of_run: bool) Text {
    const name = drawn.who.name;
    switch (blamed) {
        .depth => return print(arena, "Lower `depth` {s}: its pixels then take fewer steps through the heights, and with `depth_shadow` 0 none for each light.", .{try lookText(arena, drawn)}),
        .wear => return print(arena, "Take the SurfaceWear off {s} where it hardly shows, and paint what never changes into its textures.", .{name}),
        .texture => {
            if (texture) |found| if (!found.mipmaps) return print(arena, "Set `mipmaps` to true in {s}.import.json, or make the picture smaller.", .{drawn.texture});
            return print(arena, "Make {s} smaller, or wear a plain colour where it does not show.", .{drawn.texture});
        },
        .material => if (!drawn.see_through) return print(arena, "Give {s} a plainer Material: fewer textures, no `{s}`, no `transmission` or `clearcoat`.", .{ name, if (drawn.deep) "depth" else "shader" }),
        else => {},
    }
    if (drawn.detail_off and blamed != .material and !drawn.byPixels()) return print(arena, "Turn `detail_levels` on for the MeshRenderer of {s}, so it has fewer triangles far away.", .{name});
    if (drawn.see_through) return print(arena, "Draw fewer of {s} over each other, or set `alpha_mode` to cutout on its Material.", .{name});
    if (drawn.byPixels() and !of_run and surfaceText(drawn).len != 0) return askForRun(arena, drawn);
    if (drawn.byPixels()) return print(arena, "It is the pixels {s} covers, not its triangles: let fewer lights reach it, or show less of it at once.", .{name});
    return print(arena, "Give {s} a model with fewer triangles, or hide it far away (a Lod with `cull_distance`).", .{name});
}

/// What is drawn and is no model of the scene.
pub fn otherDrawnWhat(arena: Allocator, drawn: *const report.Drawn) Text {
    const start = try print(arena, "{s} {s}{f} ms of the GPU a frame", .{
        switch (drawn.sort) {
            .model => try print(arena, "{s} takes", .{try whoFirst(arena, &drawn.who)}),
            .planet, .terrain => try print(arena, "The ground of {s} takes", .{drawn.who.name}),
            .water => try print(arena, "The water of {s} takes", .{drawn.who.name}),
            .cloth => if (drawn.who.copies > 1) try print(arena, "The {f} Cloths of {s} take", .{ count(drawn.who.copies), drawn.who.name }) else try print(arena, "The cloth of {s} takes", .{drawn.who.name}),
            .crowd => if (drawn.who.copies > 1) try print(arena, "The {f} crowds take", .{count(drawn.who.copies)}) else try print(arena, "The crowd {s} takes", .{drawn.who.name}),
            .copies => try print(arena, "The copies of {s} take", .{drawn.who.name}),
            .scattered, .thrown => try print(arena, "{c}{s} takes", .{ std.ascii.toUpper(drawn.who.name[0]), drawn.who.name[1..] }),
        },
        about(drawn.how),
        ms(drawn.ms),
    });
    if (drawn.triangles == 0) return print(arena, "{s}.", .{start});
    return print(arena, "{s}: {f} triangles.", .{ start, count(drawn.triangles) });
}

pub fn otherDrawnNext(arena: Allocator, drawn: *const report.Drawn, of_run: bool) Text {
    const name = drawn.who.name;
    if (!of_run and surfaceText(drawn).len != 0) return askForRun(arena, drawn);
    return switch (drawn.sort) {
        .planet => print(arena, "Lower `lod_distance` or `resolution` on {s}: less of its ground is drawn in full detail.", .{name}),
        .terrain => print(arena, "Lower `resolution` on the Terrain of {s}, or give it a plainer material.", .{name}),
        .water => print(arena, "Lower `resolution` on the Water of {s}, or make it cover less of the picture.", .{name}),
        .cloth => print(arena, "Lower `cols` and `rows` on the Cloth of {s}.", .{name}),
        .crowd => if (drawn.who.copies > 1)
            "Set `impostor_distance` on the Crowds, so that those far away are cards, or lower `capacity`."
        else
            print(arena, "Set `impostor_distance` on the Crowd of {s}, so that those far away are cards, or lower `capacity`.", .{name}),
        .copies => print(arena, "Lower `draw_distance` on the ModelScatter of {s}, or give its model fewer triangles.", .{name}),
        .thrown => "Throw fewer pieces: lower `rate` or `burst` of the emitters whose `draw` is mesh, or give them a `mesh` with fewer triangles.",
        .model, .scattered => "Have less of it grow: lower `density` or `draw_distance` in the TerrainScatter, or `density` in the `scatter` rules of the planet's graph.",
    };
}

/// Drawing the scene beside all that is told of it.
pub fn undrawnWhat(arena: Allocator, undrawn_ms: f64) Text {
    return print(arena, "Drawing the scene takes about {f} ms of the GPU a frame beside everything named here: what it is was not measured.", .{ms(undrawn_ms)});
}

/// A run has drawn the moment without each of the dearest already.
pub fn undrawnNext(of_run: bool) []const u8 {
    if (!of_run) return "Ask for a run (`zigame perf <dir> --frames 120`, or `get_perf` with `frames`): it draws the moment without each model and says what that saves.";
    return "Leave a part of the scene out and ask again (the sky, a light, a material's layers): what makes the picture quicker is what to have less of.";
}

pub const undrawn_row = "beside all of these";

pub fn drawnNote(arena: Allocator, drawn: *const report.Drawn) Text {
    if (drawn.sort != .model) {
        const what = switch (drawn.sort) {
            .planet, .terrain => "ground",
            .water => "water",
            .cloth => "cloth",
            .crowd => "a crowd's units",
            .copies => "copies",
            .thrown => "flying pieces",
            .model, .scattered => "",
        };
        if (what.len == 0) return print(arena, "{f} triangles", .{count(drawn.triangles)});
        return print(arena, "{f} triangles of {s}", .{ count(drawn.triangles), what });
    }
    const material = if (drawn.material.len == 0) "" else try print(arena, " in {s}", .{drawn.material});
    return print(arena, "{f} triangles of {s}{s}", .{ count(drawn.triangles), drawn.mesh, material });
}

// ---------------------------------------------------------------- room

/// Of a game over its memory budget, when only the kinds are known.
pub fn mostRoomWhat(arena: Allocator, most: perf.MemoryCategory, bytes: u64) Text {
    return print(arena, "The most of it is {s}: {f}.", .{ switch (most) {
        .gpu_textures => "textures on the graphics card",
        .meshes => "models on the graphics card",
        .ecs => "the entities and their components",
        .lua => "what the scripts keep",
        .audio => "sounds, unpacked",
    }, megabytes(bytes) });
}

pub const most_room_next = "`zigame perf --memory` (`get_perf` with `memory`, the panel's Memory page) names every file and script that holds any of it.";

// ----------------------------------------------------------- particles

pub fn emitterWhat(arena: Allocator, emitter: *const report.Emitter) Text {
    return print(arena, "The particles of {s} take {s}{f} ms of the GPU a frame: {f} of them, drawn over each other.", .{ emitter.who.name, about(emitter.how), ms(emitter.ms), count(emitter.alive) });
}

pub fn emitterNext(arena: Allocator, emitter: *const report.Emitter) Text {
    return print(arena, "Lower `rate`, `max_particles` or `size_start` on the ParticleEmitter of {s}.", .{emitter.who.name});
}

// -------------------------------------------------------- effects from files

/// The dearest of them says how much of all effects is in the picture.
pub fn effectFileWhat(arena: Allocator, file: *const report.EffectFile, facts: *const report.Facts) Text {
    const held = for (facts.effect_files) |*other| {
        if (other.ms > file.ms) break "";
    } else try heldBack(arena, facts);
    if (file.copies <= 1) return print(arena, "The effect {s} takes {s}{f} ms of the GPU a frame.{s}", .{ file.name, about(file.how), ms(file.ms), held });
    return print(arena, "The effect {s} takes {s}{f} ms of the GPU a frame: {f} of them are in the picture.{s}", .{ file.name, about(file.how), ms(file.ms), count(file.copies), held });
}

/// What follows where effects are kept within their limit: how much of them is
/// drawn, and how many are not. Nothing where all of them is.
fn heldBack(arena: Allocator, facts: *const report.Facts) Text {
    const held = &facts.effects_held;
    const room = ms(held.budget_ms);
    const verb = if (held.left_out == 1) "is" else "are";
    // None of them is in the picture, so none has a name here.
    if (held.left_out != 0 and facts.effect_files.len == 0) return print(arena, " Effects may take {f} ms, so {s}{f} {s} left out.", .{ room, if (held.left_out == 1) "" else "all ", count(held.left_out), verb });
    const thinner = held.share < 0.995;
    if (thinner and held.left_out != 0) return print(arena, " Effects may take {f} ms, so they are drawn at {d:.0} % and {f} {s} left out.", .{ room, 100 * held.share, count(held.left_out), verb });
    if (thinner) return print(arena, " Effects may take {f} ms, so they are drawn at {d:.0} %.", .{ room, 100 * held.share });
    if (held.left_out != 0) return print(arena, " Effects may take {f} ms, so {f} {s} left out.", .{ room, count(held.left_out), verb });
    return "";
}

pub fn effectFileNext(arena: Allocator, file: *const report.EffectFile) Text {
    const start = if (file.copies > 1) try print(arena, "Have fewer of {s} in the picture at once, or lower", .{file.name}) else "Lower";
    return print(arena, "{s} `rate`, `burst` or `size` of the emitters of {s}; `perf.effects_ms` is what all effects together may take.", .{ start, file.name });
}

// -------------------------------------------------------------- decals

/// The pass that finds out what lies under them (`gpu/decal_surface.zig`).
pub const under_decals = "decal_surface";

/// "the Decal Puddle", or "the Decals of Puddle".
fn decalsText(arena: Allocator, who: *const report.Named) Text {
    return if (who.copies <= 1) print(arena, "the Decal {s}", .{who.name}) else print(arena, "the Decals of {s}", .{who.name});
}

pub fn decalsWhat(arena: Allocator, decals: *const report.Decals, width: u32, height: u32) Text {
    const many = decals.who.copies > 1;
    const start = if (many)
        try print(arena, "The {f} Decals of {s} take {s}{f} ms of the GPU a frame", .{ count(decals.who.copies), decals.who.name, about(decals.how), ms(decals.ms) })
    else
        try print(arena, "The Decal {s} takes {s}{f} ms of the GPU a frame", .{ decals.who.name, about(decals.how), ms(decals.ms) });
    const pixels = @as(u64, width) * height;
    const layers = @as(f64, @floatFromInt(decals.pixels)) / @as(f64, @floatFromInt(@max(pixels, 1)));
    if (pixels == 0 or layers < 0.005) return print(arena, "{s}.", .{start});
    const covers = if (many) "they cover" else "it covers";
    if (layers < 1.05) return print(arena, "{s}: {s} {d:.0}% of the picture.", .{ start, covers, layers * 100 });
    return print(arena, "{s}: {s} the picture {d:.1} times over.", .{ start, covers, layers });
}

pub fn decalsNext(arena: Allocator, decals: *const report.Decals) Text {
    const who = try decalsText(arena, &decals.who);
    const lit = decals.lit != 0;
    if (decals.who.copies <= 1) return if (lit)
        print(arena, "Turn `lit` off on {s}, or make its `size` smaller: every light is worked out again for each pixel it covers.", .{who})
    else
        print(arena, "Make `size` smaller on {s}: each pixel its box covers is worked out.", .{who});
    return if (lit)
        print(arena, "Have fewer of {s} over each other, or turn their `lit` off where it hardly shows: every light is worked out again for each pixel of each one.", .{who})
    else
        print(arena, "Have fewer of {s} over each other, or set their `fade_distance`, so that those far away are gone.", .{who});
}

pub fn decalsNote(arena: Allocator, decals: *const report.Decals) Text {
    if (decals.lit == 0) return "";
    return if (decals.lit == decals.who.copies) "lit" else print(arena, "{f} of them lit", .{count(decals.lit)});
}

/// The decals of `all` with the most that are so.
fn mostThatAre(all: []const report.Decals, comptime so: []const u8) ?*const report.Named {
    var most: ?*const report.Decals = null;
    for (all) |*decals| if (@field(decals, so) > if (most) |found| @field(found, so) else 0) {
        most = decals;
    };
    return if (most) |found| &found.who else null;
}

/// What a decal has to know of the surface it lies on, that is drawn a second
/// time for: how the light falls there, whose it is, how deep it lies.
pub fn underDecalsNext(arena: Allocator, all: []const report.Decals) Text {
    if (mostThatAre(all, "lit")) |who| return print(arena, "Turn `lit` off on {s} where it hardly shows: whatever lies under a lit Decal is drawn a second time.", .{try decalsText(arena, who)});
    if (mostThatAre(all, "only_parent")) |who| return print(arena, "Turn `only_parent` off on {s} where nothing else comes into the box: for it, whatever lies under a Decal is drawn a second time.", .{try decalsText(arena, who)});
    return "Keep Decals off what has `depth` in its surface or `receive_decals` off, or give that fewer triangles: it is drawn a second time.";
}

// -------------------------------------------------------------- passes

/// What a pass draws, for the ones a light, a model, an emitter, an effect
/// file or a decal answers for.
pub const Work = enum { shadows, models, particles, effect_files, decals, other };

/// The graphics card finding the casters of every part of a shadow map that is
/// drawn again, for all lights at once.
pub const shadow_cull_pass = "shadow_cull";

/// What makes the blocks of the map of a sun that has a size, where the map was drawn (`gpu/sun_blocks.zig`).
pub const sun_blocks_pass = "sun_blocks";

/// The two maps of the sun that hair asks (`ForwardPipeline.ensureCoatMaps`): all but the coats, and the coats.
pub const fur_shadow_passes = [_][]const u8{ "sun_things", "sun_undercoats" };

/// The maps of more than eight lamps and spots, many of them in one pass, so
/// its time is no one light's (`Environment.shadow_lights`).
pub const lamp_shadows_pass = "lamp_shadows";

pub fn workOf(pass: []const u8) Work {
    if (std.mem.endsWith(u8, pass, "_shadow") or std.mem.eql(u8, pass, lamp_shadows_pass) or std.mem.eql(u8, pass, shadow_cull_pass) or std.mem.eql(u8, pass, sun_blocks_pass)) return .shadows;
    for (fur_shadow_passes) |name| if (std.mem.eql(u8, pass, name)) return .shadows;
    if (std.mem.eql(u8, pass, "main") or std.mem.eql(u8, pass, "translucent")) return .models;
    if (std.mem.startsWith(u8, pass, "particles")) return .particles;
    if (std.mem.startsWith(u8, pass, "effects")) return .effect_files;
    if (std.mem.eql(u8, pass, "decals")) return .decals;
    return .other;
}

/// Whether what a pass takes is told by a name of its own: the shadows as the
/// lights', the decals and what is drawn again under them as the decals', and
/// each effect as itself. So it is no model's, though it can be gone with one.
pub fn hasOwnName(pass: []const u8) bool {
    return switch (workOf(pass)) {
        .models => false,
        .shadows, .particles, .effect_files, .decals => true,
        .other => for (&effects) |*effect| {
            if (effect.owns(pass)) break true;
        } else std.mem.eql(u8, pass, under_decals) or sharedWork(pass) != null,
    };
}

/// Whether lights are worked out in a pass, or their shadows drawn. The others
/// take as long in the dark: what lies under the decals, how each pixel moves,
/// and an effect on the picture that is there.
pub fn isLit(pass: []const u8) bool {
    return workOf(pass) != .other or !hasOwnName(pass);
}

/// What a pass draws, as a part of a sentence.
pub fn passName(arena: Allocator, pass: []const u8) Text {
    switch (workOf(pass)) {
        .shadows => return "the shadows",
        .models => return if (std.mem.eql(u8, pass, "main")) "the scene" else "the see-through things",
        .particles => return "the particles",
        .effect_files => return "the effects",
        .decals => return "the decals",
        .other => {},
    }
    if (std.mem.eql(u8, pass, "hud")) return "the game's screens";
    if (std.mem.eql(u8, pass, under_decals)) return "what lies under the decals";
    if (std.mem.eql(u8, pass, screen_models_pass)) return "the 3D models on the screens";
    if (sharedWork(pass)) |shared| return switch (shared) {
        .motion => "how each pixel moves (for `taa`, `motion_blur` and `resolution`)",
        .changes => "where glass and particles changed (for `taa` and `resolution`)",
    };
    if (std.mem.eql(u8, pass, "air_light")) return "the light in the air (`air`)";
    if (std.mem.eql(u8, pass, "air_sum")) return "the air between the eye and the scene (`air`)";
    if (std.mem.eql(u8, pass, "rain") or std.mem.eql(u8, pass, "rain_whole")) return "rain, snow and sand (`Weather`)";
    if (std.mem.eql(u8, pass, "rain_drops")) return "where each drop, flake and grain is, and its light (`Weather`)";
    if (std.mem.eql(u8, pass, "rain_map")) return "the map from above, which knows what the rain cannot reach (`Weather`)";
    if (std.mem.eql(u8, pass, "morph")) return "the shapes that faces wear (`BlendShapes`, `Morph`)";
    if (std.mem.eql(u8, pass, "cloud_march")) return "the clouds (`Clouds`)";
    if (std.mem.eql(u8, pass, "cloud_noise")) return "the shapes of the clouds, made once (`Clouds`)";
    if (std.mem.eql(u8, pass, "sky_tables")) return "the full sky (`atmosphere_model`)";
    for (&effects) |*effect| if (effect.owns(pass)) return if (effect.drawn.len == 0) print(arena, "`{s}`", .{effect.name}) else print(arena, "{s} (`{s}`)", .{ effect.drawn, effect.name });
    return print(arena, "`{s}`", .{pass});
}

/// What is drawn once for every effect that asks for it.
const Shared = enum {
    /// How far each pixel moved, and each unit of a crowd.
    motion,
    /// Where glass, sprites and particles are not what they were.
    changes,
};

fn sharedWork(pass: []const u8) ?Shared {
    if (std.mem.eql(u8, pass, "velocity") or std.mem.eql(u8, pass, "crowd_motion")) return .motion;
    return if (std.mem.startsWith(u8, pass, "layer_")) .changes else null;
}

/// Passes that go by the size of the window, whatever size the scene is drawn
/// at (docs/RENDERING.md → "Render scale").
const window_passes = [_][]const u8{ "hud", "postprocess", "bloom", "upscale", "temporal_gather", "temporal_sharpen", "particles_small", "effects_small", "rain_whole", "overlay", "view", "air_", "sky_" };

pub fn goesByWindow(pass: []const u8, passes: []const report.Pass) bool {
    for (window_passes) |start| if (std.mem.startsWith(u8, pass, start)) return true;
    // A picture rebuilt over time is blurred by its motion once it is whole.
    if (!std.mem.startsWith(u8, pass, "motion_")) return false;
    return for (passes) |*other| {
        if (std.mem.eql(u8, other.name, "temporal_gather")) break true;
    } else false;
}

/// Whether a pass is drawn over the whole picture for an effect.
pub fn isEffect(pass: []const u8) bool {
    if (sharedWork(pass)) |shared| return shared == .changes;
    for (&effects) |*effect| if (effect.owns(pass)) return !effect.of_rays;
    return false;
}

/// Whether a pass follows rays through the scene, whatever the picture shows.
pub fn followsRays(pass: []const u8) bool {
    for (&effects) |*effect| if (effect.of_rays and effect.owns(pass)) return true;
    return false;
}

/// All that draws the pictures of the `ModelView`s (`gpu/model_views.zig`).
const screen_models_pass = "screen_models";

/// An effect over the whole picture: the passes it draws and the setting that
/// turns it on.
pub const Effect = struct {
    /// The setting, which is what the report calls it.
    name: []const u8,
    /// How its sentence starts.
    title: []const u8,
    takes: []const u8 = "takes",
    /// Its passes start with one of these.
    passes: []const []const u8,
    /// A PostProcess field, against one of the Environment or a setting that
    /// is `kept` elsewhere.
    of_post_process: bool = true,
    /// The scene's `Clouds`, whatever its fields say.
    of_clouds: bool = false,
    /// The scene's `Weather`.
    of_weather: bool = false,
    kept: []const u8 = "",
    /// What its passes draw, as a part of a sentence, where the setting's name
    /// alone says too little.
    drawn: []const u8 = "",
    /// They follow rays through the scene, the same number whatever the size
    /// of the picture.
    of_rays: bool = false,
    /// It needs to know how each pixel moved.
    needs_motion: bool = false,
    /// It goes on from the frame before: it needs to know what changed too.
    keeps_past: bool = false,
    next: []const u8,

    /// Where the setting is.
    pub fn component(self: *const Effect) []const u8 {
        if (self.of_clouds) return "Clouds";
        if (self.of_weather) return "Weather";
        return if (self.of_post_process) "PostProcess" else "Environment";
    }

    pub fn owns(self: *const Effect, pass: []const u8) bool {
        for (self.passes) |start| if (std.mem.startsWith(u8, pass, start)) return true;
        return false;
    }

    /// Whether `pass`, one of the picture's, is there for this effect alone.
    pub fn drew(self: *const Effect, pass: []const u8, passes: []const report.Pass) bool {
        const shared = sharedWork(pass) orelse return self.owns(pass);
        if (!self.needs(shared) or !self.isIn(passes)) return false;
        for (&effects) |*other| if (other != self and other.needs(shared) and other.isIn(passes)) return false;
        return true;
    }

    fn needs(self: *const Effect, shared: Shared) bool {
        return switch (shared) {
            .motion => self.needs_motion,
            .changes => self.keeps_past,
        };
    }

    fn isIn(self: *const Effect, passes: []const report.Pass) bool {
        for (passes) |*pass| if (self.owns(pass.name)) return true;
        return false;
    }
};

pub const effects = [_]Effect{
    .{ .name = "ssr", .title = "Reflections on the screen", .takes = "take", .passes = &.{"reflection"}, .next = "Lower `ssr_distance` or `ssr_max_roughness`, or set `ssr` to 0" },
    .{ .name = "ssao", .title = "Ambient occlusion", .passes = &.{"ssao"}, .next = "Lower `ssao_radius`, or set `ssao` to 0" },
    .{ .name = "bloom", .title = "Bloom", .passes = &.{"bloom"}, .next = "Set `bloom` to 0" },
    .{ .name = "depth_of_field", .title = "Depth of field", .passes = &.{"depth_of_field"}, .next = "Set `depth_of_field` to 0" },
    .{ .name = "motion_blur", .title = "Motion blur", .passes = &.{"motion_"}, .needs_motion = true, .next = "Set `motion_blur` to 0" },
    .{ .name = "taa", .title = "Temporal antialiasing", .passes = &.{"taa"}, .needs_motion = true, .keeps_past = true, .next = "Turn `taa` off, or use `fxaa`" },
    .{ .name = "painterly", .title = "The painted look", .passes = &.{"painterly"}, .next = "Lower `painterly`, or set it to 0" },
    .{ .name = "edges", .title = "The edge lines", .takes = "take", .passes = &.{"edges"}, .next = "Set `edges` to 0" },
    .{ .name = "god_rays", .title = "The god rays", .takes = "take", .passes = &.{"god_rays"}, .next = "Set `god_rays` to 0" },
    .{ .name = "resolution", .title = "Rebuilding the picture from the frames before it", .passes = &.{"temporal_"}, .of_post_process = false, .kept = project_rendering, .drawn = full_size, .needs_motion = true, .keeps_past = true, .next = "Set `upscaler` to `spatial` in the project's `rendering.resolution`: each frame is enlarged alone, which is quicker and less sharp" },
    .{ .name = "resolution", .title = "Making the picture as large as the window", .passes = &.{"upscale"}, .of_post_process = false, .kept = project_rendering, .drawn = full_size, .next = "It goes by the size of the window, whatever is in the picture" },
    .{ .name = "air", .title = "The air that light shines through", .passes = &.{"air_"}, .of_post_process = false, .next = "Lower `air_quality` in the project's rendering settings, have fewer lights that shine into it or give them a shorter `range`, or turn `air` off" },
    .{ .name = "atmosphere_model", .title = "The full sky", .passes = &.{"sky_"}, .of_post_process = false, .next = "Set `atmosphere_model` to `simple`" },
    .{ .name = "kind", .title = "What falls out of the sky", .passes = &.{"rain"}, .of_post_process = false, .of_weather = true, .next = "Lower `weather_quality` in the project's rendering settings (each step has half as many drops), or lower `intensity`" },
    .{ .name = "coverage", .title = "The clouds in the sky", .takes = "take", .passes = &.{"cloud_"}, .of_post_process = false, .of_clouds = true, .next = "Lower `cloud_quality` in the project's rendering settings (`medium` takes about half of what `high` does), or set `coverage` and `high_clouds` to 0" },
    .{ .name = "contact_shadows", .title = "The contact shadows", .takes = "take", .passes = &.{"contact_shadows"}, .of_post_process = false, .next = "Lower `contact_shadows`, or set it to 0" },
    .{ .name = "bounced_light", .title = "Light that bounces", .passes = &.{ "probe_rays", "probe_blend", "probe_shows", "trace_tiles", "light_depth", "light_air", "light_toon", "light_coarse", "light_keeps", "light_asks", "light_few", "light_far_test", "light_far_pick", "light_far", "light_far_gather", "light_far_show", "light_gathers", "light_shows", "light_few_shows" }, .of_post_process = false, .drawn = "the light that bounces", .of_rays = true, .next = "While the light changes, `medium` follows twice as many rays as `low` and `high` four times: set `bounced_light` to `low` or `off`" },
};

const project_rendering = " in the project's `rendering`";
const full_size = "the picture at its full size";

/// `on`: whose PostProcess or Environment the setting is of.
pub fn effectWhat(arena: Allocator, effect: *const Effect, cost_ms: f64, on: *const report.Named) Text {
    const where = if (effect.kept.len != 0) effect.kept else if (on.name.len == 0) "" else try print(arena, " on {s}'s {s}", .{ on.name, effect.component() });
    return print(arena, "{s} {s} {f} ms of the GPU a frame (`{s}`{s}).", .{ effect.title, effect.takes, ms(cost_ms), effect.name, where });
}

pub fn effectNext(arena: Allocator, effect: *const Effect, on: *const report.Named) Text {
    if (effect.kept.len != 0 or on.name.len == 0) return print(arena, "{s}.", .{effect.next});
    return print(arena, "{s} on the {s} of {s}.", .{ effect.next, effect.component(), on.name });
}

// ------------------------------------------------------- how many pixels

/// `cost_ms`: what of the frame goes by how many there are.
pub fn resolutionWhat(arena: Allocator, facts: *const report.Facts, cost_ms: f64) Text {
    const scene = facts.sceneSize();
    if (facts.fineness() > 1) return print(arena, "Drawing the scene with more pixels than the picture has, {d} x {d} for {d} x {d}, takes about {f} ms of the GPU a frame: `scale` in the project's `rendering.resolution` is above 1.", .{ scene[0], scene[1], facts.width, facts.height, ms(cost_ms) });
    return print(arena, "Drawing the scene with every pixel of the picture, {d} x {d}, takes about {f} ms of the GPU a frame: a `scale` of 0.67 in the project's `rendering.resolution` draws less than half of them.", .{ facts.width, facts.height, ms(cost_ms) });
}

pub fn resolutionNext(facts: *const report.Facts) []const u8 {
    const doors = " in the project's `rendering.resolution` (`zigame rendering <dir> set`, or `set_rendering_settings`)";
    if (facts.fineness() > 1) return "Lower `scale`" ++ doors ++ ": at 1 the scene has the picture's own pixels, at 0.67 less than half of them.";
    return "Set `scale` to 0.67" ++ doors ++ ": the scene is drawn with less than half of the pixels and the picture rebuilt at its full size, with the game's screens as sharp as they are.";
}

/// How many times over a pass shaded what it is drawn into: the picture, or
/// the scene where that has another size. Null: not counted.
fn layersOf(pass: *const report.Pass, facts: *const report.Facts) ?f64 {
    const pixels = @as(f64, @floatFromInt(@as(u64, facts.width) * facts.height)) * if (goesByWindow(pass.name, facts.passes)) 1 else facts.fineness();
    if (pixels == 0 or pass.fragments == 0) return null;
    return @as(f64, @floatFromInt(pass.fragments)) / pixels;
}

pub fn passWhat(arena: Allocator, pass: *const report.Pass, facts: *const report.Facts) Text {
    const title: []const u8 = switch (workOf(pass.name)) {
        .shadows => if (std.mem.eql(u8, pass.name, lamp_shadows_pass)) "Drawing the lamps' shadows" else "Drawing the shadows",
        .models => if (std.mem.eql(u8, pass.name, "main")) "Drawing the scene" else "Drawing the see-through things",
        .particles => "Drawing the particles",
        .effect_files => "Moving and drawing the effects",
        .decals => "Drawing the decals",
        .other => if (std.mem.eql(u8, pass.name, "hud")) "Drawing the game's screens" else if (std.mem.eql(u8, pass.name, screen_models_pass)) "Drawing the 3D models on the game's screens" else if (std.mem.eql(u8, pass.name, under_decals)) "Finding out what lies under the decals" else if (sharedWork(pass.name)) |shared| switch (shared) {
            .motion => if (std.mem.eql(u8, pass.name, "velocity")) "Finding out how each pixel moves" else "Finding out how each unit of a crowd moves",
            .changes => "Finding out where glass and particles changed the picture",
        } else try print(arena, "The pass `{s}`", .{pass.name}),
    };
    if (workOf(pass.name) == .effect_files) return print(arena, "{s} takes {f} ms of the GPU a frame.{s}", .{ title, ms(pass.ms), try heldBack(arena, facts) });
    if (std.mem.eql(u8, pass.name, under_decals) and facts.under_decals != 0) return print(arena, "{s} takes {f} ms of the GPU a frame: {f} triangles are drawn a second time for it.", .{ title, ms(pass.ms), count(facts.under_decals) });
    const layers = layersOf(pass, facts) orelse return print(arena, "{s} takes {f} ms of the GPU a frame.", .{ title, ms(pass.ms) });
    if (layers < 1.05) return print(arena, "{s} takes {f} ms of the GPU a frame.", .{ title, ms(pass.ms) });
    return print(arena, "{s} takes {f} ms of the GPU a frame: it shades the picture {d:.1} times over.", .{ title, ms(pass.ms), layers });
}

pub fn passNext(arena: Allocator, pass: []const u8, passes: []const report.Pass) Text {
    if (std.mem.eql(u8, pass, "hud")) return "Show fewer things on the game's screens at once.";
    if (std.mem.eql(u8, pass, screen_models_pass)) return "Show fewer ModelViews at once, or smaller ones: one that turns (`spin`) or plays a clip is drawn every frame, one that stands still is not.";
    if (std.mem.eql(u8, pass, lamp_shadows_pass)) return "Set a lower `shadow_lights` on the Environment (0 can be 16 of them), or let lamps and what moves in their light stand still.";
    if (std.mem.eql(u8, pass, "outlines")) return "Have fewer entities with an Outline.";
    if (sharedWork(pass)) |shared| return sharedNext(arena, shared, passes);
    if (std.mem.eql(u8, pass, "decals")) return "Have fewer Decals, and smaller ones.";
    if (std.mem.eql(u8, pass, "sprites")) return "Draw fewer sprites over each other.";
    if (workOf(pass) == .effect_files) return "Have fewer effects in the picture at once, or lower `rate`, `burst` or `size` in their files.";
    if (std.mem.startsWith(u8, pass, "crowd")) return "Lower `capacity` on the Crowds, or set `impostor_distance`.";
    if (std.mem.startsWith(u8, pass, "probe")) return "Keep the sky still: every change of it makes the reflections again.";
    if (std.mem.startsWith(u8, pass, "overlay")) return "Turn the debug drawing off.";
    if (std.mem.startsWith(u8, pass, "postprocess_")) return "It goes by the size of the picture, whatever is in it: a smaller window takes less.";
    return "`zigame perf` finds which lights and models are behind it.";
}

/// Of what several effects of the picture need: which they are.
fn sharedNext(arena: Allocator, shared: Shared, passes: []const report.Pass) Text {
    var names: [effects.len][]const u8 = undefined;
    var len: usize = 0;
    var index: usize = effects.len;
    while (index > 0) {
        index -= 1;
        if (!effects[index].needs(shared) or !effects[index].isIn(passes)) continue;
        names[len] = effects[index].name;
        len += 1;
    }
    if (len == 2) return print(arena, "Both `{s}` and `{s}` need it: it is gone when both are off.", .{ names[0], names[1] });
    return "It is gone when `taa`, `motion_blur` and the project's `rendering.resolution` are off.";
}

pub fn passNote(arena: Allocator, pass: *const report.Pass, facts: *const report.Facts) Text {
    const times = if (pass.count > 1) try print(arena, "{f} times", .{count(pass.count)}) else "";
    const layers = layersOf(pass, facts) orelse return times;
    return print(arena, "{s}{s}{d:.1} x the {s}", .{ times, if (times.len == 0) "" else ", ", layers, if (facts.fineness() == 1 or goesByWindow(pass.name, facts.passes)) "picture" else "scene's size" });
}
