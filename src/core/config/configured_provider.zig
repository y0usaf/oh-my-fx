const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const request_fragment = @import("request_fragment.zig");
const mod_program = @import("../shared/mod_program.zig");
const durable_model = @import("../shared/durable_model.zig");
const Allocator = std.mem.Allocator;

pub const max_providers = 32;
const max_models = 256;
pub const max_id_bytes = 64;
pub const max_model_bytes = durable_model.max_bytes;
const max_url_bytes = 2048;
const max_env_bytes = 128;
const max_json_bytes = 1024 * 1024;
pub const max_effort_levels = 16;
const max_effort_name_bytes = 64;
const max_headers = 16;
pub const max_header_name_bytes = 64;
const max_command_args = 16;
const max_command_arg_bytes = 1024;
pub const max_timeout_ms = 24 * 60 * 60 * 1000;

pub const ParseError = Allocator.Error || error{
    InvalidJson,
    DuplicateField,
    LimitExceeded,
    InvalidObject,
    UnknownField,
    MissingField,
    InvalidProviderId,
    ReservedProviderId,
    InvalidProtocol,
    InvalidBaseUrl,
    InsecureBaseUrl,
    InvalidAuth,
    InvalidEnvironmentName,
    InvalidToolChoiceMode,
    InvalidModelId,
    InvalidModelMetadata,
    InvalidRequestFields,
    ReservedRequestField,
    InvalidEffortLevel,
    InvalidHeader,
    InvalidHeaderName,
    ReservedHeader,
    InvalidTimeout,
    InvalidConnectionOption,
};

pub const Protocol = enum {
    @"openai-chat-completions",
    @"openai-responses",
    @"anthropic-messages",

    pub fn request_path(self: Protocol) []const u8 {
        return switch (self) {
            .@"openai-chat-completions" => "/chat/completions",
            .@"openai-responses" => "/responses",
            .@"anthropic-messages" => "/messages",
        };
    }

    pub fn owned_request_fields(self: Protocol) []const []const u8 {
        return switch (self) {
            .@"openai-chat-completions" => &.{ "model", "messages", "stream", "stream_options", "tools", "tool_choice", "parallel_tool_calls", "max_tokens", "max_completion_tokens", "response_format" },
            .@"openai-responses" => &.{ "model", "input", "instructions", "stream", "store", "tools", "tool_choice", "parallel_tool_calls", "max_output_tokens", "include", "text" },
            .@"anthropic-messages" => &.{ "model", "messages", "system", "stream", "tools", "tool_choice", "max_tokens" },
        };
    }
};

pub const ToolChoiceMode = enum { omit, send };

pub const OutputLimitField = enum { max_tokens, max_completion_tokens };

pub const Auth = union(enum) {
    none,
    bearer: []const u8,
    command: []const []const u8,
};

pub const Header = struct {
    name: []const u8,
    env: []const u8,
};

pub const Timeouts = struct {
    connect_ms: ?u32 = null,
    first_response_ms: ?u32 = null,
    stall_ms: ?u32 = null,
};

pub const EffortLevel = struct {
    name: []const u8,
    fields: request_fragment.Fragment,
};

pub const ModelMetadata = struct {
    id: []const u8,
    context_window: ?u32 = null,
    max_output_tokens: ?u32 = null,
    supports_tool_use: ?bool = null,
    supports_vision: ?bool = null,
    output_limit_field: ?OutputLimitField = null,
    request: ?request_fragment.Fragment = null,
    reasoning_efforts: ?[]const EffortLevel = null,

    pub fn effort(self: *const ModelMetadata, name: []const u8) ?*const EffortLevel {
        const levels = self.reasoning_efforts orelse return null;
        for (levels) |*level| {
            if (std.mem.eql(u8, level.name, name)) return level;
        }
        return null;
    }
};

pub fn firstDeclaredModel(def: *const Definition) ?[]const u8 {
    for (def.model_metadata) |metadata| {
        if (metadata.id.len > 0) return metadata.id;
    }
    return null;
}

