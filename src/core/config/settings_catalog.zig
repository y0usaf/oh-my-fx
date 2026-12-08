const std = @import("std");
const fuzzy_match = @import("../shared/fuzzy_match.zig");
const list_window = @import("../shared/list_window.zig");
const model_capabilities = @import("model_capabilities.zig");
const packed_words = @import("../shared/packed_words.zig");

pub const Category = enum {
    all,
    interface,
    agent,
    notifications,
    advanced,

    pub fn label(self: Category) []const u8 {
        return switch (self) {
            .all => "All",
            .interface => "Interface",
            .agent => "Agent",
            .notifications => "Notifications",
            .advanced => "Advanced",
        };
    }
};

pub const category_count = @typeInfo(Category).@"enum".field_names.len;

pub const SettingId = enum {
    statusline_context,
    statusline_session,
    statusline_workspace,
    slash_menu_categories,
    collapse_tool_calls,
    message_background,
    session_titles,
    model,
    effort,
    fast_mode,
    ultrafast_mode,
    permission_mode,
    sound_level,
    prompt_history,
    rex_session_rename,
};

pub const effort_change_source = "effort";

pub const Spec = struct {
    id: SettingId,
    category: Category,
    label: []const u8,
    description: []const u8,
};

pub const Snapshot = struct {
    model: []const u8 = "",
    effort: []const u8 = "default",
    reasoning_efforts: model_capabilities.ReasoningEffortOptions = .{},
    fast_mode: bool = false,
    supports_fast_mode: bool = false,
    ultrafast_mode: bool = false,
    supports_ultrafast_mode: bool = false,
    permission_mode: []const u8 = "ask",
    statusline_context: bool = false,
    statusline_session: bool = false,
    statusline_workspace: bool = false,
    slash_menu_categories: bool = true,
    collapse_tool_calls: bool = false,
    message_background: bool = false,
    session_titles: bool = true,
    prompt_history: bool = true,
    rex_session_rename: bool = true,
    sound_level: []const u8 = "on",

    pub fn value(self: Snapshot, id: SettingId) []const u8 {
        return switch (id) {
            .model => self.model,
            .effort => self.effort,
            .fast_mode => onOff(self.fast_mode),
            .ultrafast_mode => onOff(self.ultrafast_mode),
            .permission_mode => if (std.mem.eql(u8, self.permission_mode, "yolo")) "full access" else self.permission_mode,
            .statusline_context => onOff(self.statusline_context),
            .statusline_session => onOff(self.statusline_session),
            .statusline_workspace => onOff(self.statusline_workspace),
            .slash_menu_categories => onOff(self.slash_menu_categories),
            .collapse_tool_calls => onOff(self.collapse_tool_calls),
            .message_background => onOff(self.message_background),
            .session_titles => onOff(self.session_titles),
            .prompt_history => onOff(self.prompt_history),
            .rex_session_rename => onOff(self.rex_session_rename),
            .sound_level => self.sound_level,
        };
    }
};

pub const Item = struct {
    id: SettingId,
    category: Category,
    label: []const u8,
    description: []const u8,
    value: []const u8,
};

pub const Change = struct {
    setting: SettingId,
    value: []const u8,
};

pub const StatuslineChoice = struct {
    label: []const u8,
    description: []const u8,
    setting: SettingId,

    pub fn isEnabled(self: StatuslineChoice, snapshot: Snapshot) bool {
        return std.mem.eql(u8, snapshot.value(self.setting), "on");
    }

    pub fn toggledChange(self: StatuslineChoice, snapshot: Snapshot) Change {
        return .{
            .setting = self.setting,
            .value = if (self.isEnabled(snapshot)) "off" else "on",
        };
    }
};

const statusline_choices_src = [_]StatuslineChoice{
    .{
        .label = "Context",
        .description = "Show context-window usage",
        .setting = .statusline_context,
    },
    .{
        .label = "Session",
        .description = "Show the current session title",
        .setting = .statusline_session,
    },
    .{
        .label = "Workspace",
        .description = "Show the workspace path and Git branch",
        .setting = .statusline_workspace,
    },
};

const PackedSpan = struct { off: u16, len: u16 };

