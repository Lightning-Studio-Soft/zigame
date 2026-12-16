//! Small ELF executables for `strip_tests.zig`, laid out the two ways real
//! linkers lay one out, and a reader that takes one apart again. The bytes
//! are written field by field from the ELF specification (little-endian,
//! 64-bit), never through `strip.zig`, so a test reads the result with
//! different code than the code that wrote it.
const std = @import("std");

const Allocator = std.mem.Allocator;

pub const ehdr_size = 64;
pub const phdr_size = 56;
pub const shdr_size = 64;
pub const sym_size = 24;

pub const PT_LOAD = 1;
pub const PT_GNU_STACK = 0x6474e551;
pub const SHT_PROGBITS = 1;
pub const SHT_SYMTAB = 2;
pub const SHT_STRTAB = 3;
pub const SHT_RELA = 4;
pub const SHF_ALLOC = 0x2;
pub const SHF_EXECINSTR = 0x4;
pub const SHF_INFO_LINK = 0x40;
pub const SHN_ABS = 0xfff1;

/// Where the loaded bytes and the debug bytes sit relative to each other.
pub const Layout = enum {
    /// LLD's (a ReleaseFast zigame): every loaded byte first, then every
    /// section the program never maps, then the section headers.
    tail,
    /// Zig's own linker (a Debug build): debug sections in the gaps between
    /// page-aligned loaded segments, so a segment must move to close a gap.
    interleaved,
};

/// The address `.text` is loaded at: congruent with its file offset modulo
/// the page, as a loader requires.
pub fn textAddress(layout: Layout) u64 {
    return switch (layout) {
        .tail => 0x400100,
        .interleaved => 0x402000,
    };
}
/// `.text`'s bytes: what a test checks survived the move unchanged.
pub const text_fill: u8 = 0xC3;
pub const text_size: usize = 0x100;
pub const comment = "zigame strip fixture\x00";

/// The section names, index order (index 0 is the null section).
pub const names = [_][]const u8{ "", ".text", ".debug_info", ".comment", ".debug_line", ".rela.debug_line", ".symtab", ".strtab", ".shstrtab" };
pub const index_text = 1;
pub const index_debug_info = 2;
pub const index_comment = 3;
pub const index_debug_line = 4;
pub const index_rela = 5;
pub const index_symtab = 6;
pub const index_strtab = 7;
pub const index_shstrtab = 8;

const strtab = "\x00main\x00note\x00";
const name_main = 1;
const name_note = 6;

