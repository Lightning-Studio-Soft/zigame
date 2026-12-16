//! **Project tools** — a Lua file in `tools/` gives the project's agent a door
//! of its own (docs/PROJECT_FORMAT.md → "Project tools"):
//!
//! ```lua
//! -- tools/waves.lua
//! register_tool {
//!   name = "spawn_wave",
//!   description = "Spawn a wave of enemies around the arena's centre.",
//!   schema = {
//!     properties = {
//!       count = { type = "integer", minimum = 1, maximum = 50 },
//!       kind = { type = "string", enum = { "slime", "bat" } },
//!     },
//!     required = { "count" },
//!   },
//!   handler = function(args)
//!     for index = 1, args.count do
//!       local enemy = zigame.world.spawn((args.kind or "slime") .. "_" .. index)
//!       enemy:add("Transform", { position = { x = index * 2, y = 0.5, z = 0 } })
//!     end
//!     return { spawned = args.count }
//!   end,
//! }
//! ```
//!
//! This file is the Lua half: it loads every `tools/*.lua` into the game's own
//! sandboxed state (`ScriptRuntime`), collects the registrations and calls a
//! handler. What a tool may be called and when it may run — the names a
//! project tool can never take, the approval, the checkpoint — is the ops
//! layer's (`ops/project_tool_ops.zig`) and the MCP server's.
//!
//! **A tools file's top level only registers.** It runs with the libraries
//! and `register_tool`, and WITHOUT `zigame`: listing the tools (which every
//! MCP `tools/list` does) must never touch the world. Once the file has run,
//! its environment is switched to the scripts' full one, so a handler reaches
//! `zigame.world`, `zigame.vars` and the rest exactly as a script does — with
//! no `self` (a tool is not on an entity) and no timers (a call owns none).
//! Every handler call runs under the runtime's instruction budget and memory
//! cap, and an error in it is a message with the file and the line.
const std = @import("std");
const zlua = @import("zlua");
const runtime_mod = @import("runtime.zig");
const bindings = @import("bindings.zig");
const errors_mod = @import("errors.zig");
const lua_json = @import("lua_json.zig");
const blocking_io = @import("../util/blocking_io.zig");

const ScriptRuntime = runtime_mod.ScriptRuntime;
const Lua = zlua.Lua;
const Allocator = std.mem.Allocator;
const log = @import("../util/log.zig").scoped(.script);

/// The folder, project-relative.
pub const folder = "tools";
/// Most tools files read.
pub const max_files: usize = 32;
/// Most tools one project registers.
pub const max_tools: usize = 64;
/// Largest tools file read.
pub const max_file_bytes: usize = 256 * 1024;
/// Longest registered name: `project_` plus this fits in 48 bytes.
pub const max_name_len: usize = 40;
/// Longest description.
pub const max_description_len: usize = 1024;

/// One registration, as the file made it. Strings are owned by the table.
pub const Registration = struct {
    name: []u8,
    description: []u8,
    /// The declared schema as JSON ("" when the tool declared none); the ops
    /// layer checks it (`tool_schema.check`) and renders it.
    schema_json: []u8,
    /// `tools/<file>.lua`.
    file: []u8,
    /// The file's digest: what an approval is for.
    digest: u64,
    handler_ref: i32,
};

/// A tools file that did not load, or a registration it could not make.
pub const Problem = struct {
    file: []u8,
    message: []u8,
};

const Stamp = struct {
    path: []u8,
    digest: u64,
};

/// What a handler call produced.
pub const Outcome = union(enum) {
    /// The answer as JSON text (allocated with the caller's allocator).
    ok: []u8,
    /// Why it has no answer, in words (allocated likewise): the handler's own
    /// error with its file and line, or an answer JSON cannot spell.
    failed: []u8,
};

