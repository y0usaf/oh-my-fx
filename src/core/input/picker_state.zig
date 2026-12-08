const std = @import("std");
const file_picker_path = @import("file_picker_path.zig");
const file_completion_state = @import("file_completion_state.zig");
const editor_state = @import("editor_state.zig");
const fuzzy_match = @import("../shared/fuzzy_match.zig");

const Allocator = std.mem.Allocator;

pub const ModelPickerStage = enum {
    model,
    effort,
    fast,
};

pub const ProviderPickerStage = enum {
    provider,
    method,
    team,
    key_source,
    api_key,
};

pub const InlinePickerKind = enum {
    slash,
    model,
    copy,
    provider,
    file,
    skill,
};

const InlinePickerSuppression = union(enum) {
    dismissed_until_trigger_change: InlinePickerKind,
    history_recall_until_edit: InlinePickerKind,

    fn kind(self: InlinePickerSuppression) InlinePickerKind {
        return switch (self) {
            .dismissed_until_trigger_change, .history_recall_until_edit => |suppressed_kind| suppressed_kind,
        };
    }
};

pub const model_picker_speed_options = [_][]const u8{ "normal", "fast", "ultrafast" };

pub const max_copy_replies = 3;

pub const effort_prefix = "/effort ";

pub const provider_prefix = "/provider ";
pub const login_prefix = "/login ";
pub const provider_picker_prefixes = [_][]const u8{ provider_prefix, login_prefix };

pub const ModelPickerCommand = enum { model, effort };

pub const ModelPickerQuery = struct {
    stage: ModelPickerStage,
    query: []const u8,
    token_start: usize,
    command: ModelPickerCommand = .model,
};

pub const ProviderPickerQuery = struct {
    stage: ProviderPickerStage,
    prefix: []const u8,
    query: []const u8,
    token_start: usize,
};

pub const FilePickerQuery = file_picker_path.Query;

pub const InlineSkillQuery = struct {
    query: []const u8,
    dollar_offset: usize,
    token_start: usize,
};

pub const InlineSlashQuery = struct {
    prefix: []const u8,
};

const FileListingWait = struct {
    const hold_ms: i64 = 8;

    started_ms: ?i64 = null,
    last_outlasted_hold: bool = false,

    pub fn hold(self: *FileListingWait, listing_in_flight: bool, now_ms: i64) bool {
        if (!listing_in_flight) {
            if (self.started_ms) |started| self.last_outlasted_hold = !withinHold(started, now_ms);
            self.started_ms = null;
            return false;
        }
        if (self.started_ms == null) self.started_ms = now_ms;
        return self.active(now_ms);
    }

    pub fn active(self: FileListingWait, now_ms: i64) bool {
        return !self.last_outlasted_hold and self.measuring(now_ms);
    }

    pub fn measuring(self: FileListingWait, now_ms: i64) bool {
        const started = self.started_ms orelse return false;
        return withinHold(started, now_ms);
    }

    fn withinHold(started_ms: i64, now_ms: i64) bool {
        return now_ms >= started_ms and now_ms - started_ms < hold_ms;
    }
};

