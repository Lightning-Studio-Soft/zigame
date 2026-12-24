//! **`how_to`: ask the engine how to do something, get it in a few lines**.
//!
//! agents should "use less token and be faster and more
//! accurate … know better our engines available code and features". In the
//! Lamplighter run 38 % of every character the tools gave back was an agent
//! learning the engine: 206 reads and searches of the guides and 12 schema
//! calls. One question now answers with ranked hits: the component and the
//! fields that matter, the Lua function with its signature, the tool, the
//! recipe, a real use from a shipped game, and the lines of the doc that say
//! more.
//!
//! And what a person asks about zigame itself: "what can it do", "can I sell my
//! game", "photo to 3d". Its answers are rows of `project/features.zig` and
//! `project/facts.zig`, in a list of their own (`about.zig`): what it is, where to
//! click, what it needs and whether this computer has it.
//!
//! `sources.zig` reads what the engine knows from its own tables, `search.zig`
//! ranks it, `games.zig` finds the example, `answer.zig` writes the text,
//! `spelling.zig` reads a misspelt word, `slow.zig` tells a slow game from a slow
//! car, and `help.zig` answers a person who asks without an agent. Pure: no I/O, no
//! network, no model; the op (`ops/how_to_ops.zig`) brings the project's own files
//! and what this computer has.
const std = @import("std");

pub const words = @import("words.zig");
pub const entry = @import("entry.zig");
pub const sources = @import("sources.zig");
pub const search = @import("search.zig");
pub const games = @import("games.zig");
pub const about = @import("about.zig");
pub const spelling = @import("spelling.zig");
pub const slow = @import("slow.zig");
pub const help = @import("help.zig");
pub const answer = @import("answer.zig");

pub const Entry = entry.Entry;
pub const Kind = entry.Kind;
pub const Request = answer.Request;

/// Everything the engine knows, indexed. One a session: built at the first
/// question (the docs are 1.9 MB), kept until the session closes.
pub const Engine = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    index: search.Index,
    /// What zigame can do and what people ask about it, by themselves.
    about: about.List,
    blocks: []const entry.Block,

    pub fn create(gpa: std.mem.Allocator) error{OutOfMemory}!*Engine {
        const self = try gpa.create(Engine);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .arena = .init(gpa), .index = undefined, .about = undefined, .blocks = undefined };
        errdefer self.arena.deinit();
        const lists = try sources.engine(self.arena.allocator());
        self.index = try .build(self.arena.allocator(), lists.entries.items);
        self.about = try .build(self.arena.allocator());
        self.blocks = lists.blocks.items;
        return self;
    }

    /// Whether `word` stands anywhere in what the engine knows, as it is written.
    /// Reads it all: for a word that looks misspelt, not for every word.
    pub fn says(self: *const Engine, word: []const u8) bool {
        if (self.about.vocabulary.known.contains(word)) return true;
        for (self.index.entries) |*one| {
            for ([_][]const u8{ one.name(), one.signature, one.text, one.fields, one.also, one.section }) |text| {
                if (hasWord(text, word)) return true;
            }
        }
        return false;
    }

    fn hasWord(text: []const u8, word: []const u8) bool {
        var from: usize = 0;
        while (std.ascii.findIgnoreCasePos(text, from, word)) |at| {
            const end = at + word.len;
            if ((at == 0 or !std.ascii.isAlphabetic(text[at - 1])) and (end == text.len or !std.ascii.isAlphabetic(text[end]))) return true;
            from = at + 1;
        }
        return false;
    }

    pub fn destroy(self: *Engine) void {
        const gpa = self.gpa;
        self.arena.deinit();
        gpa.destroy(self);
    }
};

test {
    _ = words;
    _ = sources;
    _ = search;
    _ = games;
    _ = about;
    _ = spelling;
    _ = slow;
    _ = help;
    _ = answer;
    _ = @import("project_entries.zig");
    _ = @import("knowhow_tests.zig");
    _ = @import("asked_tests.zig");
    _ = @import("knowhow_lua_tests.zig");
}