const PackedSpec = struct {
    id: SettingId,
    category: Category,
    label: PackedSpan,
    description: PackedSpan,
};

const PackedStatuslineChoice = struct {
    label: PackedSpan,
    description: PackedSpan,
    setting: SettingId,
};

const packed_catalog = blk: {
    @setEvalBranchQuota(200_000);
    var total: usize = 0;
    for (specs_src) |s| total += s.label.len + s.description.len;
    for (statusline_choices_src) |c| total += c.label.len + c.description.len;
    var buf: [total]u8 = undefined;
    var used: usize = 0;
    const intern = struct {
        fn add(b: []u8, u: *usize, text: []const u8) PackedSpan {
            if (std.mem.find(u8, b[0..u.*], text)) |pos| {
                return .{ .off = @intCast(pos), .len = @intCast(text.len) };
            }
            const off = u.*;
            @memcpy(b[off..][0..text.len], text);
            u.* = off + text.len;
            return .{ .off = @intCast(off), .len = @intCast(text.len) };
        }
    }.add;

    var packed_specs: [specs_src.len]PackedSpec = undefined;
    for (specs_src, 0..) |s, i| {
        packed_specs[i] = .{
            .id = s.id,
            .category = s.category,
            .label = intern(&buf, &used, s.label),
            .description = intern(&buf, &used, s.description),
        };
    }
    var packed_choices: [statusline_choices_src.len]PackedStatuslineChoice = undefined;
    for (statusline_choices_src, 0..) |c, i| {
        packed_choices[i] = .{
            .label = intern(&buf, &used, c.label),
            .description = intern(&buf, &used, c.description),
            .setting = c.setting,
        };
    }
    const final_blob = buf[0..used].*;
    const final_specs = packed_specs;
    const final_choices = packed_choices;
    break :blk struct {
        const blob = final_blob;
        const specs = final_specs;
        const choices = final_choices;
    };
};

fn catalogText(span: PackedSpan) []const u8 {
    return packed_catalog.blob[span.off..][0..span.len];
}

pub const StatuslineMenu = struct {
    active: bool = false,
    selected_index: usize = 0,

    pub fn open(self: *StatuslineMenu) void {
        self.* = .{ .active = true };
    }

    pub fn close(self: *StatuslineMenu) void {
        self.* = .{};
    }

    pub fn move(self: *StatuslineMenu, delta: i32) bool {
        const next = moveCompactSelection(self.active, self.selected_index, delta, packed_catalog.choices.len) orelse return false;
        self.selected_index = next;
        return true;
    }

    pub fn selectedChoice(self: *const StatuslineMenu) ?StatuslineChoice {
        if (!self.active) return null;
        return statuslineChoiceAt(self.selected_index % packed_catalog.choices.len);
    }

    pub fn selectedChange(self: *const StatuslineMenu, snapshot: Snapshot) ?Change {
        return (self.selectedChoice() orelse return null).toggledChange(snapshot);
    }

    pub fn changeSelectedOption(self: *const StatuslineMenu, snapshot: *const Snapshot, delta: i32) ?Change {
        if (delta == 0) return null;
        const choice = self.selectedChoice() orelse return null;
        return cycleChange(snapshot, choice.setting, delta);
    }
};

pub fn statuslineChoiceCount() usize {
    return packed_catalog.choices.len;
}

pub fn statuslineChoiceAt(index: usize) ?StatuslineChoice {
    if (index >= packed_catalog.choices.len) return null;
    const c = packed_catalog.choices[index];
    return .{
        .label = catalogText(c.label),
        .description = catalogText(c.description),
        .setting = c.setting,
    };
}

fn moveCompactSelection(active: bool, selected_index: usize, delta: i32, count: usize) ?usize {
    if (!active or delta == 0 or count == 0) return null;
    const count_signed: i32 = @intCast(count);
    var next: i32 = @intCast(selected_index % count);
    next += delta;
    while (next < 0) next += count_signed;
    while (next >= count_signed) next -= count_signed;
    return @intCast(next);
}