pub const Definition = struct {
    id: []const u8,
    protocol: Protocol,
    base_url: []const u8,
    auth: Auth,
    tool_choice_mode: ToolChoiceMode = .omit,
    reviewer_model: ?[]const u8 = null,
    title_model: ?[]const u8 = null,
    vision_model: ?[]const u8 = null,
    headers: []const Header = &.{},
    timeouts: Timeouts = .{},
    fetch_models: bool = false,
    model_defaults: ?ModelMetadata = null,
    model_metadata: []const ModelMetadata = &.{},
    working_dir: ?[]const u8 = null,
    mod_name: ?[]const u8 = null,

    pub fn chat_url(self: Definition, alloc: Allocator) Allocator.Error![]u8 {
        return std.mem.concat(alloc, u8, &.{ self.base_url, "/chat/completions" });
    }

    pub fn request_url(self: Definition, alloc: Allocator) Allocator.Error![]u8 {
        return std.mem.concat(alloc, u8, &.{ self.base_url, self.protocol.request_path() });
    }

    pub fn models_url(self: Definition, alloc: Allocator) Allocator.Error![]u8 {
        return std.mem.concat(alloc, u8, &.{ self.base_url, "/models" });
    }

    pub fn model(self: Definition, id: []const u8) ?*const ModelMetadata {
        if (id.len > max_model_bytes) return null;
        for (self.model_metadata) |*metadata| {
            if (std.mem.eql(u8, metadata.id, id)) return metadata;
        }
        return null;
    }

    pub fn metadata_for(self: Definition, id: []const u8) ?ModelMetadata {
        if (id.len > max_model_bytes) return null;
        const declared = self.model(id);
        const defaults = self.model_defaults orelse return if (declared) |metadata| metadata.* else null;
        var merged: ModelMetadata = if (declared) |metadata| metadata.* else .{ .id = id };
        inline for (@typeInfo(ModelMetadata).@"struct".field_names) |name| {
            if (comptime !std.mem.eql(u8, name, "id")) {
                if (@field(merged, name) == null) @field(merged, name) = @field(defaults, name);
            }
        }
        return merged;
    }

    pub fn binding_identity(self: Definition) [32]u8 {
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        hash.update("fx-configured-provider-v1");
        hash_part(&hash, self.id);
        hash_part(&hash, @tagName(self.protocol));
        hash_part(&hash, self.base_url);
        hash_part(&hash, @tagName(self.auth));
        switch (self.auth) {
            .none => {},
            .bearer => |env| hash_part(&hash, env),
            .command => |argv| {
                var count: [4]u8 = undefined;
                std.mem.writeInt(u32, &count, @intCast(argv.len), .little);
                hash.update(&count);
                for (argv) |arg| hash_part(&hash, arg);
            },
        }
        if (self.working_dir) |dir| hash_part(&hash, dir);
        return hash.finalResult();
    }
};

pub const ModSource = struct {
    name: []const u8,
    dir: []const u8,
};

pub const FailurePath = struct {
    bytes: [max_bytes]u8 = undefined,
    len: usize = 0,
    starts: [max_depth]usize = undefined,
    depth: usize = 0,

    const max_depth = 8;
    const max_key_bytes = 48;
    const cut_mark = "…";
    const max_bytes = max_depth * (max_key_bytes + cut_mark.len + 3);

    pub fn text(self: *const FailurePath) []const u8 {
        return self.bytes[0..self.len];
    }

    fn push(self: *FailurePath, key: []const u8) void {
        if (self.depth < max_depth) self.starts[self.depth] = self.len;
        self.depth += 1;
        if (self.depth > max_depth) return;
        if (self.depth > 1) self.append(".");
        const plain = key.len > 0 and for (key) |byte| {
            if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '-') break false;
        } else true;
        if (!plain) self.append("\"");
        var end = @min(key.len, max_key_bytes);
        while (end < key.len and end > 0 and key[end] & 0xC0 == 0x80) end -= 1;
        for (key[0..end]) |byte| self.append(&.{if (byte < 0x20 or byte == 0x7f) '?' else byte});
        if (end < key.len) self.append(cut_mark);
        if (!plain) self.append("\"");
    }

    fn pop(self: *FailurePath) void {
        self.depth -= 1;
        if (self.depth < max_depth) self.len = self.starts[self.depth];
    }

    fn append(self: *FailurePath, part: []const u8) void {
        const room = @min(part.len, self.bytes.len - self.len);
        @memcpy(self.bytes[self.len..][0..room], part[0..room]);
        self.len += room;
    }
};

fn enter(at: ?*FailurePath, key: []const u8) void {
    if (at) |path| path.push(key);
}

fn leave(at: ?*FailurePath) void {
    if (at) |path| path.pop();
}

const reserved_provider_advice = "gateway, google, codex, and grok are fx's own providers; give the connection another name";

