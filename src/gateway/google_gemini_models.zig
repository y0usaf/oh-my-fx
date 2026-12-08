const std = @import("std");
const durable_model = @import("../core/shared/durable_model.zig");
const credentials = @import("../core/auth/credentials.zig");
const debug_trace = @import("../core/shared/debug_trace.zig");
const gateway_provider = @import("../core/gateway/gateway_provider.zig");
const io_mod = @import("../core/shared/io.zig");
const json_decode = @import("../core/shared/json_decode.zig");
const model_catalog = @import("../core/gateway/model_catalog.zig");
const types = @import("../core/shared/types.zig");
const gateway_client = @import("client.zig");
const gemini_interactions_protocol = @import("gemini_interactions_protocol.zig");
const google_gemini = @import("google_gemini.zig");

const Allocator = std.mem.Allocator;
const ThinkingLevel = gemini_interactions_protocol.ThinkingLevel;

const hydrogen_id = "gemini-4-hydrogen";
const neon_id = "gemini-4-neon";
const carbon_id = "gemini-4-carbon";
const flash_lite_id = "gemini-3.5-flash-lite";
const flash_lite_alias = "gemini-flash-lite-latest";

pub const title_model = flash_lite_id;
pub const default_model = model_catalog.gemini_lineup[0];

pub const api_key_reviewer_model = "gemini-3.8-flash";
pub const plan_reviewer_model = hydrogen_id;

const language_model_type = "language";
const context_window_tokens: u32 = 1_048_576;
const max_output_tokens: u32 = 65_536;

const max_list_bytes: usize = 1024 * 1024;
const max_list_pages: usize = 4;
const max_listed_models: usize = 512;
const max_model_id_bytes: usize = durable_model.max_bytes;
const max_display_name_bytes: usize = 128;
const list_deadline_ms: i64 = 5_000;
const listed_name_prefix = "models/";
const text_generation_method = "generateContent";

const non_chat_markers = [_][]const u8{
    "-tts",
    "-image",
    "nano-banana",
    "lyria",
    "transcribe",
    "embedding",
    "-live",
    "native-audio",
    "computer-use",
    "robotics",
    "deep-research",
    "antigravity",
    "genie",
};

const Model = struct {
    id: []const u8,
    alias: ?[]const u8 = null,
    name: []const u8,
    levels: []const ThinkingLevel,
};

const models = [_]Model{
    .{
        .id = neon_id,
        .name = "Gemini 4 Neon",
        .levels = &.{ .low, .medium, .high, .xhigh },
    },
    .{
        .id = carbon_id,
        .name = "Gemini 4 Carbon",
        .levels = &.{ .low, .medium, .high },
    },
    .{
        .id = hydrogen_id,
        .name = "Gemini 4 Hydrogen",
        .levels = &.{ .low, .medium, .high, .xhigh },
    },
    .{
        .id = flash_lite_id,
        .alias = flash_lite_alias,
        .name = "Gemini 3.5 Flash-Lite",
        .levels = &.{ .minimal, .low, .medium, .high },
    },
};

pub const model_catalog_provider = model_catalog.Provider{
    .fetch_fn = fetchCatalogForProvider,
    .provider_id = .google,
    .shows_display_names = true,
};

pub const fixed_model_catalog_provider = model_catalog.Provider{
    .fetch_fn = fetchFixedCatalog,
    .provider_id = .google,
    .shows_display_names = true,
};

fn fetchFixedCatalog(
    _: ?*anyopaque,
    alloc: Allocator,
    _: model_catalog.FetchInput,
) Allocator.Error!model_catalog.ProviderResult {
    return .{ .catalog = try catalogEntries(alloc) };
}

pub const cli_model_catalog_provider = gateway_provider.CliModelCatalogProvider{
    .fetch_fn = fetchCliModelCatalog,
};

pub fn thinkingLevel(model_id: []const u8, effort: types.ReasoningEffort) ?ThinkingLevel {
    const model = findModel(model_id) orelse return null;
    const level = switch (effort) {
        .auto => return null,
        .named => std.meta.stringToEnum(ThinkingLevel, effort.label()) orelse return null,
    };
    if (std.mem.findScalar(ThinkingLevel, model.levels, level) == null) return null;
    return level;
}

