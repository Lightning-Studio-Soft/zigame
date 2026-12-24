//! **The fields of one account** (`agent/account.zig`): a name, a program, a config folder,
//! launch arguments, variables, models. One form, under the setup card and on the Settings
//! page, and what is wrong stands under its own field.
//!
//! A secret that is kept is never read back: its field says that it is set, and takes a new
//! one. What was typed is wiped when the form goes.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const account_mod = @import("../agent/account.zig");
const accounts = @import("../agent/accounts.zig");
const agent_api = @import("../agent/api.zig");
const setup_offers = @import("../agent/setup_offers.zig");
const blocking_io = @import("../util/blocking_io.zig");
const layout = @import("layout.zig");
const theme_dvui = @import("theme_dvui.zig");

const Account = account_mod.Account;
const Allocator = std.mem.Allocator;
const Provider = agent_api.Provider;

pub const form_tag = "account-form";
pub const name_tag = "account-form-name";
pub const program_tag = "account-form-program";
pub const folder_tag = "account-form-folder";
pub const arguments_tag = "account-form-arguments";
pub const models_tag = "account-form-models";
pub const add_variable_tag = "account-form-add-variable";
pub const save_tag = "account-form-save";
pub const cancel_tag = "account-form-cancel";
pub const problem_tag = "account-form-problem";
/// The first rows' own fields, for a test.
pub const variable_name_tags = rowTags("account-form-variable-name");
pub const variable_value_tags = rowTags("account-form-variable-value");
pub const variable_secret_tags = rowTags("account-form-variable-secret");
pub const variable_remove_tags = rowTags("account-form-variable-remove");

fn rowTags(comptime prefix: []const u8) [4][]const u8 {
    var tags: [4][]const u8 = undefined;
    for (&tags, 0..) |*tag, index| tag.* = std.fmt.comptimePrint("{s}-{d}", .{ prefix, index });
    return tags;
}

/// What the words are drawn with: the card's, or the sheet's on its glass.
pub const Ink = struct {
    strong: dvui.Color,
    weak: dvui.Color,

    pub fn card() Ink {
        const theme = ds.tokens.current;
        return .{ .strong = theme.text_primary, .weak = theme.text_muted };
    }

    pub fn sheet() Ink {
        return .{ .strong = theme_dvui.onGlass(.primary), .weak = theme_dvui.onGlass(.weak) };
    }
};

pub const Outcome = enum { none, save, cancel };

const Variable = struct {
    name: [account_mod.max_variable_name + 1]u8 = @splat(0),
    value: [account_mod.max_value + 1]u8 = @splat(0),
    secret: bool = false,
    /// It is a secret whose value is on disk.
    kept: bool = false,
    /// Whether it is a secret was said, by the person or by the form's start: its name says
    /// no more about it.
    said: bool = false,
};