pub fn failure_advice(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.ReservedRequestField => "fx writes this field itself; remove it",
        error.ReservedHeader => "fx sets this header itself; remove it",
        error.InvalidHeader => "a header's value is {\"env\": \"VARIABLE\"}, the environment variable that holds it",
        error.InvalidHeaderName => "a header's name uses letters, digits, and !#$%&'*+-.^_`|~",
        error.DuplicateField => "another key here names the same thing, perhaps in other letter case; keep one",
        error.InvalidTimeout => "a timeout is a whole number of milliseconds from 1 to 86400000",
        error.InvalidEffortLevel => "an effort level's name uses letters, digits, -, _, and ., and is not auto, adaptive, or default",
        error.UnknownField => "fx doesn't know this field; check its spelling or remove it",
        error.MissingField => "this field is required; add it",
        error.InvalidObject => "this must be a JSON object",
        error.InvalidProtocol => "the protocol is openai-chat-completions, openai-responses, or anthropic-messages",
        error.InvalidBaseUrl => "base_url is an http or https URL with no user, query, or fragment",
        error.InsecureBaseUrl => "base_url uses https, or http only for localhost, 127.0.0.1, or [::1]",
        error.InvalidAuth => "auth is {\"type\": \"none\"}, {\"type\": \"bearer\", \"env\": \"VARIABLE\"}, or {\"type\": \"command\", \"command\": [\"program\", \"argument\"]} where program is a bare name or an absolute path",
        error.InvalidEnvironmentName => "a variable's name uses letters, digits, and _, and does not start with a digit",
        error.InvalidProviderId => "a connection's name starts with a letter and uses letters, digits, _, and -",
        error.ReservedProviderId => reserved_provider_advice,
        error.InvalidToolChoiceMode => "tool_choice_mode is omit or send",
        error.InvalidConnectionOption => "this is true or false",
        error.InvalidModelId => "a model id is text with no control characters and no spaces at either end",
        error.InvalidModelMetadata => "fx can't use this value; fx.sh/docs/configure-fx/custom-model-connections lists each field",
        error.InvalidRequestFields => "request fields are a JSON object with non-empty keys, nested at most 16 deep",
        error.LimitExceeded => "this is over fx's limit; make it shorter, or use fewer entries",
        else => null,
    };
}

pub fn mod_failure_advice(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.InvalidAuth => "auth is {\"type\": \"none\"}, {\"type\": \"bearer\", \"env\": \"VARIABLE\"}, or {\"type\": \"command\", \"command\": [\"program\", \"argument\"]}; a mod's program must stay inside the mod",
        else => failure_advice(err),
    };
}

pub const max_header_value_bytes = 16 * 1024;

pub const HeaderValue = enum { usable, unset, empty, too_long, unsendable };

pub fn header_value(value: ?[]const u8) HeaderValue {
    const present = value orelse return .unset;
    if (present.len == 0) return .empty;
    if (present.len > max_header_value_bytes) return .too_long;
    for (present) |byte| {
        if (byte < 0x20 or byte == 0x7f) return .unsendable;
    }
    return .usable;
}