/// The project's tools as last loaded, and the Lua refs behind them. Belongs
/// to whoever owns the runtime (the Session); `deinit` before the runtime.
pub const ProjectTools = struct {
    registrations: std.ArrayList(Registration) = .empty,
    problems: std.ArrayList(Problem) = .empty,
    stamps: std.ArrayList(Stamp) = .empty,
    /// The files have been read at least once.
    loaded: bool = false,
    /// The prelude's environment maker, built once per state.
    maker_ref: i32 = zlua.no_ref,
    /// How many times the files were (re)loaded — a test and log readout.
    loads: u32 = 0,

    /// Release every ref and string. The runtime must still be alive.
    pub fn deinit(self: *ProjectTools, runtime: *ScriptRuntime) void {
        self.clear(runtime);
        for (self.stamps.items) |stamp| runtime.allocator.free(stamp.path);
        self.stamps.deinit(runtime.allocator);
        self.registrations.deinit(runtime.allocator);
        self.problems.deinit(runtime.allocator);
        runtime.dropRef(self.maker_ref);
        self.maker_ref = zlua.no_ref;
    }

    fn clear(self: *ProjectTools, runtime: *ScriptRuntime) void {
        const allocator = runtime.allocator;
        for (self.registrations.items) |registration| {
            runtime.dropRef(registration.handler_ref);
            allocator.free(registration.name);
            allocator.free(registration.description);
            allocator.free(registration.schema_json);
            allocator.free(registration.file);
        }
        self.registrations.clearRetainingCapacity();
        for (self.problems.items) |problem| {
            allocator.free(problem.file);
            allocator.free(problem.message);
        }
        self.problems.clearRetainingCapacity();
    }

    /// The registration called `name`, or null.
    pub fn find(self: *const ProjectTools, name: []const u8) ?*const Registration {
        for (self.registrations.items) |*registration| {
            if (std.mem.eql(u8, registration.name, name)) return registration;
        }
        return null;
    }

    /// Re-read `tools/*.lua` when any file was added, removed or changed since
    /// the last load (a digest per file), and load them all again. Cheap when
    /// nothing changed: one directory listing and one hash per file.
    pub fn refresh(self: *ProjectTools, runtime: *ScriptRuntime) void {
        const allocator = runtime.allocator;
        var files = readFiles(allocator, runtime.project_dir) catch |err| {
            log.warn("tools/: not read ({s})", .{@errorName(err)});
            return;
        };
        defer files.deinit(allocator);
        if (self.loaded and self.sameAs(files.items.items)) return;
        self.reload(runtime, files.items.items);
    }

    fn sameAs(self: *const ProjectTools, files: []const File) bool {
        if (files.len != self.stamps.items.len) return false;
        for (files, self.stamps.items) |file, stamp| {
            if (file.digest != stamp.digest or !std.mem.eql(u8, file.path, stamp.path)) return false;
        }
        return true;
    }

    fn reload(self: *ProjectTools, runtime: *ScriptRuntime, files: []const File) void {
        const allocator = runtime.allocator;
        self.clear(runtime);
        for (self.stamps.items) |stamp| allocator.free(stamp.path);
        self.stamps.clearRetainingCapacity();
        self.loaded = true;
        self.loads += 1;
        for (files) |file| {
            const path = allocator.dupe(u8, file.path) catch return;
            self.stamps.append(allocator, .{ .path = path, .digest = file.digest }) catch {
                allocator.free(path);
                return;
            };
        }
        if (!self.ensureMaker(runtime)) {
            for (files) |file| self.note(allocator, file.path, "the tools loader could not start (see the log)");
            return;
        }
        for (files) |file| {
            if (file.too_many) {
                self.note(allocator, file.path, "more than 32 files in tools/; this one was not read");
                continue;
            }
            if (file.problem.len > 0) {
                self.note(allocator, file.path, file.problem);
                continue;
            }
            self.loadFile(runtime, file);
        }
    }

    fn note(self: *ProjectTools, allocator: Allocator, file: []const u8, message: []const u8) void {
        const owned_file = allocator.dupe(u8, file) catch return;
        const owned_message = allocator.dupe(u8, message) catch {
            allocator.free(owned_file);
            return;
        };
        self.problems.append(allocator, .{ .file = owned_file, .message = owned_message }) catch {
            allocator.free(owned_file);
            allocator.free(owned_message);
        };
    }

    fn noteFmt(self: *ProjectTools, allocator: Allocator, file: []const u8, comptime format: []const u8, format_args: anytype) void {
        var buffer: [512]u8 = undefined;
        const text = std.fmt.bufPrint(&buffer, format, format_args) catch buffer[0..];
        self.note(allocator, file, text);
    }

    /// Run one file in a fresh registering environment and keep what it
    /// registered.
    fn loadFile(self: *ProjectTools, runtime: *ScriptRuntime, file: File) void {
        const allocator = runtime.allocator;
        const lua = runtime.lua;
        const top = lua.getTop();
        defer lua.setTop(top);
        lua.pushFunction(zlua.wrap(bindings.messageHandler));
        const handler = top + 1;

        // env, registered, arm = maker()
        runtime.pushRef(self.maker_ref);
        runtime.instructions = 0;
        lua.protectedCall(.{ .args = 0, .results = 3, .msg_handler = handler }) catch {
            self.note(allocator, file.path, lua.toString(-1) catch "the loader failed");
            return;
        };
        const env = top + 2;
        const registered = top + 3;
        const arm = top + 4;

        var name_buffer: [300]u8 = undefined;
        const chunk_name = std.fmt.bufPrintSentinel(&name_buffer, "@{s}", .{file.path}, 0) catch "@tools";
        lua.loadBuffer(file.source, chunk_name, .text) catch {
            self.note(allocator, file.path, lua.toString(-1) catch "syntax error");
            return;
        };
        lua.pushValue(env);
        _ = lua.setUpvalue(-2, 1) catch {
            self.note(allocator, file.path, "the file has no environment to run in");
            return;
        };
        const previous_current = runtime.current;
        runtime.current = null;
        defer runtime.current = previous_current;
        runtime.instructions = 0;
        runtime.limiter.strict = true;
        lua.protectedCall(.{ .args = 0, .results = 0, .msg_handler = handler }) catch {
            runtime.limiter.strict = false;
            const combined = lua.toString(-1) catch "the file failed";
            self.note(allocator, file.path, errors_mod.splitTraceback(combined).message);
            return;
        };
        runtime.limiter.strict = false;

        // From here on the file's globals see the scripts' full API.
        lua.pushValue(arm);
        lua.protectedCall(.{ .args = 0, .results = 0, .msg_handler = handler }) catch {
            self.note(allocator, file.path, "the file's environment could not be armed");
            return;
        };

        const count = lua.lenRaw(registered);
        var position: usize = 1;
        while (position <= count) : (position += 1) {
            _ = lua.getIndexRaw(registered, @intCast(position));
            defer lua.pop(1);
            self.takeRegistration(runtime, file, lua.getTop());
        }
    }

    /// One checked spec (a plain table the prelude built) into a registration.
    fn takeRegistration(self: *ProjectTools, runtime: *ScriptRuntime, file: File, spec: i32) void {
        const allocator = runtime.allocator;
        const lua = runtime.lua;
        if (self.registrations.items.len == max_tools) {
            self.note(allocator, file.path, "more than 64 project tools; the rest were not registered");
            return;
        }
        _ = lua.getField(spec, "name");
        const name = lua.toString(-1) catch "";
        lua.pop(1);
        _ = lua.getField(spec, "description");
        const description = lua.toString(-1) catch "";
        lua.pop(1);
        if (self.find(name)) |earlier| {
            self.noteFmt(allocator, file.path, "register_tool \"{s}\": {s} already registered a tool of that name (the first one counts)", .{ name, earlier.file });
            return;
        }
        // The schema: a table converted to JSON, or JSON text as it is.
        var schema_json: []u8 = &.{};
        const schema_type = lua.getField(spec, "schema");
        switch (schema_type) {
            .nil => {},
            .string => {
                const text = lua.toString(-1) catch "";
                schema_json = allocator.dupe(u8, text) catch {
                    lua.pop(1);
                    return;
                };
            },
            else => {
                var refusal: lua_json.Refusal = .{};
                schema_json = lua_json.stringify(allocator, lua, -1, zlua.no_ref, &refusal) catch |err| {
                    lua.pop(1);
                    if (err == error.Refused) self.noteFmt(allocator, file.path, "register_tool \"{s}\": the schema {s}", .{ name, refusal.message() });
                    return;
                };
            },
        }
        lua.pop(1);
        _ = lua.getField(spec, "handler");
        const handler_ref = runtime.takeRef();

        const owned_name = allocator.dupe(u8, name) catch return self.dropPartial(runtime, handler_ref, schema_json, &.{}, &.{});
        const owned_description = allocator.dupe(u8, description) catch return self.dropPartial(runtime, handler_ref, schema_json, owned_name, &.{});
        const owned_file = allocator.dupe(u8, file.path) catch return self.dropPartial(runtime, handler_ref, schema_json, owned_name, owned_description);
        self.registrations.append(allocator, .{
            .name = owned_name,
            .description = owned_description,
            .schema_json = schema_json,
            .file = owned_file,
            .digest = file.digest,
            .handler_ref = handler_ref,
        }) catch {
            allocator.free(owned_file);
            self.dropPartial(runtime, handler_ref, schema_json, owned_name, owned_description);
        };
    }

    fn dropPartial(self: *ProjectTools, runtime: *ScriptRuntime, handler_ref: i32, schema_json: []u8, name: []u8, description: []u8) void {
        _ = self;
        runtime.dropRef(handler_ref);
        runtime.allocator.free(schema_json);
        runtime.allocator.free(name);
        runtime.allocator.free(description);
    }

    /// Call `registration`'s handler with `arguments` (a JSON object the ops
    /// layer has already checked against the schema). The answer is JSON; an
    /// error is words with the file and the line.
    pub fn call(self: *const ProjectTools, runtime: *ScriptRuntime, registration: *const Registration, arguments: *const std.json.Value, allocator: Allocator) error{OutOfMemory}!Outcome {
        _ = self;
        const lua = runtime.lua;
        const top = lua.getTop();
        defer lua.setTop(top);
        lua.pushFunction(zlua.wrap(bindings.messageHandler));
        const handler = top + 1;
        runtime.pushRef(registration.handler_ref);
        var refusal: lua_json.Refusal = .{};
        lua_json.pushProtected(lua, arguments, &refusal) catch {
            return .{ .failed = try std.fmt.allocPrint(allocator, "{s}: the arguments could not be handed to the handler: {s}", .{ registration.file, refusal.message() }) };
        };

        const previous_current = runtime.current;
        runtime.current = null;
        defer runtime.current = previous_current;
        runtime.instructions = 0;
        runtime.limiter.strict = true;
        lua.protectedCall(.{ .args = 1, .results = 1, .msg_handler = handler }) catch {
            runtime.limiter.strict = false;
            const combined = lua.toString(-1) catch "the handler failed";
            return .{ .failed = try allocator.dupe(u8, errors_mod.splitTraceback(combined).message) };
        };
        runtime.limiter.strict = false;
        const text = lua_json.stringify(allocator, lua, -1, runtime.entity_meta_ref, &refusal) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Refused => return .{ .failed = try std.fmt.allocPrint(allocator, "{s}: \"{s}\" answered with {s}", .{ registration.file, registration.name, refusal.message() }) },
        };
        return .{ .ok = text };
    }

    fn ensureMaker(self: *ProjectTools, runtime: *ScriptRuntime) bool {
        if (self.maker_ref != zlua.no_ref) return true;
        const lua = runtime.lua;
        const top = lua.getTop();
        defer lua.setTop(top);
        lua.pushFunction(zlua.wrap(bindings.messageHandler));
        const handler = top + 1;
        lua.loadBuffer(prelude, "=tools-prelude", .text) catch {
            log.err("tools prelude: {s}", .{lua.toString(-1) catch "syntax error"});
            return false;
        };
        runtime.pushRef(runtime.base_ref);
        runtime.instructions = 0;
        lua.protectedCall(.{ .args = 1, .results = 1, .msg_handler = handler }) catch {
            log.err("tools prelude: {s}", .{lua.toString(-1) catch "failed"});
            return false;
        };
        self.maker_ref = runtime.takeRef();
        return true;
    }
};