pub const State = struct {
    slash_completion_index: usize = 0,
    slash_completion_window_start: usize = 0,
    inline_picker_suppression: ?InlinePickerSuppression = null,
    copy_completion_index: usize = 0,
    copy_completion_window_start: usize = 0,
    copy_completion_moved: bool = false,
    copy_completion_storage: std.ArrayList(u8) = .empty,
    copy_completion_all_labels: std.ArrayList([]const u8) = .empty,
    copy_completion_labels: std.ArrayList([]const u8) = .empty,
    copy_completion_cached: bool = false,
    copy_snapshot_lengths: [max_copy_replies]usize = @splat(0),
    copy_snapshot_hashes: [max_copy_replies]u64 = @splat(0),
    copy_snapshot_count: ?usize = null,
    copy_snapshot_agent: usize = 0,
    copy_snapshot_stale: bool = false,
    model_completion_index: usize = 0,
    model_completion_window_start: usize = 0,
    model_completion_anchor_current: bool = false,
    model_picker_stage: ModelPickerStage = .model,
    model_picker_pending_model: std.ArrayList(u8) = .empty,
    model_picker_effort_index: usize = 0,
    model_picker_effort_preselect: ?usize = null,
    model_picker_effort_window_start: usize = 0,
    model_picker_fast_index: usize = 0,
    model_picker_fast_window_start: usize = 0,
    provider_picker_stage: ProviderPickerStage = .provider,
    provider_picker_pending_provider: std.ArrayList(u8) = .empty,
    provider_picker_pending_method: std.ArrayList(u8) = .empty,
    provider_column_index: usize = 0,
    provider_column_window_start: usize = 0,
    method_column_index: usize = 0,
    method_column_window_start: usize = 0,
    team_column_index: usize = 0,
    team_column_window_start: usize = 0,
    key_source_column_index: usize = 0,
    key_source_column_window_start: usize = 0,
    file_completion: file_completion_state.State = .{},
    file_completion_index: usize = 0,
    file_completion_window_start: usize = 0,
    file_picker_episode_seen: bool = false,
    file_listing_wait: FileListingWait = .{},

    pub fn initInto(self: *State) void {
        const state_info = @typeInfo(State).@"struct";
        inline for (state_info.field_names, state_info.field_types, state_info.field_attrs) |field_name, field_type, field_attrs| {
            if (comptime std.mem.eql(u8, field_name, "file_completion")) continue;
            @field(self.*, field_name) = field_attrs.defaultValue(field_type).?;
        }
        self.file_completion.initInto();
    }

    pub fn deinit(self: *State, alloc: Allocator) void {
        self.file_completion.deinit(alloc);
        self.copy_completion_storage.deinit(alloc);
        self.copy_completion_all_labels.deinit(alloc);
        self.copy_completion_labels.deinit(alloc);
        self.model_picker_pending_model.deinit(alloc);
        self.provider_picker_pending_provider.deinit(alloc);
        self.provider_picker_pending_method.deinit(alloc);
        const state_info = @typeInfo(State).@"struct";
        inline for (state_info.field_names, state_info.field_types, state_info.field_attrs) |field_name, field_type, field_attrs| {
            if (comptime std.mem.eql(u8, field_name, "file_completion")) continue;
            @field(self.*, field_name) = field_attrs.defaultValue(field_type).?;
        }
    }

    pub fn resetInlinePickerEpisode(self: *State) void {
        self.file_completion.invalidate();
        self.slash_completion_index = 0;
        self.slash_completion_window_start = 0;
        self.copy_completion_index = 0;
        self.copy_completion_window_start = 0;
        self.copy_completion_moved = false;
        self.copy_completion_cached = false;
        self.copy_snapshot_count = null;
        self.copy_snapshot_stale = false;
        self.inline_picker_suppression = null;
    }

    pub fn resetInlinePickerForHistoryRecall(self: *State, editor: *const editor_state.State) void {
        self.resetInlinePickerEpisode();
        self.inline_picker_suppression = suppressionForHistoryRecall(
            self.inlinePickerTriggerKind(editor),
        );
    }

    pub fn dismissInlinePicker(self: *State, kind: InlinePickerKind) void {
        if (kind == .file) self.file_completion.invalidate();
        self.inline_picker_suppression = .{ .dismissed_until_trigger_change = kind };
    }

    pub fn isInlinePickerDismissed(self: *const State, kind: InlinePickerKind) bool {
        const suppression = self.inline_picker_suppression orelse return false;
        return switch (suppression) {
            .dismissed_until_trigger_change => |dismissed| dismissed == kind,
            .history_recall_until_edit => false,
        };
    }

    pub fn isInlinePickerSuppressed(self: *const State, kind: InlinePickerKind) bool {
        const suppression = self.inline_picker_suppression orelse return false;
        return suppression.kind() == kind;
    }

    pub fn reconcileInlinePickerAfterEdit(self: *State, editor: *const editor_state.State) void {
        self.slash_completion_index = 0;
        self.slash_completion_window_start = 0;
        self.reconcileProviderPickerAfterEdit(editor);
        self.inline_picker_suppression = suppressionAfterEdit(
            self.inline_picker_suppression,
            self.inlinePickerTriggerKind(editor),
        );
    }

    fn reconcileProviderPickerAfterEdit(self: *State, editor: *const editor_state.State) void {
        if (self.provider_picker_stage == .provider) return;
        if (self.rawProviderPickerQuery(editor) != null) return;
        const trimmed = editor.input.items[leadingWhitespaceLen(editor.input.items)..];
        if (providerPickerPrefixLen(trimmed) == null) return;
        self.clearProviderPickerFlow();
    }

    pub fn resetFilePickerIndex(self: *State) void {
        self.file_completion_index = 0;
        self.file_completion_window_start = 0;
    }

    pub fn activeFilePickerQuery(self: *const State, editor: *const editor_state.State) ?FilePickerQuery {
        if (self.isInlinePickerSuppressed(.file)) return null;
        return self.rawFilePickerQuery(editor);
    }

    pub fn activeCopyPickerQuery(self: *const State, editor: *const editor_state.State) ?ModelPickerQuery {
        if (self.isInlinePickerSuppressed(.copy)) return null;
        return self.rawCopyPickerQuery(editor);
    }

    pub fn rawCopyPickerQuery(_: *const State, editor: *const editor_state.State) ?ModelPickerQuery {
        const items = editor.input.items;
        const start = leadingWhitespaceLen(items);
        const trimmed = items[start..];
        if (!std.mem.startsWith(u8, trimmed, "/copy")) return null;
        if (trimmed.len > 5 and trimmed[5] != ' ') return null;
        const token_start = start + @min(trimmed.len, 6);
        return .{ .stage = .model, .query = items[token_start..], .token_start = token_start };
    }

    pub fn reconcileCopySnapshot(self: *State, agent: usize, replies: []const []const u8) bool {
        std.debug.assert(replies.len <= self.copy_snapshot_lengths.len);
        if (self.copy_snapshot_count == null) {
            for (replies, 0..) |reply, i| {
                self.copy_snapshot_lengths[i] = reply.len;
                self.copy_snapshot_hashes[i] = std.hash.Wyhash.hash(0, reply);
            }
            self.copy_snapshot_count = replies.len;
            self.copy_snapshot_agent = agent;
            self.copy_snapshot_stale = false;
            return true;
        }
        if (self.copy_snapshot_stale) return false;
        const same = self.copy_snapshot_agent == agent and self.copy_snapshot_count.? == replies.len and for (replies, 0..) |reply, i| {
            if (reply.len != self.copy_snapshot_lengths[i] or std.hash.Wyhash.hash(0, reply) != self.copy_snapshot_hashes[i]) break false;
        } else true;
        if (!same) self.copy_snapshot_stale = true;
        return same;
    }

    pub fn revealStaleCopyPicker(self: *State) void {
        if (self.isInlinePickerSuppressed(.copy)) self.inline_picker_suppression = null;
    }

    pub fn activeModelPickerQuery(self: *const State, editor: *const editor_state.State) ?ModelPickerQuery {
        if (self.isInlinePickerSuppressed(.model)) return null;
        return self.rawModelPickerQuery(editor);
    }

    pub fn activeProviderPickerQuery(self: *const State, editor: *const editor_state.State) ?ProviderPickerQuery {
        if (self.isInlinePickerDismissed(.provider)) return null;
        return self.rawProviderPickerQuery(editor);
    }

    pub fn activeInlineSkillQuery(self: *const State, editor: *const editor_state.State) ?InlineSkillQuery {
        if (self.isInlinePickerSuppressed(.skill)) return null;
        return findInlineSkillQuery(editor.input.items, editor.cursor);
    }

    pub fn activeInlineSlashQuery(self: *const State, editor: *const editor_state.State) ?InlineSlashQuery {
        if (self.isInlinePickerSuppressed(.slash)) return null;
        return findInlineSlashQuery(editor.input.items, editor.cursor);
    }

    fn rawFilePickerQuery(self: *const State, editor: *const editor_state.State) ?FilePickerQuery {
        if (self.rawModelPickerQuery(editor) != null) return null;
        if (self.rawCopyPickerQuery(editor) != null) return null;
        if (self.rawProviderPickerQuery(editor) != null) return null;
        const command_text = std.mem.trimStart(u8, editor.input.items, " \t\r\n");
        if (tokenMatchesAt(command_text, 0, "/mcp")) return null;
        if (tokenMatchesAt(command_text, 0, "/hook")) return null;
        if (tokenMatchesAt(command_text, 0, "/hooks")) return null;
        return findFilePickerQuery(editor.input.items, editor.cursor);
    }

    pub fn inlinePickerTriggerKind(self: *const State, editor: *const editor_state.State) ?InlinePickerKind {
        if (self.rawModelPickerQuery(editor) != null) return .model;
        if (self.rawCopyPickerQuery(editor) != null) return .copy;
        if (self.rawProviderPickerQuery(editor) != null) return .provider;
        if (self.rawFilePickerQuery(editor) != null) return .file;
        if (findInlineSkillQuery(editor.input.items, editor.cursor) != null) return .skill;
        if (findInlineSlashQuery(editor.input.items, editor.cursor) != null) return .slash;
        const trimmed = std.mem.trimStart(u8, editor.input.items, " \t\r\n");
        if (trimmed.len > 0 and trimmed[0] == '/') return .slash;
        return null;
    }

    fn rawModelPickerQuery(self: *const State, editor: *const editor_state.State) ?ModelPickerQuery {
        const items = editor.input.items;
        const trim_start = leadingWhitespaceLen(items);
        const trimmed = items[trim_start..];
        if (std.mem.startsWith(u8, trimmed, effort_prefix)) return .{
            .stage = .effort,
            .command = .effort,
            .query = trimmed[effort_prefix.len..],
            .token_start = trim_start + effort_prefix.len,
        };
        const prefix = "/model ";
        if (!std.mem.startsWith(u8, trimmed, prefix)) return null;

        switch (self.model_picker_stage) {
            .model => return .{
                .stage = .model,
                .query = trimmed[prefix.len..],
                .token_start = trim_start + prefix.len,
            },
            .effort => {
                const token_start = modelPickerTokenStart(trimmed, self.model_picker_pending_model.items, .effort) orelse return null;
                return .{
                    .stage = .effort,
                    .query = trimmed[token_start..],
                    .token_start = trim_start + token_start,
                };
            },
            .fast => {
                const token_start = modelPickerTokenStart(trimmed, self.model_picker_pending_model.items, .fast) orelse return null;
                return .{
                    .stage = .fast,
                    .query = trimmed[token_start..],
                    .token_start = trim_start + token_start,
                };
            },
        }
    }

    fn rawProviderPickerQuery(self: *const State, editor: *const editor_state.State) ?ProviderPickerQuery {
        const items = editor.input.items;
        const trim_start = leadingWhitespaceLen(items);
        const trimmed = items[trim_start..];
        const prefix_len = providerPickerPrefixLen(trimmed) orelse return null;

        const stage = self.provider_picker_stage;
        if (stage == .provider) return .{
            .stage = .provider,
            .prefix = trimmed[0..prefix_len],
            .query = trimmed[prefix_len..],
            .token_start = trim_start + prefix_len,
        };

        const method: ?[]const u8 = switch (stage) {
            .team, .key_source, .api_key => self.provider_picker_pending_method.items,
            .provider, .method => null,
        };
        const token_start = providerPickerTokenStart(
            trimmed,
            prefix_len,
            self.provider_picker_pending_provider.items,
            method,
        ) orelse return null;
        return .{
            .stage = stage,
            .prefix = trimmed[0..prefix_len],
            .query = trimmed[token_start..],
            .token_start = trim_start + token_start,
        };
    }

    pub fn resetActiveCompletionIndex(self: *State) void {
        self.copy_completion_index = 0;
        self.copy_completion_window_start = 0;
        self.copy_completion_moved = false;
        self.copy_completion_cached = false;
        self.copy_snapshot_count = null;
        self.copy_snapshot_stale = false;
        self.resetActiveModelPickerIndex();
        self.resetActiveProviderPickerIndex();
    }

    fn resetActiveProviderPickerIndex(self: *State) void {
        switch (self.provider_picker_stage) {
            .provider => {
                self.provider_column_index = 0;
                self.provider_column_window_start = 0;
            },
            .method => {
                self.method_column_index = 0;
                self.method_column_window_start = 0;
            },
            .team => {
                self.team_column_index = 0;
                self.team_column_window_start = 0;
            },
            .key_source => {
                self.key_source_column_index = 0;
                self.key_source_column_window_start = 0;
            },
            .api_key => {},
        }
    }

    pub fn beginProviderPickerFlow(
        self: *State,
        alloc: Allocator,
        provider: []const u8,
        method: []const u8,
        stage: ProviderPickerStage,
    ) Allocator.Error!void {
        const stable_provider = try alloc.dupe(u8, provider);
        defer alloc.free(stable_provider);
        const stable_method = try alloc.dupe(u8, method);
        defer alloc.free(stable_method);

        try self.provider_picker_pending_provider.ensureTotalCapacity(alloc, stable_provider.len);
        try self.provider_picker_pending_method.ensureTotalCapacity(alloc, stable_method.len);
        self.provider_picker_pending_provider.clearRetainingCapacity();
        self.provider_picker_pending_provider.appendSliceAssumeCapacity(stable_provider);
        self.provider_picker_pending_method.clearRetainingCapacity();
        self.provider_picker_pending_method.appendSliceAssumeCapacity(stable_method);
        self.provider_picker_stage = stage;
        self.resetActiveProviderPickerIndex();
    }

    pub fn clearProviderPickerFlow(self: *State) void {
        self.provider_picker_stage = .provider;
        self.provider_picker_pending_provider.clearRetainingCapacity();
        self.provider_picker_pending_method.clearRetainingCapacity();
        self.provider_column_index = 0;
        self.provider_column_window_start = 0;
        self.method_column_index = 0;
        self.method_column_window_start = 0;
        self.team_column_index = 0;
        self.team_column_window_start = 0;
        self.key_source_column_index = 0;
        self.key_source_column_window_start = 0;
    }

    pub fn isModelShapedInput(self: *const State, editor: *const editor_state.State) bool {
        return isBareModelCommandAtCursor(editor) or self.rawModelPickerQuery(editor) != null;
    }

    fn resetActiveModelPickerIndex(self: *State) void {
        switch (self.model_picker_stage) {
            .model => {
                self.model_completion_index = 0;
                self.model_completion_window_start = 0;
                self.model_completion_anchor_current = false;
                self.model_picker_effort_index = 0;
                self.model_picker_effort_window_start = 0;
            },
            .effort => {
                self.model_picker_effort_index = 0;
                self.model_picker_effort_window_start = 0;
            },
            .fast => {
                self.model_picker_fast_index = 0;
                self.model_picker_fast_window_start = 0;
            },
        }
    }

    pub fn beginModelPickerFlow(
        self: *State,
        alloc: Allocator,
        model: []const u8,
        effort_index: usize,
        fast_mode: bool,
        ultrafast_mode: bool,
        stage: ModelPickerStage,
    ) Allocator.Error!void {
        const stable_model = try alloc.dupe(u8, model);
        defer alloc.free(stable_model);

        try self.model_picker_pending_model.ensureTotalCapacity(alloc, stable_model.len);
        self.model_picker_pending_model.clearRetainingCapacity();
        self.model_picker_pending_model.appendSliceAssumeCapacity(stable_model);
        self.model_picker_stage = stage;
        self.model_picker_effort_index = effort_index;
        self.model_picker_effort_preselect = null;
        self.model_picker_effort_window_start = 0;
        self.model_picker_fast_index = if (ultrafast_mode) 2 else if (fast_mode) 1 else 0;
        self.model_picker_fast_window_start = 0;
    }

    pub fn clearModelPickerFlow(self: *State) void {
        self.model_picker_stage = .model;
        self.model_picker_pending_model.clearRetainingCapacity();
        self.model_picker_effort_index = 0;
        self.model_picker_effort_preselect = null;
        self.model_picker_effort_window_start = 0;
        self.model_picker_fast_index = 0;
        self.model_picker_fast_window_start = 0;
        self.model_completion_index = 0;
        self.model_completion_window_start = 0;
        self.model_completion_anchor_current = false;
    }

    pub fn hasPendingModelPickerSelection(self: *const State) bool {
        return self.model_picker_pending_model.items.len > 0;
    }

    pub fn selectedModelPickerEffortIndex(self: *const State) usize {
        return self.model_picker_effort_index;
    }

    pub fn selectedModelPickerSpeed(self: *const State) []const u8 {
        return model_picker_speed_options[self.model_picker_fast_index % model_picker_speed_options.len];
    }

    pub fn selectedModelPickerFast(self: *const State) bool {
        return std.mem.eql(u8, self.selectedModelPickerSpeed(), "fast");
    }
};