pub const Registry = struct {
    definitions: []const Definition = &.{},
    warnings: []const []const u8 = &.{},
    arena: ?*std.heap.ArenaAllocator = null,

    pub fn parse(alloc: Allocator, providers: std.json.Value) ParseError!Registry {
        return parse_located(alloc, providers, null);
    }

    pub fn parse_located(alloc: Allocator, providers: std.json.Value, at: ?*FailurePath) ParseError!Registry {
        return parse_located_impl(alloc, providers, at, null);
    }

    pub fn parse_located_for_mod(
        alloc: Allocator,
        providers: std.json.Value,
        at: ?*FailurePath,
        mod_source: ModSource,
    ) ParseError!Registry {
        return parse_located_impl(alloc, providers, at, mod_source);
    }

    pub fn parse_definitions_for_mod(
        owned: Allocator,
        providers: std.json.Value,
        at: ?*FailurePath,
        mod_source: ModSource,
    ) ParseError![]const Definition {
        if (providers != .object) return error.InvalidObject;
        if (providers.object.count() > max_providers) return error.LimitExceeded;
        const definitions = try owned.alloc(Definition, providers.object.count());
        var iterator = providers.object.iterator();
        var index: usize = 0;
        while (iterator.next()) |entry| : (index += 1) {
            enter(at, entry.key_ptr.*);
            definitions[index] = try parse_definition(owned, entry.key_ptr.*, entry.value_ptr.*, at, mod_source);
            leave(at);
        }
        return definitions;
    }

    fn parse_located_impl(
        alloc: Allocator,
        providers: std.json.Value,
        at: ?*FailurePath,
        mod_source: ?ModSource,
    ) ParseError!Registry {
        if (providers != .object) return error.InvalidObject;
        if (providers.object.count() > max_providers) return error.LimitExceeded;
        const arena = try alloc.create(std.heap.ArenaAllocator);
        arena.* = .init(alloc);
        errdefer {
            arena.deinit();
            alloc.destroy(arena);
        }
        const owned = arena.allocator();
        const definitions_buf = try owned.alloc(Definition, providers.object.count());
        var warnings_list: std.ArrayList([]const u8) = .empty;
        var iterator = providers.object.iterator();
        var index: usize = 0;
        while (iterator.next()) |entry| {
            if (mod_source == null) {
                if (late_reserved_name(entry.key_ptr.*)) |reserved| {
                    const warning = try fmt_rt.allocPrint(
                        owned,
                        "providers.{s}: {s} is now fx's own provider; rename this connection to keep using it",
                        .{ entry.key_ptr.*, reserved },
                    );
                    try warnings_list.append(owned, warning);
                    continue;
                }
            }
            enter(at, entry.key_ptr.*);
            definitions_buf[index] = try parse_definition(owned, entry.key_ptr.*, entry.value_ptr.*, at, mod_source);
            leave(at);
            index += 1;
        }
        return .{
            .definitions = definitions_buf[0..index],
            .warnings = warnings_list.items,
            .arena = arena,
        };
    }

    pub fn parse_json(alloc: Allocator, json: []const u8) ParseError!Registry {
        if (json.len > max_json_bytes) return error.LimitExceeded;
        var parsed = std.json.parseFromSlice(std.json.Value, alloc, json, .{
            .duplicate_field_behavior = .@"error",
            .max_value_len = max_url_bytes,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.DuplicateField => return error.DuplicateField,
            error.ValueTooLong => return error.LimitExceeded,
            else => return error.InvalidJson,
        };
        defer parsed.deinit();
        return parse(alloc, parsed.value);
    }

    pub fn deinit(self: *Registry, alloc: Allocator) void {
        if (self.arena) |arena| {
            arena.deinit();
            alloc.destroy(arena);
        }
        self.* = .{};
    }

    pub fn get(self: Registry, id: []const u8) ?*const Definition {
        if (id.len > max_id_bytes) return null;
        for (self.definitions) |*definition| {
            if (std.mem.eql(u8, definition.id, id)) return definition;
        }
        return null;
    }
};

fn parse_definition(owned: Allocator, id: []const u8, value: std.json.Value, at: ?*FailurePath, mod_source: ?ModSource) ParseError!Definition {
    try validate_id(id);
    if (mod_source != null and is_late_reserved_id(id)) return error.ReservedProviderId;
    try check_fields(value, &.{ "protocol", "base_url", "auth", "tool_choice_mode", "reviewer_model", "title_model", "vision_model", "headers", "timeouts", "fetch_models", "model_defaults", "model_metadata" }, at);
    enter(at, "protocol");
    const protocol_name = try required(value, "protocol");
    if (protocol_name != .string) return error.InvalidProtocol;
    const protocol = std.meta.stringToEnum(Protocol, protocol_name.string) orelse return error.InvalidProtocol;
    leave(at);
    enter(at, "base_url");
    const url = try required(value, "base_url");
    if (url != .string) return error.InvalidBaseUrl;
    const normalized = try validate_url(url.string);
    leave(at);
    enter(at, "auth");
    const auth = try parse_auth(owned, try required(value, "auth"), at, if (mod_source) |src| src.dir else null);
    leave(at);
    var mode: ToolChoiceMode = .omit;
    if (value.object.get("tool_choice_mode")) |choice| {
        enter(at, "tool_choice_mode");
        if (choice != .string) return error.InvalidToolChoiceMode;
        mode = if (std.mem.eql(u8, choice.string, "omit")) .omit else if (std.mem.eql(u8, choice.string, "send")) .send else return error.InvalidToolChoiceMode;
        leave(at);
    }
    var fetch_models = false;
    if (value.object.get("fetch_models")) |fetch| {
        enter(at, "fetch_models");
        if (fetch != .bool) return error.InvalidConnectionOption;
        fetch_models = fetch.bool;
        leave(at);
    }
    const reviewer_model = try optional_model(owned, value, "reviewer_model", at);
    const title_model = try optional_model(owned, value, "title_model", at);
    const vision_model = try optional_model(owned, value, "vision_model", at);
    const headers = if (value.object.get("headers")) |headers| try parse_headers(owned, headers, at) else &.{};
    const timeouts = if (value.object.get("timeouts")) |timeouts| try parse_timeouts(timeouts, at) else Timeouts{};
    var model_defaults: ?ModelMetadata = null;
    if (value.object.get("model_defaults")) |defaults| {
        enter(at, "model_defaults");
        model_defaults = try parse_model(owned, protocol, "", defaults, at);
        leave(at);
    }
    const model_metadata = if (value.object.get("model_metadata")) |metadata| try parse_metadata(owned, protocol, metadata, at) else &.{};
    return .{
        .id = try owned.dupe(u8, id),
        .protocol = protocol,
        .base_url = try owned.dupe(u8, normalized),
        .auth = auth,
        .tool_choice_mode = mode,
        .reviewer_model = reviewer_model,
        .title_model = title_model,
        .vision_model = vision_model,
        .headers = headers,
        .timeouts = timeouts,
        .fetch_models = fetch_models,
        .model_defaults = model_defaults,
        .model_metadata = model_metadata,
        .working_dir = if (mod_source) |src| try owned.dupe(u8, src.dir) else null,
        .mod_name = if (mod_source) |src| try owned.dupe(u8, src.name) else null,
    };
}

fn optional_model(owned: Allocator, parent: std.json.Value, key: []const u8, at: ?*FailurePath) ParseError!?[]const u8 {
    const present = parent.object.get(key) orelse return null;
    enter(at, key);
    if (present != .string) return error.InvalidModelId;
    try validate_model_id(present.string);
    leave(at);
    return try owned.dupe(u8, present.string);
}

fn parse_auth(owned: Allocator, value: std.json.Value, at: ?*FailurePath, mod_dir: ?[]const u8) ParseError!Auth {
    try check_fields(value, &.{ "type", "env", "command" }, at);
    const kind = try required(value, "type");
    if (kind != .string) return error.InvalidAuth;
    if (std.mem.eql(u8, kind.string, "none")) {
        if (value.object.contains("env") or value.object.contains("command")) return error.InvalidAuth;
        return .none;
    }
    if (std.mem.eql(u8, kind.string, "bearer")) {
        if (value.object.contains("command")) return error.InvalidAuth;
        enter(at, "env");
        const env = try environment_name(try required(value, "env"));
        leave(at);
        return .{ .bearer = try owned.dupe(u8, env) };
    }
    if (std.mem.eql(u8, kind.string, "command")) {
        if (value.object.contains("env")) return error.InvalidAuth;
        enter(at, "command");
        const argv = try command_argv(owned, try required(value, "command"), mod_dir);
        leave(at);
        return .{ .command = argv };
    }
    return error.InvalidAuth;
}

fn command_argv(owned: Allocator, value: std.json.Value, mod_dir: ?[]const u8) ParseError![]const []const u8 {
    if (value != .array) return error.InvalidAuth;
    const items = value.array.items;
    if (items.len == 0) return error.InvalidAuth;
    if (items.len > max_command_args) return error.LimitExceeded;
    const argv = try owned.alloc([]const u8, items.len);
    for (items, 0..) |item, index| argv[index] = try command_arg(owned, item, index == 0, mod_dir);
    return argv;
}

fn command_arg(owned: Allocator, value: std.json.Value, is_program: bool, mod_dir: ?[]const u8) ParseError![]const u8 {
    if (value != .string) return error.InvalidAuth;
    const arg = value.string;
    if (arg.len == 0) return error.InvalidAuth;
    if (arg.len > max_command_arg_bytes) return error.LimitExceeded;
    if (is_program) {
        return mod_program.resolve(owned, arg, mod_dir) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.InvalidProgram => error.InvalidAuth,
            error.PathTooLong => error.LimitExceeded,
        };
    }
    if (std.mem.findScalar(u8, arg, 0) != null) return error.InvalidAuth;
    return owned.dupe(u8, arg);
}