fn findModel(model_id: []const u8) ?Model {
    for (models) |model| {
        if (std.mem.eql(u8, model.id, model_id)) return model;
        if (model.alias) |alias| {
            if (std.mem.eql(u8, alias, model_id)) return model;
        }
    }
    return null;
}

fn fetchCatalogForProvider(
    _: ?*anyopaque,
    alloc: Allocator,
    input: model_catalog.FetchInput,
) Allocator.Error!model_catalog.ProviderResult {
    const auth = listAuth(input.access) orelse return .{ .catalog = try catalogEntries(alloc) };
    var fallback_cancel = std.atomic.Value(bool).init(false);
    const cancel_flag = input.cancel_flag orelse &fallback_cancel;
    const live = fetchLiveCatalog(alloc, auth, cancel_flag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Cancelled => return .{ .failure = .{ .category = .cancellation } },
        else => {
            debug_trace.logf("catalog", "google_model_list_fallback reason={t}", .{err});
            return .{ .catalog = try catalogEntries(alloc) };
        },
    };
    return .{ .catalog = live };
}

fn fetchCliModelCatalog(
    _: ?*anyopaque,
    alloc: Allocator,
    input: gateway_provider.CliModelCatalogInput,
) gateway_provider.CliModelCatalogResult {
    const access = model_catalog.AccessMetadata.init(input.access);
    const result = fetchCatalogForProvider(null, alloc, .{
        .access = input.access,
        .endpoint = input.endpoint,
        .cancel_flag = input.cancel_flag,
    }) catch return resourceExhausted(access);
    var entries = switch (result) {
        .catalog => |entries| entries,
        .failure => |failure| return .{ .failure = .{
            .access = access,
            .anonymous_fallback_used = false,
            .failure = failure,
        } },
    };
    const ids = model_catalog.projectModelIds(alloc, entries.items) catch {
        model_catalog.freeModelCatalog(alloc, &entries);
        return resourceExhausted(access);
    };
    return .{ .loaded = .{
        .ids = ids,
        .entries = entries,
        .provenance = .{ .access = access },
    } };
}

fn resourceExhausted(access: model_catalog.AccessMetadata) gateway_provider.CliModelCatalogResult {
    return .{ .failure = .{
        .access = access,
        .anonymous_fallback_used = false,
        .failure = .{ .category = .resource_exhausted },
    } };
}

const ListAuth = struct {
    api_key: []const u8,
};

fn listAuth(access: credentials.CatalogAccess) ?ListAuth {
    const authenticated = switch (access) {
        .authenticated => |value| value,
        .public_only, .host_managed => return null,
    };
    if (authenticated.source != .gemini_api_key) return null;
    if (!google_gemini.validApiKey(authenticated.credential)) return null;
    return .{ .api_key = authenticated.credential };
}

fn fetchLiveCatalog(
    alloc: Allocator,
    auth: ListAuth,
    cancel_flag: *std.atomic.Value(bool),
) !std.ArrayList(model_catalog.ModelCatalogEntry) {
    const deadline = std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{
        .clock = .awake,
        .raw = .fromMilliseconds(list_deadline_ms),
    });
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var listed: std.ArrayList(ListedModel) = .empty;
    var page_token: ?[]const u8 = null;
    for (0..max_list_pages) |_| {
        const url = try google_gemini.modelsUrl(alloc, page_token);
        defer alloc.free(url);
        var response = try fetchPage(alloc, url, auth, cancel_flag, deadline);
        defer response.deinit(alloc);
        if (response.status != .ok) {
            debug_trace.logf("catalog", "google_model_list_status status={d} google_status={s}", .{
                @backingInt(response.status),
                refusalStatus(arena, response.body),
            });
            return error.GoogleModelListRefused;
        }
        const page = try parsePage(arena, response.body);
        if (listed.items.len + page.models.len > max_listed_models) return error.GoogleModelListTooLarge;
        try listed.appendSlice(arena, page.models);
        page_token = page.nextPageToken orelse return catalogFromListed(alloc, listed.items);
        if (page_token.?.len == 0) return catalogFromListed(alloc, listed.items);
    }
    return error.GoogleModelListTooManyPages;
}