/// An x86-64 executable with `.debug_info` (0x1800 bytes in the interleaved
/// layout, 0x300 in the tail one), `.debug_line` and a relocation section for
/// it, and a symbol table whose symbols point at `.text`, at `.debug_info` (a
/// section symbol) and at `.comment` — so removing the debug sections moves
/// `.comment`'s index and a symbol has to follow it. Caller frees.
pub fn executable(allocator: Allocator, layout: Layout) ![]u8 {
    var shstrtab: std.ArrayList(u8) = .empty;
    defer shstrtab.deinit(allocator);
    var name_offsets: [names.len]u32 = undefined;
    for (names, 0..) |name, index| {
        name_offsets[index] = @intCast(shstrtab.items.len);
        try shstrtab.appendSlice(allocator, name);
        try shstrtab.append(allocator, 0);
    }

    // File offsets, chosen per layout.
    const phnum: u16 = if (layout == .tail) 2 else 3;
    const text_offset: u64 = if (layout == .tail) 0x100 else 0x2000;
    const debug_info_offset: u64 = if (layout == .tail) 0x200 else 0x100;
    const debug_info_size: u64 = if (layout == .tail) 0x300 else 0x1800;
    const after_text: u64 = text_offset + text_size;
    const after_info: u64 = debug_info_offset + debug_info_size;
    const comment_offset: u64 = @max(after_text, after_info) + 0x10;
    const debug_line_offset: u64 = comment_offset + comment.len;
    const debug_line_size: u64 = 0x200;
    const rela_offset = std.mem.alignForward(u64, debug_line_offset + debug_line_size, 8);
    const symtab_offset = rela_offset + 24;
    const symtab_size: u64 = 4 * sym_size;
    const strtab_offset = symtab_offset + symtab_size;
    const shstrtab_offset = strtab_offset + strtab.len;
    const shoff = std.mem.alignForward(u64, shstrtab_offset + shstrtab.items.len, 8);
    const total = shoff + names.len * shdr_size;

    const text_address = textAddress(layout);
    const bytes = try allocator.alloc(u8, @intCast(total));
    @memset(bytes, 0);

    // The ELF header.
    @memcpy(bytes[0..4], "\x7fELF");
    bytes[4] = 2; // 64-bit
    bytes[5] = 1; // little-endian
    bytes[6] = 1; // version
    put(u16, bytes, 0x10, 2); // ET_EXEC
    put(u16, bytes, 0x12, 62); // EM_X86_64
    put(u32, bytes, 0x14, 1);
    put(u64, bytes, 0x18, text_address);
    put(u64, bytes, 0x20, ehdr_size); // e_phoff
    put(u64, bytes, 0x28, shoff);
    put(u16, bytes, 0x34, ehdr_size);
    put(u16, bytes, 0x36, phdr_size);
    put(u16, bytes, 0x38, phnum);
    put(u16, bytes, 0x3A, shdr_size);
    put(u16, bytes, 0x3C, names.len);
    put(u16, bytes, 0x3E, index_shstrtab);

    // Program headers.
    var at: usize = ehdr_size;
    switch (layout) {
        .tail => {
            // One segment maps the headers and .text together.
            phdr(bytes, at, PT_LOAD, 5, 0, text_address - text_offset, text_offset + text_size, 0x1000);
            at += phdr_size;
        },
        .interleaved => {
            phdr(bytes, at, PT_LOAD, 4, 0, 0x400000, 0x100, 0x1000);
            at += phdr_size;
            phdr(bytes, at, PT_LOAD, 5, text_offset, text_address, text_size, 0x1000);
            at += phdr_size;
        },
    }
    phdr(bytes, at, PT_GNU_STACK, 6, 0, 0, 0, 16);

    // Section contents.
    @memset(bytes[@intCast(text_offset)..][0..text_size], text_fill);
    @memset(bytes[@intCast(debug_info_offset)..][0..@intCast(debug_info_size)], 0xD1);
    @memcpy(bytes[@intCast(comment_offset)..][0..comment.len], comment);
    @memset(bytes[@intCast(debug_line_offset)..][0..@intCast(debug_line_size)], 0xD2);
    // One relocation against .debug_line (r_offset, r_info, r_addend).
    put(u64, bytes, @intCast(rela_offset), 0x10);
    put(u64, bytes, @intCast(rela_offset + 8), (@as(u64, 1) << 32) | 10);
    // Symbols: null, a section symbol for .debug_info, `note` in .comment
    // (both local), then `main` in .text (global).
    const symbols = bytes[@intCast(symtab_offset)..];
    symbol(symbols, 1, 0, 0x03, index_debug_info, 0); // STB_LOCAL, STT_SECTION
    symbol(symbols, 2, name_note, 0x01, index_comment, 0); // STB_LOCAL, STT_OBJECT
    symbol(symbols, 3, name_main, 0x12, index_text, text_address); // STB_GLOBAL, STT_FUNC
    @memcpy(bytes[@intCast(strtab_offset)..][0..strtab.len], strtab);
    @memcpy(bytes[@intCast(shstrtab_offset)..][0..shstrtab.items.len], shstrtab.items);

    // Section headers.
    const Header = struct { kind: u32, flags: u64, address: u64 = 0, offset: u64, size: u64, link: u32 = 0, info: u32 = 0, alignment: u64 = 1, entsize: u64 = 0 };
    const headers = [names.len]Header{
        .{ .kind = 0, .flags = 0, .offset = 0, .size = 0, .alignment = 0 },
        .{ .kind = SHT_PROGBITS, .flags = SHF_ALLOC | SHF_EXECINSTR, .address = text_address, .offset = text_offset, .size = text_size, .alignment = 16 },
        .{ .kind = SHT_PROGBITS, .flags = 0, .offset = debug_info_offset, .size = debug_info_size },
        .{ .kind = SHT_PROGBITS, .flags = 0x30, .offset = comment_offset, .size = comment.len, .entsize = 1 },
        .{ .kind = SHT_PROGBITS, .flags = 0, .offset = debug_line_offset, .size = debug_line_size },
        .{ .kind = SHT_RELA, .flags = SHF_INFO_LINK, .offset = rela_offset, .size = 24, .link = index_symtab, .info = index_debug_line, .alignment = 8, .entsize = 24 },
        .{ .kind = SHT_SYMTAB, .flags = 0, .offset = symtab_offset, .size = symtab_size, .link = index_strtab, .info = 3, .alignment = 8, .entsize = sym_size },
        .{ .kind = SHT_STRTAB, .flags = 0, .offset = strtab_offset, .size = strtab.len },
        .{ .kind = SHT_STRTAB, .flags = 0, .offset = shstrtab_offset, .size = shstrtab.items.len },
    };
    for (headers, 0..) |header, index| {
        const base: usize = @intCast(shoff + index * shdr_size);
        put(u32, bytes, base, name_offsets[index]);
        put(u32, bytes, base + 4, header.kind);
        put(u64, bytes, base + 8, header.flags);
        put(u64, bytes, base + 16, header.address);
        put(u64, bytes, base + 24, header.offset);
        put(u64, bytes, base + 32, header.size);
        put(u32, bytes, base + 40, header.link);
        put(u32, bytes, base + 44, header.info);
        put(u64, bytes, base + 48, header.alignment);
        put(u64, bytes, base + 56, header.entsize);
    }
    return bytes;
}

