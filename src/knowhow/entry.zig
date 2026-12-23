//! **An entry**: one thing the engine, or this project, knows how to do, as
//! `how_to` finds and prints it. Every entry is read from the thing itself —
//! a component's metadata, a tool's row, a line of the Lua reference — by
//! `sources.zig` (the engine's) and `project_entries.zig` (the project's).
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const api = @import("../ops/api.zig");
const recipes = @import("../project/agent_recipes.zig");
const templates = @import("../project/templates.zig");
const features = @import("../project/features.zig");
const facts = @import("../project/facts.zig");

pub const Kind = enum {
    /// A component, built in or the project's native one.
    component,
    /// A function of the scripts' API: `zigame.physics.raycast`, `self:get`.
    lua,
    /// An event a script can listen for and a reaction row can answer.
    event,
    /// A function of a play test: `t.press`.
    play_test,
    /// An MCP tool.
    tool,
    /// A `zigame` command with no tool of its own.
    command,
    recipe,
    /// A paragraph, list item or table row of a doc.
    doc,
    /// A template or example game.
    game,
    /// One of the project's own files: a script, a prefab, a screen.
    project_file,
    /// What zigame can do for a person (`project/features.zig`).
    feature,
    /// What a person asks about zigame that is no feature (`project/facts.zig`).
    fact,

    /// The word an answer puts before a hit's name.
    pub fn label(self: Kind) []const u8 {
        return switch (self) {
            .component => "component",
            .lua => "Lua",
            .event => "event",
            .play_test => "play test",
            .tool => "tool",
            .command => "command",
            .recipe => "recipe",
            .doc => "doc",
            .game => "template",
            .project_file => "this project",
            .feature => "zigame can",
            .fact => "about zigame",
        };
    }
};

/// What an entry was read from, for what an answer shows beyond its text.
pub const Source = union(enum) {
    none,
    component: *const component_meta.ComponentMeta,
    tool: *const api.Tool,
    recipe: *const recipes.Recipe,
    game: *const templates.Template,
    feature: *const features.Feature,
    fact: *const facts.Fact,
};

/// A fenced code block of a doc (`sources.zig`).
pub const Block = struct {
    /// `lua`, `json`, `bash`.
    language: []const u8,
    text: []const u8,
    path: []const u8,
    /// Its first line inside the fence, from 1.
    line: u32,
};

pub const Entry = struct {
    kind: Kind,
    /// Every name it answers to; the first is its own.
    names: []const []const u8 = &.{},
    /// How it is written: `zigame.physics.raycast(origin, direction, …)`, a
    /// command's line. Empty when the name says it.
    signature: []const u8 = "",
    /// What it does, whole; an answer cuts it.
    text: []const u8 = "",
    /// The names of its fields, for a component.
    fields: []const u8 = "",
    /// Words it is also found by and an answer does not print.
    also: []const u8 = "",
    /// The project's file that says more, and the lines there (from 1; 0 for
    /// the whole file).
    path: []const u8 = "",
    line: u32 = 0,
    last_line: u32 = 0,
    /// The doc's heading above it.
    section: []const u8 = "",
    source: Source = .none,

    pub fn name(self: *const Entry) []const u8 {
        return if (self.names.len == 0) self.section else self.names[0];
    }
};
