//! **Why a picture didn't come**: what a `Renderer` answers, as an op's error and in words
//! a person and an agent can do something about.
const api = @import("api.zig");

/// For whoever reads `error.CardRefused`: the CLI, a tool's result, a log line.
pub const refused = "the graphics card refused this picture twice. Most often its memory is full: close other programs that use it, or ask for a smaller picture (its own error is in the log)";

/// The op's error for a renderer's.
pub fn of(err: anyerror) api.Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NotSupported => error.NotSupported,
        error.CardRefused, error.WorkRefused => error.CardRefused,
        else => error.RenderFailed,
    };
}

/// What a log line or a sentence says of a renderer's error.
pub fn words(err: anyerror) []const u8 {
    return if (of(err) == error.CardRefused) refused else @errorName(err);
}