fn environment_name(value: std.json.Value) ParseError![]const u8 {
    if (value != .string) return error.InvalidEnvironmentName;
    const env = value.string;
    if (env.len > max_env_bytes) return error.LimitExceeded;
    if (env.len == 0 or (!std.ascii.isAlphabetic(env[0]) and env[0] != '_')) return error.InvalidEnvironmentName;
    for (env) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '_') return error.InvalidEnvironmentName;
    }
    return env;
}

const reserved_headers = [_][]const u8{ "authorization", "content-type", "content-length", "host", "accept", "accept-encoding", "user-agent", "connection", "transfer-encoding" };

pub fn is_reserved_header(name: []const u8) bool {
    for (reserved_headers) |reserved| {
        if (std.ascii.eqlIgnoreCase(name, reserved)) return true;
    }
    return false;
}

fn parse_headers(owned: Allocator, value: std.json.Value, at: ?*FailurePath) ParseError![]const Header {
    enter(at, "headers");
    if (value != .object) return error.InvalidObject;
    if (value.object.count() > max_headers) return error.LimitExceeded;
    const headers = try owned.alloc(Header, value.object.count());
    var iterator = value.object.iterator();
    var index: usize = 0;
    while (iterator.next()) |entry| : (index += 1) {
        const name = entry.key_ptr.*;
        enter(at, name);
        if (name.len > max_header_name_bytes) return error.LimitExceeded;
        if (name.len == 0) return error.InvalidHeaderName;
        for (name) |byte| {
            if (!std.ascii.isAlphanumeric(byte) and std.mem.findScalar(u8, "!#$%&'*+-.^_`|~", byte) == null) return error.InvalidHeaderName;
        }
        if (is_reserved_header(name)) return error.ReservedHeader;
        for (headers[0..index]) |earlier| {
            if (std.ascii.eqlIgnoreCase(earlier.name, name)) return error.DuplicateField;
        }
        const slot = entry.value_ptr.*;
        if (slot != .object) return error.InvalidHeader;
        try check_fields(slot, &.{"env"}, at);
        enter(at, "env");
        const env = try environment_name(try required(slot, "env"));
        leave(at);
        headers[index] = .{
            .name = try owned.dupe(u8, name),
            .env = try owned.dupe(u8, env),
        };
        leave(at);
    }
    leave(at);
    return headers;
}

