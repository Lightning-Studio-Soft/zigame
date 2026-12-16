//! **Is somebody already listening on this port?**.
//!
//! On Windows the pinned std binds a listening socket through AFD with the
//! "reuse" share mode (`AFD.BIND_INFO.MODE.Passive` is AFD's
//! `AFD_SHARE_REUSE`), so a second process's bind of a port another one listens
//! on SUCCEEDS instead of answering `AddressInUse` — and two editors served
//! one port, the run-4 agent editing the run-3 project (docs/GAME_QUALITY.md).
//! `Server.start` asks this first and treats a taken port as busy. Elsewhere a
//! bind without `SO_REUSEADDR` already refuses, so this answers false.
const std = @import("std");
const builtin = @import("builtin");

/// Whether a TCP socket already listens on `port` at the IPv4 address
/// `address` (network order, as `IpAddress.ip4.bytes`) or on every address.
/// False when the table cannot be read: the bind's own answer then stands.
pub fn listening(address: [4]u8, port: u16) bool {
    if (comptime builtin.os.tag != .windows) return false;
    return listeningWindows(address, port);
}

/// `MIB_TCPROW`: one row of `TCP_TABLE_BASIC_LISTENER`. The port is in network
/// order in the low 16 bits; the address is network order in memory.
const Row = extern struct {
    state: u32,
    local_address: [4]u8,
    local_port: u32,
    remote_address: u32,
    remote_port: u32,
};

const table_basic_listener: u32 = 0;
const address_family_inet: u32 = 2;
const no_error: u32 = 0;

extern "iphlpapi" fn GetExtendedTcpTable(table: ?*anyopaque, size: *u32, order: i32, family: u32, class: u32, reserved: u32) callconv(.winapi) u32;

fn listeningWindows(address: [4]u8, port: u16) bool {
    // Room for ~3,000 listeners on the stack; a machine with more is read on
    // the heap.
    var stack: [64 * 1024]u8 align(@alignOf(u32)) = undefined;
    var size: u32 = stack.len;
    if (GetExtendedTcpTable(&stack, &size, 0, address_family_inet, table_basic_listener, 0) == no_error) {
        return rowsName(stack[0..size], address, port);
    }
    const heap = std.heap.page_allocator.alignedAlloc(u8, .of(u32), size) catch return false;
    defer std.heap.page_allocator.free(heap);
    var heap_size: u32 = @intCast(heap.len);
    if (GetExtendedTcpTable(heap.ptr, &heap_size, 0, address_family_inet, table_basic_listener, 0) != no_error) return false;
    return rowsName(heap[0..heap_size], address, port);
}

/// Whether the `MIB_TCPTABLE` in `table` lists a listener on `port` at
/// `address` or on 0.0.0.0. Pure, so a test can hand it a table.
pub fn rowsName(table: []const u8, address: [4]u8, port: u16) bool {
    if (table.len < @sizeOf(u32)) return false;
    const count = std.mem.readInt(u32, table[0..4], .little);
    const rows_offset = @sizeOf(u32);
    var index: usize = 0;
    while (index < count) : (index += 1) {
        const start = rows_offset + index * @sizeOf(Row);
        if (start + @sizeOf(Row) > table.len) break;
        var row: Row = undefined;
        @memcpy(std.mem.asBytes(&row), table[start..][0..@sizeOf(Row)]);
        const row_port = std.mem.bigToNative(u16, @truncate(row.local_port));
        if (row_port != port) continue;
        const any = std.mem.eql(u8, &row.local_address, &.{ 0, 0, 0, 0 });
        if (any or std.mem.eql(u8, &row.local_address, &address)) return true;
    }
    return false;
}
