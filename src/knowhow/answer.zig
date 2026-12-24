//! **The answer's text**: the hits a question gets, best first, each in a few
//! lines, the whole under `answer_budget.ceiling` characters.
const std = @import("std");
const api = @import("../ops/api.zig");
const answer_budget = @import("../mcp/answer_budget.zig");
const schema = @import("../schema/schema.zig");
const schema_summary = @import("../schema/schema_summary.zig");
const recipes = @import("../project/agent_recipes.zig");
const features_page = @import("../project/features_page.zig");
const entry_mod = @import("entry.zig");
const search = @import("search.zig");
const about_mod = @import("about.zig");
const spelling = @import("spelling.zig");
const words_mod = @import("words.zig");
const games = @import("games.zig");
const knowhow = @import("knowhow.zig");

const Allocator = std.mem.Allocator;
const Entry = entry_mod.Entry;
const Kind = entry_mod.Kind;
const Hit = search.Hit;

pub const Request = api.HowToRequest;

/// Most hits an answer holds.
const default_hits = 6;
const detail_hits = 14;
/// Of those, how many may be lines of a doc, and how many one kind.
const doc_hits = 3;
/// Hits after "the engine has no feature for …".
const nearest_hits = 3;
const kind_hits = 3;
/// The most characters `detail` answers.
pub const detail_ceiling: usize = 3 * answer_budget.ceiling;

/// A hit under this share of the best one's score is left out.
const score_floor: f32 = 0.35;
/// A word of the question this telling (in fewer than one entry in thirty)
/// that no hit has is something the engine lacks.
const rare_weight: f32 = 3.4;
/// The share of a question its first hit covers for a word it lacks to be a
/// detail of it, not the feature asked for.
const answered_share: f32 = 0.3;
/// Hits with a real use under them; the rest name where to read.
const example_hits = 3;

/// Answer `request` from the engine's entries and the project's own.
pub fn write(arena: Allocator, engine: *const knowhow.Engine, project: []const Entry, request: Request) error{OutOfMemory}![]const u8 {
    return writeHere(arena, engine, project, .{}, request);
}

/// `write`, saying beside what a feature needs whether `here` has it.
pub fn writeHere(arena: Allocator, engine: *const knowhow.Engine, project: []const Entry, here: about_mod.Here, request: Request) error{OutOfMemory}![]const u8 {
    var answer: Answer = .{
        .arena = arena,
        .engine = engine,
        .project = try search.Index.build(arena, project),
        .here = here,
        .detail = request.detail,
        .limit = if (request.detail) detail_ceiling else answer_budget.ceiling,
    };
    const about = std.mem.trim(u8, request.about, " \t\r\n?.!`\"'");
    const found = try find(arena, engine, &answer.project, about, request.detail);
    if (!found.by_name and try answer.byParts(about)) return answer.out.items;
    if (found.everything) {
        try about_mod.writeOverview(arena, &answer.out, .{ .whole = features_page.shipped_path });
        return answer.out.items;
    }
    answer.question = found.question;
    try answer.out.appendSlice(arena, found.read_as);
    var hits = found.hits;
    // A row that has most of the question answers it: what it lacks ("for my
    // sister") is a detail.
    const answered = found.by_name or (hits.len != 0 and isRow(hits[0].entry) and hits[0].covered >= 0.5);
    // What is only near the question is not worth as many lines.
    if (!answered and try answer.preamble(hits) and !request.detail) hits = hits[0..@min(hits.len, nearest_hits)];
    for (hits, 1..) |hit, number| {
        answer.aside = hit.aside;
        if (!try answer.add(hit.entry, number)) break;
    }
    return answer.out.items;
}

/// What a question gets, before it is written.
pub const Found = struct {
    /// The question as the API's list was asked.
    question: search.Question = .{ .words = &.{} },
    /// Best first: rows about zigame and hits of the API.
    hits: []const Hit = &.{},
    /// It asks for everything zigame can do, so for no hit.
    everything: bool = false,
    /// The question is the whole name of a thing, and the hits begin with it.
    by_name: bool = false,
    /// How its misspelt words were read, as a line of the answer; or empty.
    read_as: []const u8 = "",
};

