const std = @import("std");
const build_options = @import("build_options");
const io_mod = @import("../core/shared/io.zig");
const local_time = @import("../core/shared/local_time.zig");
const debug_trace = @import("../core/shared/debug_trace.zig");
const agent_frame = @import("../core/shared/agent_frame.zig");
const recovery_prompt = @import("../core/shared/recovery_prompt.zig");
const turn_continuation = @import("../core/continuation/continuation.zig");
const mem_utils = @import("../core/shared/mem_utils.zig");
const jsonrpc = @import("jsonrpc.zig");
const output_contracts = if (host_target.is_wasm)
    struct {}
else
    @import("../core/output/output_contracts.zig");
const libfx_hooks = @import("libfx_hooks.zig");
const acp_types = @import("types.zig");
const mcp_servers = @import("mcp_servers.zig");
const client_instructions = @import("client_instructions.zig");
const tool_call_identities = @import("../core/mcp/tool_call_identities.zig");
const workspace_binding = @import("workspace_binding.zig");
const server = @import("server.zig");
const prompt_handler = @import("prompt.zig");
const session_codec = @import("../core/session/session_codec.zig");
const session_display_metadata = @import("../core/session/session_display_metadata.zig");
const session_store = @import("../core/session/session_store.zig");
const session_adapter = @import("../core/session/session_adapter.zig");
const session_sink = @import("../core/session/session_sink.zig");
const session_store_paths = @import("../core/session/session_store_paths.zig");
const js_host_session_store = @import("../core/session/js_host_session_store.zig");
const session_runtime = @import("../core/session/session.zig");
const agent_execution_memory = @import("../core/agent/execution_memory.zig");
const tool_dispatch = @import("../core/tooling/tool_dispatch.zig");
const tool_call_presentation = @import("tool_call_presentation.zig");
const runtime_tool_presentation = @import("../core/agent/runtime/tool_presentation.zig");
const mcp_host = @import("../core/mcp_host/host.zig");
const mcp_contract = @import("../core/mcp/mcp_contract.zig");
const project_config = @import("../core/mcp/project_config.zig");
const builtin_mcp = @import("../builtins/mcp.zig");
const workspace_config = @import("../core/mcp/workspace_config.zig");
const config_runtime = @import("../core/config/config_runtime.zig");
const model_catalog = @import("../core/gateway/model_catalog.zig");
const model_capabilities = @import("../core/config/model_capabilities.zig");
const provider_set = @import("../core/gateway/provider_set.zig");
const host = @import("../core/hosts/host.zig");
const host_target = @import("../core/hosts/target.zig");
const image_attachments = @import("../core/images/image_attachments.zig");
const credentials = @import("../core/auth/credentials.zig");
const model_provider = @import("../core/config/model_provider.zig");
const provider_catalog = @import("../core/auth/provider_catalog.zig");
const provider_picker_catalog = @import("../core/auth/provider_picker_catalog.zig");
const mode_registry = @import("../core/modes/mode_registry.zig");
const types = @import("../core/shared/types.zig");

const Allocator = std.mem.Allocator;
const ErrorCode = jsonrpc.ErrorCode;
const writeJsonStr = jsonrpc.writeJsonStr;

fn requestedLibfxSessionId(alloc: Allocator, params_raw: ?[]const u8) error{ InvalidSessionId, OutOfMemory }!?[]u8 {
    const raw = params_raw orelse return null;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidSessionId,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidSessionId;
    const value = parsed.value.object.get("sessionId") orelse return null;
    switch (value) {
        .null => return null,
        .string => |id| {
            session_store_paths.validateSessionId(id) catch return error.InvalidSessionId;
            return try alloc.dupe(u8, id);
        },
        else => return error.InvalidSessionId,
    }
}

pub fn handleNewLibfxSession(
    state: *server.ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
) !void {
    const requested = requestedLibfxSessionId(alloc, msg.params_raw) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidSessionId => return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Invalid sessionId",
        }),
    };
    var requested_owned = requested != null;
    defer if (requested_owned) alloc.free(requested.?);
    const observer_hooks = libfx_hooks.parseConfig(alloc, msg.params_raw) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Invalid hooks" }),
    };
    server.stopSubagentsForSwitch(state);
    try server.releaseActiveSession(state);
    requested_owned = false;
    const session_id = requested orelse try session_store.generateSessionId(alloc);
    var session_id_owned = true;
    defer if (session_id_owned) alloc.free(session_id);
    const model = try alloc.dupe(u8, state.selected_model);
    var model_owned = true;
    defer if (model_owned) alloc.free(model);
    var session_rt = session_runtime.SessionRuntime.init(state.cfg.max_history_turns);
    var session_rt_owned = true;
    defer if (session_rt_owned) session_rt.deinit(alloc);

    const start = server.loadStartingMode(state, alloc);
    state.active_session = .{
        .observer_hooks = observer_hooks,
        .session_id = session_id,
        .model = model,
        .provider = state.provider,
        .mode = start.id,
        .workspace_root = state.workspace_root,
        .api_key = state.api_key,
        .credential_source = state.credential_source,
        .account_id = state.account_id,
        .agent_step_limit = state.agent_step_limit,
        .max_tool_result_bytes = state.max_tool_result_bytes,
        .fast_mode = state.fast_mode,
        .ultrafast_mode = state.ultrafast_mode,
        .effort = state.effort,
        .first_call_tool_choice = state.first_call_tool_choice,
        .permission_mode = start.permission_mode,
        .permission_rules = state.permission_rules,
        .session_rt = session_rt,
        .cancel_flag = std.atomic.Value(bool).init(false),
        .pending_prompt_id = null,
    };
    session_id_owned = false;
    model_owned = false;
    session_rt_owned = false;
    try writeNewSessionResponse(state, alloc, msg, session_id, observer_hooks);
}

pub fn handleNewWasmSession(state: *server.ServerState, alloc: Allocator, msg: *jsonrpc.Message) !void {
    const observer_hooks = libfx_hooks.parseConfig(alloc, msg.params_raw) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Invalid hooks" }),
    };
    try server.releaseActiveSession(state);

    var durable = try freshAcpState(state, alloc, state.workspace_root);
    var durable_owned = true;
    defer if (durable_owned) durable.deinit(alloc);
    const session_id = try alloc.dupe(u8, durable.id);
    var session_id_owned = true;
    defer if (session_id_owned) alloc.free(session_id);
    const model = try alloc.dupe(u8, durable.preferences.model);
    var model_owned = true;
    defer if (model_owned) alloc.free(model);
    var session_rt = session_runtime.SessionRuntime.init(state.cfg.max_history_turns);
    var session_rt_owned = true;
    defer if (session_rt_owned) session_rt.deinit(alloc);
    const revision = js_host_session_store.commit(alloc, durable, null) catch
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.internal_error,
            .message = "Failed to create session",
        });
    var revision_owned = true;
    defer if (revision_owned) alloc.free(revision);

    const start = server.loadStartingMode(state, alloc);
    state.active_session = .{
        .session_id = session_id,
        .wasm_state = durable,
        .wasm_revision = revision,
        .model = model,
        .provider = durable.preferences.provider,
        .mode = start.id,
        .workspace_root = state.workspace_root,
        .api_key = state.api_key,
        .credential_source = state.credential_source,
        .credential_refresh_after_ms = state.credential_refresh_after_ms,
        .account_id = state.account_id,
        .agent_step_limit = state.agent_step_limit,
        .max_tool_result_bytes = state.max_tool_result_bytes,
        .fast_mode = state.fast_mode,
        .ultrafast_mode = state.ultrafast_mode,
        .effort = state.effort,
        .first_call_tool_choice = state.first_call_tool_choice,
        .permission_mode = start.permission_mode,
        .permission_rules = state.permission_rules,
        .session_rt = session_rt,
        .cancel_flag = std.atomic.Value(bool).init(false),
        .pending_prompt_id = null,
    };
    durable_owned = false;
    revision_owned = false;
    session_id_owned = false;
    model_owned = false;
    session_rt_owned = false;

    try writeNewSessionResponse(state, alloc, msg, session_id, observer_hooks);
}

pub fn commitWasmSessionLocked(alloc: Allocator, session: *server.ActiveSessionState) !void {
    const base = if (session.wasm_state) |*value| value else return error.SessionPersistenceUnavailable;
    var next = try base.dupe(alloc);
    var next_owned = true;
    defer if (next_owned) next.deinit(alloc);
    const history = try session.session_rt.snapshotHistory(alloc);
    types.freeHistoryTurnSlice(alloc, next.history);
    next.history = history;
    const permission_state = try session.session_rt.snapshotPermissionState(alloc);
    next.permission_state.deinit(alloc);
    next.permission_state = permission_state;
    next.context_history_start = 0;
    next.conversation_language = session.session_rt.languageSnapshot();
    next.updated_at_ms = io_mod.milliTimestamp();
    const model = try alloc.dupe(u8, session.model);
    alloc.free(next.preferences.model);
    next.preferences.model = model;
    next.preferences.provider = session.provider;
    next.preferences.effort = session.effort;
    next.preferences.fast_mode = session.fast_mode;

    const revision = try js_host_session_store.commit(alloc, next, session.wasm_revision);
    if (session.wasm_revision) |old| alloc.free(old);
    session.wasm_revision = revision;
    base.deinit(alloc);
    session.wasm_state = next;
    next_owned = false;
}

pub fn commitWasmSession(alloc: Allocator, session: *server.ActiveSessionState) !void {
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    try commitWasmSessionLocked(alloc, session);
}

pub fn commitWasmUltrafastPreference(alloc: Allocator, session: *server.ActiveSessionState, ultrafast: bool) !void {
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    const durable = if (session.wasm_state) |*value| value else return error.SessionPersistenceUnavailable;
    const previous = durable.preferences.ultrafast_mode;
    durable.preferences.ultrafast_mode = ultrafast;
    commitWasmSessionLocked(alloc, session) catch |err| {
        durable.preferences.ultrafast_mode = previous;
        return err;
    };
    session.ultrafast_mode = ultrafast;
}