/// Built in Lua because it is Lua: an environment with `register_tool` and
/// the libraries but no `zigame` while a file loads, switched to the full one
/// afterwards, and every spec checked and copied into a plain table (the Zig
/// side then reads it with no metamethod in the way).
const prelude =
    \\local full = ...
    \\local setmetatable, error, type, tostring, pairs = full.setmetatable, full.error, full.type, full.tostring, full.pairs
    \\local string_match = full.string.match
    \\local restricted = setmetatable({}, {
    \\  __index = function(_, key)
    \\    if key == "zigame" then
    \\      error("zigame is not available while a tools file loads -- use it inside the handler, which runs when the tool is called", 2)
    \\    end
    \\    return full[key]
    \\  end,
    \\  __metatable = false,
    \\})
    \\local allowed = { name = true, description = true, schema = true, handler = true }
    \\return function()
    \\  local registered = {}
    \\  local env = {}
    \\  local meta = { __index = restricted, __metatable = false }
    \\  env.register_tool = function(spec)
    \\    if type(spec) ~= "table" then
    \\      error("register_tool takes one table: { name = ..., description = ..., schema = ..., handler = function(args) ... end }", 2)
    \\    end
    \\    for key in pairs(spec) do
    \\      if not allowed[key] then error("register_tool: unknown key " .. tostring(key) .. " (it takes name, description, schema, handler)", 2) end
    \\    end
    \\    local name, description, schema, handler = spec.name, spec.description, spec.schema, spec.handler
    \\    if type(name) ~= "string" or not string_match(name, "^[a-z][a-z0-9_]*$") or #name > 40 then
    \\      error("register_tool: name must be 1-40 lower-case letters, digits and _, starting with a letter (got " .. tostring(name) .. ")", 2)
    \\    end
    \\    if type(description) ~= "string" or #description == 0 or #description > 1024 then
    \\      error("register_tool \"" .. name .. "\": description must be a sentence (1-1024 bytes) saying what the tool does", 2)
    \\    end
    \\    if schema ~= nil and type(schema) ~= "table" and type(schema) ~= "string" then
    \\      error("register_tool \"" .. name .. "\": schema must be a table of JSON Schema keywords, or JSON text", 2)
    \\    end
    \\    if type(handler) ~= "function" then
    \\      error("register_tool \"" .. name .. "\": handler must be a function(args)", 2)
    \\    end
    \\    registered[#registered + 1] = { name = name, description = description, schema = schema, handler = handler }
    \\  end
    \\  setmetatable(env, meta)
    \\  local function arm()
    \\    env.register_tool = nil
    \\    meta.__index = full
    \\  end
    \\  return env, registered, arm
    \\end
;

/// One file of `tools/`, read.
const File = struct {
    path: []u8,
    source: []u8,
    digest: u64,
    /// Why it could not be read ("" when it was).
    problem: []const u8 = "",
    /// Past `max_files`: listed, not read.
    too_many: bool = false,
};

const Files = struct {
    items: std.ArrayList(File) = .empty,

    fn deinit(self: *Files, allocator: Allocator) void {
        for (self.items.items) |file| {
            allocator.free(file.path);
            allocator.free(file.source);
        }
        self.items.deinit(allocator);
    }
};

/// `tools/*.lua` under `project_dir`, sorted, each read and hashed.
fn readFiles(allocator: Allocator, project_dir: []const u8) error{OutOfMemory}!Files {
    const io = blocking_io.io();
    var files: Files = .{};
    errdefer files.deinit(allocator);
    const dir_path = try std.fs.path.join(allocator, &.{ project_dir, folder });
    defer allocator.free(dir_path);
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return files;
    defer dir.close(io);
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |name| allocator.free(name);
        names.deinit(allocator);
    }
    var iterator = dir.iterate();
    while (iterator.next(io) catch null) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".lua")) continue;
        try names.append(allocator, try allocator.dupe(u8, entry.name));
    }
    std.mem.sort([]u8, names.items, {}, struct {
        fn lessThan(_: void, left: []u8, right: []u8) bool {
            return std.mem.lessThan(u8, left, right);
        }
    }.lessThan);
    for (names.items, 0..) |name, index| {
        const path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ folder, name });
        errdefer allocator.free(path);
        if (index >= max_files) {
            try files.items.append(allocator, .{ .path = path, .source = try allocator.alloc(u8, 0), .digest = 0, .too_many = true });
            continue;
        }
        const source = dir.readFileAlloc(io, name, allocator, .limited(max_file_bytes)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.StreamTooLong => {
                try files.items.append(allocator, .{ .path = path, .source = try allocator.alloc(u8, 0), .digest = 1, .problem = "larger than 256 KiB; not read" });
                continue;
            },
            else => {
                try files.items.append(allocator, .{ .path = path, .source = try allocator.alloc(u8, 0), .digest = 2, .problem = "could not be read" });
                continue;
            },
        };
        errdefer allocator.free(source);
        try files.items.append(allocator, .{ .path = path, .source = source, .digest = fileDigest(source) });
    }
    return files;
}

/// **A tools file's digest**: the first 64 bits of its SHA-256. It is what a
/// person's approval of a tool is for — and since D33 an "Always allow" keeps
/// it in the per-user store across sessions (`project/permissions.zig`), so it
/// must not be a hash an agent could steer: a rewritten file that kept a
/// non-cryptographic 64-bit hash would inherit the approval. (Wyhash until
/// 2026-09-27, when approvals lasted one server's lifetime.)
pub fn fileDigest(source: []const u8) u64 {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(source, &hash, .{});
    return std.mem.readInt(u64, hash[0..8], .big);
}

test {
    _ = @import("project_tools_tests.zig");
}
