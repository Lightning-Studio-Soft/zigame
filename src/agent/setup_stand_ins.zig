//! **A computer made of stand-ins**, for the tests of the agent setup: a scratch home
//! with whatever agents a state needs, each a small script, and nothing of the machine
//! the test runs on. No network, no account, no real program.
const std = @import("std");
const builtin = @import("builtin");
const api = @import("api.zig");
const maker_install = @import("maker_install.zig");
const program_path = @import("../util/program_path.zig");
const setup = @import("setup.zig");

const testing = std.testing;
const io = testing.io;
const is_windows = builtin.os.tag == .windows;

/// A scratch computer. `path` is its home; programs go to `bin`, which is its `PATH`.
pub const StandIn = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    path: []const u8 = "",
    bin: []const u8 = "",
    git: setup.Git = .here,
    /// The proxy its settings name.
    proxy: ?program_path.Proxy = null,
    /// How long a look waits for a program to say its version.
    answer_limit_ms: i64 = 20_000,

    pub fn init() !StandIn {
        var self: StandIn = .{ .tmp = testing.tmpDir(.{ .iterate = true }), .arena = .init(testing.allocator) };
        errdefer self.deinit();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try self.tmp.dir.realPath(io, &buffer);
        self.path = try self.arena.allocator().dupe(u8, buffer[0..len]);
        self.bin = try self.join("bin");
        try self.tmp.dir.createDirPath(io, "bin");
        return self;
    }

    pub fn deinit(self: *StandIn) void {
        self.arena.deinit();
        self.tmp.cleanup();
    }

    pub fn join(self: *StandIn, below: []const u8) ![]const u8 {
        return std.fs.path.join(self.arena.allocator(), &.{ self.path, below });
    }

    /// How a stand-in's own sign-in ends.
    pub const Login = enum {
        /// As the browser's answer comes in: once `browserAnswers` was called.
        browser,
        /// With `code` on its input, as where no browser opens. Another one is refused.
        code,
        /// The page was closed: it ends without an account.
        refused,
    };

    /// The code a stand-in's sign-in takes.
    pub const code = "CODE-1234";

    /// The link a stand-in's sign-in prints: longer than a card is wide, and on the maker's
    /// own host, or the card shows none. No test opens it.
    pub fn linkOf(provider: api.Provider) []const u8 {
        return switch (provider) {
            .claude => "https://claude.com" ++ link_rest,
            .codex => "https://auth.openai.com" ++ link_rest,
            .gemini, .antigravity => "https://accounts.google.com" ++ link_rest,
        };
    }

    const link_rest = "/oauth/authorize?code=true&client_id=zigame-stand-in&response_type=code" ++
        "&redirect_uri=https%3A%2F%2Fexample.com%2Foauth%2Fcode%2Fcallback&scope=org%3Acreate_api_key+user%3Aprofile+user%3Ainference" ++
        "&code_challenge=0123456789abcdef0123456789abcdef&state=fedcba9876543210fedcba9876543210";

    /// What one stand-in agent answers.
    pub const Behaviour = struct {
        version: []const u8,
        /// Its answer to its own sign-in question.
        signed_in: bool = true,
        /// Ends with 1 and says nothing, as a program without its libraries does.
        broken: bool = false,
        login: Login = .browser,
        /// Off, it ends at once with a word about an option the editor gave it, as a CLI
        /// does that is older than its version says.
        knows_editor: bool = true,
        folder: []const u8 = "bin",
    };

    /// Put `provider`'s CLI on this computer. It answers `--version`, its sign-in
    /// question, its sign-in, its sign-out and its key; started for anything else it waits
    /// on its input. In a folder of its own (`account.folder`) it knows that one's account.
    pub fn put(self: *StandIn, provider: api.Provider, how: Behaviour) !void {
        const arena = self.arena.allocator();
        const below = try std.fs.path.join(arena, &.{ how.folder, nameOf(provider) });
        if (how.broken) return self.write(below, if (is_windows) "@echo off\r\nexit /b 1\r\n" else "#!/bin/sh\nexit 1\n");
        if (how.signed_in) try self.signIn(provider) else self.signOut(provider);
        const yes: []const u8 = switch (provider) {
            .claude => "{\"loggedIn\": true}",
            .codex => "Logged in using ChatGPT",
            .antigravity => "Signed in",
            .gemini => "",
        };
        const no: []const u8 = switch (provider) {
            .claude => "{\"loggedIn\": false}",
            .codex => "Not logged in",
            .antigravity => "error: not signed in",
            .gemini => "",
        };
        const marker = try self.join(try accountOf(arena, provider));
        const key = try self.join(try std.fmt.allocPrint(arena, "key-{s}", .{@tagName(provider)}));
        const browser = try self.join("browser");
        const sign_ins = try self.join("sign-ins");
        try self.write(below, if (is_windows) try std.fmt.allocPrint(arena, windows_agent, .{
            marker,
            how.version,
            no,
            yes,
            key,
            sign_ins,
            sign_ins,
            try inBatch(arena, linkOf(provider)),
            @tagName(how.login),
            browser,
            code,
            if (how.knows_editor) "findstr \"^\" >nul" else "echo error: unknown option --a-new-one>&2",
        }) else try std.fmt.allocPrint(arena, posix_agent, .{ marker, key, browser, sign_ins, how.version, yes, no, linkOf(provider), @tagName(how.login), code, if (how.knows_editor) "while read line; do :; done" else "echo 'error: unknown option --a-new-one' >&2; exit 1" }));
    }

    /// `provider` knows an account from now on, or none.
    pub fn signIn(self: *StandIn, provider: api.Provider) !void {
        try self.tmp.dir.writeFile(io, .{ .sub_path = try accountOf(self.arena.allocator(), provider), .data = "ok" });
    }

    pub fn signOut(self: *StandIn, provider: api.Provider) void {
        const account = accountOf(self.arena.allocator(), provider) catch return;
        self.tmp.dir.deleteFile(io, account) catch {}; // there was none
    }

    /// The person said yes on the page: a sign-in that waits for its browser goes on.
    pub fn browserAnswers(self: *StandIn) !void {
        try self.tmp.dir.writeFile(io, .{ .sub_path = "browser", .data = "ok" });
    }

    /// How many sign-ins were started. The folder of the last one stands in `sign-ins-at`.
    pub fn signIns(self: *StandIn) !usize {
        var buffer: [512]u8 = undefined;
        const text = self.tmp.dir.readFile(io, "sign-ins", &buffer) catch |err| switch (err) {
            error.FileNotFound => return 0,
            else => return err,
        };
        return std.mem.countScalar(u8, text, 'x');
    }

    fn accountOf(arena: std.mem.Allocator, provider: api.Provider) ![]const u8 {
        return std.fmt.allocPrint(arena, "account-{s}", .{@tagName(provider)});
    }

    /// `text` as a line of a batch file keeps it.
    fn inBatch(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
        const percent = try std.mem.replaceOwned(u8, arena, text, "%", "%%");
        return std.mem.replaceOwned(u8, arena, percent, "&", "^&");
    }

    const posix_agent =
        \\#!/bin/sh
        \\account='{s}'
        \\folder="$CLAUDE_CONFIG_DIR$CODEX_HOME"
        \\if [ -n "$folder" ]; then account="$folder/signed-in"; fi
        \\key_file='{s}'
        \\browser='{s}'
        \\sign_ins='{s}'
        \\case "$*" in
        \\  --version) echo '{s}'; exit 0 ;;
        \\  'auth status'*|'login status'*|'login --status'*)
        \\    if [ -f "$account" ]; then echo '{s}'; exit 0; fi
        \\    echo '{s}'; exit 1 ;;
        \\  *--help) echo '--claudeai --console --sso --device-auth --with-api-key --no-browser'; exit 0 ;;
        \\  'auth logout'|logout) rm -f "$account"; echo 'Signed out.'; exit 0 ;;
        \\  'login --with-api-key'*)
        \\    read key; printf '%s' "$key" > "$key_file"; echo ok > "$account"; exit 0 ;;
        \\  'auth login'*|login*)
        \\    echo x >> "$sign_ins"; pwd > "$sign_ins-at"
        \\    case "$*" in *--device-auth*) echo 'Enter this one-time code:'; echo '   ABCD-12345' ;; esac
        \\    echo 'Opening browser to sign in...'
        \\    echo "If the browser didn't open, visit: {s}"
        \\    case {s} in
        \\      refused) echo 'The page was closed.'; exit 1 ;;
        \\      browser) while [ ! -f "$browser" ]; do sleep 0.05; done ;;
        \\      code)
        \\        printf 'Paste code here if prompted > '
        \\        read code
        \\        if [ "$code" != '{s}' ]; then echo 'That code was not accepted.'; exit 1; fi ;;
        \\    esac
        \\    echo ok > "$account"; echo 'Login successful.'; exit 0 ;;
        \\esac
        \\{s}
        \\
    ;

    // `ping` waits a second: `timeout` wants a keyboard.
    const windows_agent = "@echo off\r\n" ++
        "set \"account={s}\"\r\nset \"folder=%CLAUDE_CONFIG_DIR%%CODEX_HOME%\"\r\n" ++
        "if not \"%folder%\"==\"\" set \"account=%folder%\\signed-in\"\r\n" ++
        "if \"%~1\"==\"--version\" goto version\r\n" ++
        "if \"%~2\"==\"--help\" goto help\r\n" ++
        "if \"%~3\"==\"--help\" goto help\r\n" ++
        "if \"%~1 %~2\"==\"auth logout\" goto logout\r\n" ++
        "if \"%~1\"==\"logout\" goto logout\r\n" ++
        "if \"%~1 %~2\"==\"auth status\" goto status\r\n" ++
        "if \"%~1 %~2\"==\"login status\" goto status\r\n" ++
        "if \"%~1 %~2\"==\"login --status\" goto status\r\n" ++
        "if \"%~1 %~2\"==\"login --with-api-key\" goto key\r\n" ++
        "if \"%~1 %~2\"==\"auth login\" goto login\r\n" ++
        "if \"%~1\"==\"login\" goto login\r\n" ++
        "goto other\r\n" ++
        ":version\r\necho {s}\r\nexit /b 0\r\n" ++
        ":help\r\necho --claudeai --console --sso --device-auth --with-api-key --no-browser\r\nexit /b 0\r\n" ++
        ":logout\r\ndel /q \"%account%\" 2>nul\r\necho Signed out.\r\nexit /b 0\r\n" ++
        ":status\r\nif exist \"%account%\" goto yes\r\necho {s}\r\nexit /b 1\r\n" ++
        ":yes\r\necho {s}\r\nexit /b 0\r\n" ++
        ":key\r\nset /p key=\r\n>\"{s}\" <nul set /p=%key%\r\n>\"%account%\" echo ok\r\nexit /b 0\r\n" ++
        ":login\r\n>>\"{s}\" echo x\r\n>\"{s}-at\" cd\r\nif \"%~2\"==\"--device-auth\" echo    ABCD-12345\r\necho Opening browser to sign in...\r\necho If the browser didn't open, visit: {s}\r\ngoto {s}\r\n" ++
        ":refused\r\necho The page was closed.\r\nexit /b 1\r\n" ++
        ":browser\r\nif exist \"{s}\" goto done\r\nping -n 2 127.0.0.1 >nul\r\ngoto browser\r\n" ++
        ":code\r\n<nul set /p=Paste code here if prompted ^> \r\nset /p code=\r\nif \"%code%\"==\"{s}\" goto done\r\necho That code was not accepted.\r\nexit /b 1\r\n" ++
        ":done\r\n>\"%account%\" echo ok\r\necho Login successful.\r\nexit /b 0\r\n" ++
        ":other\r\n{s}\r\n";

    /// Write an executable file below the home.
    pub fn write(self: *StandIn, below: []const u8, text: []const u8) !void {
        if (std.fs.path.dirname(below)) |folder| try self.tmp.dir.createDirPath(io, folder);
        try self.tmp.dir.writeFile(io, .{ .sub_path = below, .data = text });
        if (!is_windows) try self.tmp.dir.setFilePermissions(io, below, @fromBackingInt(@intCast(0o755)), .{});
    }

    pub fn exists(self: *StandIn, below: []const u8) bool {
        _ = self.tmp.dir.statFile(io, below, .{ .follow_symlinks = false }) catch return false;
        return true;
    }

    pub fn homes(self: *StandIn) maker_install.Homes {
        return .{ .home = self.path, .local_app_data = self.join("AppData/Local") catch null };
    }

    /// Where a look at this computer looks.
    pub fn options(self: *StandIn) !setup.Options {
        return .{
            .env = .{ .path = self.bin, .home = self.path, .local_app_data = try self.join("AppData/Local"), .app_data = try self.join("AppData/Roaming") },
            .homes = self.homes(),
            .git = self.git,
            .proxy = self.proxy,
            .answer_limit_ms = self.answer_limit_ms,
        };
    }

    pub fn look(self: *StandIn) !setup.Computer {
        return setup.look(testing.allocator, io, try self.options());
    }

    /// An installer of this computer's: `posix` for sh, `windows` for PowerShell. `$HOME`
    /// is the scratch home in both. `hold <path> <bytes>` writes a file and keeps it open
    /// for a minute, as a download under way does; on Windows as long as its answer is kept.
    pub fn installer(self: *StandIn, posix: []const u8, windows: []const u8) ![]const []const u8 {
        const arena = self.arena.allocator();
        const argv = try arena.alloc([]const u8, if (is_windows) 5 else 3);
        if (is_windows) {
            const text = try std.fmt.allocPrint(arena, "$ErrorActionPreference = 'Stop'; $home_folder = '{s}'; " ++
                "function hold($path, $bytes) {{ $file = [IO.File]::Open($path, 'Create', 'Write', 'Read'); $file.Write((New-Object byte[] $bytes), 0, $bytes); $file.Flush(); $file }}\n{s}", .{ self.path, windows });
            argv[0..5].* = .{ "powershell.exe", "-NoProfile", "-NonInteractive", "-Command", text };
        } else {
            const text = try std.fmt.allocPrint(arena,
                \\home_folder='{s}'
                \\hold() {{
                \\  : > "$1"
                \\  {{ head -c "$2" /dev/zero; sleep 60; }} >> "$1" &
                \\  while [ "$(wc -c < "$1")" -lt "$2" ]; do sleep 0.01; done
                \\}}
                \\{s}
            , .{ self.path, posix });
            argv[0..3].* = .{ "sh", "-c", text };
        }
        return argv;
    }
};

/// What a stand-in for Git is called, and one that answers as a whole one does.
pub const git_name = if (is_windows) "git.cmd" else "git";
pub const git_text = gitOf("2.50.1");

/// One of another version.
pub fn gitOf(comptime version: []const u8) []const u8 {
    return if (is_windows) "@echo git version " ++ version ++ "\r\n" else "#!/bin/sh\necho git version " ++ version ++ "\n";
}

/// One that ends without a word.
pub const git_broken = if (is_windows) "@exit /b 1\r\n" else "#!/bin/sh\nexit 1\n";

/// What `provider`'s program is called where a stand-in goes.
pub fn nameOf(provider: api.Provider) []const u8 {
    return switch (provider) {
        .claude => if (is_windows) "claude.cmd" else "claude",
        .codex => if (is_windows) "codex.cmd" else "codex",
        .gemini => if (is_windows) "gemini.cmd" else "gemini",
        .antigravity => if (is_windows) "agy.cmd" else "agy",
    };
}