fn suppressionForHistoryRecall(trigger: ?InlinePickerKind) ?InlinePickerSuppression {
    const kind = trigger orelse return null;
    if (kind != .slash and kind != .copy) return null;
    return .{ .history_recall_until_edit = kind };
}

fn suppressionAfterEdit(
    current: ?InlinePickerSuppression,
    trigger: ?InlinePickerKind,
) ?InlinePickerSuppression {
    const suppression = current orelse return null;
    return switch (suppression) {
        .dismissed_until_trigger_change => |dismissed| if (trigger == dismissed)
            suppression
        else
            null,
        .history_recall_until_edit => null,
    };
}

pub fn isBareModelCommandAtCursor(editor: *const editor_state.State) bool {
    if (editor.cursor != editor.input.items.len) return false;
    const trimmed = std.mem.trimStart(u8, editor.input.items, " \t");
    return std.mem.eql(u8, trimmed, "/model");
}

pub fn isBareEffortCommandAtCursor(editor: *const editor_state.State) bool {
    if (editor.cursor != editor.input.items.len) return false;
    const trimmed = std.mem.trimStart(u8, editor.input.items, " \t");
    return std.mem.eql(u8, trimmed, effort_prefix[0 .. effort_prefix.len - 1]);
}

pub fn filterCompletionLabels(query: []const u8, options: []const []const u8, out: [][]const u8) usize {
    const kept: fuzzy_match.Filter(fuzzy_match.LabelMatches) = .init(.{ .labels = options, .query = query }, options.len);
    var count: usize = 0;
    for (options, 0..) |option, position| {
        if (count >= out.len) break;
        if (kept.keeps(position)) {
            out[count] = option;
            count += 1;
        }
    }
    return count;
}