/// The answers to `about`, but for names put together (`Trigger.size Mover`),
/// which `Answer.byParts` reads.
pub fn find(arena: Allocator, engine: *const knowhow.Engine, project: *const search.Index, about: []const u8, detail: bool) error{OutOfMemory}!Found {
    var found: Found = .{};
    var called: std.ArrayList(Hit) = .empty;
    // Everything called that (the component Checkpoint, the tool checkpoint), as
    // it is written first.
    for ([_]bool{ true, false }) |exact| for ([_]*const search.Index{ project, &engine.index, &engine.about.index }) |index| {
        for (index.entries) |*entry| {
            if (!isCalled(entry, about, exact) or (!exact and isCalled(entry, about, true))) continue;
            try called.append(arena, .{ .entry = entry, .score = 1, .covered = 1 });
        }
    };
    if (called.items.len != 0) {
        found.by_name = true;
        // An ordinary word that is a name too ("ragdoll", "undo"): what a person
        // does about it, in a line.
        if (std.mem.indexOfAny(u8, about, "._:ABCDEFGHIJKLMNOPQRSTUVWXYZ") == null) {
            const rows = try about_mod.rank(arena, &engine.about.index, about);
            if (rows.len != 0 and rows[0].covered == 1) {
                try called.insert(arena, @min(called.items.len, 2), rows[0]);
                called.items[@min(called.items.len - 1, 2)].aside = true;
            }
        }
        found.hits = called.items;
        return found;
    }
    if (about_mod.isOverview(about)) return .{ .everything = true };
    const indexes = [_]*const search.Index{ &engine.index, project };
    const text = try spelling.correct(arena, &engine.about.vocabulary, about, Known{ .engine = engine, .project = project }, &found.read_as);
    if (try about_mod.troubleRows(arena, &engine.about.index, text)) |rows| {
        found.hits = rows;
        return found;
    }
    found.question = try search.ask(arena, &indexes, text);
    const most: usize = if (detail) detail_hits else default_hits;
    const hits = try pick(arena, try search.rank(arena, &indexes, &found.question), most);
    const rows = try about_mod.rank(arena, &engine.about.index, text);
    const all = try about_mod.merge(arena, text, &found.question, rows, hits, most);
    found.hits = all[0..@min(all.len, most)];
    return found;
}

/// What a word of a question is known by: the engine, the rows about zigame, the
/// project's own files.
const Known = struct {
    engine: *const knowhow.Engine,
    project: *const search.Index,

    pub fn hasTerm(self: Known, term: words_mod.Term) bool {
        return self.engine.index.known(term) + self.engine.about.index.known(term) + self.project.known(term) != 0;
    }

    pub fn says(self: Known, word: []const u8) bool {
        return self.engine.says(word);
    }
};

fn isCalled(entry: *const Entry, name: []const u8, exact: bool) bool {
    return for (entry.names) |own| {
        if (if (exact) std.mem.eql(u8, own, name) else std.ascii.eqlIgnoreCase(own, name)) break true;
    } else false;
}

fn isRow(entry: *const Entry) bool {
    return entry.kind == .feature or entry.kind == .fact;
}

/// The hits an answer shows of `ranked`: the best, a section of a doc once, a
/// few of a kind.
pub fn pick(arena: Allocator, ranked: []const Hit, most: usize) error{OutOfMemory}![]const Hit {
    var picked: std.ArrayList(Hit) = .empty;
    var kinds = std.EnumArray(Kind, usize).initFill(0);
    for (ranked) |hit| {
        if (picked.items.len == most) break;
        if (hit.score < ranked[0].score * score_floor) break;
        const cap: usize = if (hit.entry.kind == .doc) doc_hits else kind_hits;
        if (kinds.get(hit.entry.kind) == if (most == default_hits) cap else cap * 2) continue;
        if (hit.entry.kind == .doc and for (picked.items) |other| {
            if (std.mem.eql(u8, other.entry.section, hit.entry.section) and std.mem.eql(u8, other.entry.path, hit.entry.path)) break true;
        } else false) continue;
        // Two rows of the reference on one function: the better one speaks.
        if (hit.entry.names.len != 0 and for (picked.items) |other| {
            if (std.mem.eql(u8, other.entry.name(), hit.entry.name())) break true;
        } else false) continue;
        kinds.getPtr(hit.entry.kind).* += 1;
        try picked.append(arena, hit);
    }
    return picked.items;
}