pub fn handleNewSession(state: *server.ServerState, alloc: Allocator, msg: *jsonrpc.Message) !void {
    const observer_hooks = libfx_hooks.parseConfig(alloc, msg.params_raw) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Invalid hooks" }),
    };
    var client_system_prompt = client_instructions.parse(alloc, msg.params_raw) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = client_instructions.parseErrorMessage(err),
        }),
    };
    defer if (client_system_prompt) |text| alloc.free(text);
    var workspace = workspace_binding.prepare(state, alloc, msg.params_raw) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = workspace_binding.prepareErrorMessage(err),
        }),
    };
    defer if (workspace) |*binding| binding.deinit(alloc);
    const workspace_root = if (workspace) |binding| binding.root else state.workspace_root;
    var mcp_configs = mcp_servers.parse(alloc, msg.params_raw) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = mcp_servers.parseErrorMessage(err),
        }),
    };
    defer mcp_configs.deinit(alloc);
    if (try mcp_servers.duplicateNameMessage(alloc, &mcp_configs)) |message| {
        defer alloc.free(message);
        return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = message });
    }
    if (!state.cfg.allowsAcpMcp() and mcp_configs.items.items.len > 0) {
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "MCP servers are unavailable in this runtime",
        });
    }
    if (state.cfg.allowsAcpMcp()) {
        try appendMcpConfigs(state, alloc, msg.params_raw, workspace_root, &mcp_configs);
    }
    var mcp_preparation: mcp_servers.Preparation = .none;
    if (state.cfg.allowsAcpMcp()) {
        mcp_preparation = try mcp_servers.prepare(
            alloc,
            &mcp_configs,
            workspace_root,
            state.client_elicitation,
            server.legacyUrlCompletionSink(state),
        );
    }
    defer if (state.cfg.allowsAcpMcp()) mcp_preparation.deinit(alloc);
    if (state.cfg.allowsAcpMcp()) switch (mcp_preparation) {
        .none, .host => {},
        .failed => |message| return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = message,
        }),
    };
    const session_host = if (state.cfg.allowsAcpMcp()) mcp_preparation.takeHost() else null;
    var session_host_owned = true;
    defer if (state.cfg.allowsAcpMcp() and session_host_owned) if (session_host) |h| h.destroy();
    const v2_store = server.sessionsStore(state) orelse return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.internal_error,
        .message = "Session store not available",
    });
    session_host_owned = false;
    return startV2Session(state, alloc, msg, v2_store, .{
        .observer_hooks = observer_hooks,
        .mcp_host = session_host,
        .workspace = if (workspace) |*binding| binding else null,
        .client_system_prompt = &client_system_prompt,
    });
}

const V2Start = struct {
    observer_hooks: ?libfx_hooks.Config = null,
    mcp_host: ?*mcp_host.Host = null,
    workspace: ?*workspace_binding.Binding,
    client_system_prompt: *?[]u8,
};

fn startV2Session(
    state: *server.ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    v2_store: *session_adapter.Store,
    start: V2Start,
) !void {
    const session_host = start.mcp_host;
    var session_host_owned = true;
    defer if (state.cfg.allowsAcpMcp() and session_host_owned) if (session_host) |h| h.destroy();
    const workspace_root = if (start.workspace) |binding| binding.root else state.workspace_root;
    server.cancelAndReapActivePrompt(state);
    try server.awaitTokenPassForNewSession(state);
    const sink: session_sink.SessionSink = .{ .v2 = session_adapter.Session.create(alloc, v2_store, workspace_root, .acp, .{
        .preferences = .{
            .provider = state.provider,
            .model = state.configured_model,
            .effort = state.effort,
            .fast_mode = state.fast_mode,
            .ultrafast_mode = state.configured_ultrafast_mode,
        },
        .language = session_runtime.ConversationLanguage.default(),
        .permission_state = .{},
    }) catch
        return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.internal_error, .message = "Failed to create session" }) };
    var sink_owned = true;
    defer if (sink_owned) sink.close();
    if (start.client_system_prompt.*) |text| {
        sink.clientSystemPrompt(text) catch |err| {
            debug_trace.logf("acp", "failed to persist client system prompt err={s}", .{@errorName(err)});
            return state.writer.writeError(alloc, msg.id, .{
                .code = ErrorCode.internal_error,
                .message = "Failed to save the client system prompt",
            });
        };
    }
    const session_id = try alloc.dupe(u8, sink.id().?);
    var session_id_owned = true;
    defer if (session_id_owned) alloc.free(session_id);
    const model_copy = try alloc.dupe(u8, state.selected_model);
    var model_owned = true;
    defer if (model_owned) alloc.free(model_copy);
    var session_rt = session_runtime.SessionRuntime.init(state.cfg.max_history_turns);
    var session_rt_owned = true;
    defer if (session_rt_owned) session_rt.deinit(alloc);
    session_rt.configureWebFetchArtifactBlobs(alloc, try sink.childCapability(), sink.id().?);
    activateSession(state, .{
        .session_id = session_id,
        .sink = sink,
        .model = model_copy,
        .provider = state.provider,
        .fast_mode = state.fast_mode,
        .ultrafast_mode = state.ultrafast_mode,
        .effort = state.effort,
        .session_rt = session_rt,
        .mcp_host = session_host,
        .client_system_prompt = start.client_system_prompt.*,
        .workspace = start.workspace,
    }) catch
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.internal_error,
            .message = "Failed to save active session",
        });
    start.client_system_prompt.* = null;
    sink_owned = false;
    session_id_owned = false;
    model_owned = false;
    session_rt_owned = false;
    session_host_owned = false;
    try writeNewSessionResponse(state, alloc, msg, session_id, start.observer_hooks);
}

fn writeNewSessionResponse(
    state: *server.ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    session_id: []const u8,
    observer_hooks: ?libfx_hooks.Config,
) !void {
    setObserverHooks(state, observer_hooks);
    try server.refreshModelCatalogForOptions(state);
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    try out.writer.writeAll("{\"sessionId\":");
    try writeJsonStr(session_id, &out.writer);
    try out.writer.writeAll(",\"configOptions\":[");
    if (comptime !host_target.is_wasm) {
        try writeProviderConfigOption(&out.writer, state.active_session.?.provider, state.configured_providers.definitions);
        try out.writer.writeAll(",");
    }
    try writeModelConfigOption(
        &out.writer,
        state.active_session.?.model,
        state.capability_resolver.catalogEntries(),
    );
    try out.writer.writeAll(",");
    try writeModeConfigOption(
        &out.writer,
        state.cfg.mode_registry,
        state.active_session.?.mode,
    );
    if (effortConfigState(state)) |config| {
        try out.writer.writeAll(",");
        try writeEffortConfigOption(&out.writer, config.efforts, config.current);
    }
    if (fastConfigState(state)) |current| {
        try out.writer.writeAll(",");
        try writeFastConfigOption(&out.writer, current);
    }
    if (ultrafastConfigState(state)) |current| {
        try out.writer.writeAll(",");
        try writeUltrafastConfigOption(&out.writer, current);
    }
    try out.writer.writeAll("],\"modes\":{\"currentModeId\":");
    try writeJsonStr(state.active_session.?.mode, &out.writer);
    try out.writer.writeAll(",\"availableModes\":");
    try writeModesArray(&out.writer, state.cfg.mode_registry);
    try out.writer.writeByte('}');
    if (state.active_session.?.observer_hooks != null) try out.writer.writeAll(",\"_meta\":{\"fx\":{\"hooksVersion\":1}}");
    try out.writer.writeByte('}');

    try state.writer.writeResponse(alloc, msg.id, out.writer.buffered());

    try sendAvailableCommandsForState(state, alloc, session_id);
    prompt_handler.sendStartupNotes(state, session_id);
}

pub fn handleLoadWasmSession(state: *server.ServerState, alloc: Allocator, msg: *jsonrpc.Message) !void {
    const observer_hooks = libfx_hooks.parseConfig(alloc, msg.params_raw) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Invalid hooks" }),
    };
    const params = msg.params_raw orelse return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Missing params",
    });
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, params, .{}) catch
        return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Invalid params" });
    defer parsed.deinit();
    const session_id = if (parsed.value == .object)
        if (parsed.value.object.get("sessionId")) |value|
            if (value == .string) value.string else return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Missing sessionId" })
        else
            return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Missing sessionId" })
    else
        return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Missing sessionId" });

    if (state.active_session) |*active| {
        if (sameSessionId(active.session_id, session_id)) {
            var sources: runtime_tool_presentation.ReplayedSavedOutputSources = .{};
            defer sources.deinit(alloc);
            for (active.session_rt.agent.history.items) |turn| try sendHistoryTurnAsUpdates(state, alloc, session_id, &sources, turn);
            try sendActiveSessionInfoUpdate(state, alloc);
            setObserverHooks(state, observer_hooks);
            return writeLoadSessionResponse(state, alloc, msg, active.model, observer_hooks);
        }
    }

    var loaded = (js_host_session_store.load(alloc, session_id) catch
        return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.internal_error, .message = "Session could not be loaded" })) orelse
        return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Session not found" });
    var loaded_owned = true;
    defer if (loaded_owned) loaded.deinit(alloc);
    const sid_copy = try alloc.dupe(u8, loaded.state.id);
    var sid_owned = true;
    defer if (sid_owned) alloc.free(sid_copy);
    if (loaded.state.preferences.provider != .gateway) {
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_request,
            .message = "Subscription models are unavailable in this WASM runtime",
        });
    }
    const model_copy = try alloc.dupe(u8, loaded.state.preferences.model);
    var model_owned = true;
    defer if (model_owned) alloc.free(model_copy);
    var session_rt = session_runtime.SessionRuntime.init(state.cfg.max_history_turns);
    var session_rt_owned = true;
    defer if (session_rt_owned) session_rt.deinit(alloc);
    try session_rt.restoreWithPermissionState(
        alloc,
        loaded.state.conversation_language,
        loaded.state.history,
        loaded.state.permission_state,
    );

    try server.releaseActiveSession(state);
    const start = server.loadStartingMode(state, alloc);
    state.active_session = .{
        .session_id = sid_copy,
        .wasm_state = loaded.state,
        .wasm_revision = loaded.revision,
        .model = model_copy,
        .provider = loaded.state.preferences.provider,
        .mode = start.id,
        .workspace_root = state.workspace_root,
        .api_key = state.api_key,
        .credential_source = state.credential_source,
        .credential_refresh_after_ms = state.credential_refresh_after_ms,
        .account_id = state.account_id,
        .agent_step_limit = state.agent_step_limit,
        .max_tool_result_bytes = state.max_tool_result_bytes,
        .fast_mode = loaded.state.preferences.fast_mode,
        .ultrafast_mode = restoredUltrafastMode(state, loaded.state.preferences.ultrafast_mode),
        .effort = loaded.state.preferences.effort,
        .first_call_tool_choice = state.first_call_tool_choice,
        .permission_mode = start.permission_mode,
        .permission_rules = state.permission_rules,
        .session_rt = session_rt,
        .cancel_flag = std.atomic.Value(bool).init(false),
        .pending_prompt_id = null,
    };
    loaded_owned = false;
    sid_owned = false;
    model_owned = false;
    session_rt_owned = false;
    var sources: runtime_tool_presentation.ReplayedSavedOutputSources = .{};
    defer sources.deinit(alloc);
    for (state.active_session.?.session_rt.agent.history.items) |turn| try sendHistoryTurnAsUpdates(state, alloc, session_id, &sources, turn);
    try sendActiveSessionInfoUpdate(state, alloc);
    setObserverHooks(state, observer_hooks);
    try writeLoadSessionResponse(state, alloc, msg, state.active_session.?.model, observer_hooks);
}

