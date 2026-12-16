//! The assertion behind `zig build web-check`: the wasm module
//! built from `src/core_web.zig` imports **nothing**.
//!
//! A zero-import `.wasm` is the whole claim — it means the browser-clean core
//! needs no libc, no WASI shim, no Emscripten and no JS glue beyond whatever the
//! page chooses to call. The moment a module in the pure tier reaches
//! `util/blocking_io.zig`, `std.Io.Dir`, `std.Thread` or `std.process`, the
//! wasm build fails outright (freestanding has no such syscalls), so this file
//! mostly guards the subtler case: a target that *does* link and then asks the
//! host for a function at instantiation time.
//!
//! The artefact is `@embedFile`d (`build.zig` wires the anonymous import
//! `zigame_core_wasm` to the emitted binary), so the check runs on the host with
//! no Node, no browser and no second toolchain — which is what makes it CI-cheap.
//! The spike did this in Node with `WebAssembly.Module.imports()`; this is the
//! same question asked of the same bytes by a ~60-line binary reader.
const std = @import("std");

const wasm: []const u8 = @embedFile("zigame_core_wasm");

/// Section ids from the WebAssembly binary format (core spec 5.5.2).
const Section = enum(u8) {
    custom = 0,
    type = 1,
    import = 2,
    function = 3,
    table = 4,
    memory = 5,
    global = 6,
    @"export" = 7,
    _,
};

const Reader = struct {
    bytes: []const u8,
    pos: usize = 0,

    fn byte(self: *Reader) !u8 {
        if (self.pos >= self.bytes.len) return error.Truncated;
        defer self.pos += 1;
        return self.bytes[self.pos];
    }

    /// Unsigned LEB128, the only integer encoding a section header uses.
    fn leb(self: *Reader) !u32 {
        var result: u32 = 0;
        var shift: u5 = 0;
        while (true) {
            const b = try self.byte();
            result |= @as(u32, b & 0x7f) << shift;
            if (b & 0x80 == 0) return result;
            shift = std.math.add(u5, shift, 7) catch return error.Overflow;
        }
    }

    fn take(self: *Reader, n: usize) ![]const u8 {
        if (self.pos + n > self.bytes.len) return error.Truncated;
        defer self.pos += n;
        return self.bytes[self.pos..][0..n];
    }

    fn name(self: *Reader) ![]const u8 {
        return self.take(try self.leb());
    }
};

/// What one pass over the module found.
const Summary = struct {
    imports: u32 = 0,
    /// The first import, so a failure names the culprit instead of a count.
    first_import: [2][]const u8 = .{ "", "" },
    exports: u32 = 0,
    has_version_export: bool = false,
};

fn scan(bytes: []const u8) !Summary {
    var r: Reader = .{ .bytes = bytes };
    if (!std.mem.eql(u8, try r.take(4), "\x00asm")) return error.NotWasm;
    const version = std.mem.readInt(u32, (try r.take(4))[0..4], .little);
    if (version != 1) return error.UnsupportedWasmVersion;

    var summary: Summary = .{};
    while (r.pos < bytes.len) {
        const id: Section = @fromBackingInt(@intCast(try r.byte()));
        const size = try r.leb();
        const payload = try r.take(size);
        var body: Reader = .{ .bytes = payload };
        switch (id) {
            .import => {
                summary.imports = try body.leb();
                if (summary.imports > 0) summary.first_import = .{
                    try body.name(),
                    try body.name(),
                };
            },
            .@"export" => {
                summary.exports = try body.leb();
                for (0..summary.exports) |_| {
                    const export_name = try body.name();
                    _ = try body.byte(); // kind
                    _ = try body.leb(); // index
                    if (std.mem.eql(u8, export_name, "zigame_web_version"))
                        summary.has_version_export = true;
                }
            },
            else => {},
        }
    }
    return summary;
}

test "the browser core is a real wasm module" {
    const summary = try scan(wasm);
    std.debug.print(
        "\nweb-check: zig-out/web/zigame_core.wasm  {d} bytes  {d} imports  {d} exports\n",
        .{ wasm.len, summary.imports, summary.exports },
    );
    try std.testing.expect(summary.has_version_export);
}

test "the browser core imports nothing from the host" {
    const summary = try scan(wasm);
    if (summary.imports != 0) {
        std.debug.print(
            \\
            \\web-check FAILED: the browser core needs {d} host import(s); the first is "{s}"."{s}".
            \\A wasm import means something in src/core_web.zig reached the host — file IO
            \\(util/blocking_io.zig, std.Io.Dir), a thread, a process, or a C library. Keep a
            \\byte-slice API beside the path one and reference only that (DECISIONS D16,
            \\docs/WEB.md).
            \\
        , .{ summary.imports, summary.first_import[0], summary.first_import[1] });
    }
    try std.testing.expectEqual(@as(u32, 0), summary.imports);
}

test "the reader rejects bytes that are not wasm" {
    try std.testing.expectError(error.NotWasm, scan("not a wasm file"));
}