const Answer = struct {
    arena: Allocator,
    engine: *const knowhow.Engine,
    project: search.Index,
    question: search.Question = .{ .words = &.{} },
    detail: bool,
    limit: usize,
    out: std.ArrayList(u8) = .empty,
    /// What this computer has of what a feature needs.
    here: about_mod.Here = .{},
    /// Whether the row being written stands beside hits of another kind.
    aside: bool = false,
    /// Whether the hit being written shows a real use.
    shows_example: bool = true,

    // ─── Names ──────────────────────────────────────────────────────────────

    /// `about` as names put together: `Trigger.size Mover`, `zigame.ui`. False
    /// when any part of it is not one, so the words are searched.
    fn byParts(self: *Answer, about: []const u8) error{OutOfMemory}!bool {
        const Named = struct { entry: ?*const Entry = null, field: []const u8 = "", family: []const u8 = "" };
        var found: std.ArrayList(Named) = .empty;
        var parts = std.mem.tokenizeAny(u8, about, " ,`");
        while (parts.next()) |part| {
            if (found.items.len == 8) return false;
            const bare = part[0 .. std.mem.indexOfAny(u8, part, "({") orelse part.len];
            if (bare.len == 0) return false;
            if (self.lookUp(bare)) |entry| {
                // An ordinary word that happens to be a name ("door opens")
                // is one only when it is written like one.
                if (std.mem.indexOfAny(u8, bare, "._:ABCDEFGHIJKLMNOPQRSTUVWXYZ") == null) return false;
                try found.append(self.arena, .{ .entry = entry });
                continue;
            }
            // `t`, `self`: every function of a play test, every method.
            if (std.mem.eql(u8, bare, about) and try self.familySize(bare) != 0) {
                try found.append(self.arena, .{ .family = bare });
                continue;
            }
            if (std.mem.indexOfScalar(u8, bare, '.')) |dot| {
                if (self.lookUp(bare[0..dot])) |entry| if (entry.source == .component) {
                    try found.append(self.arena, .{ .entry = entry, .field = bare[dot + 1 ..] });
                    continue;
                };
                const family = std.mem.trimEnd(u8, bare, ".*_");
                if (try self.familySize(family) != 0) {
                    try found.append(self.arena, .{ .family = family });
                    continue;
                }
            }
            return false;
        }
        if (found.items.len == 0) return false;
        for (found.items) |named| {
            if (named.entry) |entry| {
                if (named.field.len != 0) {
                    if (!try self.addFields(entry, named.field)) return false;
                } else _ = try self.add(entry, if (found.items.len == 1) 1 else 0);
            } else try self.addFamily(named.family);
        }
        return true;
    }

    fn lookUp(self: *const Answer, name: []const u8) ?*const Entry {
        if (self.project.named(name)) |at| return &self.project.entries[at];
        if (self.engine.index.named(name)) |at| return &self.engine.index.entries[at];
        return null;
    }

    fn inFamily(entry: *const Entry, family: []const u8) bool {
        if (entry.kind != .lua and entry.kind != .play_test) return false;
        return for (entry.names) |name| {
            if (std.mem.startsWith(u8, name, family) and name.len > family.len and (name[family.len] == '.' or name[family.len] == ':')) break true;
        } else false;
    }

    fn familySize(self: *const Answer, family: []const u8) error{OutOfMemory}!usize {
        var size: usize = 0;
        for (self.engine.index.entries) |*entry| size += @intFromBool(inFamily(entry, family));
        return size;
    }

    /// Every function of `zigame.ui`, a line each, cut to fit.
    fn addFamily(self: *Answer, family: []const u8) error{OutOfMemory}!void {
        const size = try self.familySize(family);
        const room = (self.limit - @min(self.limit, self.out.items.len + 200)) / @max(size, 1);
        var path: []const u8 = "";
        var first: u32 = 0;
        var last: u32 = 0;
        for (self.engine.index.entries) |*entry| {
            if (!inFamily(entry, family)) continue;
            const words = room -| (entry.signature.len + 5);
            const line = if (words < 20)
                try std.fmt.allocPrint(self.arena, "{s}\n", .{entry.signature})
            else
                try std.fmt.allocPrint(self.arena, "{s}: {s}\n", .{ entry.signature, try self.short(entry.text, @min(words, 160)) });
            if (self.out.items.len + line.len > self.limit - 120) break;
            try self.out.appendSlice(self.arena, line);
            if (path.len == 0) {
                path = entry.path;
                first = entry.line;
            }
            if (std.mem.eql(u8, path, entry.path)) last = @max(last, entry.line);
        }
        try self.out.print(self.arena, "more: {s}:{d}-{d}\n", .{ path, first, last });
    }

    /// One field of a component, whole: `Trigger.size`, `Button.reactions`.
    fn addFields(self: *Answer, entry: *const Entry, field: []const u8) error{OutOfMemory}!bool {
        const lines = try self.fieldLines(entry, &.{field}, schema_summary.whole_clause);
        if (lines.len == 0) return false;
        try self.out.print(self.arena, "{s}:\n", .{entry.name()});
        for (lines) |line| {
            if (self.out.items.len + line.len > self.limit) break;
            try self.out.print(self.arena, "  {s}\n", .{line});
        }
        try self.example(try games.component(self.arena, entry.name(), try self.properties(entry), &.{field}, self.engine.blocks));
        return true;
    }

    // ─── Hits ───────────────────────────────────────────────────────────────

    /// How many of the question's words `hit` has an answer to.
    fn wordsIn(self: *const Answer, hit: Hit) usize {
        var count: usize = 0;
        for (self.question.words) |*asked| {
            if (search.Question.covers(asked, hit.entry)) count += 1;
        }
        return count;
    }

    /// What the answer says before its hits: which of the question's words the
    /// engine has no answer to. A word it never uses, and a rare one none of
    /// the hits has, are features it lacks; what follows is the nearest (true).
    /// A page that only mentions the word in passing has no answer to it.
    fn preamble(self: *Answer, hits: []const Hit) error{OutOfMemory}!bool {
        var missing: std.ArrayList(u8) = .empty;
        for (self.question.words) |*asked| {
            const answered = for (hits) |hit| {
                if (hit.entry.kind == .doc and hit.covered < 0.5) continue;
                if (search.Question.covers(asked, hit.entry)) break true;
            } else false;
            if (answered) continue;
            // "attach a sword to a hand bone": a hit that answers the rest of
            // the question answers it, whatever the sword is.
            // The rest is at least half of its words: a Rope answers "rope
            // bridge", a Light has one of "ray traced global illumination".
            // And the question names it: a volume slider that only speaks of
            // voices and players is no "voice chat between players".
            const nearly = hits.len != 0 and hits[0].covered >= answered_share and self.wordsIn(hits[0]) * 2 >= self.question.words.len and
                search.nameCover(hits[0].entry, &self.question) > 0;
            if (asked.known and (asked.weight < rare_weight or nearly)) continue;
            try missing.print(self.arena, "{s}\"{s}\"", .{ if (missing.items.len == 0) "" else ", ", asked.word });
        }
        if (hits.len == 0) {
            try self.out.appendSlice(self.arena, "The engine has no such feature");
            if (missing.items.len != 0) try self.out.print(self.arena, ": nothing it has is about {s}", .{missing.items});
            try self.out.appendSlice(self.arena, ". Ask in other words (in English), build it in a script (ask \"script\"), or see what there is (ask \"what can it do\").\n");
            return true;
        }
        if (missing.items.len != 0) try self.out.print(self.arena, "The engine has no feature for {s}. Nearest:\n", .{missing.items});
        return missing.items.len != 0;
    }

    /// Adds one hit; false when the answer is full. `number` 0 writes none.
    fn add(self: *Answer, entry: *const Entry, number: usize) error{OutOfMemory}!bool {
        const before = self.out.items.len;
        const first = number <= 1;
        self.shows_example = number <= example_hits or self.detail;
        if (number != 0) try self.out.print(self.arena, "{d}. ", .{number});
        switch (entry.source) {
            .component => try self.component(entry, first),
            .tool => |row| try self.tool(entry, row, first),
            .recipe => |recipe| try self.out.print(self.arena, "recipe \"{s}\" ({s}): {s}\n", .{ recipe.title, entry.path, try self.short(recipe.when, 200) }),
            .game => |template| try self.out.print(self.arena, "template {s}: {s} Start one: zigame new <dir> --template {s}\n", .{ template.name, try self.short(entry.text, 240), template.name }),
            .feature => |feature| if (self.aside) {
                try about_mod.writeAside(self.arena, &self.out, feature);
            } else {
                try about_mod.writeFeature(self.arena, &self.out, feature, self.here, .agent, first);
                try self.moreOf(entry, feature.recipes);
            },
            .fact => |fact| {
                try about_mod.writeFact(self.arena, &self.out, fact);
                try self.moreOf(entry, &.{});
            },
            .none => switch (entry.kind) {
                .lua, .event, .play_test => try self.function(entry, first),
                .command => try self.out.print(self.arena, "command {s}: {s}\n", .{ entry.signature, try self.short(entry.text, 220) }),
                .doc => try self.out.print(self.arena, "{s} \"{s}\": {s}\n", .{ try self.place(entry), entry.section, try self.short(entry.text, if (first) 600 else 320) }),
                else => try self.out.print(self.arena, "{s} {s}: {s}\n", .{ entry.kind.label(), entry.name(), try self.short(entry.text, 320) }),
            },
        }
        if (self.out.items.len > self.limit and before != 0) {
            self.out.shrinkRetainingCapacity(before);
            return false;
        }
        // One hit past the limit on its own is cut there.
        if (self.out.items.len > self.limit) self.out.shrinkRetainingCapacity(answer_budget.cut(self.out.items, self.limit).len);
        return true;
    }

    /// `   more: .zigame/docs/ASSETS.md "Kits"; do it: .zigame/recipes/kits.md`,
    /// for a row that has a doc and recipes.
    fn moreOf(self: *Answer, entry: *const Entry, keys: []const []const u8) error{OutOfMemory}!void {
        if (entry.path.len == 0) return;
        try self.out.print(self.arena, "   more: {s} \"{s}\"", .{ entry.path, entry.section });
        for (keys, 0..) |key, index| for (&recipes.all, recipes.paths) |*recipe, path| {
            if (std.mem.eql(u8, recipe.key, key)) try self.out.print(self.arena, "{s}{s}", .{ if (index == 0) "; to do it: " else ", ", path });
        };
        try self.out.append(self.arena, '\n');
    }

    fn component(self: *Answer, entry: *const Entry, first: bool) error{OutOfMemory}!void {
        const meta = entry.source.component;
        try self.out.print(self.arena, "component {s}: {s}\n", .{ entry.name(), try self.short(entry.text, if (first) 320 else 200) });
        // The fields the question is about, then its first ones.
        const Scored = struct { name: []const u8, score: f32 };
        var fields: std.ArrayList(Scored) = .empty;
        for (meta.fields) |field| {
            const text = try std.fmt.allocPrint(self.arena, "{s} {s}", .{ field.name, field.tooltip });
            const named = 2 * self.question.score(field.name);
            try fields.append(self.arena, .{ .name = field.name, .score = named + self.question.score(text) });
        }
        std.mem.sort(Scored, fields.items, {}, struct {
            fn before(_: void, left: Scored, right: Scored) bool {
                return left.score > right.score;
            }
        }.before);
        const most: usize = if (self.detail) fields.items.len else if (first) 6 else 3;
        // The best hit shows a few fields whatever was asked.
        const least: usize = if (self.detail) fields.items.len else if (first) 4 else 0;
        var shown: std.ArrayList([]const u8) = .empty;
        var asked: std.ArrayList([]const u8) = .empty;
        for (fields.items[0..@min(most, fields.items.len)], 0..) |field, index| {
            if (field.score == 0 and index >= least) break;
            try shown.append(self.arena, field.name);
            if (field.score > 0) try asked.append(self.arena, field.name);
        }
        for (try self.fieldLines(entry, shown.items, if (self.detail) 400 else 90)) |line| try self.out.print(self.arena, "   {s}\n", .{line});
        if (meta.fields.len > shown.items.len) try self.out.print(self.arena, "   ({d} more field{s}: get_schema {s})\n", .{ meta.fields.len - shown.items.len, if (meta.fields.len - shown.items.len == 1) "" else "s", entry.name() });
        if (self.shows_example) try self.example(try games.component(self.arena, entry.name(), try self.properties(entry), asked.items, self.engine.blocks));
        if (self.docOf(entry)) |doc| try self.out.print(self.arena, "   more: {s} \"{s}\"\n", .{ try self.place(doc), doc.section });
    }

    /// The component's JSON Schema, read back.
    fn schemaOf(self: *Answer, entry: *const Entry) error{OutOfMemory}!std.json.Value {
        const text = try schema.componentSchema(self.arena, entry.source.component);
        return std.json.parseFromSliceLeaky(std.json.Value, self.arena, text, .{ .parse_numbers = false }) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => .null,
        };
    }

    fn properties(self: *Answer, entry: *const Entry) error{OutOfMemory}!?std.json.ObjectMap {
        const described = try self.schemaOf(entry);
        if (described != .object) return null;
        const fields = described.object.get("properties") orelse return null;
        return if (fields == .object) fields.object else null;
    }

    /// `name kind = default: what it does` for each of `names`.
    fn fieldLines(self: *Answer, entry: *const Entry, names: []const []const u8, words: usize) error{OutOfMemory}![]const []const u8 {
        return schema_summary.compactLines(self.arena, try self.schemaOf(entry), .{ .names = names }, words);
    }

    /// The doc that explains a component: a heading with its name, else the
    /// first paragraph that names it in code marks.
    fn docOf(self: *const Answer, entry: *const Entry) ?*const Entry {
        const name = entry.name();
        var mention: ?*const Entry = null;
        for (self.engine.index.entries) |*doc| {
            if (doc.kind != .doc) continue;
            if (std.mem.indexOf(u8, doc.section, name) != null) return doc;
            if (mention != null) continue;
            const at = std.mem.indexOf(u8, doc.text, name) orelse continue;
            if (at > 0 and doc.text[at - 1] == '`' and at + name.len < doc.text.len and doc.text[at + name.len] == '`') mention = doc;
        }
        return mention;
    }

    fn function(self: *Answer, entry: *const Entry, first: bool) error{OutOfMemory}!void {
        try self.out.print(self.arena, "{s} {s}: {s}\n", .{ entry.kind.label(), entry.signature, try self.short(entry.text, if (first) 500 else 260) });
        if (entry.kind != .event and self.shows_example) {
            // A row of two functions shows the one that was asked for first.
            var name = entry.name();
            var best: f32 = -1;
            for (entry.names) |candidate| {
                const score = self.question.score(candidate);
                if (score > best) {
                    best = score;
                    name = candidate;
                }
            }
            try self.example(try games.function(self.arena, name, self.engine.blocks));
        }
        try self.out.print(self.arena, "   more: {s} \"{s}\"\n", .{ try self.place(entry), entry.section });
    }

    fn tool(self: *Answer, entry: *const Entry, row: anytype, first: bool) error{OutOfMemory}!void {
        try self.out.print(self.arena, "tool {s}{s}: {s}\n", .{ entry.name(), try argumentNames(self.arena, row.input_schema), try self.short(entry.text, if (first) 420 else 220) });
        if (entry.signature.len != 0 and first) try self.out.print(self.arena, "   command: {s}\n", .{entry.signature});
        for (recipes.all) |recipe| {
            for (recipe.example) |step| {
                if (!std.mem.eql(u8, step.tool, entry.name()) or step.args.len == 0 or step.args.len > 300) continue;
                return self.out.print(self.arena, "   example, recipe {s}: {s} {s}\n", .{ recipe.key, step.tool, step.args });
            }
        }
    }

    fn example(self: *Answer, use: ?games.Use) error{OutOfMemory}!void {
        const found = use orelse return;
        try self.out.print(self.arena, "   example, {s}", .{found.owner});
        if (found.path.len != 0) try self.out.print(self.arena, " {s}", .{found.path});
        if (found.line != 0) try self.out.print(self.arena, ":{d}", .{found.line});
        if (found.in.len != 0) try self.out.print(self.arena, " in {s}", .{found.in});
        if (found.beside.len != 0) {
            try self.out.appendSlice(self.arena, " (beside");
            for (found.beside, 0..) |other, index| try self.out.print(self.arena, "{s} {s}", .{ if (index == 0) "" else ",", other });
            try self.out.appendSlice(self.arena, ")");
        }
        // A use too long to print is worth naming all the same.
        if (found.text.len > example_chars and !self.detail) return self.out.appendSlice(self.arena, "\n");
        try self.out.appendSlice(self.arena, ":\n");
        var lines = std.mem.splitScalar(u8, found.text, '\n');
        while (lines.next()) |line| try self.out.print(self.arena, "     {s}\n", .{line});
    }

    /// `.zigame/SCRIPTING.md:732-740`.
    fn place(self: *const Answer, entry: *const Entry) error{OutOfMemory}![]const u8 {
        if (entry.line == 0) return entry.path;
        if (entry.last_line <= entry.line) return std.fmt.allocPrint(self.arena, "{s}:{d}", .{ entry.path, entry.line });
        return std.fmt.allocPrint(self.arena, "{s}:{d}-{d}", .{ entry.path, entry.line, entry.last_line });
    }

    /// `text` in at most `most` characters: whole sentences, else cut at a word.
    fn short(self: *const Answer, text: []const u8, most: usize) error{OutOfMemory}![]const u8 {
        return shorten(self.arena, text, if (self.detail) @max(most, 1_500) else most);
    }
};