pub fn handleListWasmSessions(state: *server.ServerState, alloc: Allocator, msg: *jsonrpc.Message) !void {
    const entries = js_host_session_store.list(alloc) catch
        return state.writer.writeResponse(alloc, msg.id, "{\"sessions\":[]}");
    defer {
        for (entries) |*entry| entry.deinit(alloc);
        alloc.free(entries);
    }
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll("{\"sessions\":[");
    for (entries, 0..) |entry, index| {
        if (index > 0) try out.writer.writeByte(',');
        try out.writer.writeAll("{\"sessionId\":");
        try writeJsonStr(entry.id, &out.writer);
        try out.writer.writeAll(",\"cwd\":");
        try writeJsonStr(state.workspace_root, &out.writer);
        if (try formatIso8601(alloc, entry.updated_at_ms)) |iso| {
            defer alloc.free(iso);
            try out.writer.writeAll(",\"updatedAt\":");
            try writeJsonStr(iso, &out.writer);
        }
        try out.writer.writeByte('}');
    }
    try out.writer.writeAll("]}");
    try state.writer.writeResponse(alloc, msg.id, out.writer.buffered());
}

pub fn handleRemoveWasmSession(state: *server.ServerState, alloc: Allocator, msg: *jsonrpc.Message) !void {
    const params = msg.params_raw orelse return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Missing params" });
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, params, .{}) catch
        return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Invalid params" });
    defer parsed.deinit();
    const value = if (parsed.value == .object) parsed.value.object.get("sessionId") else null;
    const session_id = if (value) |id| if (id == .string) id.string else return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Missing sessionId" }) else return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Missing sessionId" });
    js_host_session_store.remove(session_id) catch return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.internal_error, .message = "Failed to remove session" });
    if (state.active_session) |*active| {
        if (sameSessionId(active.session_id, session_id)) try server.releaseActiveSession(state);
    }
    try state.writer.writeResponse(alloc, msg.id, "null");
}

const RestoreKind = enum {
    load,
    reconnect,

    fn replaysHistory(self: RestoreKind) bool {
        return self == .load;
    }
};

pub fn handleLoadSession(state: *server.ServerState, alloc: Allocator, msg: *jsonrpc.Message) !void {
    return handleRestoreSession(state, alloc, msg, .load);
}

pub fn handleResumeSession(state: *server.ServerState, alloc: Allocator, msg: *jsonrpc.Message) !void {
    return handleRestoreSession(state, alloc, msg, .reconnect);
}

fn handleRestoreSession(
    state: *server.ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    kind: RestoreKind,
) !void {
    const observer_hooks = libfx_hooks.parseConfig(alloc, msg.params_raw) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Invalid hooks" }),
    };
    const params = msg.params_raw orelse return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Missing params",
    });

    const parsed = std.json.parseFromSlice(std.json.Value, alloc, params, .{}) catch
        return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Invalid params" });
    defer parsed.deinit();

    const session_id = blk: {
        if (parsed.value == .object) {
            if (parsed.value.object.get("sessionId")) |v| {
                if (v == .string) break :blk v.string;
            }
        }
        return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Missing sessionId" });
    };

    var workspace = workspace_binding.prepare(state, alloc, msg.params_raw) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = workspace_binding.prepareErrorMessage(err),
        }),
    };
    defer if (workspace) |*binding| binding.deinit(alloc);
    const workspace_root = if (workspace) |binding| binding.root else state.workspace_root;

    var mcp_configs = switch (kind) {
        .load => mcp_servers.parse(alloc, msg.params_raw),
        .reconnect => mcp_servers.parseResume(alloc, msg.params_raw),
    } catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = mcp_servers.parseErrorMessage(err),
        }),
    };
    defer mcp_configs.deinit(alloc);
    if (try mcp_servers.duplicateNameMessage(alloc, &mcp_configs)) |message| {
        defer alloc.free(message);
        return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = message });
    }
    if (!state.cfg.allowsAcpMcp()) {
        if (mcp_configs.items.items.len > 0) {
            return state.writer.writeError(alloc, msg.id, .{
                .code = ErrorCode.invalid_params,
                .message = "MCP servers are unavailable in this runtime",
            });
        }
    } else {
        try appendMcpConfigs(state, alloc, msg.params_raw, workspace_root, &mcp_configs);
    }
    var mcp_preparation: mcp_servers.Preparation = .none;
    if (state.cfg.allowsAcpMcp()) {
        mcp_preparation = try mcp_servers.prepare(
            alloc,
            &mcp_configs,
            workspace_root,
            state.client_elicitation,
            server.legacyUrlCompletionSink(state),
        );
    }
    defer if (state.cfg.allowsAcpMcp()) mcp_preparation.deinit(alloc);
    if (state.cfg.allowsAcpMcp()) switch (mcp_preparation) {
        .none, .host => {},
        .failed => |message| return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = message,
        }),
    };
    const session_host = if (state.cfg.allowsAcpMcp()) mcp_preparation.takeHost() else null;
    var session_host_owned = true;
    defer if (state.cfg.allowsAcpMcp() and session_host_owned) if (session_host) |h| h.destroy();

    if (state.active_session) |*active| {
        if (sameSessionId(active.session_id, session_id) and workspace != null) {
            server.cancelAndReapActivePrompt(state);
            server.stopSubagentsForReopen(state);
            try server.releaseActiveSession(state);
        }
    }
    if (state.active_session) |*active| {
        if (sameSessionId(active.session_id, session_id)) {
            return reloadActiveSession(state, alloc, msg, kind, &mcp_configs, session_host, &session_host_owned, observer_hooks);
        }
    }

    var sink: session_sink.SessionSink = .none;
    var sink_owned = true;
    defer if (sink_owned) sink.close();
    var v2_resumed: ?session_adapter.Resumed = null;
    defer if (v2_resumed) |*value| value.deinit(alloc);
    const v2_store = server.sessionsStore(state) orelse return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.internal_error,
        .message = "Session store not available",
    });
    {
        var notice: ConversionNotice = .{ .state = state, .session_id = session_id, .replays_history = kind.replaysHistory() };
        v2_store.notice = .{ .context = &notice, .emit = ConversionNotice.emit };
        defer v2_store.notice = null;
        const log = session_adapter.Session.resumeSessionWithoutWaiting(alloc, v2_store, .{ .id = session_id }, workspace_root, .acp) catch |err|
            return handleLoadFailure(state, alloc, msg, session_id, err);
        sink = .{ .v2 = log };
        v2_resumed = sink.durableState(alloc, workspace_root) catch |err|
            return handleLoadFailure(state, alloc, msg, session_id, err);
    }
    const durable: *const session_codec.DurableSessionState = &v2_resumed.?.state;

    const sid_copy = try alloc.dupe(u8, durable.id);
    var sid_owned = true;
    defer if (sid_owned) alloc.free(sid_copy);
    const effective_provider = if (state.process_provider_override)
        state.provider
    else
        durable.preferences.provider;
    const effective_model = if (state.process_model_override or state.process_provider_override)
        state.selected_model
    else
        durable.preferences.model;
    var staged_credential = server.prepareCredentialForProvider(state, effective_provider) catch |err| {
        if (err == error.GoogleSignInRequired) {
            return state.writer.writeError(alloc, msg.id, .{
                .code = ErrorCode.invalid_request,
                .message = credentials.google_sign_in_required_message,
            });
        }
        if (err == error.GoogleSessionDamaged) {
            return state.writer.writeError(alloc, msg.id, .{
                .code = ErrorCode.invalid_request,
                .message = credentials.google_session_damaged_message,
            });
        }
        if (err != error.ProviderCredentialUnavailable) return err;
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_request,
            .message = server.missingCredentialMessage(effective_provider),
        });
    };
    defer if (staged_credential) |*credential| credential.deinit(alloc);
    const model_copy = try alloc.dupe(u8, effective_model);
    var model_owned = true;
    defer if (model_owned) alloc.free(model_copy);

    var session_rt = session_runtime.SessionRuntime.init(state.cfg.max_history_turns);
    var session_rt_owned = true;
    defer if (session_rt_owned) session_rt.deinit(alloc);
    try session_rt.restoreWithPermissionState(
        alloc,
        durable.conversation_language,
        durable.history,
        durable.permission_state,
    );
    var client_system_prompt: ?[]u8 = restoredClientSystemPrompt(state.alloc, sink) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ClientSystemPromptUnreadable => return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.internal_error,
            .message = "Session client system prompt could not be restored",
        }),
    };
    defer if (client_system_prompt) |text| state.alloc.free(text);
    session_rt.configureWebFetchArtifactBlobs(alloc, try sink.childCapability(), sink.id().?);
    server.cancelAndReapActivePrompt(state);
    activateSession(state, .{
        .session_id = sid_copy,
        .sink = sink,
        .model = model_copy,
        .provider = effective_provider,
        .credential = if (staged_credential) |*credential| credential else null,
        .fast_mode = durable.preferences.fast_mode,
        .ultrafast_mode = restoredUltrafastMode(state, durable.preferences.ultrafast_mode),
        .effort = durable.preferences.effort,
        .session_rt = session_rt,
        .mcp_host = session_host,
        .client_system_prompt = client_system_prompt,
        .workspace = if (workspace) |*binding| binding else null,
    }) catch
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.internal_error,
            .message = "Failed to save active session",
        });
    client_system_prompt = null;
    sink_owned = false;
    sid_owned = false;
    model_owned = false;
    session_rt_owned = false;
    session_host_owned = false;
    var sources: runtime_tool_presentation.ReplayedSavedOutputSources = .{};
    defer sources.deinit(alloc);
    if (kind.replaysHistory()) {
        try sendActiveHistoryUpdates(state, alloc, session_id, &sources);
    }
    prompt_handler.sendHeldStoreNotices(state, session_id, kind.replaysHistory());
    try notifyPendingAcceptedInputs(state, alloc, session_id);
    try sendActiveSessionInfoUpdate(state, alloc);
    try sendAvailableCommandsForState(state, alloc, session_id);

    setObserverHooks(state, observer_hooks);
    try writeLoadSessionResponse(
        state,
        alloc,
        msg,
        state.active_session.?.model,
        observer_hooks,
    );
}