const ListedModel = struct {
    name: []const u8,
    displayName: ?[]const u8 = null,
    inputTokenLimit: ?u64 = null,
    outputTokenLimit: ?u64 = null,
    supportedGenerationMethods: []const []const u8 = &.{},
    thinking: ?bool = null,
};

const ListPage = struct {
    models: []const ListedModel = &.{},
    nextPageToken: ?[]const u8 = null,
};

const max_refusal_status_bytes: usize = 64;

fn refusalStatus(arena: Allocator, body: []const u8) []const u8 {
    const Refusal = struct { @"error": struct { status: []const u8 = "" } };
    const parsed = json_decode.parseFromSliceLeaky(Refusal, arena, body, .{ .ignore_unknown_fields = true }) catch return "unknown";
    const status = parsed.@"error".status;
    if (status.len == 0 or status.len > max_refusal_status_bytes) return "unknown";
    for (status) |byte| {
        if (!std.ascii.isUpper(byte) and byte != '_') return "unknown";
    }
    return status;
}

fn parsePage(arena: Allocator, body: []const u8) !ListPage {
    return json_decode.parseFromSliceLeaky(ListPage, arena, body, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.GoogleModelListMalformed,
    };
}

fn catalogFromListed(
    alloc: Allocator,
    listed: []const ListedModel,
) !std.ArrayList(model_catalog.ModelCatalogEntry) {
    var entries: std.ArrayList(model_catalog.ModelCatalogEntry) = .empty;
    errdefer model_catalog.freeModelCatalog(alloc, &entries);
    for (listed) |model| {
        const id = listedId(model.name) orelse continue;
        if (!runsTextChat(model, id) or retiredForNewProjects(id)) continue;
        if (containsId(entries.items, id)) continue;
        const entry = if (findModel(id)) |known|
            try knownEntry(alloc, known, id, model)
        else
            try listedEntry(alloc, id, model);
        errdefer model_catalog.freeModelCatalogEntry(alloc, entry);
        try entries.append(alloc, entry);
    }
    if (entries.items.len == 0) return error.GoogleModelListEmpty;
    model_catalog.leadWithGeminiLineup(entries.items);
    return entries;
}

fn listedId(name: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, name, listed_name_prefix)) return null;
    const id = name[listed_name_prefix.len..];
    if (id.len == 0 or id.len > max_model_id_bytes) return null;
    for (id) |byte| {
        const allowed = std.ascii.isLower(byte) or std.ascii.isDigit(byte) or byte == '-' or byte == '.' or byte == '_';
        if (!allowed) return null;
    }
    return id;
}

fn runsTextChat(model: ListedModel, id: []const u8) bool {
    var generates = false;
    for (model.supportedGenerationMethods) |method| {
        if (std.mem.eql(u8, method, text_generation_method)) generates = true;
    }
    if (!generates) return false;
    for (non_chat_markers) |marker| {
        if (std.mem.find(u8, id, marker) != null) return false;
    }
    return true;
}

const retired_prefix = "gemini-2.5-";

fn retiredForNewProjects(id: []const u8) bool {
    return std.mem.startsWith(u8, id, retired_prefix);
}

fn containsId(entries: []const model_catalog.ModelCatalogEntry, id: []const u8) bool {
    for (entries) |entry| {
        if (std.mem.eql(u8, entry.id, id)) return true;
    }
    return false;
}

fn knownEntry(alloc: Allocator, known: Model, id: []const u8, listed: ListedModel) Allocator.Error!model_catalog.ModelCatalogEntry {
    const name = if (std.mem.eql(u8, known.id, id)) known.name else displayName(listed) orelse known.name;
    return catalogEntry(alloc, .{
        .id = id,
        .name = name,
        .levels = known.levels,
        .has_reasoning = true,
        .has_vision = true,
        .context_window = context_window_tokens,
        .max_tokens = max_output_tokens,
    });
}

