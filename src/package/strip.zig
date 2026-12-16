//! A packaged game ships without the engine's debug information
//! (docs/PACKAGING.md → "Debug information").
//!
//! `zigame build` copies the running executable, and a Linux zigame carries
//! its DWARF inside: a ReleaseFast one is about 50 MB of program and 140 MB
//! of `.debug_*` sections nobody but a debugger reads. `stripFile` removes
//! those sections from the bundle's copy — the source is never touched — and
//! keeps everything a player's machine runs, byte for byte, at the same
//! addresses. The symbol table stays, so a crash still names its functions
//! (Zig's stack trace falls back to it when there is no DWARF); only the
//! files and line numbers go. `"publish": {"keep_debug_symbols": true}` in
//! `project.json` keeps everything (`bundle.zig`).
//!
//! Only ELF has anything to remove. A Windows zigame keeps its debug
//! information in `zigame.pdb` beside it, which is never copied; a macOS one
//! leaves it in the object files of the machine that built it. Both come
//! back `.none` and are not touched.
//!
//! The rewrite works in place on the copy:
//!
//!   1. every section that is not allocated and is named `.debug*` or
//!      `.zdebug*` goes, with a relocation section that applies to one;
//!   2. what stays is laid out again in file order — each loaded segment as
//!      one block that keeps its offset congruent with its address modulo its
//!      alignment (a loader maps it from there), each other section by its own
//!      alignment — and every block lands at or before where it was, so moving
//!      them front to back never overwrites a byte not yet moved;
//!   3. program headers, section offsets, `sh_link`/`sh_info` and the symbol
//!      tables' section indices follow, and the file is cut short.
//!
//! Anything this does not understand — another ELF class or byte order,
//! extended section numbering, a debug section inside a loaded segment, a
//! header pointing outside the file, overlapping blocks — is checked before a
//! byte is written and leaves the file exactly as it was (`.unchanged`, with
//! the reason): a game that ships its debug information is better than one
//! that does not start.
const std = @import("std");
const runtimes = @import("runtimes.zig");

const Allocator = std.mem.Allocator;

pub const Format = runtimes.Format;

pub const Stripped = struct {
    /// The executable's size before and after.
    before: u64,
    after: u64,
    /// How many sections went.
    sections: u32,

    pub fn removed(self: Stripped) u64 {
        return self.before - self.after;
    }
};

/// What happened to an executable's debug information.
pub const Outcome = union(enum) {
    /// Removed.
    stripped: Stripped,
    /// Kept on purpose: the project's `publish.keep_debug_symbols`.
    kept,
    /// Nothing inside to remove: an ELF without `.debug*` sections, a
    /// Windows executable (its `.pdb` is never copied), a Mach-O (its DWARF
    /// stays in the building machine's object files), or not an executable.
    none: Format,
    /// Left exactly as it was: a layout `stripFile` does not rewrite. A
    /// static sentence saying which.
    unchanged: []const u8,
};

const ehdr_size = 64;
const phdr_size = 56;
const shdr_size = 64;
const sym_size = 24;

const PT_LOAD = 1;
const SHT_SYMTAB = 2;
const SHT_RELA = 4;
const SHT_NOBITS = 8;
const SHT_REL = 9;
const SHT_DYNSYM = 11;
const SHT_SYMTAB_SHNDX = 18;
const SHF_ALLOC = 0x2;
const SHF_INFO_LINK = 0x40;
const SHN_LORESERVE = 0xff00;
const SHN_ABS = 0xfff1;

/// Most section headers rewritten (a ReleaseFast zigame has 46).
const max_sections = 4096;
/// Most program headers (it has 12).
const max_segments = 256;
/// Largest section-name table read (it has under 1 KB).
const max_names_bytes = 1 << 20;
/// Largest symbol table rewritten in memory (it has 1.7 MB).
const max_symbols_bytes = 256 << 20;
/// Bytes moved per read and write.
const chunk_bytes = 1 << 20;

