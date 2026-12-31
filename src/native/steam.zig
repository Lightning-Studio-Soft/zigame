//! The standalone player's optional desktop service. Only the game maker
//! supplies the runtime. No SDK, import library or generated bindings.
const std = @import("std");
const builtin = @import("builtin");
const config = @import("../project/steam_settings.zig");
const Library = @import("library.zig").Library;
const Session = @import("../ops/ops.zig").Session;
const log = @import("../util/log.zig").scoped(.net);

/// Desktop builds include the loader unless built with -Dsteam=false.
pub const enabled = config.enabled;

/// A test can detect an attempted start even if a guard would refuse it.
pub const Probe = if (builtin.is_test) struct {
    pub threadlocal var attempts: usize = 0;
} else void;

/// A script gets a copy of these values, never a library pointer.
pub const Info = struct {
    reason: ?[]const u8 = "Steam is not configured for this game",
    id: [20]u8 = undefined,
    id_len: usize = 0,
    name: [128]u8 = undefined,
    name_len: usize = 0,
};

// Flat C exports. Requiring the versioned accessors before init checks
// the ABI we actually call, rather than guessing from a filename.
const Interface = *anyopaque;
const Access = *const fn () callconv(.c) ?Interface;
const Action = *const fn () callconv(.c) void;
const Api = struct {
    SteamAPI_InitFlat: *const fn (*[1024]u8) callconv(.c) c_int,
    SteamAPI_Shutdown: Action,
    SteamAPI_RunCallbacks: Action,
    SteamAPI_SteamUser: Access,
    SteamAPI_SteamFriends: Access,
    SteamAPI_SteamUtils: Access,
    SteamAPI_ISteamUtils_GetAppID: *const fn (Interface) callconv(.c) u32,
    SteamAPI_ISteamUser_GetSteamID: *const fn (Interface) callconv(.c) u64,
    SteamAPI_ISteamFriends_GetPersonaName: *const fn (Interface) callconv(.c) ?[*:0]const u8,

    // Newest compatible accessor first. Only GetAppID is used on Utils.
    const Versions = struct {
        const SteamAPI_SteamUser = .{"023"};
        const SteamAPI_SteamFriends = .{"018"};
        const SteamAPI_SteamUtils = .{ "011", "010" };
    };

    fn load(lib: *Library) !Api {
        var api: Api = undefined;
        inline for (@typeInfo(Api).@"struct".field_names) |name| {
            @field(api, name) = if (@FieldType(Api, name) == Access) access: {
                inline for (@field(Versions, name)) |version| {
                    if (lib.lookup(Access, name ++ "_v" ++ version)) |found| break :access found;
                }
                return error.Incompatible;
            } else lib.lookup(@FieldType(Api, name), name) orelse return error.Incompatible;
        }
        return api;
    }
};

/// The game window owns a single client. Start before on_start and stop
/// before leaving the window, including when starting the game fails.
pub const Client = struct {
    info: Info = .{},
    lib: ?Library = null,
    api: Api = undefined,

    /// One attempt on entering play. No retries or repeated warnings per frame.
    pub fn start(self: *Client, session: *Session) void {
        if (comptime builtin.is_test) {
            Probe.attempts += 1;
            return;
        }
        self.startImpl(session);
    }

    /// Only the loader tests opt in, with a library inside a temporary project.
    pub fn startFixture(self: *Client, session: *Session) void {
        if (!builtin.is_test) @compileError("Only tests can start a Steam fixture");
        self.startImpl(session);
    }

    fn startImpl(self: *Client, session: *Session) void {
        if (!session.interactive_play or session.agent_run or self.lib != null) return;
        if (session.scripts) |scripts| scripts.steam_info = &self.info;
        var message: [1024]u8 = @splat(0);
        self.open(session, &message) catch |err| {
            const reason: []const u8 = switch (err) {
                error.InvalidSettings => "Check the Steam App ID in project.json",
                error.InvalidDirectory, error.PathEscapesProject => "The Steam directory must be inside the project",
                error.NotTrusted => "The project is not trusted to load Steam",
                error.Incompatible => "This Steam runtime version is incompatible",
                error.WrongApp => "Steam started a different App ID",
                error.NoClient => "The Steam client is not running",
                error.NoUser => "Steam has no current player",
                error.LoadFailed, error.FileNotFound, error.NotDir => "The Steam runtime is missing or cannot be loaded",
                else => "Steam could not start",
            };
            self.info = .{ .reason = reason };
            var clean: [1024]u8 = undefined;
            const detail = std.mem.trim(u8, clean[0..copyText(&clean, &message)], " .");
            if (detail.len == 0) {
                log.warn("{s}. Continuing offline.", .{reason});
            } else {
                log.warn("{s}. {s}. Continuing offline.", .{ reason, detail });
            }
        };
    }

    fn open(self: *Client, session: *Session, message: *[1024]u8) !void {
        var arena = std.heap.ArenaAllocator.init(session.host_allocator);
        defer arena.deinit();
        const scratch = arena.allocator();
        const settings = try config.read(scratch, session.project.manifest_text) orelse return;
        if (!session.trusted) return error.NotTrusted;
        var exe_dir: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = if (settings.path) |rel| path: {
            const file = try session.project.resolve(scratch, rel);
            // A link must stay under the project too. Load the resolved file.
            const canonical = try std.Io.Dir.cwd().realPathFileAlloc(session.io, file, scratch);
            break :path try session.project.resolve(scratch, canonical);
        } else path: {
            // Even a misconfigured fixture must never probe beside the test runner.
            if (comptime builtin.is_test) return error.InvalidDirectory;
            const len = try std.process.executableDirPath(session.io, &exe_dir);
            break :path try std.fs.path.join(scratch, &.{ exe_dir[0..len], config.file_name });
        };
        try self.connect(path, settings.app_id, message);
    }

    fn connect(self: *Client, path: []const u8, app_id: u32, message: *[1024]u8) !void {
        var lib = try Library.open(path);
        errdefer if (self.lib == null) lib.close();
        const api = try Api.load(&lib);
        const result = try initForApp(api, app_id, message);
        // Once initialization has run, even a failed attempt may leave
        // client threads or handlers pointing into the library. Let the
        // operating system unmap it at process exit.
        self.lib = lib;
        switch (result) {
            0 => message[0] = 0,
            2 => return error.NoClient,
            3 => return error.Incompatible,
            else => return error.InitFailed,
        }
        errdefer api.SteamAPI_Shutdown();
        const utils = api.SteamAPI_SteamUtils() orelse return error.Incompatible;
        if (api.SteamAPI_ISteamUtils_GetAppID(utils) != app_id) return error.WrongApp;
        const user = api.SteamAPI_SteamUser() orelse return error.Incompatible;
        const friends = api.SteamAPI_SteamFriends() orelse return error.Incompatible;
        const id = api.SteamAPI_ISteamUser_GetSteamID(user);
        if (id == 0) return error.NoUser;
        const name = api.SteamAPI_ISteamFriends_GetPersonaName(friends) orelse return error.NoUser;
        self.info.name_len = copyText(&self.info.name, name);
        self.info.id_len = (try std.fmt.bufPrint(&self.info.id, "{d}", .{id})).len;
        self.api = api;
        self.info.reason = null;
    }

    /// Once per display frame, even when paused or catching up on ticks.
    pub fn pump(self: *Client) void {
        if (self.info.reason == null) self.api.SteamAPI_RunCallbacks();
    }

    /// Detach scripts and shut down an initialized client exactly once.
    /// A provider using Steam must leave its match and close its connections
    /// before calling this, while the service can still send the goodbye.
    pub fn stop(self: *Client, session: *Session) void {
        if (session.scripts) |scripts| scripts.steam_info = null;
        if (self.info.reason == null) self.api.SteamAPI_Shutdown();
        self.* = .{ .lib = self.lib };
    }
};