fn appendMcpConfigs(
    state: *server.ServerState,
    alloc: Allocator,
    params_raw: ?[]const u8,
    workspace_root: []const u8,
    configs: *mcp_servers.OwnedServerConfigs,
) !void {
    var project = try loadProjectMcpConfigs(state, alloc, workspace_root);
    defer project.deinit(alloc);
    if (!profileMcpRequested(alloc, params_raw)) {
        try project_config.appendWorkspaceAfterAcpPrimary(alloc, &configs.items, &project.configs);
        return;
    }
    const home = state.cfg.home_override orelse io_mod.homeDir() orelse {
        debug_trace.logf("mcp", "ACP profile MCP servers skipped reason=no_home", .{});
        try project_config.appendWorkspaceAfterAcpPrimary(alloc, &configs.items, &project.configs);
        return;
    };
    const config_path = try builtin_mcp.configPathFromHome(alloc, home);
    defer alloc.free(config_path);
    var loaded: builtin_mcp.NativeConfigs = .{};
    defer loaded.deinit(alloc);
    var profile = builtin_mcp.readProfile(alloc, config_path, &loaded.diagnostics) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        debug_trace.logf("mcp", "ACP profile MCP servers unavailable err={s}", .{@errorName(err)});
        try project_config.appendWorkspaceAfterAcpPrimary(alloc, &configs.items, &project.configs);
        return;
    };
    defer {
        for (profile.items) |*config| config.deinit(alloc);
        profile.deinit(alloc);
    }
    var mod_configs: std.ArrayList(mcp_contract.McpServerConfig) = .empty;
    defer {
        for (mod_configs.items) |*config| config.deinit(alloc);
        mod_configs.deinit(alloc);
    }
    if (comptime !build_options.libfx) {
        mod_configs = try builtin_mcp.loadModServersForProfile(alloc, home, profile.items, &loaded.diagnostics, &loaded.mod_pins, &loaded.mods_root);
    }
    try builtin_mcp.mergeNativeConfigsWithMods(alloc, &loaded, &profile, &mod_configs, &project);
    var inherited = try io_mod.cloneEnvironMap(alloc);
    defer inherited.deinit();
    try builtin_mcp.composeHostConfigs(alloc, &loaded, configs.items.items, &inherited);
    debug_trace.logf("mcp", "ACP profile MCP servers requested count={d} notes={d}", .{ loaded.configs.items.len, loaded.diagnostics.items.len });
    const notes = try builtin_mcp.renderNotes(alloc, loaded.diagnostics.items);
    configs.setNotes(alloc, notes);
    try configs.items.appendSlice(alloc, loaded.configs.items);
    loaded.configs.clearRetainingCapacity();
    if (comptime !build_options.libfx) {
        if (configs.mod_pins) |*p| p.deinit(alloc);
        configs.mod_pins = loaded.mod_pins;
        loaded.mod_pins = null;
        if (configs.mods_root) |r| alloc.free(r);
        configs.mods_root = loaded.mods_root;
        loaded.mods_root = null;
    }
}

fn profileMcpRequested(alloc: Allocator, params_raw: ?[]const u8) bool {
    const raw = params_raw orelse return false;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{}) catch return false;
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    return acp_types.fxMetaBool(parsed.value.object, "profileMcpServers") orelse false;
}

fn loadProjectMcpConfigs(
    state: *server.ServerState,
    alloc: Allocator,
    workspace_root: []const u8,
) !project_config.WorkspaceParseResult {
    var choices = if (state.cfg.home_override) |home|
        config_runtime.loadProjectMcpChoicesFromHome(alloc, home, workspace_root) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            debug_trace.logf("mcp", "ACP workspace MCP choices unavailable err={s}", .{@errorName(err)});
            return .{};
        }
    else
        config_runtime.loadProjectMcpChoices(alloc, workspace_root) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            debug_trace.logf("mcp", "ACP workspace MCP choices unavailable err={s}", .{@errorName(err)});
            return .{};
        };
    defer choices.deinit(alloc);

    var workspace = try workspace_config.load(
        alloc,
        workspace_root,
        .workspace,
        choices.choices,
    );
    errdefer workspace.deinit(alloc);
    traceAcpWorkspaceDiagnostics(workspace.diagnostics.items);
    for (workspace.configs.items) |*config| {
        if (config.transport != .stdio or config.cwd != null) continue;
        config.cwd = try alloc.dupe(u8, workspace_root);
    }
    return workspace;
}

fn traceAcpWorkspaceDiagnostics(diagnostics: []const project_config.WorkspaceDiagnostic) void {
    if (!debug_trace.isScopeEnabled("mcp")) return;
    for (diagnostics) |diagnostic| {
        var name_buf: [256]u8 = undefined;
        var variable_buf: [160]u8 = undefined;
        debug_trace.logf(
            "mcp",
            "ACP workspace MCP config skipped cause={s} server={s} field={s} variable={s}",
            .{
                @tagName(diagnostic.cause),
                if (diagnostic.server_name) |name|
                    debug_trace.terminalPreview(name_buf[0..], name)
                else
                    "none",
                if (diagnostic.environment_field) |field| @tagName(field) else "none",
                if (diagnostic.environment_variable) |name|
                    debug_trace.terminalPreview(variable_buf[0..], name)
                else
                    "none",
            },
        );
    }
}

fn sameSessionId(active_session_id: []const u8, requested_session_id: []const u8) bool {
    return std.mem.eql(u8, active_session_id, requested_session_id);
}

fn reloadActiveSession(
    state: *server.ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    kind: RestoreKind,
    mcp_configs: *const mcp_servers.OwnedServerConfigs,
    session_host: ?*mcp_host.Host,
    session_host_owned: *bool,
    observer_hooks: ?libfx_hooks.Config,
) !void {
    const active = &state.active_session.?;
    const session_id = active.session_id;
    server.cancelAndReapActivePrompt(state);
    if (state.cfg.allowsNativeTools()) if (state.subagent_host) |subagents| {
        const interrupted = subagents.interruptApprovalWaits();
        if (interrupted > 0) {
            debug_trace.logf("acp", "event=reload_interrupted_approval_waits session={s} count={d} reason=approval_reaches_no_client", .{ session_id, interrupted });
        }
    };
    const previous_host = active.mcp_host;
    const subagents_working = state.cfg.allowsNativeTools() and if (state.subagent_host) |subagents| !subagents.quiet() else false;
    const in_place = state.cfg.allowsAcpMcp() and subagents_working and previous_host != null;
    if (in_place) {
        debug_trace.logf("acp", "event=reload_mcp_in_place session={s} reason=subagents_working", .{session_id});
        mcp_servers.reloadHost(alloc, previous_host.?, mcp_configs) catch |err| {
            debug_trace.logf("acp", "event=reload_mcp_in_place_failed session={s} err={s}", .{ session_id, @errorName(err) });
            const message = try alloc.print("MCP servers could not be reloaded: {s}", .{@errorName(err)});
            defer alloc.free(message);
            return state.writer.writeError(alloc, msg.id, .{
                .code = ErrorCode.internal_error,
                .message = message,
            });
        };
    }
    {
        state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
        defer state.subagent_authority_mutex.unlock(io_mod.getIo());
        if (!in_place) {
            active.mcp_host = session_host;
            session_host_owned.* = false;
        }
        const start = server.loadStartingMode(state, alloc);
        active.mode = start.id;
        active.permission_mode = start.permission_mode;
        active.observer_hooks = observer_hooks;
    }
    if (state.cfg.allowsAcpMcp() and !in_place) if (previous_host) |h| h.stop();
    if (state.subagent_host == null) server.enableSubagentHost(state);
    var sources: runtime_tool_presentation.ReplayedSavedOutputSources = .{};
    defer sources.deinit(alloc);
    if (kind.replaysHistory()) {
        try sendActiveHistoryUpdates(state, alloc, session_id, &sources);
    }
    prompt_handler.sendHeldStoreNotices(state, session_id, kind.replaysHistory());
    try notifyPendingAcceptedInputs(state, alloc, session_id);
    try sendActiveSessionInfoUpdate(state, alloc);
    try sendAvailableCommandsForState(state, alloc, session_id);
    return writeLoadSessionResponse(state, alloc, msg, active.model, observer_hooks);
}

fn setObserverHooks(state: *server.ServerState, observer_hooks: ?libfx_hooks.Config) void {
    state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
    defer state.subagent_authority_mutex.unlock(io_mod.getIo());
    state.active_session.?.observer_hooks = observer_hooks;
}

fn writeLoadSessionResponse(
    state: *server.ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    model: []const u8,
    observer_hooks: ?libfx_hooks.Config,
) !void {
    try server.refreshModelCatalogForOptions(state);
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll("{\"configOptions\":[");
    if (comptime !host_target.is_wasm) {
        try writeProviderConfigOption(&out.writer, state.active_session.?.provider, state.configured_providers.definitions);
        try out.writer.writeAll(",");
    }
    try writeModelConfigOption(
        &out.writer,
        model,
        state.capability_resolver.catalogEntries(),
    );
    try out.writer.writeAll(",");
    try writeModeConfigOption(
        &out.writer,
        state.cfg.mode_registry,
        state.active_session.?.mode,
    );
    if (effortConfigState(state)) |config| {
        try out.writer.writeAll(",");
        try writeEffortConfigOption(&out.writer, config.efforts, config.current);
    }
    if (fastConfigState(state)) |current| {
        try out.writer.writeAll(",");
        try writeFastConfigOption(&out.writer, current);
    }
    if (ultrafastConfigState(state)) |current| {
        try out.writer.writeAll(",");
        try writeUltrafastConfigOption(&out.writer, current);
    }
    try out.writer.writeAll("],\"modes\":{\"currentModeId\":");
    try writeJsonStr(state.active_session.?.mode, &out.writer);
    try out.writer.writeAll(",\"availableModes\":");
    try writeModesArray(&out.writer, state.cfg.mode_registry);
    try out.writer.writeByte('}');
    if (observer_hooks != null) try out.writer.writeAll(",\"_meta\":{\"fx\":{\"hooksVersion\":1}}");
    try out.writer.writeByte('}');

    try state.writer.writeResponse(alloc, msg.id, out.writer.buffered());
    prompt_handler.sendStartupNotes(state, state.active_session.?.session_id);
}

fn freshAcpState(
    state: *server.ServerState,
    alloc: Allocator,
    workspace_root: []const u8,
) !session_codec.DurableSessionState {
    const now = io_mod.milliTimestamp();
    const id = try session_store.generateSessionId(alloc);
    errdefer alloc.free(id);
    const origin = try alloc.dupe(u8, workspace_root);
    errdefer alloc.free(origin);
    const workspace = try alloc.dupe(u8, workspace_root);
    errdefer alloc.free(workspace);
    const model = try alloc.dupe(u8, state.configured_model);
    errdefer alloc.free(model);
    const history = try alloc.alloc(types.HistoryTurn, 0);
    errdefer alloc.free(history);
    return .{
        .id = id,
        .origin_workspace_root = origin,
        .workspace_root = workspace,
        .created_at_ms = now,
        .updated_at_ms = now,
        .conversation_language = session_runtime.ConversationLanguage.default(),
        .preferences = .{
            .provider = state.provider,
            .model = model,
            .effort = state.effort,
            .fast_mode = state.fast_mode,
            .ultrafast_mode = state.configured_ultrafast_mode,
        },
        .history = history,
        .total_input_tokens = 0,
        .total_output_tokens = 0,
    };
}