fn parse_timeouts(value: std.json.Value, at: ?*FailurePath) ParseError!Timeouts {
    enter(at, "timeouts");
    if (value != .object) return error.InvalidObject;
    try check_fields(value, &.{ "connect_ms", "first_response_ms", "stall_ms" }, at);
    const timeouts: Timeouts = .{
        .connect_ms = try timeout(value, "connect_ms", at),
        .first_response_ms = try timeout(value, "first_response_ms", at),
        .stall_ms = try timeout(value, "stall_ms", at),
    };
    leave(at);
    return timeouts;
}

fn timeout(parent: std.json.Value, key: []const u8, at: ?*FailurePath) ParseError!?u32 {
    const present = parent.object.get(key) orelse return null;
    enter(at, key);
    if (present != .integer or present.integer <= 0 or present.integer > max_timeout_ms) return error.InvalidTimeout;
    leave(at);
    return @intCast(present.integer);
}

fn parse_metadata(owned: Allocator, protocol: Protocol, value: std.json.Value, at: ?*FailurePath) ParseError![]const ModelMetadata {
    enter(at, "model_metadata");
    if (value != .object) return error.InvalidObject;
    if (value.object.count() > max_models) return error.LimitExceeded;
    const models = try owned.alloc(ModelMetadata, value.object.count());
    var iterator = value.object.iterator();
    var index: usize = 0;
    while (iterator.next()) |entry| : (index += 1) {
        enter(at, entry.key_ptr.*);
        try validate_model_id(entry.key_ptr.*);
        models[index] = try parse_model(owned, protocol, entry.key_ptr.*, entry.value_ptr.*, at);
        leave(at);
    }
    leave(at);
    return models;
}

fn parse_model(owned: Allocator, protocol: Protocol, id: []const u8, metadata: std.json.Value, at: ?*FailurePath) ParseError!ModelMetadata {
    try check_fields(metadata, &.{ "context_window", "max_output_tokens", "supports_tool_use", "supports_vision", "output_limit_field", "request", "reasoning_efforts" }, at);
    const context = try positive_limit(metadata, "context_window", at);
    const output = try positive_limit(metadata, "max_output_tokens", at);
    if (context != null and output != null and output.? >= context.?) {
        enter(at, "max_output_tokens");
        return error.InvalidModelMetadata;
    }
    var limit_field: ?OutputLimitField = null;
    if (metadata.object.get("output_limit_field")) |field| {
        enter(at, "output_limit_field");
        if (protocol != .@"openai-chat-completions" or field != .string) return error.InvalidModelMetadata;
        limit_field = std.meta.stringToEnum(OutputLimitField, field.string) orelse return error.InvalidModelMetadata;
        leave(at);
    }
    const fx_fields = protocol.owned_request_fields();
    var request: ?request_fragment.Fragment = null;
    if (metadata.object.get("request")) |fields| {
        enter(at, "request");
        request = try parse_fragment(owned, fields, fx_fields, at);
        leave(at);
    }
    var efforts: ?[]const EffortLevel = null;
    if (metadata.object.get("reasoning_efforts")) |levels| {
        enter(at, "reasoning_efforts");
        efforts = try parse_efforts(owned, levels, fx_fields, at);
        leave(at);
    }
    return .{
        .id = try owned.dupe(u8, id),
        .context_window = context,
        .max_output_tokens = output,
        .supports_tool_use = try optional_bool(metadata, "supports_tool_use", at),
        .supports_vision = try optional_bool(metadata, "supports_vision", at),
        .output_limit_field = limit_field,
        .request = request,
        .reasoning_efforts = efforts,
    };
}