// Read at most one buffer, stopping at the first NUL. Skip broken letters
// and any partial last letter without losing the player's identity.
fn copyText(buffer: []u8, source: [*]const u8) usize {
    var end: usize = 0;
    while (end < buffer.len and source[end] != 0) : (end += 1) {}
    var pos: usize = 0;
    var written: usize = 0;
    while (pos < end) {
        const len = std.unicode.utf8ByteSequenceLength(source[pos]) catch 0;
        if (len == 0 or pos + len > end) {
            pos += 1;
            continue;
        }
        const code = std.unicode.utf8Decode(source[pos..][0..len]) catch {
            pos += 1;
            continue;
        };
        if (code < 32 or (code >= 127 and code <= 159) or code == 0x2028 or code == 0x2029) {
            if (written != 0 and buffer[written - 1] != ' ') {
                buffer[written] = ' ';
                written += 1;
            }
            pos += len;
            continue;
        }
        @memcpy(buffer[written..][0..len], source[pos..][0..len]);
        pos += len;
        written += len;
    }
    return written;
}

// InitFlat has no App ID argument. Keep Steam's launch context when present.
// For a direct launch supply the project's ID only during initialization,
// then verify the actual app through ISteamUtils before exposing any identity.
fn initForApp(api: Api, app_id: u32, message: *[1024]u8) !c_int {
    var buffer: [11]u8 = undefined;
    const number = try std.fmt.bufPrintSentinel(&buffer, "{d}", .{app_id}, 0);
    const added = try hint("SteamAppId", number);
    defer if (added) clear("SteamAppId");
    const game = try hint("SteamGameId", number);
    defer if (game) clear("SteamGameId");
    return api.SteamAPI_InitFlat(message);
}

extern "c" fn setenv([*:0]const u8, [*:0]const u8, c_int) c_int;
extern "c" fn unsetenv([*:0]const u8) c_int;
extern "kernel32" fn GetEnvironmentVariableA([*:0]const u8, ?[*]u8, u32) callconv(.winapi) u32;
extern "kernel32" fn SetEnvironmentVariableA([*:0]const u8, ?[*:0]const u8) callconv(.winapi) i32;

fn hint(key: [:0]const u8, value: [:0]const u8) !bool {
    if (comptime builtin.os.tag == .windows) {
        if (GetEnvironmentVariableA(key, null, 0) != 0) return false;
        if (SetEnvironmentVariableA(key, value) == 0) return error.Environment;
    } else {
        if (std.c.getenv(key) != null) return false;
        @import("../util/libc_environ.zig").detach();
        if (setenv(key, value, 0) != 0) return error.Environment;
    }
    return true;
}

fn clear(key: [:0]const u8) void {
    if (comptime builtin.os.tag == .windows) {
        _ = SetEnvironmentVariableA(key, null);
    } else {
        _ = unsetenv(key);
    }
}
