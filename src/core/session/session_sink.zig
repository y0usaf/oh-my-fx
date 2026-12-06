const std = @import("std");
const types = @import("../shared/types.zig");
const session_adapter = @import("session_adapter.zig");
const session_codec = @import("session_codec.zig");
const session_child_store = @import("session_child_store.zig");
const tool_call_identities = @import("../mcp/tool_call_identities.zig");

const Allocator = std.mem.Allocator;
const Session = session_adapter.Session;

pub const Unstored = enum { stored };

pub const Fact = enum {
    turns,
    usage,
    prompt_images,
    workspace_captures,
    preferences,
    inputs,
};

pub const SessionSink = union(enum) {
    none,
    v2: *Session,

    pub fn keeps(self: SessionSink, fact: Fact) bool {
        return switch (self) {
            .none => false,
            .v2 => switch (fact) {
                .turns, .usage, .prompt_images, .workspace_captures, .preferences, .inputs => true,
            },
        };
    }

    pub fn id(self: SessionSink) ?[]const u8 {
        return switch (self) {
            .none => null,
            .v2 => |log| log.id(),
        };
    }

    pub fn close(self: SessionSink) void {
        switch (self) {
            .none => {},
            .v2 => |log| log.close(),
        }
    }

    pub fn store(self: SessionSink, mark: Unstored) !void {
        switch (self) {
            .none, .v2 => switch (mark) {
                .stored => {},
            },
        }
    }

    pub fn openTurn(self: SessionSink) !void {
        switch (self) {
            .none => {},
            .v2 => |log| try log.beginTurn(),
        }
    }

    pub fn turnProgress(
        self: SessionSink,
        user: types.UserTurn,
        execution: types.ExecutionMemory,
        saved_execution: ?types.ExecutionMemory,
        running: Session.Running,
        record: types.RecoveryRecordWrite,
    ) !Unstored {
        switch (self) {
            .none => {},
            .v2 => |log| try log.appendProgressWithRecord(user, execution, saved_execution, running, record),
        }
        return .stored;
    }

    pub fn requestRecord(self: SessionSink, record: types.RecoveryRecordWrite) !?Unstored {
        return switch (self) {
            .none => null,
            .v2 => |log| if (try log.saveRecovery(record)) .stored else null,
        };
    }

    pub fn continueTurn(self: SessionSink, base: ?*const types.ExecutionMemory, crashes: u8) Unstored {
        switch (self) {
            .none => {},
            .v2 => |log| log.setContinuesYielded(base, crashes),
        }
        return .stored;
    }

    pub fn turnCancelling(self: SessionSink) void {
        switch (self) {
            .none, .v2 => session_adapter.wakeCancelMarker(),
        }
    }

    pub fn watchCancel(self: SessionSink, flag: *const std.atomic.Value(bool)) void {
        switch (self) {
            .none => {},
            .v2 => |log| log.watchCancel(flag),
        }
    }

    pub fn prepareTurn(self: SessionSink, turn: *types.HistoryTurn) !void {
        switch (self) {
            .none => {},
            .v2 => |log| try log.prepareTurn(turn),
        }
    }

    pub fn commitTurn(self: SessionSink, turn: types.HistoryTurn, language: types.ConversationLanguage) !void {
        switch (self) {
            .none => {},
            .v2 => |log| try log.commitTurn(turn, language),
        }
    }

    pub fn commitTurnWithCaptures(self: SessionSink, turn: types.HistoryTurn, language: types.ConversationLanguage, capture: Session.CaptureTurn) !void {
        switch (self) {
            .none => {},
            .v2 => |log| try log.commitTurnWithCaptures(turn, language, capture),
        }
    }

    pub fn commitCompaction(
        self: SessionSink,
        summary: types.CompactedSummaryHistoryTurn,
        active_prefix: bool,
        retained_from: ?types.ContextHistoryCut,
    ) !void {
        switch (self) {
            .none => {},
            .v2 => |log| try log.commitCompaction(summary, active_prefix, retained_from),
        }
    }

    pub fn dropOpenTurn(self: SessionSink, reason: []const u8) !void {
        switch (self) {
            .none => {},
            .v2 => |log| try log.dropOpenTurn(reason),
        }
    }

    pub fn endFailedContinuation(self: SessionSink) void {
        switch (self) {
            .none => {},
            .v2 => |log| log.endFailedContinuation(),
        }
    }

    pub fn interruptedRequest(self: SessionSink) !?Session.InterruptedRequest {
        return switch (self) {
            .none => null,
            .v2 => |log| try log.interruptedRequest(),
        };
    }

    pub fn replyUsage(self: SessionSink, usage: types.Usage) !void {
        switch (self) {
            .none => {},
            .v2 => |log| try log.recordUsage(usage),
        }
    }

    pub fn routeRecoveryStatus(self: SessionSink, status: types.RouteRecoveryStatus) !void {
        switch (self) {
            .none => {},
            .v2 => |log| try log.saveModelRecovery(status),
        }
    }

    pub fn promptImages(self: SessionSink, alloc: Allocator, images: []types.ImageAttachment) !void {
        switch (self) {
            .none => {},
            .v2 => |log| try log.savePromptImages(alloc, images),
        }
    }

    pub fn generatedTitle(self: SessionSink, history: []const types.HistoryTurn, title: []const u8) !bool {
        return switch (self) {
            .none => false,
            .v2 => |log| try log.installGeneratedTitle(history, title),
        };
    }

    pub fn clientSystemPrompt(self: SessionSink, text: []const u8) !void {
        switch (self) {
            .none => {},
            .v2 => |log| try log.setClientPrompt(text),
        }
    }

    pub fn savedClientPrompt(self: SessionSink, alloc: Allocator) !?[]u8 {
        return switch (self) {
            .none => null,
            .v2 => |log| try log.clientPrompt(alloc),
        };
    }

    pub fn preferencesChanged(self: SessionSink, preferences: session_codec.DurableSessionPreferences) !void {
        switch (self) {
            .none => {},
            .v2 => |log| try log.setPreferences(preferences),
        }
    }

    pub fn currentPreferences(self: SessionSink, alloc: Allocator) !session_codec.DurableSessionPreferences {
        return switch (self) {
            .none => error.SessionPersistenceUnavailable,
            .v2 => |log| try log.currentPreferences(alloc),
        };
    }

    pub fn inputAccepted(self: SessionSink, text: []const u8) !u64 {
        return switch (self) {
            .none => error.SessionPersistenceUnavailable,
            .v2 => |log| try log.recordInputAccepted(text),
        };
    }

    pub fn inputWithdrawn(self: SessionSink, input_id: u64) !void {
        switch (self) {
            .none => {},
            .v2 => |log| try log.recordInputWithdrawn(input_id),
        }
    }

    pub fn inputsWithdrawn(self: SessionSink, ids: []const u64) !void {
        switch (self) {
            .none => {},
            .v2 => |log| try log.recordInputsWithdrawn(ids),
        }
    }

    pub fn pendingAcceptedInputs(self: SessionSink, alloc: Allocator) !Session.PendingAcceptedInputs {
        return switch (self) {
            .none => error.SessionPersistenceUnavailable,
            .v2 => |log| try log.pendingAcceptedInputs(alloc),
        };
    }

    pub fn pendingInputsReader(self: SessionSink) ?session_adapter.PendingInputsReader {
        return switch (self) {
            .none => null,
            .v2 => |log| log.pendingInputsReader(),
        };
    }

    pub fn visitHistory(self: SessionSink, alloc: Allocator, visitor: anytype) !void {
        switch (self) {
            .none => return error.SessionPersistenceUnavailable,
            .v2 => |log| try log.visitHistory(alloc, visitor),
        }
    }

    pub fn info(self: SessionSink, alloc: Allocator) !?Session.Info {
        return switch (self) {
            .none => null,
            .v2 => |log| try log.info(alloc),
        };
    }

    pub fn durableState(self: SessionSink, alloc: Allocator, workspace: []const u8) !session_adapter.Resumed {
        return switch (self) {
            .none => error.SessionPersistenceUnavailable,
            .v2 => |log| try log.durableState(alloc, workspace),
        };
    }

    pub fn childCapability(self: SessionSink) !*session_child_store.SessionChildCapability {
        return switch (self) {
            .none => error.SessionPersistenceUnavailable,
            .v2 => |log| try log.childCapability(),
        };
    }

    pub fn restoreToolIdentities(self: SessionSink, alloc: Allocator) Allocator.Error!tool_call_identities.Record {
        return switch (self) {
            .none => .{},
            .v2 => |log| try tool_call_identities.restore(alloc, log),
        };
    }

    pub fn toolIdentityTarget(self: SessionSink) tool_call_identities.Target {
        return switch (self) {
            .none => .none,
            .v2 => |log| .{ .v2 = log },
        };
    }

    pub fn captureLog(self: SessionSink) ?*Session {
        return switch (self) {
            .none => null,
            .v2 => |log| log,
        };
    }

    pub fn childLog(self: SessionSink) ?*Session {
        return switch (self) {
            .none => null,
            .v2 => |log| log,
        };
    }
};