fn parse_efforts(owned: Allocator, value: std.json.Value, fx_fields: []const []const u8, at: ?*FailurePath) ParseError![]const EffortLevel {
    if (value != .object) return error.InvalidObject;
    if (value.object.count() > max_effort_levels) return error.LimitExceeded;
    const levels = try owned.alloc(EffortLevel, value.object.count());
    var iterator = value.object.iterator();
    var index: usize = 0;
    while (iterator.next()) |entry| : (index += 1) {
        enter(at, entry.key_ptr.*);
        try validate_effort_name(entry.key_ptr.*);
        levels[index] = .{
            .name = try owned.dupe(u8, entry.key_ptr.*),
            .fields = try parse_fragment(owned, entry.value_ptr.*, fx_fields, at),
        };
        leave(at);
    }
    return levels;
}

fn parse_fragment(owned: Allocator, value: std.json.Value, fx_fields: []const []const u8, at: ?*FailurePath) ParseError!request_fragment.Fragment {
    var refused: ?[]const u8 = null;
    return request_fragment.parseReporting(owned, value, fx_fields, &refused) catch |err| {
        if (refused) |key| enter(at, key);
        return err;
    };
}

fn validate_effort_name(name: []const u8) error{ LimitExceeded, InvalidEffortLevel }!void {
    if (name.len > max_effort_name_bytes) return error.LimitExceeded;
    if (name.len == 0) return error.InvalidEffortLevel;
    for (name) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_' and byte != '.') return error.InvalidEffortLevel;
    }
    for ([_][]const u8{ "auto", "adaptive", "default" }) |unset| {
        if (std.ascii.eqlIgnoreCase(name, unset)) return error.InvalidEffortLevel;
    }
}

fn positive_limit(parent: std.json.Value, key: []const u8, at: ?*FailurePath) ParseError!?u32 {
    const present = parent.object.get(key) orelse return null;
    enter(at, key);
    if (present != .integer or present.integer <= 0 or present.integer > std.math.maxInt(u32)) return error.InvalidModelMetadata;
    leave(at);
    return @intCast(present.integer);
}

fn optional_bool(parent: std.json.Value, key: []const u8, at: ?*FailurePath) ParseError!?bool {
    const present = parent.object.get(key) orelse return null;
    enter(at, key);
    if (present != .bool) return error.InvalidModelMetadata;
    leave(at);
    return present.bool;
}

fn check_fields(value: std.json.Value, allowed: []const []const u8, at: ?*FailurePath) ParseError!void {
    if (value != .object) return error.InvalidObject;
    for (value.object.keys()) |key| {
        for (allowed) |name| {
            if (std.mem.eql(u8, key, name)) break;
        } else {
            enter(at, key);
            return error.UnknownField;
        }
    }
}

fn required(value: std.json.Value, name: []const u8) ParseError!std.json.Value {
    return value.object.get(name) orelse error.MissingField;
}

pub const late_reserved_ids = [_][]const u8{"google"};

pub fn late_reserved_name(id: []const u8) ?[]const u8 {
    for (late_reserved_ids) |reserved| {
        if (std.ascii.eqlIgnoreCase(id, reserved)) return reserved;
    }
    return null;
}

pub fn is_late_reserved_id(id: []const u8) bool {
    return late_reserved_name(id) != null;
}