pub const Menu = struct {
    active: bool = false,
    category: Category = .all,
    selected_index: usize = 0,
    window_start: usize = 0,

    pub fn open(self: *Menu) void {
        self.* = .{ .active = true };
    }

    pub fn close(self: *Menu) void {
        self.* = .{};
    }

    pub fn resetForQuery(self: *Menu) void {
        self.selected_index = 0;
        self.window_start = 0;
    }

    pub fn cycleCategory(self: *Menu, delta: i32) bool {
        if (!self.active) return false;
        const count: i32 = @intCast(category_count);
        var next: i32 = @backingInt(self.category) + delta;
        while (next < 0) next += count;
        while (next >= count) next -= count;
        self.category = @fromBackingInt(@intCast(next));
        self.selected_index = 0;
        self.window_start = 0;
        return true;
    }

    pub fn move(self: *Menu, snapshot: *const Snapshot, query: []const u8, delta: i32, visible_items: u16) bool {
        const item_count = filteredCount(snapshot.*, self.category, query);
        if (!self.active or item_count == 0) return false;
        list_window.advanceSelectionWithin(&self.selected_index, &self.window_start, item_count, delta, @max(visible_items, 1));
        return true;
    }

    pub fn selectedItem(self: *const Menu, snapshot: *const Snapshot, query: []const u8) ?Item {
        const item_count = filteredCount(snapshot.*, self.category, query);
        if (!self.active or item_count == 0) return null;
        return itemAt(snapshot.*, self.category, query, self.selected_index % item_count);
    }

    pub fn changeSelectedOption(
        self: *const Menu,
        snapshot: *const Snapshot,
        query: []const u8,
        delta: i32,
    ) ?Change {
        if (delta == 0) return null;
        const item = self.selectedItem(snapshot, query) orelse return null;
        return cycleChange(snapshot, item.id, delta);
    }
};

const specs_src = [_]Spec{
    .{ .id = .statusline_context, .category = .interface, .label = "Status line context", .description = "Show context usage in the status line" },
    .{ .id = .statusline_session, .category = .interface, .label = "Status line session", .description = "Show the session title in the status line" },
    .{ .id = .statusline_workspace, .category = .interface, .label = "Status line workspace", .description = "Show the workspace path and Git branch in the status line" },
    .{ .id = .slash_menu_categories, .category = .interface, .label = "Slash menu categories", .description = "Show categories and skill sources in slash-command results" },
    .{ .id = .collapse_tool_calls, .category = .interface, .label = "Collapse tool calls", .description = "Show only a summary for each group of tool calls" },
    .{ .id = .message_background, .category = .interface, .label = "Message background", .description = "Fill the background behind your sent messages" },
    .{ .id = .model, .category = .agent, .label = "Model", .description = "Choose the model used for new turns" },
    .{ .id = .effort, .category = .agent, .label = "Reasoning effort", .description = "Control how much reasoning the model applies" },
    .{ .id = .fast_mode, .category = .agent, .label = "Fast mode", .description = "Use faster inference when the model supports it" },
    .{ .id = .ultrafast_mode, .category = .agent, .label = "Ultrafast mode", .description = "Request the highest-speed mode when the model supports it" },
    .{ .id = .permission_mode, .category = .agent, .label = "Permission mode", .description = "Choose when fx asks before taking actions" },
    .{ .id = .session_titles, .category = .agent, .label = "Session titles", .description = "Generate a short session title from the first prompt" },
    .{ .id = .sound_level, .category = .notifications, .label = "Sound level", .description = "Choose off, on, or max sounds and terminal bells" },
    .{ .id = .prompt_history, .category = .advanced, .label = "Prompt history", .description = "Save accepted prompts and slash commands for composer history" },
    .{ .id = .rex_session_rename, .category = .advanced, .label = "Rex session names", .description = "In a Rex tab, name the Rex session after the chat title when Rex lets agents rename sessions" },
};

const on_off_options = packed_words.pack(.{ "off", "on" });
const permission_options = packed_words.pack(.{ "ask", "auto", "full access" });
const sound_level_options = packed_words.pack(.{ "off", "on", "max" });

pub fn filteredCount(snapshot: Snapshot, category: Category, query: []const u8) usize {
    return settingsFilter(snapshot, category, query).count();
}

pub fn itemAt(snapshot: Snapshot, category: Category, query: []const u8, display_index: usize) ?Item {
    const spec = packed_catalog.specs[settingsFilter(snapshot, category, query).at(display_index) orelse return null];
    return .{
        .id = spec.id,
        .category = spec.category,
        .label = catalogText(spec.label),
        .description = catalogText(spec.description),
        .value = snapshot.value(spec.id),
    };
}