fn listedEntry(alloc: Allocator, id: []const u8, listed: ListedModel) Allocator.Error!model_catalog.ModelCatalogEntry {
    return catalogEntry(alloc, .{
        .id = id,
        .name = displayName(listed) orelse id,
        .levels = &.{},
        .has_reasoning = listed.thinking orelse false,
        .has_vision = false,
        .context_window = tokenLimit(listed.inputTokenLimit, context_window_tokens),
        .max_tokens = tokenLimit(listed.outputTokenLimit, max_output_tokens),
    });
}

fn displayName(listed: ListedModel) ?[]const u8 {
    const name = std.mem.trim(u8, listed.displayName orelse return null, " ");
    if (name.len == 0 or name.len > max_display_name_bytes) return null;
    for (name) |byte| {
        if (byte < 0x20 or byte > 0x7e) return null;
    }
    return name;
}

fn tokenLimit(listed: ?u64, fallback: u32) u32 {
    const value = listed orelse return fallback;
    if (value == 0) return fallback;
    return std.math.cast(u32, value) orelse std.math.maxInt(u32);
}

fn catalogEntries(alloc: Allocator) Allocator.Error!std.ArrayList(model_catalog.ModelCatalogEntry) {
    var entries: std.ArrayList(model_catalog.ModelCatalogEntry) = .empty;
    errdefer model_catalog.freeModelCatalog(alloc, &entries);
    try entries.ensureTotalCapacity(alloc, models.len);
    for (models) |model| {
        const entry = try catalogEntry(alloc, .{
            .id = model.id,
            .name = model.name,
            .levels = model.levels,
            .has_reasoning = true,
            .has_vision = true,
            .context_window = context_window_tokens,
            .max_tokens = max_output_tokens,
        });
        entries.appendAssumeCapacity(entry);
    }
    model_catalog.leadWithGeminiLineup(entries.items);
    return entries;
}

const EntrySpec = struct {
    id: []const u8,
    name: []const u8,
    levels: []const ThinkingLevel,
    has_reasoning: bool,
    has_vision: bool,
    context_window: u32,
    max_tokens: u32,
};

fn catalogEntry(alloc: Allocator, spec: EntrySpec) Allocator.Error!model_catalog.ModelCatalogEntry {
    const id = try alloc.dupe(u8, spec.id);
    errdefer alloc.free(id);
    const name = try alloc.dupe(u8, spec.name);
    errdefer alloc.free(name);
    const model_type = try alloc.dupe(u8, language_model_type);
    errdefer alloc.free(model_type);
    var efforts = try effortList(alloc, spec.levels);
    errdefer efforts.deinit(alloc);
    return .{
        .id = id,
        .name = name,
        .model_type = model_type,
        .has_tool_use = true,
        .has_reasoning = spec.has_reasoning,
        .reasoning_efforts = efforts,
        .has_vision = spec.has_vision,
        .context_window = spec.context_window,
        .max_tokens = spec.max_tokens,
    };
}

fn effortList(alloc: Allocator, levels: []const ThinkingLevel) Allocator.Error!std.ArrayList(types.ReasoningEffort) {
    var efforts: std.ArrayList(types.ReasoningEffort) = .empty;
    errdefer efforts.deinit(alloc);
    try efforts.ensureTotalCapacity(alloc, levels.len);
    for (levels) |level| {
        efforts.appendAssumeCapacity(types.ReasoningEffort.parse(@tagName(level)) orelse unreachable);
    }
    return efforts;
}

const PageResponse = struct {
    status: std.http.Status,
    body: []u8,

    pub fn deinit(self: *PageResponse, alloc: Allocator) void {
        alloc.free(self.body);
        self.* = undefined;
    }
};