pub fn filterAnnotatedLabels(
    query: []const u8,
    labels: [][]const u8,
    annotations: [][]const u8,
    count: usize,
) usize {
    const keep: fuzzy_match.Filter(fuzzy_match.LabelMatches) = .init(.{ .labels = labels[0..count], .query = query }, count);
    var kept: usize = 0;
    for (0..count) |i| {
        if (!keep.keeps(i)) continue;
        labels[kept] = labels[i];
        annotations[kept] = annotations[i];
        kept += 1;
    }
    return kept;
}

pub fn filterAnnotatedLabelRows(
    comptime Row: type,
    query: []const u8,
    labels: [][]const u8,
    annotations: [][]const u8,
    rows: []Row,
    count: usize,
) usize {
    const keep: fuzzy_match.Filter(fuzzy_match.LabelMatches) = .init(.{ .labels = labels[0..count], .query = query }, count);
    var kept: usize = 0;
    for (0..count) |i| {
        if (!keep.keeps(i)) continue;
        labels[kept] = labels[i];
        annotations[kept] = annotations[i];
        rows[kept] = rows[i];
        kept += 1;
    }
    return kept;
}

pub fn isFilePickerTerminator(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r';
}

fn leadingWhitespaceLen(bytes: []const u8) usize {
    var index: usize = 0;
    while (index < bytes.len and (bytes[index] == ' ' or bytes[index] == '\t')) : (index += 1) {}
    return index;
}

