const std = @import("std");
const event = @import("event.zig");
const answer = @import("answer.zig");
const match = @import("match.zig");
const limits = @import("limits.zig");

pub const Layer = enum { profile, workspace, project, claude_user, claude_project };

pub const Command = union(enum) {
    shell: []u8,
    argv: [][]u8,
};

pub const Hook = struct {
    id: []u8,
    event: event.EventName,
    matcher_text: []u8,
    matcher: match.Matcher,
    command: Command,
    timeout_ms: u32,
    on_failure: answer.OnFailure,
    layer: Layer,
    hash: [std.crypto.hash.sha2.Sha256.digest_length]u8,
    where: []u8,
};

const Diagnostic = struct { where: []u8, message: []u8 };

pub const File = struct {
    hooks: []Hook = &.{},
    diagnostics: []Diagnostic = &.{},
    claude_settings: bool = false,

    pub fn deinit(self: *File, alloc: std.mem.Allocator) void {
        for (self.hooks) |*hook| freeHook(alloc, hook);
        for (self.diagnostics) |diagnostic| {
            alloc.free(diagnostic.where);
            alloc.free(diagnostic.message);
        }
        if (self.hooks.len > 0) alloc.free(self.hooks);
        if (self.diagnostics.len > 0) alloc.free(self.diagnostics);
        self.* = undefined;
    }
};

pub const ParseOptions = struct {
    layer: Layer,
    workspace_root: ?[]const u8 = null,
    report_unknown_keys: bool = true,
};

pub fn parse(alloc: std.mem.Allocator, bytes: []const u8, options: ParseOptions) std.mem.Allocator.Error!File {
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            const message = try alloc.print("not valid JSON: {s}", .{@errorName(err)});
            defer alloc.free(message);
            return singleDiagnostic(alloc, "", message);
        },
    };
    defer parsed.deinit();

    var builder: Builder = .{ .alloc = alloc, .options = options };
    errdefer builder.deinit();

    try builder.readTop(parsed.value);
    return builder.finish();
}

const default_id_hash_bytes = 6;

fn defaultId(hash: [std.crypto.hash.sha2.Sha256.digest_length]u8) [default_id_hash_bytes * 2]u8 {
    const digits = "0123456789abcdef";
    var id: [default_id_hash_bytes * 2]u8 = undefined;
    for (hash[0..default_id_hash_bytes], 0..) |byte, index| {
        id[index * 2] = digits[byte >> 4];
        id[index * 2 + 1] = digits[byte & 0x0f];
    }
    return id;
}

pub fn hasDefaultId(hook: *const Hook) bool {
    return std.mem.eql(u8, hook.id, &defaultId(hook.hash));
}

fn freeHook(alloc: std.mem.Allocator, hook: *Hook) void {
    alloc.free(hook.id);
    alloc.free(hook.matcher_text);
    hook.matcher.deinit(alloc);
    freeCommand(alloc, hook.command);
    alloc.free(hook.where);
}

fn freeCommand(alloc: std.mem.Allocator, command: Command) void {
    switch (command) {
        .shell => |text| alloc.free(text),
        .argv => |items| {
            for (items) |item| alloc.free(item);
            if (items.len > 0) alloc.free(items);
        },
    }
}

fn singleDiagnostic(alloc: std.mem.Allocator, where: []const u8, message: []const u8) std.mem.Allocator.Error!File {
    const owned_where = try alloc.dupe(u8, where);
    errdefer alloc.free(owned_where);
    const owned_message = try alloc.dupe(u8, message);
    errdefer alloc.free(owned_message);
    const diagnostics = try alloc.alloc(Diagnostic, 1);
    diagnostics[0] = .{ .where = owned_where, .message = owned_message };
    return .{ .diagnostics = diagnostics };
}

const ignored_handler_keys = [_][]const u8{
    "asyncRewake", "statusMessage", "shell",  "if",              "once",   "allowedEnvVars", "headers",
    "url",         "model",         "prompt", "continueOnBlock", "server", "tool",           "input",
};

const read_handler_keys = [_][]const u8{
    "type", "command", "args", "timeout", "on_failure", "onFailure", "async", "id",
};

fn isKnownGroupKey(key: []const u8) bool {
    return std.mem.eql(u8, key, "matcher") or std.mem.eql(u8, key, "hooks");
}

fn isKnownHandlerKey(key: []const u8) bool {
    for (read_handler_keys) |name| {
        if (std.mem.eql(u8, key, name)) return true;
    }
    for (ignored_handler_keys) |name| {
        if (std.mem.eql(u8, key, name)) return true;
    }
    return false;
}

fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > limits.hook_id_bytes) return false;
    for (id) |c| {
        switch (c) {
            'A'...'Z', 'a'...'z', '0'...'9', '.', '_', '-' => {},
            else => return false,
        }
    }
    return true;
}

const Builder = struct {
    alloc: std.mem.Allocator,
    options: ParseOptions,
    hooks: std.ArrayList(Hook) = .empty,
    diagnostics: std.ArrayList(Diagnostic) = .empty,
    capped: bool = false,
    claude_settings: bool = false,

    fn deinit(self: *Builder) void {
        for (self.hooks.items) |*hook| freeHook(self.alloc, hook);
        self.hooks.deinit(self.alloc);
        for (self.diagnostics.items) |diagnostic| {
            self.alloc.free(diagnostic.where);
            self.alloc.free(diagnostic.message);
        }
        self.diagnostics.deinit(self.alloc);
    }

    fn finish(self: *Builder) std.mem.Allocator.Error!File {
        var file = File{};
        errdefer file.deinit(self.alloc);
        file.hooks = try self.hooks.toOwnedSlice(self.alloc);
        file.diagnostics = try self.diagnostics.toOwnedSlice(self.alloc);
        file.claude_settings = self.claude_settings;
        return file;
    }

    noinline fn report(self: *Builder, where: []const u8, message: []const u8) std.mem.Allocator.Error!void {
        const owned_message = try self.alloc.dupe(u8, message);
        try self.reportOwned(where, owned_message);
    }

    noinline fn reportOwned(self: *Builder, where: []const u8, owned_message: []u8) std.mem.Allocator.Error!void {
        errdefer self.alloc.free(owned_message);
        const owned_where = try self.alloc.dupe(u8, where);
        errdefer self.alloc.free(owned_where);
        try self.diagnostics.append(self.alloc, .{ .where = owned_where, .message = owned_message });
    }

    noinline fn concat3(self: *Builder, a: []const u8, b: []const u8, c: []const u8) std.mem.Allocator.Error![]u8 {
        return std.mem.concat(self.alloc, u8, &.{ a, b, c });
    }

    noinline fn reportParts(self: *Builder, where: []const u8, a: []const u8, b: []const u8, c: []const u8) std.mem.Allocator.Error!void {
        const message = try self.concat3(a, b, c);
        try self.reportOwned(where, message);
    }

    noinline fn reportUnknownKeys(
        self: *Builder,
        where: []const u8,
        keys: []const []const u8,
        isKnown: *const fn ([]const u8) bool,
    ) std.mem.Allocator.Error!void {
        if (!self.options.report_unknown_keys) return;
        for (keys) |key| {
            if (isKnown(key)) continue;
            const key_path = try self.concat3(where, ".", key);
            defer self.alloc.free(key_path);
            try self.reportParts(key_path, "unknown key \"", key, "\"");
        }
    }

    fn readTop(self: *Builder, root: std.json.Value) std.mem.Allocator.Error!void {
        if (root != .object) {
            try self.report("", "the file must hold a JSON object");
            return;
        }
        if (root.object.get("hooks")) |hooks_value| {
            try self.readEvents(hooks_value, self.options.layer, "hooks");
        }
        if (root.object.get("workspaces")) |workspaces_value| {
            try self.readWorkspaces(workspaces_value);
        }
        if (root.object.get("claude_settings")) |claude_value| {
            if (self.options.layer == .profile) {
                if (claude_value != .bool) {
                    try self.report("claude_settings", "claude_settings must be true or false");
                } else {
                    self.claude_settings = claude_value.bool;
                }
            } else if (self.options.report_unknown_keys) {
                try self.report("claude_settings", "claude_settings is read only from the profile hook file");
            }
        }
        for (root.object.keys()) |key| {
            if (std.mem.eql(u8, key, "hooks") or std.mem.eql(u8, key, "workspaces") or
                std.mem.eql(u8, key, "claude_settings") or std.mem.eql(u8, key, "$schema")) continue;
            if (!self.options.report_unknown_keys) continue;
            try self.reportParts(key, "unknown key \"", key, "\"");
        }
    }

    fn readWorkspaces(self: *Builder, value: std.json.Value) std.mem.Allocator.Error!void {
        if (self.options.layer != .profile) {
            if (self.options.report_unknown_keys) {
                try self.report("workspaces", "workspaces is read only from the profile hook file");
            }
            return;
        }
        if (value != .object) {
            try self.report("workspaces", "workspaces must be an object");
            return;
        }
        const root = self.options.workspace_root orelse return;
        const entry = value.object.get(root) orelse return;
        if (entry != .object) {
            try self.report("workspaces", "a workspace must be an object");
            return;
        }

        const prefix = try self.concat3("workspaces[\"", root, "\"].hooks");
        defer self.alloc.free(prefix);
        if (entry.object.get("hooks")) |hooks_value| {
            try self.readEvents(hooks_value, .workspace, prefix);
        }
        if (self.options.report_unknown_keys) {
            for (entry.object.keys()) |key| {
                if (std.mem.eql(u8, key, "hooks")) continue;
                const where = try self.concat3("workspaces[\"", root, "\"]");
                defer self.alloc.free(where);
                const key_path = try self.concat3(where, ".", key);
                defer self.alloc.free(key_path);
                try self.reportParts(key_path, "unknown key \"", key, "\"");
            }
        }
    }

    fn readEvents(
        self: *Builder,
        value: std.json.Value,
        layer: Layer,
        prefix: []const u8,
    ) std.mem.Allocator.Error!void {
        if (value != .object) {
            try self.report(prefix, "hooks must be an object");
            return;
        }
        for (value.object.keys(), value.object.values()) |key, event_value| {
            const where = try self.concat3(prefix, ".", key);
            defer self.alloc.free(where);

            const name = event.EventName.fromFileName(key) orelse {
                try self.reportParts(where, "unknown event \"", key, "\"");
                continue;
            };
            if (event_value != .array) {
                try self.reportParts(where, "", key, " must be a list");
                continue;
            }
            for (event_value.array.items, 0..) |group, index| {
                try self.readGroup(group, name, layer, where, index);
            }
        }
    }

    fn readGroup(
        self: *Builder,
        value: std.json.Value,
        name: event.EventName,
        layer: Layer,
        event_path: []const u8,
        index: usize,
    ) std.mem.Allocator.Error!void {
        const where = try self.alloc.print("{s}[{d}]", .{ event_path, index });
        defer self.alloc.free(where);

        if (value != .object) {
            try self.report(where, "a hook group must be an object");
            return;
        }

        var matcher_text: []const u8 = "";
        if (value.object.get("matcher")) |matcher_value| {
            if (matcher_value != .string) {
                try self.report(where, "matcher must be a string");
                return;
            }
            matcher_text = matcher_value.string;
        }
        if (name.capabilities().match == .none and matcher_text.len > 0 and !std.mem.eql(u8, matcher_text, "*")) {
            try self.reportParts(where, "", name.fileName(), " has no matcher; this matcher is ignored");
            matcher_text = "";
        }
        {
            const probe = try self.compileMatcher(where, matcher_text);
            if (probe == null) return;
            var compiled = probe.?;
            compiled.deinit(self.alloc);
        }

        const handlers = value.object.get("hooks") orelse {
            try self.report(where, "a hook group needs a \"hooks\" list");
            return;
        };
        if (handlers != .array) {
            try self.report(where, "a hook group needs a \"hooks\" list");
            return;
        }

        try self.reportUnknownKeys(where, value.object.keys(), &isKnownGroupKey);

        for (handlers.array.items, 0..) |handler, handler_index| {
            const handler_path = try self.alloc.print("{s}.hooks[{d}]", .{ where, handler_index });
            defer self.alloc.free(handler_path);
            try self.readHandler(handler, name, layer, matcher_text, handler_path);
        }
    }

    fn compileMatcher(self: *Builder, where: []const u8, matcher_text: []const u8) std.mem.Allocator.Error!?match.Matcher {
        if (match.compile(self.alloc, matcher_text)) |compiled| {
            return compiled;
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidMatcher => {
                try self.reportParts(where, "matcher \"", matcher_text, "\" is not valid");
                return null;
            },
            error.MatcherTooLong => {
                try self.report(where, comptime std.fmt.comptimePrint("matcher is longer than {d} bytes", .{limits.matcher_bytes}));
                return null;
            },
        }
    }

    fn readHandler(
        self: *Builder,
        value: std.json.Value,
        name: event.EventName,
        layer: Layer,
        matcher_text: []const u8,
        where: []const u8,
    ) std.mem.Allocator.Error!void {
        if (self.hooks.items.len >= limits.hooks_per_file) {
            if (!self.capped) {
                self.capped = true;
                try self.report(where, comptime std.fmt.comptimePrint("this file has more than {d} hooks; fx reads the first {d}", .{
                    limits.hooks_per_file,
                    limits.hooks_per_file,
                }));
            }
            return;
        }

        if (value != .object) {
            try self.report(where, "a hook must be an object");
            return;
        }

        const type_value = value.object.get("type") orelse {
            try self.report(where, "type must be \"command\"");
            return;
        };
        if (type_value != .string) {
            try self.report(where, "type must be \"command\"");
            return;
        }
        const type_text = type_value.string;
        if (!std.mem.eql(u8, type_text, "command")) {
            if (std.mem.eql(u8, type_text, "http") or std.mem.eql(u8, type_text, "prompt") or
                std.mem.eql(u8, type_text, "agent") or std.mem.eql(u8, type_text, "mcp_tool"))
            {
                try self.reportParts(where, "type \"", type_text, "\" is not supported yet");
            } else {
                try self.report(where, "type must be \"command\"");
            }
            return;
        }

        var command: ?Command = null;
        defer {
            if (command) |held| freeCommand(self.alloc, held);
        }

        const command_value = value.object.get("command") orelse {
            try self.report(where, "command must be a non-empty string or a list of strings");
            return;
        };
        switch (command_value) {
            .string => |text| {
                if (text.len == 0) {
                    try self.report(where, "command must be a non-empty string or a list of strings");
                    return;
                }
                command = Command{ .shell = try self.alloc.dupe(u8, text) };
            },
            .array => |array| {
                const built = try self.stringList(array.items);
                if (built) |items| {
                    command = Command{ .argv = items };
                } else {
                    try self.report(where, "command must be a non-empty string or a list of strings");
                    return;
                }
            },
            else => {
                try self.report(where, "command must be a non-empty string or a list of strings");
                return;
            },
        }

        if (value.object.get("args")) |args_value| {
            if (args_value != .array) {
                try self.report(where, "args must be a list of strings");
                return;
            }
            for (args_value.array.items) |item| {
                switch (item) {
                    .string => {},
                    else => {
                        try self.report(where, "args must be a list of strings");
                        return;
                    },
                }
            }
            switch (command.?) {
                .argv => {
                    try self.report(where, "args needs a command string");
                    return;
                },
                .shell => |text| {
                    var list: std.ArrayList([]u8) = .empty;
                    errdefer {
                        for (list.items) |item| self.alloc.free(item);
                        list.deinit(self.alloc);
                    }
                    try self.appendCopy(&list, text);
                    for (args_value.array.items) |item| try self.appendCopy(&list, item.string);
                    const items = try list.toOwnedSlice(self.alloc);
                    freeCommand(self.alloc, command.?);
                    command = Command{ .argv = items };
                },
            }
        }

        var timeout_ms: u32 = limits.default_timeout_ms;
        if (value.object.get("timeout")) |timeout_value| {
            const seconds: f64 = switch (timeout_value) {
                .integer => |count| @floatFromInt(count),
                .float => |count| count,
                else => {
                    try self.report(where, "timeout must be a number of seconds above 0");
                    return;
                },
            };
            if (!(seconds > 0)) {
                try self.report(where, "timeout must be a number of seconds above 0");
                return;
            }
            const scaled = @round(seconds * @as(f64, ms_per_second));
            if (scaled > @as(f64, @floatFromInt(limits.max_timeout_ms))) {
                timeout_ms = limits.max_timeout_ms;
                try self.report(where, comptime std.fmt.comptimePrint("timeout is above {d} seconds; fx uses {d}", .{
                    limits.max_timeout_ms / ms_per_second,
                    limits.max_timeout_ms / ms_per_second,
                }));
            } else if (scaled < 1.0) {
                timeout_ms = 1;
            } else {
                timeout_ms = @intFromFloat(scaled);
            }
        }

        var on_failure: answer.OnFailure = .proceed;
        {
            var found: ?answer.OnFailure = null;
            for ([_][]const u8{ "on_failure", "onFailure" }) |key| {
                const raw = value.object.get(key) orelse continue;
                if (raw != .string) {
                    try self.report(where, "on_failure must be \"block\" or \"continue\"");
                    return;
                }
                const decided: answer.OnFailure = if (std.mem.eql(u8, raw.string, "block"))
                    .block
                else if (std.mem.eql(u8, raw.string, "continue") or std.mem.eql(u8, raw.string, "proceed"))
                    .proceed
                else {
                    try self.report(where, "on_failure must be \"block\" or \"continue\"");
                    return;
                };
                if (found) |earlier| {
                    if (earlier != decided) {
                        try self.report(where, "on_failure and onFailure disagree");
                        return;
                    }
                } else {
                    found = decided;
                }
            }
            if (found) |decided| on_failure = decided;
        }

        if (value.object.get("async")) |async_value| {
            switch (async_value) {
                .bool => |is_async| {
                    if (is_async) {
                        try self.report(where, "async hooks are not supported yet; this hook runs and fx waits for it");
                    }
                },
                else => {},
            }
        }

        var explicit_id: ?[]const u8 = null;
        if (value.object.get("id")) |id_value| {
            if (id_value != .string or !validId(id_value.string)) {
                try self.report(where, comptime std.fmt.comptimePrint("id must be 1 to {d} letters, digits, dots, dashes, or underscores", .{limits.hook_id_bytes}));
                return;
            }
            explicit_id = id_value.string;
        }

        try self.reportUnknownKeys(where, value.object.keys(), &isKnownHandlerKey);

        const hash = hashOf(name, matcher_text, command.?, timeout_ms, on_failure);

        var id_owned: ?[]u8 = null;
        var text_owned: ?[]u8 = null;
        var where_owned: ?[]u8 = null;
        var hook_matcher: ?match.Matcher = null;
        defer {
            if (id_owned) |text| self.alloc.free(text);
            if (text_owned) |text| self.alloc.free(text);
            if (where_owned) |text| self.alloc.free(text);
            if (hook_matcher) |*held| held.deinit(self.alloc);
        }

        const id_default = defaultId(hash);
        id_owned = if (explicit_id) |given|
            try self.alloc.dupe(u8, given)
        else
            try self.alloc.dupe(u8, &id_default);

        for (self.hooks.items) |existing| {
            if (!std.mem.eql(u8, existing.id, id_owned.?)) continue;
            try self.reportParts(where, "id \"", id_owned.?, "\" is used twice; this hook is skipped");
            return;
        }

        hook_matcher = try self.compileMatcher(where, matcher_text);
        if (hook_matcher == null) return;
        text_owned = try self.alloc.dupe(u8, matcher_text);
        where_owned = try self.alloc.dupe(u8, where);

        try self.hooks.append(self.alloc, .{
            .id = id_owned.?,
            .event = name,
            .matcher_text = text_owned.?,
            .matcher = hook_matcher.?,
            .command = command.?,
            .timeout_ms = timeout_ms,
            .on_failure = on_failure,
            .layer = layer,
            .hash = hash,
            .where = where_owned.?,
        });
        id_owned = null;
        text_owned = null;
        where_owned = null;
        hook_matcher = null;
        command = null;
    }

    fn stringList(self: *Builder, items: []const std.json.Value) std.mem.Allocator.Error!?[][]u8 {
        if (items.len == 0) return null;
        for (items) |item| {
            switch (item) {
                .string => |text| if (text.len == 0) return null,
                else => return null,
            }
        }
        var list: std.ArrayList([]u8) = .empty;
        errdefer {
            for (list.items) |text| self.alloc.free(text);
            list.deinit(self.alloc);
        }
        for (items) |item| try self.appendCopy(&list, item.string);
        return try list.toOwnedSlice(self.alloc);
    }

    fn appendCopy(self: *Builder, list: *std.ArrayList([]u8), text: []const u8) std.mem.Allocator.Error!void {
        const copy = try self.alloc.dupe(u8, text);
        list.append(self.alloc, copy) catch |err| {
            self.alloc.free(copy);
            return err;
        };
    }
};

const ms_per_second = 1000;

const max_u32_digits = 10;

fn hashOf(
    name: event.EventName,
    matcher_text: []const u8,
    command: Command,
    timeout_ms: u32,
    on_failure: answer.OnFailure,
) [std.crypto.hash.sha2.Sha256.digest_length]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    const zero = [_]u8{0};

    hasher.update(name.fileName());
    hasher.update(&zero);
    hasher.update(matcher_text);
    hasher.update(&zero);
    switch (command) {
        .shell => |text| {
            hasher.update("shell");
            hasher.update(&zero);
            hasher.update(text);
            hasher.update(&zero);
        },
        .argv => |items| {
            hasher.update("argv");
            hasher.update(&zero);
            for (items) |item| {
                hasher.update(item);
                hasher.update(&zero);
            }
        },
    }
    var timeout_text: [max_u32_digits]u8 = undefined;
    const timeout_slice = std.mem.print(&timeout_text, "{d}", .{timeout_ms}) catch unreachable;
    hasher.update(timeout_slice);
    hasher.update(&zero);
    hasher.update(if (on_failure == .block) "block" else "proceed");

    var hash: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    hasher.final(&hash);
    return hash;
}