/// The longest example printed whole.
const example_chars = 420;

/// `text` in at most about `most` characters: as many whole sentences as fit,
/// or its first cut at a word with an ellipsis.
pub fn shorten(arena: Allocator, text: []const u8, most: usize) error{OutOfMemory}![]const u8 {
    if (text.len <= most) return text;
    var end: usize = 0;
    while (end < text.len) {
        const next = end + search.sentenceEnd(text[end..]);
        if (next > most) break;
        end = next;
        while (end < text.len and text[end] == ' ') end += 1;
    }
    if (end != 0) return std.mem.trimEnd(u8, text[0..end], " ;");
    const cut = answer_budget.cut(text, most);
    const word = std.mem.lastIndexOfScalar(u8, cut, ' ') orelse cut.len;
    return std.fmt.allocPrint(arena, "{s}…", .{std.mem.trimEnd(u8, cut[0..word], " ,;:(")});
}

/// ` {path*, onto, at}`: a tool's arguments, the required ones starred.
fn argumentNames(arena: Allocator, input_schema: []const u8) error{OutOfMemory}![]const u8 {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, input_schema, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return "",
    };
    if (parsed != .object) return "";
    const properties = parsed.object.get("properties") orelse return "";
    if (properties != .object or properties.object.count() == 0) return "";
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, " {");
    for (properties.object.keys(), 0..) |name, index| {
        const required = if (parsed.object.get("required")) |list| (list == .array and for (list.array.items) |item| {
            if (item == .string and std.mem.eql(u8, item.string, name)) break true;
        } else false) else false;
        try out.print(arena, "{s}{s}{s}", .{ if (index == 0) "" else ", ", name, if (required) "*" else "" });
    }
    try out.appendSlice(arena, "}");
    return out.items;
}