pub fn validate_id(id: []const u8) error{ LimitExceeded, InvalidProviderId, ReservedProviderId }!void {
    if (id.len > max_id_bytes) return error.LimitExceeded;
    if (id.len == 0 or !std.ascii.isAlphabetic(id[0])) return error.InvalidProviderId;
    for (id) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '-') return error.InvalidProviderId;
    }
    for ([_][]const u8{ "gateway", "codex", "grok" }) |reserved| {
        if (std.ascii.eqlIgnoreCase(id, reserved)) return error.ReservedProviderId;
    }
}

pub fn validate_model_id(id: []const u8) error{ LimitExceeded, InvalidModelId }!void {
    if (id.len > max_model_bytes) return error.LimitExceeded;
    if (id.len == 0 or !std.unicode.utf8ValidateSlice(id)) return error.InvalidModelId;
    if (std.mem.trim(u8, id, " \t\r\n").len != id.len) return error.InvalidModelId;
    for (id) |byte| {
        if (byte < 0x20 or byte == 0x7f) return error.InvalidModelId;
    }
}

fn validate_url(url: []const u8) ParseError![]const u8 {
    if (url.len > max_url_bytes) return error.LimitExceeded;
    for (url) |byte| {
        if (byte <= 0x20 or byte >= 0x7f or byte == '\\') return error.InvalidBaseUrl;
    }
    const uri = std.Uri.parse(url) catch return error.InvalidBaseUrl;
    if (uri.user != null or uri.password != null or uri.query != null or uri.fragment != null) return error.InvalidBaseUrl;
    const host = (uri.host orelse return error.InvalidBaseUrl).percent_encoded;
    if (host.len == 0) return error.InvalidBaseUrl;
    const rest = url[uri.scheme.len + 1 ..];
    if (!std.mem.startsWith(u8, rest, "//")) return error.InvalidBaseUrl;
    const authority = rest[2 .. 2 + (std.mem.findScalar(u8, rest[2..], '/') orelse rest.len - 2)];
    if (!std.mem.startsWith(u8, authority, host)) return error.InvalidBaseUrl;
    const port = authority[host.len..];
    if (port.len != 0) {
        if (port[0] != ':' or port.len < 2 or port.len > 6) return error.InvalidBaseUrl;
        for (port[1..]) |byte| if (!std.ascii.isDigit(byte)) return error.InvalidBaseUrl;
        const number = std.fmt.parseInt(u16, port[1..], 10) catch return error.InvalidBaseUrl;
        if (number == 0) return error.InvalidBaseUrl;
    }
    if (host[0] == '[') {
        if (host.len < 3 or host[host.len - 1] != ']') return error.InvalidBaseUrl;
        _ = std.Io.net.Ip6Address.parse(host[1 .. host.len - 1], 0) catch return error.InvalidBaseUrl;
    } else {
        if (host.len > 253) return error.InvalidBaseUrl;
        var labels = std.mem.splitScalar(u8, host, '.');
        while (labels.next()) |label| {
            if (label.len == 0 or label.len > 63 or label[0] == '-' or label[label.len - 1] == '-') return error.InvalidBaseUrl;
            for (label) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '-') return error.InvalidBaseUrl;
        }
    }
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "https")) {
        if (!std.ascii.eqlIgnoreCase(uri.scheme, "http")) return error.InsecureBaseUrl;
        if (!std.mem.eql(u8, host, "127.0.0.1") and !std.mem.eql(u8, host, "[::1]") and !std.ascii.eqlIgnoreCase(host, "localhost")) return error.InsecureBaseUrl;
    }
    const path = uri.path.percent_encoded;
    var index: usize = 0;
    while (index < path.len) : (index += 1) {
        const byte = path[index];
        if (byte == '%') {
            if (path.len - index < 3) return error.InvalidBaseUrl;
            const decoded = std.fmt.parseInt(u8, path[index + 1 ..][0..2], 16) catch return error.InvalidBaseUrl;
            if (!std.ascii.isHex(path[index + 1]) or !std.ascii.isHex(path[index + 2]) or decoded < 0x20 or decoded == 0x7f) return error.InvalidBaseUrl;
            index += 2;
        } else if (!std.ascii.isAlphanumeric(byte) and std.mem.findScalar(u8, "/-._~!$&'()*+,;=:@", byte) == null) return error.InvalidBaseUrl;
    }
    return if (std.mem.endsWith(u8, url, "/")) url[0 .. url.len - 1] else url;
}

fn hash_part(hash: *std.crypto.hash.sha2.Sha256, part: []const u8) void {
    var length: [8]u8 = undefined;
    std.mem.writeInt(u64, &length, @intCast(part.len), .big);
    hash.update(&length);
    hash.update(part);
}