pub const Form = struct {
    allocator: Allocator,
    agent: Provider,
    id: [32]u8 = @splat(0),
    name: [4 * account_mod.max_name + 1]u8 = @splat(0),
    program: [account_mod.max_path + 1]u8 = @splat(0),
    folder: [account_mod.max_path + 1]u8 = @splat(0),
    arguments: [2048]u8 = @splat(0),
    models: [1024]u8 = @splat(0),
    variables: [account_mod.max_variables]Variable = @splat(.{}),
    variable_count: usize = 0,
    /// What the person does besides (`ways.How.Form.besides`); static.
    besides: []const u8 = "",
    /// The field that is wrong, and why.
    problem: ?account_mod.Field = null,
    problem_text: [account_mod.max_sentence]u8 = undefined,
    problem_len: usize = 0,
    /// It could not be kept at all: static.
    failure: []const u8 = "",
    /// The name's field wants the keyboard.
    focus_pending: bool = true,

    /// A form filled in with `base`: an account there is, or the start of a new one. The
    /// caller's to `destroy`.
    pub fn create(allocator: Allocator, base: Account, besides: []const u8) Allocator.Error!*Form {
        const self = try allocator.create(Form);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .agent = base.agent, .besides = besides };
        fill(&self.id, base.id);
        fill(&self.name, base.name);
        fill(&self.program, base.program);
        fill(&self.folder, base.folder);
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        fill(&self.arguments, try account_mod.joinArguments(arena, base.arguments));
        fill(&self.models, try std.mem.join(arena, ", ", base.models));
        for (base.variables) |variable| {
            if (self.variable_count == self.variables.len) break;
            const row = &self.variables[self.variable_count];
            self.variable_count += 1;
            fill(&row.name, variable.name);
            fill(&row.value, variable.value);
            row.secret = variable.secret;
            row.kept = variable.secret and base.id.len > 0;
            row.said = true;
        }
        return self;
    }

    pub fn destroy(self: *Form) void {
        std.crypto.secureZero(u8, std.mem.asBytes(&self.variables));
        const allocator = self.allocator;
        allocator.destroy(self);
    }

    /// Whether it changes an account there is.
    pub fn isChange(self: *const Form) bool {
        return self.id[0] != 0;
    }

    /// **Keep what is typed.** The account's id, the caller's to free; null when something is
    /// wrong, and the form says what.
    pub fn save(self: *Form, place: accounts.Place) ?[]u8 {
        self.problem = null;
        self.failure = "";
        var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena_state.deinit();
        const account = self.read(arena_state.allocator()) catch |err| switch (err) {
            error.OutOfMemory => return self.fail(accounts.sentenceOf(error.OutOfMemory, .fine)),
            error.OpenQuote => return self.wrong(.argument_open_quote),
        };
        if (account_mod.checkFilledIn(account)) |problem| return self.wrong(problem);
        const saved = accounts.save(self.allocator, blocking_io.io(), place, account) catch |err| return self.fail(accounts.sentenceOf(err, conditionOf(self.allocator, place)));
        return switch (saved) {
            .done => |id| id,
            .problem => |problem| self.wrong(problem),
        };
    }

    fn fail(self: *Form, sentence: []const u8) ?[]u8 {
        self.failure = sentence;
        return null;
    }

    fn wrong(self: *Form, problem: account_mod.Problem) ?[]u8 {
        self.problem = problem.field();
        var buffer: [account_mod.max_sentence]u8 = undefined;
        const text = problem.sentence(&buffer);
        self.problem_len = @min(text.len, self.problem_text.len);
        @memcpy(self.problem_text[0..self.problem_len], text[0..self.problem_len]);
        return null;
    }

    /// The account as it is typed. Its strings are the form's and `arena`'s; a secret's value
    /// stays in the form.
    fn read(self: *const Form, arena: Allocator) (Allocator.Error || error{OpenQuote})!Account {
        var variables: std.ArrayList(account_mod.Variable) = .empty;
        for (self.variables[0..self.variable_count]) |*row| {
            const name = typed(&row.name);
            // A row nobody filled in is no variable.
            if (name.len == 0 and typed(&row.value).len == 0) continue;
            try variables.append(arena, .{ .name = name, .value = typed(&row.value), .secret = row.secret });
        }
        var models: std.ArrayList([]const u8) = .empty;
        var words = std.mem.tokenizeAny(u8, typed(&self.models), ", \t\r\n");
        while (words.next()) |word| try models.append(arena, word);
        return .{
            .id = std.mem.sliceTo(&self.id, 0),
            .agent = self.agent,
            .name = typed(&self.name),
            .program = typed(&self.program),
            .folder = typed(&self.folder),
            .arguments = try account_mod.splitArguments(arena, typed(&self.arguments)),
            .variables = variables.items,
            .models = models.items,
        };
    }

    /// Draw it, as tall as what is in it. Answers its button.
    pub fn draw(self: *Form, ink: Ink) Outcome {
        const theme = ds.tokens.current;
        var outcome: Outcome = .none;
        var frame = dvui.box(@src(), .{ .dir = .vertical, .gap = layout.snap(theme.space_md) }, .{ .expand = .horizontal, .tag = form_tag });
        defer frame.deinit();
        if (self.besides.len > 0) say(@src(), self.besides, ink.strong);
        const usual = self.isChange() and account_mod.isUsualId(self.agent, std.mem.sliceTo(&self.id, 0));
        {
            var part = self.open(@src(), .name, "Name", if (usual) "Leave it empty to call it by the agent's own name." else "What you will know it by, like Work.", ink);
            defer part.end();
            const entry = part.field(&self.name, name_tag, if (usual) setup_offers.of(self.agent).name else "Work", false);
            if (self.focus_pending) {
                dvui.focusWidget(entry.id, null, null);
                if (entry.focused) self.focus_pending = false;
            }
        }
        if (account_mod.folderVariable(self.agent) != null) {
            var part = self.open(@src(), .folder, "Config folder", "Where the agent keeps this account's sign-in and conversations. Empty is its usual one.", ink);
            defer part.end();
            var buffer: [32]u8 = undefined;
            _ = part.field(&self.folder, folder_tag, std.fmt.bufPrint(&buffer, "~/{s}-work", .{account_mod.usualFolder(self.agent)}) catch "", false);
        }
        {
            // `launch.environ`: this computer's key never pays for an account's own way.
            const help = if (account_mod.payers(self.agent).len > 0)
                "What its program finds in its environment: a gateway's address, a key. With a key, gateway or headers here, your computer's own are left out. A secret is never shown again."
            else
                "What its program finds in its environment: a gateway's address, a key. A secret is never shown again.";
            var part = self.open(@src(), .variables, "Variables", help, ink);
            defer part.end();
            self.drawVariables();
        }
        {
            var part = self.open(@src(), .program, "Program", "The whole path of your own. Empty is the one zigame finds.", ink);
            defer part.end();
            _ = part.field(&self.program, program_tag, "", false);
        }
        {
            var part = self.open(@src(), .arguments, "Launch arguments", "Given to it when a conversation starts, as you would type them.", ink);
            defer part.end();
            _ = part.field(&self.arguments, arguments_tag, "", false);
        }
        {
            var part = self.open(@src(), .models, "More models", "Names the model picker lists besides the agent's own, with a comma between them.", ink);
            defer part.end();
            _ = part.field(&self.models, models_tag, "", false);
        }
        if (self.failure.len > 0) theme_dvui.words(@src(), self.failure, .{ .padding = dvui.Rect.all(0), .font = ds.font(theme.font_size_md), .color_text = .{ .color = theme.destructive }, .tag = problem_tag });
        var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{ .expand = .horizontal });
        defer row.deinit();
        if (layout.button(@src(), if (self.isChange()) "Save" else "Add account", .filled).tag(save_tag).draw()) outcome = .save;
        if (layout.button(@src(), "Cancel", .ghost).tag(cancel_tag).draw()) outcome = .cancel;
        return outcome;
    }

    /// One field: its name, what it is for, the control, and what is wrong with it.
    const Part = struct {
        form: *const Form,
        which: account_mod.Field,
        box: *dvui.BoxWidget,

        fn field(self: *const Part, buffer: []u8, tag: []const u8, placeholder: []const u8, hidden: bool) ds.TextInput.Result {
            var cell = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal, .tag = tag });
            defer cell.deinit();
            return ds.textInput(@src(), buffer).size(.sm).idExtra(@backingInt(self.which)).password(hidden).placeholder(placeholder).err(self.form.problem == self.which).expand(.horizontal).draw();
        }

        fn end(self: *Part) void {
            if (self.form.problem == self.which) theme_dvui.words(@src(), self.form.problem_text[0..self.form.problem_len], .{
                .id_extra = @backingInt(self.which),
                .padding = dvui.Rect.all(0),
                .font = ds.font(ds.tokens.current.font_size_md),
                .color_text = .{ .color = ds.tokens.current.destructive },
                .tag = problem_tag,
            });
            self.box.deinit();
        }
    };

    fn open(self: *const Form, src: std.builtin.SourceLocation, which: account_mod.Field, name: []const u8, help: []const u8, ink: Ink) Part {
        const theme = ds.tokens.current;
        const box = dvui.box(src, .{ .dir = .vertical, .gap = layout.snap(theme.space_2xs) }, .{ .expand = .horizontal });
        theme_dvui.words(@src(), name, .{ .id_extra = @backingInt(which), .padding = dvui.Rect.all(0), .font = ds.fontMedium(theme.font_size_md), .color_text = .{ .color = ink.strong } });
        say(@src(), help, ink.weak);
        return .{ .form = self, .which = which, .box = box };
    }

    fn drawVariables(self: *Form) void {
        const theme = ds.tokens.current;
        var gone: ?usize = null;
        for (self.variables[0..self.variable_count], 0..) |*row, index| {
            const tagged = index < variable_name_tags.len;
            var both = dvui.box(@src(), .{ .dir = .vertical, .gap = layout.snap(theme.space_2xs) }, .{ .id_extra = index, .expand = .horizontal });
            defer both.deinit();
            // Each line in a box of its own: the two need no common edge.
            {
                var group = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
                defer group.deinit();
                var line = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{ .expand = .horizontal });
                defer line.deinit();
                {
                    var cell = dvui.box(@src(), .{}, .{ .expand = .horizontal, .gravity_y = 0.5, .tag = if (tagged) variable_name_tags[index] else null });
                    defer cell.deinit();
                    _ = ds.textInput(@src(), &row.name).size(.sm).idExtra(index).placeholder("NAME").expand(.horizontal).draw();
                }
                var remove = layout.button(@src(), "Remove", .ghost).gravityY(0.5);
                if (tagged) remove = remove.tag(variable_remove_tags[index]);
                if (remove.draw()) gone = index;
            }
            var group = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
            defer group.deinit();
            var line = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{ .expand = .horizontal });
            defer line.deinit();
            {
                var cell = dvui.box(@src(), .{}, .{ .expand = .horizontal, .gravity_y = 0.5, .tag = if (tagged) variable_value_tags[index] else null });
                defer cell.deinit();
                _ = ds.textInput(@src(), &row.value).size(.sm).idExtra(index).password(row.secret).placeholder(if (row.kept) "Set. Type a new one to replace it" else "Its value").expand(.horizontal).draw();
            }
            // A key is a secret as soon as its name says so, until the person says otherwise.
            if (!row.said) row.secret = account_mod.looksSecret(typed(&row.name));
            // One that is kept stays a secret: nobody may read it back.
            var cell = dvui.box(@src(), .{}, .{ .gravity_y = 0.5, .tag = if (tagged) variable_secret_tags[index] else null });
            defer cell.deinit();
            if (ds.checkbox(@src(), &row.secret).size(.sm).label("Secret").disabled(row.kept).idExtra(index).draw()) row.said = true;
        }
        if (gone) |index| self.dropVariable(index);
        if (self.variable_count < self.variables.len and layout.button(@src(), "Add a variable", .outlined).tag(add_variable_tag).draw()) {
            self.variables[self.variable_count] = .{};
            self.variable_count += 1;
        }
    }

    fn dropVariable(self: *Form, index: usize) void {
        std.mem.copyForwards(Variable, self.variables[index .. self.variable_count - 1], self.variables[index + 1 .. self.variable_count]);
        self.variable_count -= 1;
        std.crypto.secureZero(u8, std.mem.asBytes(&self.variables[self.variable_count]));
        self.variables[self.variable_count] = .{};
    }
};

/// How the person's file stands, for the sentence of a refused change.
fn conditionOf(allocator: Allocator, place: accounts.Place) accounts.Condition {
    var book = accounts.read(allocator, blocking_io.io(), place) catch return .fine;
    defer book.deinit();
    return book.condition;
}

fn say(src: std.builtin.SourceLocation, text: []const u8, color: dvui.Color) void {
    theme_dvui.words(src, text, .{ .padding = dvui.Rect.all(0), .font = ds.font(ds.tokens.current.font_size_md), .color_text = .{ .color = color } });
}

fn typed(buffer: []const u8) []const u8 {
    return std.mem.trim(u8, std.mem.sliceTo(buffer, 0), " \t\r\n");
}

/// `text` as far as `buffer` holds it, whole letters only.
fn fill(buffer: []u8, text: []const u8) void {
    @memset(buffer, 0);
    var len = @min(text.len, buffer.len - 1);
    while (len > 0 and len < text.len and (text[len] & 0xC0) == 0x80) len -= 1;
    @memcpy(buffer[0..len], text[0..len]);
}

test {
    _ = @import("account_form_tests.zig");
}