fn restoredUltrafastMode(state: *const server.ServerState, preference: bool) bool {
    return state.process_ultrafast_override orelse preference;
}

const SessionActivation = struct {
    session_id: []u8,
    sink: session_sink.SessionSink,
    model: []u8,
    provider: model_provider.ProviderId,
    credential: ?*credentials.Credential = null,
    fast_mode: bool,
    ultrafast_mode: bool,
    effort: types.ReasoningEffort,
    session_rt: session_runtime.SessionRuntime,
    mcp_host: ?*mcp_host.Host = null,
    client_system_prompt: ?[]u8 = null,
    workspace: ?*workspace_binding.Binding = null,
};

fn restoredClientSystemPrompt(
    alloc: Allocator,
    sink: session_sink.SessionSink,
) error{ OutOfMemory, ClientSystemPromptUnreadable }![]u8 {
    const text = sink.savedClientPrompt(alloc) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            debug_trace.logf(
                "acp",
                "client system prompt unreadable session={s} err={s}",
                .{ sink.id() orelse "", @errorName(err) },
            );
            return error.ClientSystemPromptUnreadable;
        },
    };
    return text orelse &.{};
}

fn activateSession(state: *server.ServerState, activation: SessionActivation) !void {
    server.stopSubagentsForSwitch(state);
    try server.releaseActiveSession(state);
    const client_system_prompt: []u8 = activation.client_system_prompt orelse &.{};
    if (activation.workspace) |binding| try workspace_binding.commit(state, binding);
    if (activation.credential) |credential| server.adoptServerCredential(state, credential);
    const start = server.loadStartingMode(state, state.alloc);
    const tool_identities = try activation.sink.restoreToolIdentities(state.alloc);
    state.active_session = .{
        .session_id = activation.session_id,
        .sink = activation.sink,
        .client_system_prompt = client_system_prompt,
        .tool_identities = tool_identities,
        .model = activation.model,
        .provider = activation.provider,
        .mode = start.id,
        .workspace_root = state.workspace_root,
        .api_key = state.api_key,
        .credential_source = state.credential_source,
        .credential_refresh_after_ms = state.credential_refresh_after_ms,
        .account_id = state.account_id,
        .agent_step_limit = state.agent_step_limit,
        .max_tool_result_bytes = state.max_tool_result_bytes,
        .fast_mode = activation.fast_mode,
        .ultrafast_mode = activation.ultrafast_mode,
        .effort = activation.effort,
        .first_call_tool_choice = state.first_call_tool_choice,
        .permission_mode = start.permission_mode,
        .permission_rules = state.permission_rules,
        .session_rt = activation.session_rt,
        .mcp_host = activation.mcp_host,
        .cancel_flag = std.atomic.Value(bool).init(false),
        .pending_prompt_id = null,
    };
    state.active_session.?.sink.watchCancel(&state.active_session.?.cancel_intent);
    server.enableSubagentHost(state);
}

pub fn v2StorageFaultMessage(comptime what: []const u8, err: anyerror) ?[]const u8 {
    return switch (err) {
        error.AccessDenied => what ++ ": permission denied",
        error.ReadOnlyFileSystem => what ++ ": the disk is read-only",
        error.NoSpaceLeft => what ++ ": the disk is full",
        error.FileTooBig => what ++ ": a file-size limit was reached",
        else => null,
    };
}

const ConversionNotice = struct {
    state: *server.ServerState,
    session_id: []const u8,
    replays_history: bool,

    fn emit(context: ?*anyopaque, text: []const u8) void {
        const notice: *ConversionNotice = @ptrCast(@alignCast(context.?));
        prompt_handler.sendStoreNotice(notice.state, notice.session_id, text, notice.replays_history);
    }
};

fn handleLoadFailure(
    state: *server.ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    session_id: []const u8,
    err: anyerror,
) !void {
    debug_trace.logf(
        "acp",
        "session operation=load outcome=failed error={s}",
        .{@errorName(err)},
    );
    if (state.sessions_v2 != null) {
        if (v2StorageFaultMessage("Session could not be loaded", err)) |message| {
            return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.internal_error, .message = message });
        }
    }
    if (err == error.SessionWorkspaceRebindFailed) {
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.internal_error,
            .message = "Failed to persist session workspace rebind",
        });
    }
    if (err == error.SessionBusy) {
        const holder_pid = if (server.sessionsStore(state)) |store| store.holderPid(session_id) else null;
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.internal_error,
            .message = "Session is busy",
            .holder_pid = holder_pid,
        });
    }
    if (err == error.InvalidSessionId) {
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Invalid session ID",
        });
    }
    if (err == error.OneOffSessionNotResumable) {
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Subagent child sessions cannot be resumed directly",
        });
    }
    if (err == error.InvalidSessionFormat or
        err == error.UnsupportedSessionSchema or
        err == error.UnsupportedSessionFormat or
        err == error.LegacySessionTooLarge or
        err == error.LegacySessionReadResourceExhausted or
        err == error.SessionAuthorityBoundaryUnavailable or
        err == error.SessionAuthorityIntentCleanupPending or
        err == error.SessionPathUnsafe or
        err == error.DurablePathUnsafe)
    {
        if (state.sessions_v2) |*store| if (err == error.InvalidSessionFormat) if (store.conversionProblem()) |problem| {
            const message = try alloc.print("Session could not be loaded (InvalidSessionFormat): {s}", .{problem});
            defer alloc.free(message);
            return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.internal_error, .message = message });
        };
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.internal_error,
            .message = "Session could not be loaded",
        });
    }
    return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Session not found",
    });
}

pub fn handleListSessions(state: *server.ServerState, alloc: Allocator, msg: *jsonrpc.Message) !void {
    var params_arena = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(params_arena);
    const params = parseListSessionsParams(params_arena.allocator(), msg) catch
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Invalid params",
        });
    const v2_store = server.sessionsStore(state) orelse return state.writer.writeResponse(alloc, msg.id, "{\"sessions\":[]}");
    return listV2Sessions(state, alloc, msg, v2_store, params);
}

pub const SessionListing = struct {
    v1_roots: session_adapter.V1Roots,
    next_updated_at_ms: i64,
    next_id: []u8,

    pub fn deinit(listing: *SessionListing, alloc: Allocator) void {
        listing.v1_roots.deinit(alloc);
        alloc.free(listing.next_id);
        listing.* = undefined;
    }

    fn continuesAt(listing: *const SessionListing, continuation: session_store.ResumableSessionContinuation) bool {
        return listing.next_updated_at_ms == continuation.updated_at_ms and std.mem.eql(u8, listing.next_id, continuation.id);
    }
};

fn takeV1Roots(
    state: *server.ServerState,
    v2_store: *session_adapter.Store,
    continuation: ?session_store.ResumableSessionContinuation,
) !session_adapter.V1Roots {
    const held = state.session_listing;
    state.session_listing = null;
    if (held) |listing| {
        if (continuation) |position| {
            if (listing.continuesAt(position)) {
                debug_trace.logf("acp", "session operation=list v1_roots=reused", .{});
                state.alloc.free(listing.next_id);
                return listing.v1_roots;
            }
        }
        const reason: []const u8 = if (continuation == null) "new_listing" else "other_cursor";
        debug_trace.logf("acp", "session operation=list v1_roots=dropped reason={s}", .{reason});
        var stale = listing;
        stale.deinit(state.alloc);
    }
    debug_trace.logf("acp", "session operation=list v1_roots=read", .{});
    return session_adapter.readV1Roots(v2_store, state.alloc);
}

fn listV2Sessions(
    state: *server.ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    v2_store: *session_adapter.Store,
    params: ListSessionsParams,
) !void {
    const cwd = if (params.cwd) |value| session_store_paths.normalizeWorkspaceRoot(value) else null;
    var v1_roots = takeV1Roots(state, v2_store, params.continuation) catch |err| {
        debug_trace.logf("acp", "session operation=list outcome=failed backend=v2 error={s}", .{@errorName(err)});
        try state.writer.writeResponse(alloc, msg.id, "{\"sessions\":[]}");
        return;
    };
    var kept = false;
    defer if (!kept) v1_roots.deinit(state.alloc);
    var page = session_adapter.listPageWithV1Roots(v2_store, alloc, &v1_roots, cwd, params.continuation, session_store.session_list_default_limit) catch |err| {
        debug_trace.logf("acp", "session operation=list outcome=failed backend=v2 error={s}", .{@errorName(err)});
        try state.writer.writeResponse(alloc, msg.id, "{\"sessions\":[]}");
        return;
    };
    defer page.deinit(alloc);
    if (page.has_more and page.summaries.items.len > 0) {
        const last = page.summaries.items[page.summaries.items.len - 1];
        const next_id = try state.alloc.dupe(u8, last.id);
        state.session_listing = .{ .v1_roots = v1_roots, .next_updated_at_ms = last.updated_at_ms, .next_id = next_id };
        kept = true;
    }
    try writeSessionPage(state, alloc, msg, page.summaries.items, page.has_more);
}

fn writeSessionPage(
    state: *server.ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    summaries: []const session_store.SessionSummary,
    has_more: bool,
) !void {
    var next_cursor_buf: [320]u8 = undefined;
    const next_cursor = if (has_more and summaries.len > 0)
        try std.mem.print(&next_cursor_buf, "v1:{d}:{s}", .{
            summaries[summaries.len - 1].updated_at_ms,
            summaries[summaries.len - 1].id,
        })
    else
        null;

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    try out.writer.writeAll("{\"sessions\":[");
    var wrote_session = false;
    for (summaries) |summary| {
        const workspace_root = summary.workspace_root orelse {
            debug_trace.logf(
                "acp",
                "session operation=list outcome=omitted id={s} reason=workspace_unknown",
                .{summary.id},
            );
            continue;
        };
        if (!std.Io.Dir.path.isAbsolute(workspace_root)) {
            debug_trace.logf(
                "acp",
                "session operation=list outcome=omitted id={s} reason=workspace_not_absolute",
                .{summary.id},
            );
            continue;
        }
        if (wrote_session) try out.writer.writeAll(",");
        wrote_session = true;
        try out.writer.writeAll("{\"sessionId\":");
        try writeJsonStr(summary.id, &out.writer);
        try out.writer.writeAll(",\"cwd\":");
        try writeJsonStr(workspace_root, &out.writer);
        if (summary.title) |title| {
            try out.writer.writeAll(",\"title\":");
            try writeJsonStr(title, &out.writer);
        }
        if (try formatIso8601(alloc, summary.updated_at_ms)) |iso| {
            defer alloc.free(iso);
            try out.writer.writeAll(",\"updatedAt\":");
            try writeJsonStr(iso, &out.writer);
        }
        try out.writer.writeAll("}");
    }
    try out.writer.writeAll("]");
    if (next_cursor) |cursor| {
        try out.writer.writeAll(",\"nextCursor\":");
        try writeJsonStr(cursor, &out.writer);
    }
    try out.writer.writeAll("}");

    try state.writer.writeResponse(alloc, msg.id, out.writer.buffered());
}

