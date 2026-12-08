const std = @import("std");
const agents = @import("../agents/agents.zig");
const app_agents_runtime = @import("app_agents_runtime.zig");
const app_auth_runtime = @import("app_auth_runtime.zig");
const app_input_runtime = @import("app_input_runtime.zig");
const clipboard_protocol = @import("../../ui/terminal/clipboard_protocol.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const image_attachments = @import("../images/image_attachments.zig");
const image_commands = @import("../images/image_commands.zig");
const input_limit_feedback = @import("input_limit_feedback.zig");
const input_paste_runtime = @import("input_paste_runtime.zig");
const io_mod = @import("../shared/io.zig");
const text_scalar = @import("../input/text_scalar.zig");

const paste_event_denied_notice =
    "The terminal blocked fx from reading the clipboard, so fx turned off paste events. Paste again.";

const inputLimitsForApp = app_input_runtime.inputLimitsForApp;

pub fn Runtime(comptime App: type) type {
    return struct {
        pub fn request(app: *App) !void {
            const reader = &app.terminal_input_runtime.terminal_clipboard_reader;
            reader.begin(io_mod.milliTimestamp(), image_attachments.max_image_bytes) catch {
                debug_trace.logf("clipboard", "clipboard request skipped reason=request_pending", .{});
                try app.writeDomainNotice(.{
                    .topic = "images",
                    .tone = .neutral,
                    .body = "still waiting for the clipboard image from the terminal",
                }, true);
                return;
            };
            app.terminal_input_runtime.pending_clipboard_read = .ctrl_v_image;
            app.terminal.requestClipboardImage() catch |err| {
                reader.cancel();
                app.terminal_input_runtime.pending_clipboard_read = .none;
                debug_trace.logf("clipboard", "clipboard request write failed err={s}", .{@errorName(err)});
                const line = try app.alloc.print("failed to paste clipboard image: {s}", .{@errorName(err)});
                defer app.alloc.free(line);
                try app.writeDomainNotice(.{ .topic = "images", .tone = .@"error", .body = line }, true);
                return;
            };
            debug_trace.logf("clipboard", "clipboard image requested from terminal", .{});
        }

        pub fn collectFacts(app: *App) !void {
            const reader = &app.terminal_input_runtime.terminal_clipboard_reader;
            const now_ms = io_mod.milliTimestamp();
            if (app.terminal_input_runtime.terminal_theme_monitor.takeDroppedClipboardStart()) {
                reader.dropReplyStart(app.alloc, now_ms);
            }
            if (!(reader.due(now_ms) and terminalInputWaiting(app))) reader.poll(app.alloc, now_ms);
            try handleImageOutcome(app);
            try handleTextOutcome(app);
            try handlePasteEventOutcome(app, now_ms);
        }

        fn terminalInputWaiting(app: *App) bool {
            if (comptime !@hasDecl(App, "terminalInputWaiting")) return false;
            return app.terminalInputWaiting();
        }

        fn handleImageOutcome(app: *App) !void {
            const reader = &app.terminal_input_runtime.terminal_clipboard_reader;
            var outcome = reader.takeOutcome() orelse return;
            defer outcome.deinit(app.alloc);
            const origin = app.terminal_input_runtime.pending_clipboard_read;
            app.terminal_input_runtime.pending_clipboard_read = .none;
            debug_trace.logf("clipboard", "clipboard reply outcome={s}", .{@tagName(outcome)});

            if (outcome == .denied and origin == .paste_event_image) {
                try disablePasteEventsAfterDenial(app);
                return;
            }
            if (outcome == .image and input_paste_runtime.PasteEditRuntime(App).composerBorrowedAsQuery(app)) {
                debug_trace.logf(
                    "clipboard",
                    "clipboard image dropped bytes={d} reason=menu_borrows_composer",
                    .{outcome.image.items.len},
                );
                try app.writeDomainNotice(.{
                    .topic = "images",
                    .tone = .neutral,
                    .body = "image not attached while the model picker is open; paste again",
                }, true);
                return;
            }
            try image_commands.Commands(App).attachTerminalClipboardOutcome(app, outcome);
        }

        fn handleTextOutcome(app: *App) !void {
            const reader = &app.terminal_input_runtime.terminal_clipboard_reader;
            var outcome = reader.takeTextOutcome() orelse return;
            defer outcome.deinit(app.alloc);
            const origin = app.terminal_input_runtime.pending_clipboard_read;
            app.terminal_input_runtime.pending_clipboard_read = .none;
            debug_trace.logf("clipboard", "clipboard text reply outcome={s}", .{@tagName(outcome)});

            const kept = switch (origin) {
                .paste_event_text => |target| target,
                else => {
                    const dropped_bytes: usize = switch (outcome) {
                        .text => |bytes| bytes.items.len,
                        else => 0,
                    };
                    debug_trace.logf(
                        "clipboard",
                        "clipboard text dropped bytes={d} origin={s} reason=unexpected_origin",
                        .{ dropped_bytes, @tagName(origin) },
                    );
                    return;
                },
            };
            const capture: input_paste_runtime.PasteCaptureTarget = .{
                .owner = kept.owner,
                .buffer_limit = kept.buffer_limit,
            };

            switch (outcome) {
                .text => |bytes| {
                    const agent = agents.screenAgentOf(app);
                    try input_paste_runtime.PasteEditRuntime(App).pasteDecodedText(
                        app,
                        agent,
                        capture,
                        bytes.items,
                        kept.max_input_len,
                    );
                    app_input_runtime.Runtime(App).syncCatalogMenus(app, agent);
                    app_input_runtime.Runtime(App).settleModelPickerDraft(app);
                },
                .no_text => try app.writeDomainNotice(.{
                    .topic = "input",
                    .tone = .neutral,
                    .body = "clipboard is empty",
                }, true),
                .denied => try disablePasteEventsAfterDenial(app),
                .too_large => try reportTextTooLarge(app, kept),
                .busy => try writeClipboardBusyNotice(app),
                .timed_out => try app.writeDomainNotice(.{
                    .topic = "input",
                    .tone = .@"error",
                    .body = "terminal didn't send the clipboard text; paste again",
                }, true),
                .malformed => try app.writeDomainNotice(.{
                    .topic = "input",
                    .tone = .@"error",
                    .body = "terminal sent unreadable clipboard text; paste again",
                }, true),
                .unsupported => try app.writeDomainNotice(.{
                    .topic = "input",
                    .tone = .@"error",
                    .body = "this terminal can't send clipboard text",
                }, true),
            }
        }

        fn reportTextTooLarge(app: *App, kept: @FieldType(@TypeOf(app.terminal_input_runtime.pending_clipboard_read), "paste_event_text")) !void {
            if (kept.owner == .auth_code or kept.owner == .auth_picker) {
                app.shell.render_requests.request(.footer);
                try app.writeDomainNotice(.{
                    .topic = "auth",
                    .tone = .@"error",
                    .body = input_paste_runtime.secretTooLongNotice(kept.owner),
                }, true);
                return;
            }
            const scalar_owner: text_scalar.Owner = switch (kept.owner) {
                .composer => .composer,
                .question_freeform => .question_freeform,
                .approval_amendment => .approval_amendment,
                .none, .decision_prompt, .auth_code, .auth_picker => {
                    debug_trace.logf(
                        "clipboard",
                        "clipboard text dropped bytes={d} owner={s} reason=unsupported_too_large_owner",
                        .{ kept.buffer_limit +| 1, @tagName(kept.owner) },
                    );
                    return;
                },
            };
            try input_limit_feedback.report(App, app, scalar_owner, kept.buffer_limit +| 1);
        }

        fn handlePasteEventOutcome(app: *App, now_ms: i64) !void {
            const reader = &app.terminal_input_runtime.terminal_clipboard_reader;
            while (reader.takePasteEventOutcome()) |taken| {
                var outcome = taken;
                defer outcome.deinit(app.alloc);
                debug_trace.logf("clipboard", "paste event outcome={s}", .{@tagName(outcome)});

                switch (outcome) {
                    .busy => try writeClipboardBusyNotice(app),
                    .timed_out => try app.writeDomainNotice(.{
                        .topic = "input",
                        .tone = .@"error",
                        .body = "terminal didn't send the clipboard paste; paste again",
                    }, true),
                    .malformed => try app.writeDomainNotice(.{
                        .topic = "input",
                        .tone = .@"error",
                        .body = "terminal sent an unreadable clipboard paste; paste again",
                    }, true),
                    .paste_event => |*event| {
                        app.terminal_input_runtime.paste_events_seen = true;
                        try startPasteEventRead(app, event, now_ms);
                    },
                }
            }
        }

        fn startPasteEventRead(
            app: *App,
            event: *clipboard_protocol.PasteEvent,
            now_ms: i64,
        ) !void {
            if (comptime @hasDecl(App, "openAgentsMenu")) {
                _ = app_agents_runtime.Runtime(App).closeMenu(app);
            }
            const input_rt = app_input_runtime.Runtime(App);
            const paste_rt = input_paste_runtime.PasteEditRuntime(App);
            const agent = agents.screenAgentOf(app);
            if (comptime @hasField(App, "auth") and @hasDecl(@TypeOf(app.auth), "signInEntryActive")) {
                if (!input_rt.modalPromptShows(app, agent)) app_auth_runtime.Runtime(App).openCodeEntryForPaste(app);
            }
            const limits = inputLimitsForApp(App);
            const capture = paste_rt.pasteCaptureTarget(app, agent, limits.composer_bytes);
            if (!paste_rt.captureTakesText(app, capture.owner)) {
                try dropPasteEvent(app, @tagName(capture.owner));
                return;
            }
            if (capture.owner == .composer) input_rt.dismissActiveMenusThenRedraw(app, agent);

            const image_allowed = capture.owner == .composer and !paste_rt.composerBorrowedAsQuery(app);
            const mime = clipboard_protocol.pickPasteMime(event.mimes.items, image_allowed) orelse {
                const empty = std.mem.trim(u8, event.mimes.items, " \t\n\r\x0b\x0c").len == 0;
                debug_trace.logf(
                    "clipboard",
                    "paste event skipped mimes_bytes={d} reason={s}",
                    .{ event.mimes.items.len, if (empty) "empty_mime_list" else "unsupported_mime" },
                );
                try app.writeDomainNotice(.{
                    .topic = "input",
                    .tone = .neutral,
                    .body = if (empty) "clipboard is empty" else "the clipboard holds nothing fx can paste",
                }, true);
                return;
            };

            var req_buf: [512]u8 = undefined;
            defer std.crypto.secureZero(u8, &req_buf);
            var req_writer: std.Io.Writer = .fixed(&req_buf);
            try clipboard_protocol.writePasteReadRequest(
                &req_writer,
                event.password.items,
                event.location,
                mime,
            );
            const request_bytes = req_writer.buffered();

            const reader = &app.terminal_input_runtime.terminal_clipboard_reader;
            if (mime == .png) {
                reader.beginPasteImage(now_ms, image_attachments.max_image_bytes) catch {
                    debug_trace.logf("clipboard", "paste event read skipped reason=request_pending", .{});
                    try writeClipboardBusyNotice(app);
                    return;
                };
                app.terminal_input_runtime.pending_clipboard_read = .paste_event_image;
            } else {
                reader.beginText(now_ms, capture.buffer_limit +| 1, mime) catch {
                    debug_trace.logf("clipboard", "paste event read skipped reason=request_pending", .{});
                    try writeClipboardBusyNotice(app);
                    return;
                };
                app.terminal_input_runtime.pending_clipboard_read = .{ .paste_event_text = .{
                    .owner = capture.owner,
                    .buffer_limit = capture.buffer_limit,
                    .max_input_len = limits.forOwner(capture.owner),
                } };
            }

            app.terminal.requestClipboardPasteRead(request_bytes) catch |err| {
                reader.cancel();
                app.terminal_input_runtime.pending_clipboard_read = .none;
                debug_trace.logf("clipboard", "paste event read write failed err={s}", .{@errorName(err)});
                const line = try app.alloc.print("failed to read clipboard paste: {s}; paste again", .{@errorName(err)});
                defer app.alloc.free(line);
                try app.writeDomainNotice(.{ .topic = "input", .tone = .@"error", .body = line }, true);
                return;
            };
        }

        fn dropPasteEvent(app: *App, reason: []const u8) !void {
            debug_trace.logf("clipboard", "paste event dropped reason={s}", .{reason});
            try app.writeDomainNotice(.{
                .topic = "input",
                .tone = .neutral,
                .body = input_paste_runtime.no_text_notice,
            }, true);
        }

        fn writeClipboardBusyNotice(app: *App) !void {
            try app.writeDomainNotice(.{
                .topic = "input",
                .tone = .@"error",
                .body = image_commands.terminal_clipboard_busy_notice,
            }, true);
        }

        fn disablePasteEventsAfterDenial(app: *App) !void {
            app.terminal_input_runtime.paste_events_enabled = false;
            var disable_failed = false;
            app.terminal.disablePasteEvents() catch |err| {
                disable_failed = true;
                debug_trace.logf("clipboard", "paste_events_disable_failed err={s}", .{@errorName(err)});
            };
            try app.writeDomainNotice(.{
                .topic = "input",
                .tone = .@"error",
                .body = paste_event_denied_notice,
            }, true);
            if (disable_failed) {
                try app.writeDomainNotice(.{
                    .topic = "input",
                    .tone = .@"error",
                    .body = "couldn't turn off paste events; restart fx if pastes stop working",
                }, true);
            }
        }
    };
}

const TestStd = @import("std");
const TestApprovalPrompt = @import("../permissions/approval_prompt.zig");
const TestSessionRuntime = @import("app_session_runtime.zig");
const TestAuthRuntime = @import("../auth/auth_runtime.zig");
const TestCoreInputRuntime = @import("../input/runtime.zig");
const TestQuestionPrompt = @import("../agent/question_prompt.zig");
const TestWaitCard = @import("../agent/wait_card.zig");
const TestShellRuntime = @import("../../ui/shell_runtime.zig");
const TestTranscriptRuntime = @import("../../ui/transcript/runtime.zig");
const TestTypes = @import("../shared/types.zig");
const TestUiInput = @import("../../ui/input/runtime.zig");

const ClipboardTestFakeApp = struct {
    pub const input_byte_limit: usize = 4096;

    alloc: TestStd.mem.Allocator,
    workspace_root: []const u8 = "/",
    terminal_input_runtime: TestUiInput.Runtime = .{},
    input_runtime: TestCoreInputRuntime.Runtime = .{},
    shell: TestTranscriptRuntime.TranscriptRuntime = .{},
    terminal: TestShellRuntime.TerminalState = .{},
    auth: TestAuthRuntime.Runtime = .{},
    main_agent: struct {
        pending_images: TestStd.ArrayList(TestTypes.ImageAttachment) = .empty,
        question_prompt: TestQuestionPrompt.QuestionPrompt = .{},
        approval_prompt: TestApprovalPrompt.ApprovalPrompt = .{},
        wait_card_prompt: TestWaitCard.WaitCardPrompt = .{},
        session_persistence: TestSessionRuntime.Persistence = .{},
    } = .{},
    next_image_id_counter: usize = 1,
    notice_count: usize = 0,
    notice_body: TestStd.ArrayList(u8) = .empty,
    notice_tone: ?TestTypes.NoticeTone = null,
    write_buf: [1024]u8 = undefined,
    write_sink: TestStd.Io.Writer = undefined,
    terminal_input_waiting: bool = false,

    pub fn terminalInputWaiting(self: *ClipboardTestFakeApp) bool {
        return self.terminal_input_waiting;
    }

    fn attachWriteSink(self: *ClipboardTestFakeApp) void {
        self.write_sink = .fixed(&self.write_buf);
        self.terminal.test_write_sink = &self.write_sink;
    }

    fn clearWrittenBytes(self: *ClipboardTestFakeApp) void {
        self.attachWriteSink();
    }

    fn deinit(self: *ClipboardTestFakeApp) void {
        self.terminal_input_runtime.deinit(self.alloc);
        self.input_runtime.deinit(self.alloc);
        self.shell.deinit(self.alloc);
        self.auth.deinit(self.alloc);
        self.main_agent.question_prompt.deinit(self.alloc);
        self.main_agent.approval_prompt.deinit(self.alloc);
        self.main_agent.session_persistence.deinit(self.alloc);
        for (self.main_agent.pending_images.items) |image| TestTypes.freeImageAttachment(self.alloc, image);
        self.main_agent.pending_images.deinit(self.alloc);
        self.notice_body.deinit(self.alloc);
    }

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }

    pub fn writeDomainNotice(self: *ClipboardTestFakeApp, notice: TestTypes.SemanticNotice, _: bool) !void {
        self.notice_count += 1;
        self.notice_tone = notice.tone;
        self.notice_body.clearRetainingCapacity();
        try self.notice_body.appendSlice(self.alloc, notice.body);
    }

    pub fn nextImageId(self: *ClipboardTestFakeApp, _: anytype) usize {
        return image_attachments.allocateImageId(&self.next_image_id_counter);
    }

    pub fn peekNextImageId(self: *const ClipboardTestFakeApp, _: anytype) usize {
        return self.next_image_id_counter;
    }

    pub fn captureImageAttachment(_: *ClipboardTestFakeApp, _: anytype, _: *TestTypes.ImageAttachment) !void {}

    fn writtenBytes(self: *ClipboardTestFakeApp) []const u8 {
        return self.write_sink.buffered();
    }
};