/// Remove the debug sections of the executable at `path`, in place. Only an
/// ELF is ever written to; see the file comment for what stays.
pub fn stripFile(allocator: Allocator, io: std.Io, path: []const u8) !Outcome {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_write });
    defer file.close(io);
    const size = (try file.stat(io)).size;
    var head: [ehdr_size]u8 = undefined;
    const got = try file.readPositionalAll(io, &head, 0);
    const format = runtimes.formatOfBytes(head[0..got]);
    if (format != .elf) return .{ .none = format };
    if (got < ehdr_size) return unchanged("its ELF header is cut short");
    if (head[4] != 2 or head[5] != 1) return unchanged("it is not a 64-bit little-endian ELF");

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const header = Header.parse(&head);
    if (header.shnum == 0) return .{ .none = .elf };
    if (header.shentsize != shdr_size or header.shnum >= SHN_LORESERVE or header.shnum > max_sections) return unchanged("its section headers are not the usual size or count");
    if (header.phnum > 0 and header.phentsize != phdr_size) return unchanged("its program headers are not the usual size");
    if (header.phnum > max_segments) return unchanged("it has too many program headers");
    if (header.shstrndx >= header.shnum) return unchanged("its section-name table is not one of its sections");
    if (!inside(header.shoff, @as(u64, header.shnum) * shdr_size, size)) return unchanged("its section headers lie outside the file");
    if (!inside(header.phoff, @as(u64, header.phnum) * phdr_size, size)) return unchanged("its program headers lie outside the file");

    // The section headers and their names.
    const sections = try arena.alloc(Section, header.shnum);
    {
        const table = try arena.alloc(u8, @as(usize, header.shnum) * shdr_size);
        if (try file.readPositionalAll(io, table, header.shoff) != table.len) return unchanged("its section headers are cut short");
        for (sections, 0..) |*section, index| section.* = Section.parse(table[index * shdr_size ..][0..shdr_size]);
    }
    const names_section = sections[header.shstrndx];
    if (names_section.kind == SHT_NOBITS or names_section.size > max_names_bytes or !inside(names_section.offset, names_section.size, size)) return unchanged("its section-name table is not readable");
    const names = try arena.alloc(u8, @intCast(names_section.size));
    if (try file.readPositionalAll(io, names, names_section.offset) != names.len) return unchanged("its section-name table is cut short");

    // The program headers.
    const segments = try arena.alloc(Segment, header.phnum);
    if (header.phnum > 0) {
        const table = try arena.alloc(u8, @as(usize, header.phnum) * phdr_size);
        if (try file.readPositionalAll(io, table, header.phoff) != table.len) return unchanged("its program headers are cut short");
        for (segments, 0..) |*segment, index| segment.* = Segment.parse(table[index * phdr_size ..][0..phdr_size]);
    }

    // 1. What goes.
    var removed: u32 = 0;
    for (sections[1..]) |*section| {
        if (section.flags & SHF_ALLOC != 0) continue;
        if (isDebugName(nameAt(names, section.name))) {
            section.remove = true;
            removed += 1;
        }
    }
    if (removed == 0) return .{ .none = .elf };
    for (sections[1..]) |*section| {
        if (section.remove or section.flags & SHF_ALLOC != 0) continue;
        if ((section.kind == SHT_REL or section.kind == SHT_RELA) and section.info < sections.len and sections[section.info].remove) {
            section.remove = true;
            removed += 1;
        }
    }
    for (sections) |section| {
        if (section.kind == SHT_SYMTAB_SHNDX) return unchanged("it uses extended section indices");
        if (section.remove) continue;
        if ((section.kind == SHT_SYMTAB or section.kind == SHT_DYNSYM) and section.size > 0) {
            if (section.entsize != sym_size or section.size % sym_size != 0 or section.size > max_symbols_bytes) return unchanged("a symbol table is not the usual shape");
        }
    }

    // 2. The blocks that stay, in file order. The headers and every loaded
    // segment are blocks a section inside them moves with; every other kept
    // section is a block of its own.
    var blocks: std.ArrayList(Block) = .empty;
    try blocks.append(arena, .{ .start = 0, .end = ehdr_size, .alignment = 0 });
    if (header.phnum > 0) try blocks.append(arena, .{ .start = header.phoff, .end = header.phoff + @as(u64, header.phnum) * phdr_size, .alignment = 1 });
    for (segments) |segment| {
        if (segment.kind != PT_LOAD or segment.file_size == 0) continue;
        if (!inside(segment.offset, segment.file_size, size)) return unchanged("a loaded segment lies outside the file");
        try blocks.append(arena, .{ .start = segment.offset, .end = segment.offset + segment.file_size, .alignment = @max(segment.alignment, 1) });
    }
    try mergeOverlapping(arena, &blocks);
    const loaded_blocks = blocks.items.len;
    for (sections[1..]) |*section| {
        if (section.kind == SHT_NOBITS or section.size == 0) continue;
        if (!inside(section.offset, section.size, size)) return unchanged("a section lies outside the file");
        const container = blockContaining(blocks.items[0..loaded_blocks], section.offset, section.size);
        if (section.remove) {
            if (container != null or overlapsAny(blocks.items[0..loaded_blocks], section.offset, section.size)) return unchanged("a debug section sits inside a loaded segment");
            continue;
        }
        if (container == null) {
            if (section.flags & SHF_ALLOC != 0) return unchanged("an allocated section sits outside every loaded segment");
            if (overlapsAny(blocks.items[0..loaded_blocks], section.offset, section.size)) return unchanged("a section straddles a loaded segment");
            try blocks.append(arena, .{ .start = section.offset, .end = section.offset + section.size, .alignment = @max(section.addralign, 1), .single = true });
        }
    }
    // Every other non-load program header must sit inside a block too, or
    // it would point at bytes that moved away.
    for (segments) |segment| {
        if (segment.kind == PT_LOAD or segment.file_size == 0) continue;
        if (blockContaining(blocks.items[0..loaded_blocks], segment.offset, segment.file_size) == null) return unchanged("a program header points outside every loaded segment");
    }
    std.mem.sort(Block, blocks.items, {}, Block.before);
    for (blocks.items[1..], 1..) |block, index| {
        if (block.start < blocks.items[index - 1].end) return unchanged("two of its parts overlap");
    }

    // Where each block goes: as early as it can, never later than it was.
    var cursor: u64 = 0;
    for (blocks.items) |*block| {
        block.new_start = place(cursor, block.start, block.alignment, block.single);
        cursor = block.new_start + (block.end - block.start);
    }
    const new_shoff = std.mem.alignForward(u64, cursor, 8);
    var new_shnum: u16 = 0;
    for (sections) |*section| {
        if (section.remove) continue;
        section.new_index = new_shnum;
        new_shnum += 1;
    }
    for (sections) |*section| {
        if (section.remove) continue;
        if (findBlock(blocks.items, section.offset)) |block| {
            section.new_offset = section.offset - block.start + block.new_start;
        } else if (section.kind == SHT_NOBITS or section.size == 0) {
            // No bytes: where it says it is means nothing, so long as it is
            // inside the file.
            section.new_offset = @min(section.offset, new_shoff);
        } else return unchanged("a section belongs to no part of the file");
    }
    const new_size = new_shoff + @as(u64, new_shnum) * shdr_size;

    // Every check passed: from here on the file is rewritten.
    // 2b. Move the blocks down, front to back.
    const buffer = try arena.alloc(u8, chunk_bytes);
    for (blocks.items) |block| {
        if (block.new_start == block.start) continue;
        var done: u64 = 0;
        const length = block.end - block.start;
        while (done < length) {
            const step: usize = @intCast(@min(length - done, chunk_bytes));
            const read = try file.readPositionalAll(io, buffer[0..step], block.start + done);
            if (read != step) return error.UnexpectedEndOfFile;
            try file.writePositionalAll(io, buffer[0..step], block.new_start + done);
            done += step;
        }
    }

    // 3. The headers follow. Program headers first, at their new place.
    if (header.phnum > 0) {
        const table = try arena.alloc(u8, @as(usize, header.phnum) * phdr_size);
        for (segments, 0..) |segment, index| {
            const raw = table[index * phdr_size ..][0..phdr_size];
            raw.* = segment.raw;
            // A segment with no file bytes keeps its offset (a loader maps
            // nothing from it, and its congruence stays as it was).
            if (segment.file_size == 0) continue;
            if (findBlock(blocks.items, segment.offset)) |block| {
                put(u64, raw, 8, segment.offset - block.start + block.new_start);
            }
        }
        const phoff_block = findBlock(blocks.items, header.phoff).?;
        try file.writePositionalAll(io, table, header.phoff - phoff_block.start + phoff_block.new_start);
    }
    // The symbol tables' section indices, where any moved.
    for (sections) |section| {
        if (section.remove or (section.kind != SHT_SYMTAB and section.kind != SHT_DYNSYM) or section.size == 0) continue;
        const symbols = try arena.alloc(u8, @intCast(section.size));
        if (try file.readPositionalAll(io, symbols, section.new_offset) != symbols.len) return error.UnexpectedEndOfFile;
        var changed = false;
        var at: usize = 0;
        while (at < symbols.len) : (at += sym_size) {
            const index = get(u16, symbols, at + 6);
            if (index == 0 or index >= SHN_LORESERVE or index >= sections.len) continue;
            const target = sections[index];
            const moved: u16 = if (target.remove) SHN_ABS else target.new_index;
            if (moved != index) {
                put(u16, symbols, at + 6, moved);
                changed = true;
            }
        }
        if (changed) try file.writePositionalAll(io, symbols, section.new_offset);
    }
    // The section headers, at the end.
    {
        const table = try arena.alloc(u8, @as(usize, new_shnum) * shdr_size);
        var slot: usize = 0;
        for (sections) |section| {
            if (section.remove) continue;
            const raw = table[slot * shdr_size ..][0..shdr_size];
            raw.* = section.raw;
            put(u64, raw, 24, section.new_offset);
            put(u32, raw, 40, remap(sections, section.link));
            if (section.flags & SHF_INFO_LINK != 0 or section.kind == SHT_REL or section.kind == SHT_RELA) {
                put(u32, raw, 44, remap(sections, section.info));
            }
            slot += 1;
        }
        try file.writePositionalAll(io, table, new_shoff);
    }
    // And the ELF header that points at them.
    put(u64, &head, 0x20, if (header.phnum > 0) blk: {
        const block = findBlock(blocks.items, header.phoff).?;
        break :blk header.phoff - block.start + block.new_start;
    } else header.phoff);
    put(u64, &head, 0x28, new_shoff);
    put(u16, &head, 0x3C, new_shnum);
    put(u16, &head, 0x3E, sections[header.shstrndx].new_index);
    try file.writePositionalAll(io, &head, 0);
    try file.setLength(io, new_size);
    return .{ .stripped = .{ .before = size, .after = new_size, .sections = removed } };
}