fn namedLogFields(alloc: Allocator, source: [:0]const u8, found: *std.ArrayList(usize)) !void {
    var tree = try std.zig.Ast.parse(alloc, source, .{ .mode = .zig });
    defer tree.deinit(alloc);
    for (tree.rootDecls()) |decl| {
        if (tree.nodeTag(decl) == .test_decl) continue;
        var token = tree.firstToken(decl);
        while (token < tree.lastToken(decl)) : (token += 1) {
            if (tree.tokenTag(token) != .period or tree.tokenTag(token + 1) != .identifier) continue;
            if (!std.mem.eql(u8, tree.tokenSlice(token + 1), "v2")) continue;
            if (tree.tokenTag(token + 2) == .equal) continue;
            try found.append(alloc, tree.tokenLocation(0, token).line + 1);
        }
    }
}

test "a field named v2 is found above the tests, but not in a literal that sets it or in a test" {
    const alloc = std.testing.allocator;
    var found: std.ArrayList(usize) = .empty;
    defer found.deinit(alloc);
    try namedLogFields(alloc,
        \\fn a(s: anytype) void {
        \\    s.sink.v2.close();
        \\    // s.v2.close();
        \\    _ = .{ .v2 = s };
        \\}
        \\test "x" {
        \\    s.v2.close();
        \\}
        \\fn b(s: anytype) void {
        \\    if (s.v2) |log| log.close();
        \\}
    , &found);
    try std.testing.expectEqualSlices(usize, &.{ 2, 10 }, found.items);
}

test "src/acp reaches the session log only through the sink" {
    const alloc = std.testing.allocator;
    const root = @import("test_paths").source_root;
    const io = std.testing.io;
    var src = try std.Io.Dir.cwd().openDir(io, root, .{});
    defer src.close(io);
    var dir = try src.openDir(io, "acp", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    var checked: usize = 0;
    var found: std.ArrayList(usize) = .empty;
    defer found.deinit(alloc);
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".zig")) continue;
        const source = try dir.readFileAllocOptions(io, entry.name, alloc, .limited(16 << 20), .of(u8), 0);
        defer alloc.free(source);
        found.clearRetainingCapacity();
        try namedLogFields(alloc, source, &found);
        for (found.items) |line| std.debug.print("src/acp/{s}:{d} reaches the session log past the sink; call SessionSink instead\n", .{ entry.name, line });
        if (found.items.len != 0) return error.BoundaryViolation;
        checked += 1;
    }
    try std.testing.expect(checked > 10);
}
