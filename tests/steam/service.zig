//! A test double with counters. No client, account or network.
var result: c_int = 0;
var starts: u32 = 0;
var frames: u32 = 0;
var stops: u32 = 0;
var token: u8 = 0;
var name: [*:0]const u8 = "Player One";

export fn testName(value: [*:0]const u8) void {
    name = value;
}

export fn testResult(value: c_int) void {
    result = value;
}

export fn testCounts() u32 {
    return starts * 10000 + frames * 100 + stops;
}

export fn SteamAPI_InitFlat(message: *[1024]u8) c_int {
    if (result == 1) {
        const detail = "No\r\nlic\xffence\x00ignored";
        @memcpy(message[0..detail.len], detail);
    }
    starts += 1;
    return result;
}

export fn SteamAPI_RunCallbacks() void {
    frames += 1;
}

export fn SteamAPI_Shutdown() void {
    stops += 1;
}

fn utils() callconv(.c) *anyopaque {
    return &token;
}

export fn SteamAPI_SteamUser_v023() *anyopaque {
    return &token;
}

comptime {
    if (!@import("fixture").no_utils) {
        @export(&utils, .{ .name = if (@import("fixture").next) "SteamAPI_SteamUtils_v011" else "SteamAPI_SteamUtils_v010" });
    }
    @export(&friends, .{ .name = if (@import("fixture").old) "SteamAPI_SteamFriends_v017" else "SteamAPI_SteamFriends_v018" });
}

fn friends() callconv(.c) *anyopaque {
    return &token;
}

export fn SteamAPI_ISteamUtils_GetAppID(_: *anyopaque) u32 {
    return 12345;
}

export fn SteamAPI_ISteamUser_GetSteamID(_: *anyopaque) u64 {
    return 9007199254740993;
}

export fn SteamAPI_ISteamFriends_GetPersonaName(_: *anyopaque) [*:0]const u8 {
    return name;
}