/// Whether `name` is debug information: `.debug_info`, `.debug_line`, …, and
/// their compressed `.zdebug_*` spellings.
pub fn isDebugName(name: []const u8) bool {
    return std.mem.startsWith(u8, name, ".debug") or std.mem.startsWith(u8, name, ".zdebug");
}

fn unchanged(comptime reason: []const u8) Outcome {
    return .{ .unchanged = reason };
}

const Header = struct {
    phoff: u64,
    shoff: u64,
    phentsize: u16,
    phnum: u16,
    shentsize: u16,
    shnum: u16,
    shstrndx: u16,

    fn parse(bytes: *const [ehdr_size]u8) Header {
        return .{
            .phoff = get(u64, bytes, 0x20),
            .shoff = get(u64, bytes, 0x28),
            .phentsize = get(u16, bytes, 0x36),
            .phnum = get(u16, bytes, 0x38),
            .shentsize = get(u16, bytes, 0x3A),
            .shnum = get(u16, bytes, 0x3C),
            .shstrndx = get(u16, bytes, 0x3E),
        };
    }
};

const Section = struct {
    raw: [shdr_size]u8,
    name: u32,
    kind: u32,
    flags: u64,
    offset: u64,
    size: u64,
    link: u32,
    info: u32,
    addralign: u64,
    entsize: u64,
    remove: bool = false,
    new_index: u16 = 0,
    new_offset: u64 = 0,

    fn parse(raw: *const [shdr_size]u8) Section {
        return .{
            .raw = raw.*,
            .name = get(u32, raw, 0),
            .kind = get(u32, raw, 4),
            .flags = get(u64, raw, 8),
            .offset = get(u64, raw, 24),
            .size = get(u64, raw, 32),
            .link = get(u32, raw, 40),
            .info = get(u32, raw, 44),
            .addralign = get(u64, raw, 48),
            .entsize = get(u64, raw, 56),
        };
    }
};