const ListSessionsParams = struct {
    cwd: ?[]const u8 = null,
    continuation: ?session_store.ResumableSessionContinuation = null,
};

fn parseListSessionsParams(
    alloc: Allocator,
    msg: *jsonrpc.Message,
) !ListSessionsParams {
    const raw = msg.params_raw orelse return .{};
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{}) catch
        return error.InvalidParams;
    if (parsed.value != .object) return error.InvalidParams;
    var result = ListSessionsParams{};
    if (parsed.value.object.get("cwd")) |cwd| {
        if (cwd != .null) {
            if (cwd != .string or !std.Io.Dir.path.isAbsolute(cwd.string)) {
                return error.InvalidParams;
            }
            result.cwd = cwd.string;
        }
    }
    if (parsed.value.object.get("cursor")) |cursor| {
        if (cursor != .null) {
            if (cursor != .string) return error.InvalidParams;
            result.continuation = parseListCursor(cursor.string) catch
                return error.InvalidParams;
        }
    }
    return result;
}

fn parseListCursor(raw: []const u8) !session_store.ResumableSessionContinuation {
    if (raw.len == 0 or raw.len > 320) return error.InvalidParams;
    var fields = std.mem.splitScalar(u8, raw, ':');
    if (!std.mem.eql(u8, fields.next() orelse return error.InvalidParams, "v1")) {
        return error.InvalidParams;
    }
    const updated_at_ms = std.fmt.parseInt(
        i64,
        fields.next() orelse return error.InvalidParams,
        10,
    ) catch return error.InvalidParams;
    const id = fields.next() orelse return error.InvalidParams;
    if (updated_at_ms < 0 or fields.next() != null) return error.InvalidParams;
    session_store.validateSessionId(id) catch return error.InvalidParams;
    return .{ .updated_at_ms = updated_at_ms, .id = id };
}

fn sendActiveHistoryUpdates(
    state: *server.ServerState,
    alloc: Allocator,
    session_id: []const u8,
    sources: *runtime_tool_presentation.ReplayedSavedOutputSources,
) !void {
    const active = &state.active_session.?;
    if (active.sink.keeps(.turns)) {
        const Visitor = struct {
            state: *server.ServerState,
            alloc: Allocator,
            session_id: []const u8,
            sources: *runtime_tool_presentation.ReplayedSavedOutputSources,

            pub fn append(self: *@This(), turn: types.HistoryTurn) !void {
                try sendHistoryTurnAsUpdates(self.state, self.alloc, self.session_id, self.sources, turn);
            }
        };
        var visitor = Visitor{ .state = state, .alloc = alloc, .session_id = session_id, .sources = sources };
        return active.sink.visitHistory(alloc, &visitor);
    }
    for (active.session_rt.agent.history.items) |turn| {
        try sendHistoryTurnAsUpdates(state, alloc, session_id, sources, turn);
    }
}

fn sendHistoryTurnAsUpdates(
    state: *server.ServerState,
    alloc: Allocator,
    session_id: []const u8,
    sources: *runtime_tool_presentation.ReplayedSavedOutputSources,
    turn: types.HistoryTurn,
) !void {
    switch (turn) {
        .assistant => |assistant| try sendUserHistoryTurn(state, alloc, session_id, assistant.user),
        .interrupted => |interrupted| try sendUserHistoryTurn(state, alloc, session_id, interrupted.user),
        .compacted_summary => return,
    }

    switch (turn) {
        .assistant => |assistant| {
            try sendExecutionHistory(state, alloc, session_id, sources, assistant.execution);
            try sendAgentHistoryChunk(state, alloc, session_id, assistant.assistant);
        },
        .interrupted => |i| {
            try sendExecutionHistory(state, alloc, session_id, sources, i.execution);
            if (i.assistant) |assistant| try sendAgentHistoryChunk(state, alloc, session_id, assistant);
            try sendAgentHistoryChunk(
                state,
                alloc,
                session_id,
                session_runtime.interruptedTurnNotice(i).body,
            );
        },
        .compacted_summary => {},
    }
}

fn sendUserHistoryTurn(
    state: *server.ServerState,
    alloc: Allocator,
    session_id: []const u8,
    user: types.UserTurn,
) !void {
    if (std.mem.eql(u8, user.text, session_runtime.resumed_request_prompt)) {
        return sendAgentHistoryChunk(state, alloc, session_id, session_runtime.resumed_request_notice.body);
    }
    if (user.author != .user) {
        debug_trace.logf("acp", "history replay skipped non-user prompt author={s} bytes={d}", .{ @tagName(user.author), user.text.len });
        return;
    }
    var message_id: acp_types.MessageIdBuffer = undefined;
    const stable_message_id = acp_types.generateMessageId(&message_id);
    if (user.text.len > 0) {
        try sendUserHistoryChunk(state, alloc, session_id, stable_message_id, user.text);
    }
    for (user.images) |attachment| {
        var snapshot = image_attachments.loadVerifiedSnapshot(alloc, attachment, .{}) catch |err| {
            if (err == error.OutOfMemory) return err;
            debug_trace.logf(
                "acp",
                "image history replay omitted id={d} err={s}",
                .{ attachment.id, @errorName(err) },
            );
            var unavailable: [96]u8 = undefined;
            const notice = try std.mem.print(
                &unavailable,
                "Image #{d} unavailable",
                .{attachment.id},
            );
            try sendUserHistoryChunk(state, alloc, session_id, stable_message_id, notice);
            continue;
        };
        defer snapshot.deinit(alloc);
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try out.writer.writeAll("{\"sessionId\":");
        try writeJsonStr(session_id, &out.writer);
        try out.writer.writeAll(",\"update\":");
        try acp_types.writeUserImageChunk(
            &out.writer,
            stable_message_id,
            snapshot.media_type,
            snapshot.bytes,
        );
        try out.writer.writeAll("}");
        try state.writer.writeNotification(alloc, "session/update", out.writer.buffered());
    }
}

fn sendUserHistoryChunk(
    state: *server.ServerState,
    alloc: Allocator,
    session_id: []const u8,
    message_id: []const u8,
    text: []const u8,
) !void {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll("{\"sessionId\":");
    try writeJsonStr(session_id, &out.writer);
    try out.writer.writeAll(",\"update\":");
    try acp_types.writeUserMessageChunk(
        &out.writer,
        message_id,
        text,
    );
    try out.writer.writeAll("}");
    try state.writer.writeNotification(alloc, "session/update", out.writer.buffered());
}

fn sendExecutionHistory(
    state: *server.ServerState,
    alloc: Allocator,
    session_id: []const u8,
    sources: *runtime_tool_presentation.ReplayedSavedOutputSources,
    execution: types.ExecutionMemory,
) !void {
    if (execution.isEmpty()) return;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(arena_state);
    const frames = try planExecutionReplay(
        arena_state.allocator(),
        tool_call_presentation.activeToolRegistry(state),
        activeSessionHost(state),
        if (state.active_session) |*active| &active.tool_identities else null,
        .{
            .alloc = alloc,
            .workspace_root = if (state.active_session) |*active| active.workspace_root else state.workspace_root,
            .sources = sources,
        },
        execution,
    );
    for (frames) |frame| {
        switch (frame) {
            .assistant_text => |text| try sendAgentHistoryChunk(state, alloc, session_id, text),
            .steering_text => |text| {
                if (agent_frame.isFrame(text)) {
                    debug_trace.logf("acp", "event=history_steering_skipped reason=subagent_frame bytes={d}", .{text.len});
                    continue;
                }
                if (std.mem.eql(u8, text, turn_continuation.resume_notice)) {
                    try sendAgentHistoryChunk(state, alloc, session_id, session_runtime.resumed_request_notice.body);
                    continue;
                }
                if (recovery_prompt.fromSaved(text) != null) {
                    debug_trace.logf("acp", "event=history_steering_skipped reason=recovery_prompt bytes={d}", .{text.len});
                    continue;
                }
                try sendSteeringHistoryChunk(state, alloc, session_id, text);
            },
            .tool_call => |call| try sendHistoryToolCall(state, alloc, session_id, call),
        }
    }
}

const ReplayToolCall = struct {
    id: []const u8,
    name: []const u8,
    title: []const u8,
    meta: acp_types.ToolCallMeta,
    kind: acp_types.ToolCallKind,
    status: acp_types.ToolCallStatus,
    raw_input: ?std.json.Value,
    content_text: ?[]const u8,
};

const ReplayFrame = union(enum) {
    assistant_text: []const u8,
    steering_text: []const u8,
    tool_call: ReplayToolCall,
};

fn replayStatus(result: ?types.PersistedToolResult) acp_types.ToolCallStatus {
    const r = result orelse return .pending;
    return switch (r.status) {
        .success => .completed,
        .failure => .failed,
    };
}

fn findToolResultIndex(results: []const types.PersistedToolResult, call_id: []const u8) ?usize {
    for (results, 0..) |result, i| {
        if (std.mem.eql(u8, result.tool_call_id, call_id)) return i;
    }
    return null;
}

const ReplaySources = struct {
    alloc: Allocator,
    workspace_root: []const u8,
    sources: *runtime_tool_presentation.ReplayedSavedOutputSources,
};

