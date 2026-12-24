//! **Whether what a feature needs is there**, on this computer: "Blender: found",
//! "Tripo: not connected yet". For the sheet "What zigame can do" and for the
//! offers, which speak of Tripo only to somebody who has not connected it.
//!
//! **It only looks**, at files (`ops/this_computer.zig`): no program is started
//! and nothing is asked of the network, so it can be read whenever the sheet
//! opens. Of a key or a certificate it says that one is set, never which.
const std = @import("std");
const features = @import("../project/features.zig");
const offers = @import("../project/offers.zig");
const ThisComputer = @import("../ops/this_computer.zig");
const Session = @import("../ops/ops.zig").Session;

const Need = features.Need;

/// What is known of one need.
pub const State = enum {
    /// Not looked at, or not ours to look at.
    unknown,
    there,
    missing,
};

/// A design longer than this is not read for the offers.
const max_design_bytes = 1 << 20;

/// Every need's state, as of the last `look`.
pub const Known = struct {
    states: std.EnumArray(Need, State) = .initFill(.unknown),
    /// What the agent offered in this project already, whatever the person said
    /// (`project/offers.zig`).
    offered: std.EnumSet(Need) = .empty,

    pub fn of(self: *const Known, need: Need) State {
        return self.states.get(need);
    }

    /// Whether everything `feature` cannot do without is there, or may be.
    pub fn enough(self: *const Known, feature: *const features.Feature) bool {
        for (feature.needs) |need| {
            if (!need.isOptional() and self.of(need) == .missing) return false;
        }
        return true;
    }

    /// Look at what this computer has. The agent's two are the chat's to say
    /// (`setAgent`): it looked for the CLIs when it opened.
    pub fn look(self: *Known, session: *const Session) void {
        const computer: ThisComputer = .of(session);
        for (std.enums.values(Need)) |need| {
            if (need == .agent or need == .claude_code) continue;
            const has = computer.has(need) orelse {
                self.states.set(need, .unknown);
                continue;
            };
            self.states.set(need, if (has) .there else .missing);
        }
        self.offered = .empty;
        const design = session.project.readFile(session.allocator, offers.path, max_design_bytes) catch return;
        defer session.allocator.free(design);
        for (std.enums.values(Need)) |need| {
            if (offers.said(design, need) != null) self.offered.insert(need);
        }
    }

    /// Whether the person was asked about one of `feature`'s needs already.
    pub fn askedAbout(self: *const Known, feature: *const features.Feature) bool {
        for (feature.needs) |need| {
            if (self.offered.contains(need)) return true;
        }
        return false;
    }

    /// Whether the chat has an agent to talk to, and whether Claude Code is one
    /// it could use.
    pub fn setAgent(self: *Known, any: bool, claude_code: bool) void {
        self.states.set(.agent, if (any) .there else .missing);
        self.states.set(.claude_code, if (claude_code) .there else .missing);
    }
};

/// One need as a line of a feature's row.
pub fn says(need: Need, state: State) []const u8 {
    return switch (need) {
        .agent => switch (state) {
            .there => "Your agent: ready",
            .missing => "Your agent: none found yet. The chat shows how to get one",
            .unknown => "Claude Code, Codex or Antigravity CLI, on your own account",
        },
        .claude_code => switch (state) {
            .there => "Claude Code: found",
            .missing => "Claude Code: not found. It works with that agent only",
            .unknown => "Claude Code as the agent",
        },
        .git => switch (state) {
            .there => "Git: found",
            .missing => "Git: not found. It is free, from git-scm.com",
            .unknown => "Git, a free program",
        },
        .blender => switch (state) {
            .there => "Blender: found on this computer",
            .missing => "Blender: not found. It is free",
            .unknown => "Blender, a free program",
        },
        .tripo => switch (state) {
            .there => "Tripo: connected",
            .missing => "Tripo: not connected. It runs on your own account, which costs credits",
            .unknown => "A Tripo account of your own, which costs credits",
        },
        .ffmpeg => switch (state) {
            .there => "ffmpeg: found, so a video is an MP4",
            .missing => "ffmpeg: not found, so a video is an AVI. With it (free) it is an MP4",
            .unknown => "With ffmpeg (free) a video is an MP4, without it an AVI",
        },
        .certificate => switch (state) {
            .there => "Your certificate: set up",
            .missing => "Your certificate: not set up. It is paid by the year",
            .unknown => "A certificate of your own, paid by the year",
        },
        .itch => switch (state) {
            .there => "itch.io: connected",
            .missing => "itch.io: not connected. An account is free",
            .unknown => "An itch.io account (free)",
        },
        .web_space => "A place on the web that can hold two files",
    };
}

test {
    _ = @import("feature_needs_tests.zig");
}