const Segment = struct {
    raw: [phdr_size]u8,
    kind: u32,
    offset: u64,
    file_size: u64,
    alignment: u64,

    fn parse(raw: *const [phdr_size]u8) Segment {
        return .{
            .raw = raw.*,
            .kind = get(u32, raw, 0),
            .offset = get(u64, raw, 8),
            .file_size = get(u64, raw, 32),
            .alignment = get(u64, raw, 48),
        };
    }
};

/// A run of bytes that moves as one. `alignment` 0 pins it where it is (the
/// ELF header).
const Block = struct {
    start: u64,
    end: u64,
    alignment: u64,
    /// A section of its own, not a segment: placed by plain alignment rather
    /// than by congruence.
    single: bool = false,
    new_start: u64 = 0,

    fn before(_: void, a: Block, b: Block) bool {
        return a.start < b.start;
    }
};

/// Segments whose bytes overlap (a loader allows it) move as one block, by a
/// step every one of their alignments divides.
fn mergeOverlapping(arena: Allocator, blocks: *std.ArrayList(Block)) !void {
    std.mem.sort(Block, blocks.items, {}, Block.before);
    var merged: std.ArrayList(Block) = .empty;
    for (blocks.items) |block| {
        if (merged.items.len > 0) {
            const last = &merged.items[merged.items.len - 1];
            if (block.start < last.end) {
                last.end = @max(last.end, block.end);
                last.alignment = if (last.alignment == 0 or block.alignment == 0) 0 else @max(last.alignment, block.alignment);
                continue;
            }
        }
        try merged.append(arena, block);
    }
    blocks.* = merged;
}