fn planToolCallFrame(
    arena: Allocator,
    registry: tool_dispatch.Registry,
    session_host: ?*mcp_host.Host,
    identities: ?*tool_call_identities.Record,
    replay_sources: ReplaySources,
    replayed_call: types.ToolCall,
    result: ?types.PersistedToolResult,
) !ReplayToolCall {
    var call = replayed_call;
    call.resolved_display_target = try runtime_tool_presentation.readToolResultDisplayTarget(
        arena,
        registry,
        call,
        replay_sources.sources,
    );
    if (result) |saved| try replay_sources.sources.record(
        replay_sources.alloc,
        registry,
        replay_sources.workspace_root,
        call,
        saved,
    );
    const shown = try tool_call_presentation.shownCall(arena, call);
    const name = tool_call_presentation.acpToolName(shown.name);
    const mcp_identity = if (registry.lookup(shown.name) == null)
        (if (session_host) |h| try h.catalog.toolIdentity(arena, shown.name) else null) orelse
            if (identities) |record| try record.lookup(arena, shown.name) else null
    else
        null;
    const presentation = try tool_call_presentation.describeToolCall(registry, arena, shown, mcp_identity);
    const masked_arguments = try agent_execution_memory.redactToolArgumentsJson(arena, shown.name, shown.arguments_json);
    const parsed: ?std.json.Parsed(std.json.Value) = std.json.parseFromSlice(
        std.json.Value,
        arena,
        masked_arguments,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
    return .{
        .id = call.id,
        .name = name,
        .title = presentation.title,
        .meta = presentation.meta,
        .kind = tool_call_presentation.mapToolKind(name),
        .status = replayStatus(result),
        .raw_input = if (parsed) |p| p.value else null,
        .content_text = if (result) |r| blk: {
            const content = if (r.status == .failure) (r.display_output orelse r.output) else r.output;
            break :blk if (content.len > 0)
                try tool_call_presentation.shellUpdateContentText(arena, call.name, content) orelse
                    tool_call_presentation.toolUpdateContentText(r.status == .failure, content)
            else
                null;
        } else null,
    };
}

fn activeSessionHost(state: *server.ServerState) ?*mcp_host.Host {
    if (comptime host_target.is_wasm) return null;
    if (!state.cfg.allowsAcpMcp()) return null;
    const session = if (state.active_session) |*active| active else return null;
    return session.mcp_host;
}

fn planExecutionReplay(
    arena: Allocator,
    registry: tool_dispatch.Registry,
    session_host: ?*mcp_host.Host,
    identities: ?*tool_call_identities.Record,
    replay_sources: ReplaySources,
    execution: types.ExecutionMemory,
) ![]ReplayFrame {
    var frames: std.ArrayList(ReplayFrame) = .empty;
    var steering_index = try appendSteeringReplay(arena, &frames, execution.steering, 0, 0);
    for (execution.tool_steps, 0..) |step, step_index| {
        if (step.assistant) |assistant| {
            if (assistant.len > 0) try frames.append(arena, .{ .assistant_text = assistant });
        }
        const matched = try arena.alloc(bool, step.tool_results.len);
        @memset(matched, false);
        for (step.tool_calls) |call| {
            const result: ?types.PersistedToolResult = if (findToolResultIndex(step.tool_results, call.id)) |i| blk: {
                matched[i] = true;
                break :blk step.tool_results[i];
            } else null;
            try frames.append(arena, .{ .tool_call = try planToolCallFrame(arena, registry, session_host, identities, replay_sources, call, result) });
        }
        for (step.tool_results, 0..) |result, i| {
            if (matched[i]) continue;
            const call: types.ToolCall = .{
                .id = result.tool_call_id,
                .name = result.tool_name,
                .arguments_json = "{}",
            };
            try frames.append(arena, .{ .tool_call = try planToolCallFrame(arena, registry, session_host, identities, replay_sources, call, result) });
        }
        steering_index = try appendSteeringReplay(arena, &frames, execution.steering, steering_index, step_index + 1);
    }
    _ = try appendSteeringReplay(arena, &frames, execution.steering, steering_index, null);
    return frames.toOwnedSlice(arena);
}

fn appendSteeringReplay(
    arena: Allocator,
    frames: *std.ArrayList(ReplayFrame),
    steering: []const types.PersistedSteering,
    start: usize,
    completed_steps: ?usize,
) !usize {
    var index = start;
    while (index < steering.len) : (index += 1) {
        const entry = steering[index];
        if (completed_steps) |count| if (entry.after_tool_step_count != count) break;
        if (entry.assistant_prefix) |prefix| {
            if (prefix.len > 0) try frames.append(arena, .{ .assistant_text = prefix });
        }
        if (entry.text.len > 0) try frames.append(arena, .{ .steering_text = entry.text });
    }
    return index;
}

fn sendHistoryToolCall(
    state: *server.ServerState,
    alloc: Allocator,
    session_id: []const u8,
    call: ReplayToolCall,
) !void {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll("{\"sessionId\":");
    try writeJsonStr(session_id, &out.writer);
    try out.writer.writeAll(",\"update\":");
    try acp_types.writeToolCall(&out.writer, call.id, call.name, call.title, call.kind, .pending, call.raw_input, call.meta);
    try out.writer.writeAll("}");
    try state.writer.writeNotification(alloc, "session/update", out.writer.buffered());
    if (call.status == .pending) return;
    out.clearRetainingCapacity();
    try out.writer.writeAll("{\"sessionId\":");
    try writeJsonStr(session_id, &out.writer);
    try out.writer.writeAll(",\"update\":");
    try acp_types.writeToolCallUpdate(&out.writer, call.id, call.status, call.content_text);
    try out.writer.writeAll("}");
    try state.writer.writeNotification(alloc, "session/update", out.writer.buffered());
}

fn sendSteeringHistoryChunk(state: *server.ServerState, alloc: Allocator, session_id: []const u8, text: []const u8) !void {
    var message_id: acp_types.MessageIdBuffer = undefined;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll("{\"sessionId\":");
    try writeJsonStr(session_id, &out.writer);
    try out.writer.writeAll(",\"update\":");
    try acp_types.writeSteeringUserMessageChunk(
        &out.writer,
        acp_types.generateMessageId(&message_id),
        text,
        null,
        null,
    );
    try out.writer.writeAll("}");
    try state.writer.writeNotification(alloc, "session/update", out.writer.buffered());
}

fn sendAgentHistoryChunk(state: *server.ServerState, alloc: Allocator, session_id: []const u8, text: []const u8) !void {
    const chunk = acp_types.ChunkText.of(text) orelse return;
    var message_id: acp_types.MessageIdBuffer = undefined;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll("{\"sessionId\":");
    try writeJsonStr(session_id, &out.writer);
    try out.writer.writeAll(",\"update\":");
    try acp_types.writeAgentMessageChunk(
        &out.writer,
        acp_types.generateMessageId(&message_id),
        chunk,
    );
    try out.writer.writeAll("}");
    try state.writer.writeNotification(alloc, "session/update", out.writer.buffered());
}

fn formatPendingInputsNotice(alloc: Allocator, texts: []const []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try session_adapter.writeUndeliveredPromptPrefix(&out.writer, texts.len);
    try out.writer.writeAll(":");
    for (texts) |text| {
        try out.writer.writeAll("\n\n");
        try out.writer.writeAll(text);
    }
    return out.toOwnedSlice();
}

fn notifyPendingAcceptedInputs(
    state: *server.ServerState,
    alloc: Allocator,
    session_id: []const u8,
) !void {
    if (comptime !server.has_v2_session_store) return;
    const active = if (state.active_session) |*value| value else return;
    var reader = active.sink.pendingInputsReader() orelse return;
    defer reader.deinit();
    reader.up_to_seq = null;
    var pending = reader.read(alloc, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            debug_trace.logf("session", "event=pending_accepted_inputs_read_failed surface=acp err={s}", .{@errorName(err)});
            const notice = try session_adapter.formatPendingRestoreFailedNotice(alloc, err);
            defer alloc.free(notice);
            sendAgentHistoryChunk(state, alloc, session_id, notice) catch |send_err| {
                debug_trace.logf("session", "event=restore_notice_failed surface=acp err={s}", .{@errorName(send_err)});
            };
            return;
        },
    };
    defer pending.deinit(alloc);
    if (pending.ids.len == 0 and pending.unreadable_ids.len == 0) return;

    if (pending.ids.len > 0) {
        if (formatPendingInputsNotice(alloc, pending.texts)) |notice| {
            defer alloc.free(notice);
            sendAgentHistoryChunk(state, alloc, session_id, notice) catch |err| {
                debug_trace.logf("session", "event=restore_notice_failed surface=acp err={s}", .{@errorName(err)});
            };
        } else |err| {
            debug_trace.logf("session", "event=restore_notice_failed surface=acp err={s}", .{@errorName(err)});
        }
    }

    active.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer active.session_write_mutex.unlock(io_mod.getIo());
    if (pending.ids.len > 0) {
        active.sink.inputsWithdrawn(pending.ids) catch |err| {
            debug_trace.logf("session", "event=input_withdrawn_batch_failed surface=acp count={d} err={s}", .{ pending.ids.len, @errorName(err) });
        };
    }
    if (pending.unreadable_ids.len > 0) {
        active.sink.inputsWithdrawn(pending.unreadable_ids) catch |err| {
            debug_trace.logf("session", "event=input_withdrawn_unreadable_failed surface=acp count={d} err={s}", .{ pending.unreadable_ids.len, @errorName(err) });
        };
    }
}

fn writeAvailableCommandsArray(w: *std.Io.Writer, state: *const server.ServerState) !void {
    if (comptime host_target.is_wasm) {
        try w.writeAll("[]");
        return;
    }
    if (state.cfg.minimalKernel()) {
        try w.writeAll("[]");
        return;
    }
    try std.json.Stringify.value(output_contracts.StatusSnapshot.native_acp_commands, .{}, w);
}

fn sendAvailableCommandsForState(state: *server.ServerState, alloc: Allocator, session_id: []const u8) !void {
    var commands: std.Io.Writer.Allocating = .init(alloc);
    defer commands.deinit();
    try writeAvailableCommandsArray(&commands.writer, state);
    try sendAvailableCommands(state, alloc, session_id, commands.writer.buffered());
}

fn sendAvailableCommands(state: *server.ServerState, alloc: Allocator, session_id: []const u8, commands_json: []const u8) !void {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll("{\"sessionId\":");
    try writeJsonStr(session_id, &out.writer);
    try out.writer.writeAll(",\"update\":");
    try acp_types.writeAvailableCommandsUpdate(&out.writer, commands_json);
    try out.writer.writeAll("}");
    try state.writer.writeNotification(alloc, "session/update", out.writer.buffered());
}

