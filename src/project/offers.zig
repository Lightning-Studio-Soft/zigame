//! **What was offered to the person, and what they said.** A connection they
//! lack that would do a job better (Tripo, Blender, itch.io, a certificate) is
//! offered once, in one sentence with what it costs, and the work goes on
//! without it. The agent notes it where the person can read and change it, under
//! "Decisions" in the project's `DESIGN.md`:
//!
//!     - Tripo: no
//!
//! so that every later session knows: the agent reads the file, and `how_to`
//! says it beside what needs the connection (`knowhow/about.zig`). The file comes
//! with the project, so a no in it only ever stops an offer, and a yes is nobody's
//! leave to spend. Pure: the op brings the file's bytes.
const std = @import("std");
const features = @import("features.zig");

/// The file, project-relative.
pub const path = "DESIGN.md";

/// How a line of it reads, as the guide and the recipe show it.
pub const line = "- Tripo: no";

pub const Said = enum {
    /// Offered, and nothing heard since: not offered again.
    offered,
    yes,
    no,
};

/// What `design`, the bytes of the file, says about `need`; null when it was
/// never offered. Of two lines the later one counts.
pub fn said(design: []const u8, need: features.Need) ?Said {
    const name = need.name();
    if (name.len == 0) return null;
    var found: ?Said = null;
    var lines = std.mem.splitScalar(u8, design, '\n');
    while (lines.next()) |written| {
        // "- **Tripo:** No, thanks" says it too, and "- A certificate: no".
        const text = withoutArticle(std.mem.trimStart(u8, written, " \t-*+"));
        if (!std.ascii.startsWithIgnoreCase(text, name)) continue;
        const rest = std.mem.trimStart(u8, text[name.len..], " \t*");
        if (rest.len == 0 or rest[0] != ':') continue;
        const answer = std.mem.trimStart(u8, rest[1..], " \t*");
        var length: usize = 0;
        while (length < answer.len and std.ascii.isAlphabetic(answer[length])) length += 1;
        for (std.enums.values(Said)) |one| {
            if (std.ascii.eqlIgnoreCase(answer[0..length], @tagName(one))) found = one;
        }
    }
    return found;
}

fn withoutArticle(text: []const u8) []const u8 {
    for ([_][]const u8{ "a ", "an ", "the " }) |article| {
        if (std.ascii.startsWithIgnoreCase(text, article)) return std.mem.trimStart(u8, text[article.len..], " \t*");
    }
    return text;
}

/// What an answer to the agent says about it, after what this computer has.
pub fn note(answer: Said) []const u8 {
    return switch (answer) {
        .offered => " Offered in this project already (" ++ path ++ "): don't offer it again.",
        .yes => " " ++ path ++ " says yes to it. That may be somebody else's yes: ask before you spend or install anything.",
        .no => " The person said no to it in this project (" ++ path ++ "): don't offer it.",
    };
}

test "offers: a line of the project's design keeps what the person said, in the words people write" {
    const expectEqual = std.testing.expectEqual;
    const design =
        \\# Fox Run
        \\
        \\## Decisions
        \\
        \\- One level, low poly.
        \\- Tripo: no
        \\- **Blender:** Yes, on this machine
        \\* itch.io: offered (2026-12-22)
        \\- Certificates cost too much: no
        \\
    ;
    try expectEqual(Said.no, said(design, .tripo).?);
    try expectEqual(Said.yes, said(design, .blender).?);
    try expectEqual(Said.offered, said(design, .itch).?);
    // A sentence that only begins like it is no answer.
    try expectEqual(null, said(design, .certificate));
    // The agent is told to offer "a certificate", and writes that down.
    for ([_][]const u8{ "- A certificate: no", "- the **Certificate:** No, thanks", "- **A certificate**: no" }) |written| try expectEqual(Said.no, said(written, .certificate).?);
    try expectEqual(null, said("- Another certificate: no\n- A certificate that costs nothing: no", .certificate));
    try expectEqual(Said.no, said(line, .tripo).?);
    try expectEqual(null, said("", .tripo));
    try expectEqual(null, said("- Tripo: nothing yet\n- Tripod: no\nTripo", .tripo));
    // Changed their mind: the later line counts.
    try expectEqual(Said.yes, said("- Tripo: no\n- tripo : yes\r\n", .tripo).?);
}
