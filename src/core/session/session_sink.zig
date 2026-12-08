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