pub fn sendActiveSessionInfoUpdate(state: *server.ServerState, alloc: Allocator) !void {
    const active = if (state.active_session) |*session| session else return;
    var metadata = try session_display_metadata.deriveFromHistory(
        alloc,
        active.session_rt.agent.history.items,
    );
    defer metadata.deinit(alloc);
    const v2_info: ?session_adapter.Session.Info = try active.sink.info(alloc);
    if (v2_info) |info| if (info.title) |title| {
        metadata.deinit(alloc);
        metadata = .{ .present = true, .title = title };
    };
    const updated_at_ms = if (active.wasm_state) |durable|
        durable.updated_at_ms
    else if (v2_info) |info|
        if (info.updated_ms > 0) info.updated_ms else io_mod.milliTimestamp()
    else
        io_mod.milliTimestamp();
    const updated_at = (try formatIso8601(alloc, std.math.clamp(updated_at_ms, 0, local_time.max_timestamp_ms))) orelse return error.TimestampOutOfRange;
    defer alloc.free(updated_at);

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll("{\"sessionId\":");
    try writeJsonStr(active.session_id, &out.writer);
    try out.writer.writeAll(",\"update\":");
    try acp_types.writeSessionInfoUpdate(&out.writer, metadata.title, updated_at);
    try out.writer.writeAll("}");
    try state.writer.writeNotification(alloc, "session/update", out.writer.buffered());
}

pub fn sendActiveSessionUsageUpdate(state: *server.ServerState, alloc: Allocator) !void {
    const active = if (state.active_session) |*session| session else return;
    const used = active.context_used.load(.acquire);
    if (used == 0) return;
    const provider_bundle = state.cfg.provider_set.select(active.provider);
    const capabilities = state.capability_resolver.available(
        active.model,
        provider_bundle.fallbackModelCapabilities(active.model),
    );
    const context_window = capabilities.context_window orelse return;

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll("{\"sessionId\":");
    try writeJsonStr(active.session_id, &out.writer);
    try out.writer.writeAll(",\"update\":");
    try acp_types.writeUsageUpdate(&out.writer, used, context_window);
    try out.writer.writeAll("}");
    try state.writer.writeNotification(alloc, "session/update", out.writer.buffered());
}

fn formatIso8601(alloc: Allocator, timestamp_ms: i64) !?[]u8 {
    if (timestamp_ms < 0 or timestamp_ms > local_time.max_timestamp_ms) return null;
    const epoch_secs: u64 = @intCast(@divTrunc(timestamp_ms, 1000));
    const epoch = std.time.epoch.EpochSeconds{ .secs = epoch_secs };
    const day = epoch.getDaySeconds();
    const year_day = epoch.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();

    return try alloc.print("{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        year_day.year,
        @backingInt(month_day.month),
        month_day.day_index + 1,
        day.getHoursIntoDay(),
        day.getMinutesIntoHour(),
        day.getSecondsIntoMinute(),
    });
}

pub fn writeModelConfigOption(
    w: *std.Io.Writer,
    current: []const u8,
    catalog: ?[]const model_catalog.ModelCatalogEntry,
) !void {
    try w.writeAll("{\"id\":\"model\",\"name\":\"Model\",\"category\":\"model\",\"type\":\"select\",\"currentValue\":");
    try writeJsonStr(current, w);
    try w.writeAll(",\"options\":[");
    const entries = catalog orelse &.{};
    var wrote_current = false;
    for (entries, 0..) |entry, i| {
        const id = entry.id;
        if (i > 0) try w.writeAll(",");
        try w.writeAll("{\"value\":");
        try writeJsonStr(id, w);
        try w.writeAll(",\"name\":");
        try writeJsonStr(id, w);
        try w.writeAll("}");
        if (std.mem.eql(u8, id, current)) wrote_current = true;
    }
    if (!wrote_current) {
        if (entries.len > 0) try w.writeAll(",");
        try w.writeAll("{\"value\":");
        try writeJsonStr(current, w);
        try w.writeAll(",\"name\":");
        try writeJsonStr(current, w);
        try w.writeAll("}");
    }
    try w.writeAll("]}");
}

pub fn writeProviderConfigOption(
    w: *std.Io.Writer,
    current: model_provider.ProviderId,
    definitions: []const @import("../core/config/configured_provider.zig").Definition,
) !void {
    try w.writeAll("{\"id\":\"provider\",\"name\":\"Provider\",\"category\":\"model_config\",\"type\":\"select\",\"currentValue\":");
    try writeJsonStr(current.label(), w);
    try w.writeAll(",\"options\":[");
    var first = true;
    for (provider_picker_catalog.offeredProviders()) |id| {
        try writeProviderChoice(w, &first, id.label(), provider_catalog.label(id));
    }
    if (comptime !host_target.is_wasm) {
        for (definitions) |definition| try writeProviderChoice(w, &first, definition.id, definition.id);
    }
    try w.writeAll("]}");
}

fn writeProviderChoice(w: *std.Io.Writer, first: *bool, value: []const u8, name: []const u8) !void {
    if (!first.*) try w.writeAll(",");
    first.* = false;
    try w.writeAll("{\"value\":");
    try writeJsonStr(value, w);
    try w.writeAll(",\"name\":");
    try writeJsonStr(name, w);
    try w.writeAll("}");
}

pub fn writeModeConfigOption(
    w: *std.Io.Writer,
    registry: mode_registry.Registry,
    current: []const u8,
) !void {
    try w.writeAll("{\"id\":\"mode\",\"name\":\"Session Mode\",\"description\":\"Controls how the agent requests permission\",\"category\":\"mode\",\"type\":\"select\",\"currentValue\":");
    try writeJsonStr(current, w);
    try w.writeAll(",\"options\":[");
    for (registry.modes, 0..) |mode, i| {
        if (i > 0) try w.writeAll(",");
        try w.writeAll("{\"value\":");
        try writeJsonStr(mode.id, w);
        try w.writeAll(",\"name\":");
        try writeJsonStr(mode.name, w);
        try w.writeAll(",\"description\":");
        try writeJsonStr(mode.description, w);
        try w.writeAll(",\"_meta\":{\"fx\":{\"permissionMode\":");
        try writeJsonStr(@tagName(mode.permission_mode), w);
        try w.writeAll("}}}");
    }
    try w.writeAll("]}");
}

fn writeModesArray(w: *std.Io.Writer, registry: mode_registry.Registry) !void {
    try w.writeAll("[");
    for (registry.modes, 0..) |mode, i| {
        if (i > 0) try w.writeAll(",");
        try w.writeAll("{\"id\":");
        try writeJsonStr(mode.id, w);
        try w.writeAll(",\"name\":");
        try writeJsonStr(mode.name, w);
        try w.writeAll(",\"description\":");
        try writeJsonStr(mode.description, w);
        try w.writeAll("}");
    }
    try w.writeAll("]");
}

pub const EffortConfigState = struct {
    efforts: model_capabilities.ReasoningEffortOptions,
    current: types.ReasoningEffort,
};

pub fn effortConfigState(state: *server.ServerState) ?EffortConfigState {
    const active = if (state.active_session) |*session| session else return null;
    const bundle = state.cfg.provider_set.select(active.provider);
    const capabilities = state.capability_resolver.available(
        active.model,
        bundle.fallbackModelCapabilities(active.model),
    );
    if (capabilities.reasoning_efforts.len == 0) return null;
    return .{ .efforts = capabilities.reasoning_efforts, .current = active.effort };
}

pub fn fastConfigState(state: *server.ServerState) ?bool {
    const active = if (state.active_session) |*session| session else return null;
    const bundle = state.cfg.provider_set.select(active.provider);
    const capabilities = state.capability_resolver.available(
        active.model,
        bundle.fallbackModelCapabilities(active.model),
    );
    if (!capabilities.supports_fast_mode) return null;
    return active.fast_mode;
}

pub fn writeFastConfigOption(w: *std.Io.Writer, current: bool) !void {
    try w.writeAll("{\"id\":\"fast\",\"name\":\"Fast Mode\",\"description\":\"Uses the model's fast lane\",\"category\":\"model_config\",\"type\":\"select\",\"currentValue\":");
    try writeJsonStr(if (current) "true" else "false", w);
    try w.writeAll(",\"options\":[{\"value\":\"false\",\"name\":\"off\"},{\"value\":\"true\",\"name\":\"on\"}]}");
}

pub fn ultrafastConfigState(state: *server.ServerState) ?bool {
    const active = if (state.active_session) |*session| session else return null;
    const bundle = state.cfg.provider_set.select(active.provider);
    const capabilities = state.capability_resolver.available(
        active.model,
        bundle.fallbackModelCapabilities(active.model),
    );
    if (!model_capabilities.ultrafastSupported(capabilities, active.provider, active.model)) return null;
    return active.ultrafast_mode;
}

pub fn writeUltrafastConfigOption(w: *std.Io.Writer, current: bool) !void {
    try w.writeAll("{\"id\":\"ultrafast\",\"name\":\"Ultrafast Mode\",\"description\":\"Uses the model's ultrafast Gateway lane\",\"category\":\"model_config\",\"type\":\"select\",\"currentValue\":");
    try writeJsonStr(if (current) "true" else "false", w);
    try w.writeAll(",\"options\":[{\"value\":\"false\",\"name\":\"off\"},{\"value\":\"true\",\"name\":\"on\"}]}");
}

pub fn effortSupportedBy(efforts: model_capabilities.ReasoningEffortOptions, effort: types.ReasoningEffort) bool {
    if (effort == .auto) return true;
    for (efforts.slice()) |option| {
        if (option.eql(effort)) return true;
    }
    return false;
}

pub fn writeEffortConfigOption(
    w: *std.Io.Writer,
    efforts: model_capabilities.ReasoningEffortOptions,
    current: types.ReasoningEffort,
) !void {
    const runs_at = model_capabilities.effectiveEffortIn(efforts.slice(), current);
    try w.writeAll("{\"id\":\"effort\",\"name\":\"Reasoning Effort\",\"description\":\"Controls how much the model thinks before responding\",\"category\":\"thought_level\",\"type\":\"select\",\"currentValue\":");
    try writeJsonStr(runs_at.label(), w);
    try w.writeAll(",\"options\":[{\"value\":\"auto\",\"name\":\"default\"}");
    for (efforts.slice()) |effort| {
        try w.writeAll(",{\"value\":");
        try writeJsonStr(effort.label(), w);
        try w.writeAll(",\"name\":");
        try writeJsonStr(effort.displayLabel(), w);
        try w.writeAll("}");
    }
    try w.writeAll("]}");
}

const AcpSessionTestHome = struct {
    alloc: Allocator,
    map: std.process.Environ.Map,

    fn install(alloc: Allocator, home: []const u8) !*AcpSessionTestHome {
        const self = try alloc.create(AcpSessionTestHome);
        errdefer alloc.destroy(self);

        self.* = .{
            .alloc = alloc,
            .map = std.process.Environ.Map.init(alloc),
        };
        errdefer self.map.deinit();
        try self.map.put("HOME", home);
        io_mod.setEnvironMap(&self.map);
        return self;
    }

    fn deinit(self: *AcpSessionTestHome) void {
        io_mod.resetEnvironForTest();
        self.map.deinit();
        const alloc = self.alloc;
        alloc.destroy(self);
    }
};