const PageFetch = struct {
    alloc: Allocator,
    url: []const u8,
    auth: ListAuth,

    pub fn run(self: *@This()) !PageResponse {
        const headers: std.http.Client.Request.Headers = .{
            .user_agent = .{ .override = gateway_client.user_agent },
            .accept_encoding = .omit,
        };
        const extra_headers = [_]std.http.Header{
            .{ .name = "accept", .value = "application/json" },
            .{ .name = "x-goog-api-key", .value = self.auth.api_key },
        };
        const body_buffer = try self.alloc.alloc(u8, max_list_bytes + 1);
        defer self.alloc.free(body_buffer);
        var response_writer = std.Io.Writer.fixed(body_buffer);
        const result = gateway_client.fetchWholeBodyOnOpenJob(.{
            .location = .{ .url = self.url },
            .method = .GET,
            .headers = headers,
            .extra_headers = &extra_headers,
            .response_writer = &response_writer,
            .redirect_behavior = .unhandled,
        }) catch |err| switch (err) {
            error.WriteFailed => return error.GoogleModelListTooLarge,
            else => return err,
        };
        const body = response_writer.buffered();
        if (body.len > max_list_bytes) return error.GoogleModelListTooLarge;
        return .{ .status = result.status, .body = try self.alloc.dupe(u8, body) };
    }
};

fn fetchPage(
    alloc: Allocator,
    url: []const u8,
    auth: ListAuth,
    cancel_flag: *std.atomic.Value(bool),
    deadline: std.Io.Clock.Timestamp,
) !PageResponse {
    var operation = PageFetch{ .alloc = alloc, .url = url, .auth = auth };
    return gateway_client.runBoundedHttpOperation(PageResponse, alloc, cancel_flag, deadline, &operation);
}

const testing_listener = @import("../core/shared/testing_listener.zig");

const ListServer = struct {
    io_backend: std.Io.Threaded = .init_single_threaded,
    server: std.Io.net.Server,
    answers: []const []const u8,
    heads: [max_answers][4096]u8 = undefined,
    head_lens: [max_answers]usize = @splat(0),
    served: usize = 0,
    thread: ?std.Thread = null,
    stopping: std.atomic.Value(bool) = .init(false),
    failure: ?anyerror = null,
    closed: bool = false,

    const max_answers = 4;

    fn init(answers: []const []const u8) !ListServer {
        std.debug.assert(answers.len <= max_answers);
        var fixture: ListServer = .{ .server = undefined, .answers = answers };
        var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        fixture.server = try address.listen(fixture.io(), .{ .reuse_address = true });
        return fixture;
    }

    fn start(self: *ListServer) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn deinit(self: *ListServer) void {
        if (self.closed) return;
        self.closed = true;
        self.stopping.store(true, .seq_cst);
        if (self.thread) |thread| thread.join();
        self.thread = null;
        self.server.deinit(self.io());
    }

    fn io(self: *ListServer) std.Io {
        return self.io_backend.io();
    }

    fn head(self: *const ListServer, index: usize) []const u8 {
        return self.heads[index][0..self.head_lens[index]];
    }

    fn run(self: *ListServer) void {
        for (self.answers, 0..) |answer, index| {
            self.serveOne(answer, index) catch |err| {
                self.failure = err;
                return;
            } orelse return;
        }
    }

    fn serveOne(self: *ListServer, answer: []const u8, index: usize) !?void {
        const zio = self.io();
        var stream = (try testing_listener.acceptUnlessStopping(&self.server, zio, &self.stopping)) orelse return null;
        defer stream.close(zio);
        var socket_buffer: [4096]u8 = undefined;
        var reader = stream.reader(zio, &socket_buffer);
        const buf = &self.heads[index];
        var len: usize = 0;
        while (len < buf.len) {
            buf[len] = try reader.interface.takeByte();
            len += 1;
            if (std.mem.endsWith(u8, buf[0..len], "\r\n\r\n")) break;
        } else return error.TestRequestTooLarge;
        self.head_lens[index] = len;
        var writer_buffer: [4096]u8 = undefined;
        var writer = stream.writer(zio, &writer_buffer);
        try writer.interface.writeAll(answer);
        try writer.interface.flush();
        self.served = index + 1;
    }
};