fn phdr(bytes: []u8, at: usize, kind: u32, flags: u32, offset: u64, address: u64, size: u64, alignment: u64) void {
    put(u32, bytes, at, kind);
    put(u32, bytes, at + 4, flags);
    put(u64, bytes, at + 8, offset);
    put(u64, bytes, at + 16, address);
    put(u64, bytes, at + 24, address);
    put(u64, bytes, at + 32, size);
    put(u64, bytes, at + 40, size);
    put(u64, bytes, at + 48, alignment);
}

fn symbol(table: []u8, index: usize, name: u32, info: u8, section: u16, value: u64) void {
    const base = index * sym_size;
    put(u32, table, base, name);
    table[base + 4] = info;
    put(u16, table, base + 6, section);
    put(u64, table, base + 8, value);
}

pub fn put(comptime T: type, bytes: []u8, at: usize, value: T) void {
    std.mem.writeInt(T, bytes[at..][0..@sizeOf(T)], value, .little);
}

pub fn get(comptime T: type, bytes: []const u8, at: usize) T {
    return std.mem.readInt(T, bytes[at..][0..@sizeOf(T)], .little);
}

// ─── Reading one back ──────────────────────────────────────────────────────

pub const Section = struct {
    name: []const u8,
    kind: u32,
    flags: u64,
    offset: u64,
    size: u64,
    link: u32,
    info: u32,

    pub fn bytes(self: Section, file: []const u8) []const u8 {
        return file[@intCast(self.offset)..][0..@intCast(self.size)];
    }
};

pub const Segment = struct {
    kind: u32,
    offset: u64,
    address: u64,
    file_size: u64,
    alignment: u64,
};

/// An ELF file's sections and segments, read with no help from `strip.zig`.
/// Names borrow `file`.
pub const Parsed = struct {
    sections: []Section,
    segments: []Segment,
    shstrndx: u16,

    pub fn init(allocator: Allocator, file: []const u8) !Parsed {
        if (file.len < ehdr_size or !std.mem.eql(u8, file[0..4], "\x7fELF")) return error.NotElf;
        const phoff = get(u64, file, 0x20);
        const shoff = get(u64, file, 0x28);
        const phnum = get(u16, file, 0x38);
        const shnum = get(u16, file, 0x3C);
        const shstrndx = get(u16, file, 0x3E);
        if (shoff + @as(u64, shnum) * shdr_size > file.len) return error.SectionHeadersOutside;
        if (phoff + @as(u64, phnum) * phdr_size > file.len) return error.ProgramHeadersOutside;
        const segments = try allocator.alloc(Segment, phnum);
        errdefer allocator.free(segments);
        for (segments, 0..) |*segment, index| {
            const base: usize = @intCast(phoff + index * phdr_size);
            segment.* = .{
                .kind = get(u32, file, base),
                .offset = get(u64, file, base + 8),
                .address = get(u64, file, base + 16),
                .file_size = get(u64, file, base + 32),
                .alignment = get(u64, file, base + 48),
            };
        }
        const sections = try allocator.alloc(Section, shnum);
        errdefer allocator.free(sections);
        const names_base: usize = @intCast(get(u64, file, @intCast(shoff + @as(u64, shstrndx) * shdr_size + 24)));
        for (sections, 0..) |*section, index| {
            const base: usize = @intCast(shoff + index * shdr_size);
            const name_at = names_base + get(u32, file, base);
            const name_end = std.mem.indexOfScalarPos(u8, file, name_at, 0) orelse return error.NameUnterminated;
            section.* = .{
                .name = file[name_at..name_end],
                .kind = get(u32, file, base + 4),
                .flags = get(u64, file, base + 8),
                .offset = get(u64, file, base + 24),
                .size = get(u64, file, base + 32),
                .link = get(u32, file, base + 40),
                .info = get(u32, file, base + 44),
            };
            if (section.kind != 8 and section.offset + section.size > file.len) return error.SectionOutside;
        }
        return .{ .sections = sections, .segments = segments, .shstrndx = shstrndx };
    }

    pub fn deinit(self: *Parsed, allocator: Allocator) void {
        allocator.free(self.sections);
        allocator.free(self.segments);
    }

    pub fn find(self: *const Parsed, name: []const u8) ?usize {
        for (self.sections, 0..) |section, index| {
            if (std.mem.eql(u8, section.name, name)) return index;
        }
        return null;
    }

    /// Whether any section is debug information (`.debug*`, `.zdebug*`) or
    /// relocates some.
    pub fn hasDebug(self: *const Parsed) bool {
        for (self.sections) |section| {
            if (std.mem.startsWith(u8, section.name, ".debug") or std.mem.startsWith(u8, section.name, ".zdebug") or
                std.mem.startsWith(u8, section.name, ".rela.debug")) return true;
        }
        return false;
    }
};