fn findFilePickerQuery(items: []const u8, cursor: usize) ?FilePickerQuery {
    return file_picker_path.query_at(items, cursor);
}

fn findInlineSkillQuery(items: []const u8, cursor: usize) ?InlineSkillQuery {
    if (cursor != items.len) return null;

    var index = cursor;
    while (index > 0) {
        const byte = items[index - 1];
        if (isFilePickerTerminator(byte)) return null;
        index -= 1;
        if (byte != '$') continue;
        if (file_picker_path.contains_position(items, index)) return null;
        return .{
            .query = items[index + 1 .. cursor],
            .dollar_offset = index,
            .token_start = index + 1,
        };
    }
    return null;
}

fn findInlineSlashQuery(items: []const u8, cursor: usize) ?InlineSlashQuery {
    if (cursor != items.len) return null;

    var token_start = cursor;
    while (token_start > 0 and !isFilePickerTerminator(items[token_start - 1])) {
        token_start -= 1;
    }
    if (token_start == 0 or token_start + 1 >= cursor or items[token_start] != '/') return null;
    if (std.mem.trim(u8, items[0..token_start], " \t\r\n").len == 0) return null;

    return .{ .prefix = items[token_start..cursor] };
}

fn modelPickerTokenStart(trimmed: []const u8, model: []const u8, stage: ModelPickerStage) ?usize {
    const prefix = "/model ";
    if (!std.mem.startsWith(u8, trimmed, prefix)) return null;
    if (model.len == 0) return null;

    const after_prefix = trimmed[prefix.len..];
    if (after_prefix.len < model.len or !std.mem.eql(u8, after_prefix[0..model.len], model)) return null;

    const after_model = prefix.len + model.len;
    if (stage == .effort) return skipPickerSpaces(trimmed, after_model);

    const effort_start = skipPickerSpaces(trimmed, after_model);
    if (effort_start >= trimmed.len) return null;

    var effort_end = effort_start;
    while (effort_end < trimmed.len and trimmed[effort_end] != ' ' and trimmed[effort_end] != '\t') : (effort_end += 1) {}
    return skipPickerSpaces(trimmed, effort_end);
}