/// The earliest offset at or after `cursor` a block that was at `old` may
/// move to: congruent with `old` modulo a segment's alignment (a step that
/// is not a power of two keeps it where it was), aligned for a lone section,
/// and never past `old` — so a move only ever goes towards the front.
fn place(cursor: u64, old: u64, alignment: u64, single: bool) u64 {
    if (alignment == 0 or cursor >= old) return old;
    if (single) {
        if (!std.math.isPowerOfTwo(alignment)) return old;
        return @min(std.mem.alignForward(u64, cursor, alignment), old);
    }
    if (!std.math.isPowerOfTwo(alignment)) return old;
    return old - ((old - cursor) / alignment) * alignment;
}

fn blockContaining(blocks: []const Block, offset: u64, length: u64) ?usize {
    for (blocks, 0..) |block, index| {
        if (offset >= block.start and offset + length <= block.end) return index;
    }
    return null;
}

fn overlapsAny(blocks: []const Block, offset: u64, length: u64) bool {
    for (blocks) |block| {
        if (offset < block.end and offset + length > block.start) return true;
    }
    return false;
}

/// The block holding `offset` (its end counts, for an empty part at it).
fn findBlock(blocks: []const Block, offset: u64) ?Block {
    for (blocks) |block| {
        if (offset >= block.start and offset < block.end) return block;
    }
    for (blocks) |block| {
        if (offset == block.end and block.end > block.start) return block;
    }
    return null;
}

fn remap(sections: []const Section, index: u32) u32 {
    if (index == 0 or index >= sections.len) return index;
    const target = sections[index];
    return if (target.remove) 0 else target.new_index;
}

fn nameAt(names: []const u8, offset: u32) []const u8 {
    if (offset >= names.len) return "";
    const end = std.mem.indexOfScalarPos(u8, names, offset, 0) orelse names.len;
    return names[offset..end];
}

fn inside(offset: u64, length: u64, size: u64) bool {
    return offset <= size and length <= size - offset;
}

fn get(comptime T: type, bytes: []const u8, at: usize) T {
    return std.mem.readInt(T, bytes[at..][0..@sizeOf(T)], .little);
}

fn put(comptime T: type, bytes: []u8, at: usize, value: T) void {
    std.mem.writeInt(T, bytes[at..][0..@sizeOf(T)], value, .little);
}