pub fn optionCount(snapshot: *const Snapshot, id: SettingId) usize {
    return switch (id) {
        .effort => if (snapshot.reasoning_efforts.len > 0 or !std.ascii.eqlIgnoreCase(snapshot.effort, "default"))
            snapshot.reasoning_efforts.len + 1
        else
            0,
        .fast_mode => if (snapshot.supports_fast_mode or snapshot.fast_mode) (packed_words.Iter{ .bytes = &on_off_options }).count() else 0,
        .ultrafast_mode => if (snapshot.supports_ultrafast_mode or snapshot.ultrafast_mode) (packed_words.Iter{ .bytes = &on_off_options }).count() else 0,
        else => (packed_words.Iter{ .bytes = staticOptionsFor(id) }).count(),
    };
}

pub fn optionAt(snapshot: *const Snapshot, id: SettingId, index: usize) ?[]const u8 {
    if (id == .effort) {
        if (index >= optionCount(snapshot, id)) return null;
        if (index == 0) return "default";
        return snapshot.reasoning_efforts.values[index - 1].displayLabel();
    }
    if (index >= optionCount(snapshot, id)) return null;
    return (packed_words.Iter{ .bytes = staticOptionsFor(id) }).at(index);
}

fn cycleChange(snapshot: *const Snapshot, id: SettingId, delta: i32) ?Change {
    const count = optionCount(snapshot, id);
    if (count == 0) return null;
    const current: i32 = @intCast(selectedOptionIndex(snapshot, id) orelse 0);
    const count_signed: i32 = @intCast(count);
    var next = current + delta;
    while (next < 0) next += count_signed;
    while (next >= count_signed) next -= count_signed;
    return changeAt(snapshot, id, @intCast(next));
}

pub fn selectedOptionIndex(snapshot: *const Snapshot, id: SettingId) ?usize {
    const current = snapshot.*.value(id);
    var index: usize = 0;
    while (index < optionCount(snapshot, id)) : (index += 1) {
        const option = optionAt(snapshot, id, index).?;
        if (std.ascii.eqlIgnoreCase(option, current)) return index;
    }
    return null;
}

pub fn changeAt(snapshot: *const Snapshot, id: SettingId, option_index: usize) ?Change {
    return .{
        .setting = id,
        .value = optionAt(snapshot, id, option_index) orelse return null,
    };
}

fn staticOptionsFor(id: SettingId) []const u8 {
    return switch (id) {
        .model, .effort => "",
        .fast_mode,
        .ultrafast_mode,
        .statusline_context,
        .statusline_session,
        .statusline_workspace,
        .slash_menu_categories,
        .collapse_tool_calls,
        .message_background,
        .session_titles,
        .prompt_history,
        .rex_session_rename,
        => &on_off_options,
        .sound_level => &sound_level_options,
        .permission_mode => &permission_options,
    };
}

const SettingMatches = struct {
    snapshot: Snapshot,
    category: Category,
    query: []const u8,

    pub fn matchAt(self: SettingMatches, position: usize) ?fuzzy_match.Match {
        const spec = packed_catalog.specs[position];
        if (self.category != .all and spec.category != self.category) return null;
        return fuzzy_match.match(self.query, &.{
            .{ .text = catalogText(spec.label) },
            .{ .text = @tagName(spec.id) },
            .{ .text = catalogText(spec.description), .kind = .text },
            .{ .text = self.snapshot.value(spec.id), .kind = .text },
        });
    }
};

fn settingsFilter(snapshot: Snapshot, category: Category, query: []const u8) fuzzy_match.Filter(SettingMatches) {
    return .init(.{ .snapshot = snapshot, .category = category, .query = query }, packed_catalog.specs.len);
}

fn onOff(value: bool) []const u8 {
    return if (value) "on" else "off";
}

pub fn notificationLevel(turn_end: bool, attention_required: bool, max: bool) []const u8 {
    if (!turn_end and !attention_required) return "off";
    if (turn_end and attention_required) return if (max) "max" else "on";
    return "custom";
}