fn providerPickerPrefixLen(trimmed: []const u8) ?usize {
    for (provider_picker_prefixes) |prefix| {
        if (std.mem.startsWith(u8, trimmed, prefix)) return prefix.len;
    }
    return null;
}

fn providerPickerTokenStart(
    trimmed: []const u8,
    prefix_len: usize,
    provider: []const u8,
    method: ?[]const u8,
) ?usize {
    if (provider.len == 0) return null;
    const after_prefix = trimmed[prefix_len..];
    if (!tokenMatchesAt(after_prefix, 0, provider)) return null;

    const cursor = skipPickerSpaces(trimmed, prefix_len + provider.len);
    const wanted_method = method orelse return cursor;
    if (wanted_method.len == 0) return null;
    if (!tokenMatchesAt(trimmed, cursor, wanted_method)) return null;
    return skipPickerSpaces(trimmed, cursor + wanted_method.len);
}

fn tokenMatchesAt(bytes: []const u8, start: usize, token: []const u8) bool {
    if (bytes.len - start < token.len) return false;
    if (!std.mem.eql(u8, bytes[start..][0..token.len], token)) return false;
    const end = start + token.len;
    return end == bytes.len or bytes[end] == ' ' or bytes[end] == '\t';
}

fn skipPickerSpaces(bytes: []const u8, start: usize) usize {
    var index = start;
    while (index < bytes.len and (bytes[index] == ' ' or bytes[index] == '\t')) : (index += 1) {}
    return index;
}
