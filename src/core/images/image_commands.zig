const std = @import("std");
const agents = @import("../agents/agents.zig");
const clipboard_read = @import("clipboard_read.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const image_attachments = @import("image_attachments.zig");
const types = @import("../shared/types.zig");
const entity_spans = @import("../shared/entity_spans.zig");
const render_request = @import("../../ui/render_request.zig");
const composer_insertion = @import("../input/composer_insertion.zig");
const composer_stash = @import("../input/composer_stash.zig");
const edit_contract = @import("../input/editor_state.zig");
const edit_history = @import("../input/edit_history.zig");
const input_limit_rejection = @import("../input/input_limit_rejection.zig");
const picker_state = @import("../input/picker_state.zig");
const registered_entities = @import("../input/registered_entities.zig");
const vertical_navigation = @import("../input/vertical_navigation.zig");

const clipboard_protocol = @import("../../ui/terminal/clipboard_protocol.zig");
const io_mod = @import("../shared/io.zig");
const builtin = @import("builtin");
const terminal_env = @import("../shared/terminal_env.zig");

const InsertImageResult = enum { inserted, rejected, input_full };
const ImageSourceLifetime = enum { retained, temporary };

pub const no_clipboard_image_notice = "no image found on clipboard";
pub const terminal_clipboard_busy_notice = "terminal clipboard is busy; paste again";
pub const terminal_clipboard_denied_notice = "clipboard access denied; allow it in the terminal and paste again";

pub const ClipboardImageResult = enum { handled, no_image };

fn writeInputFullNotice(app: anytype) !void {
    try app.writeDomainNotice(.{
        .topic = "images",
        .tone = .neutral,
        .body = "input is full; image not attached",
    }, true);
}

pub fn ctrlVAsksTerminalForImage(on_macos: bool, ssh_session: bool, paste_events_proven: bool) bool {
    const reads_locally = on_macos and !ssh_session;
    return !reads_locally and (ssh_session or paste_events_proven);
}

pub fn Commands(comptime App: type) type {
    return struct {
        const AppAgent = if (@hasField(App, "main_agent")) @FieldType(App, "main_agent") else struct {};
        pub fn attachPath(app: *App, path: []const u8) !void {
            const trimmed = std.mem.trim(u8, path, " \t");
            if (trimmed.len == 0) {
                try app.writeDomainNotice(.{ .topic = "", .tone = .@"error", .body = "usage: /image <path>" }, true);
                return;
            }

            const image = image_attachments.loadUserImageAttachment(
                app.alloc,
                app.workspace_root,
                trimmed,
            ) catch |err| {
                const line = switch (err) {
                    error.UnsupportedImageType => try app.alloc.dupe(u8, "unsupported image type"),
                    error.FileNotFound => try app.alloc.dupe(u8, "image file not found"),
                    error.ImageTooLarge => try app.alloc.dupe(u8, image_attachments.image_too_large_notice),
                    else => try app.alloc.print("failed to attach image: {s}", .{@errorName(err)}),
                };
                defer app.alloc.free(line);
                try app.writeDomainNotice(.{ .topic = "images", .tone = .@"error", .body = line }, true);
                return;
            };
            switch (try insertImageAtCursor(App, app, image, .retained)) {
                .inserted => {},
                .rejected => return,
                .input_full => {
                    try writeInputFullNotice(app);
                    return;
                },
            }

            const line = try app.alloc.print("attached image: {s}", .{std.Io.Dir.path.basename(image.path)});
            defer app.alloc.free(line);
            try app.writeDomainNotice(.{ .topic = "images", .tone = .neutral, .body = line }, true);
        }

        pub fn managePending(app: *App, agent: *AppAgent, rest: []const u8) !void {
            const trimmed = std.mem.trim(u8, rest, " \t");
            if (std.mem.eql(u8, trimmed, "clear")) {
                app.clearPendingImages(agent);
                try app.writeDomainNotice(.{ .topic = "images", .tone = .neutral, .body = "cleared pending images" }, true);
                return;
            }

            if (agent.pending_images.items.len == 0) {
                try app.writeDomainNotice(.{ .topic = "images", .tone = .neutral, .body = "no pending images" }, true);
                return;
            }

            var out: std.Io.Writer.Allocating = .init(app.alloc);
            defer out.deinit();
            try out.writer.print("{d} pending\n", .{agent.pending_images.items.len});
            for (agent.pending_images.items) |image| {
                try out.writer.print(" - {s} ({s})\n", .{ std.Io.Dir.path.basename(image.path), image.media_type });
            }
            const text = try out.toOwnedSlice();
            defer app.alloc.free(text);
            try app.writeDomainNotice(.{
                .topic = "images",
                .tone = .neutral,
                .body = std.mem.trimEnd(u8, text, "\n"),
            }, true);
        }

        fn ctrlVNeedsTerminalImage(app: *App) bool {
            const ssh_session = if (comptime @hasDecl(App, "clipboardSshSession"))
                app.clipboardSshSession()
            else
                terminal_env.sshSession();
            const proven = if (comptime @hasDecl(App, "terminalPasteEventsProven"))
                app.terminalPasteEventsProven()
            else
                false;
            return ctrlVAsksTerminalForImage(builtin.target.os.tag == .macos, ssh_session, proven);
        }

        fn startClipboardImage(app: *App, on_no_image: clipboard_read.NoImage) !ClipboardImageResult {
            if (comptime @hasDecl(App, "requestTerminalClipboardImage")) {
                if (ctrlVNeedsTerminalImage(app)) {
                    try app.requestTerminalClipboardImage();
                    return .handled;
                }
            }
            return startClipboardRead(app, on_no_image);
        }

        pub fn attachClipboardImage(app: *App) !ClipboardImageResult {
            return startClipboardImage(app, .paste_text);
        }

        pub fn attachClipboardForEmptyPaste(app: *App) !void {
            if (comptime @hasDecl(App, "requestTerminalClipboardImage")) {
                if (!image_attachments.nativeClipboardImageReadable()) {
                    debug_trace.logf("images", "empty paste clipboard check skipped reason=no_local_clipboard", .{});
                    return;
                }
            }
            return attachClipboard(app);
        }

        pub fn attachClipboard(app: *App) !void {
            _ = try startClipboardImage(app, .notice);
        }

        fn startClipboardRead(app: *App, on_no_image: clipboard_read.NoImage) !ClipboardImageResult {
            if (comptime !@hasField(App, "clipboard_read")) return .no_image;
            const started = app.clipboard_read.start(app.alloc, agents.screenAgentOf(app), on_no_image) catch |err| {
                try writeClipboardPasteFailure(app, err);
                return .handled;
            };
            switch (started) {
                .started => switch (on_no_image) {
                    .notice => try app.writeDomainNotice(.{ .topic = "images", .tone = .neutral, .body = "reading clipboard" }, true),
                    .paste_text => {},
                },
                .busy => try app.writeDomainNotice(.{ .topic = "images", .tone = .neutral, .body = "already reading clipboard" }, true),
                .unsupported => return .no_image,
            }
            return .handled;
        }

        pub fn finishClipboard(app: *App, outcome: *clipboard_read.Outcome, draft: ?*composer_stash.State) !void {
            switch (outcome.*) {
                .image => |*loaded| {
                    const result = if (draft) |stash| inserted: {
                        var composer: DraftComposer = .init(stash);
                        defer composer.deinit(app.alloc);
                        break :inserted try insertImageInto(App, app, &composer, loaded.takeAttachment(), .temporary);
                    } else try insertImageAtCursor(App, app, loaded.takeAttachment(), .temporary);
                    switch (result) {
                        .inserted => app.shell.render_requests.request(.footer),
                        .rejected => {},
                        .input_full => try writeInputFullNotice(app),
                    }
                },
                .no_image => try app.writeDomainNotice(.{ .topic = "images", .tone = .neutral, .body = no_clipboard_image_notice }, true),
                .timed_out => try app.writeDomainNotice(.{ .topic = "images", .tone = .@"error", .body = "clipboard read timed out" }, true),
                .failed => |err| try writeClipboardPasteFailure(app, err),
            }
        }

        pub fn attachTerminalClipboardOutcome(app: *App, outcome: clipboard_protocol.Outcome) !void {
            const notice: types.SemanticNotice = switch (outcome) {
                .image => |image| return attachTerminalClipboardImage(app, image.items),
                .no_image => .{ .topic = "images", .tone = .neutral, .body = no_clipboard_image_notice },
                .unsupported => .{
                    .topic = "images",
                    .tone = .@"error",
                    .body = if (io_mod.getenv("TMUX") != null)
                        "tmux can't pass clipboard images to fx; run fx outside tmux, or attach a file with /image <path>"
                    else
                        "this terminal can't send clipboard images; use kitty or Ghostty 1.4+, or attach a file with /image <path>",
                },
                .denied => .{ .topic = "images", .tone = .@"error", .body = terminal_clipboard_denied_notice },
                .busy => .{ .topic = "images", .tone = .@"error", .body = terminal_clipboard_busy_notice },
                .timed_out => .{ .topic = "images", .tone = .@"error", .body = "terminal didn't send the clipboard image; paste again" },
                .too_large => return writeImageTooLargeNotice(app),
                .malformed => .{ .topic = "images", .tone = .@"error", .body = "terminal sent an unreadable clipboard image; paste again" },
            };
            try app.writeDomainNotice(notice, true);
        }

        fn attachTerminalClipboardImage(app: *App, bytes: []const u8) !void {
            var loaded = image_attachments.clipboardImageAttachmentFromBytes(app.alloc, bytes) catch |err| return switch (err) {
                error.UnsupportedImageType => app.writeDomainNotice(.{
                    .topic = "images",
                    .tone = .@"error",
                    .body = "unsupported image type",
                }, true),
                error.ImageTooLarge => writeImageTooLargeNotice(app),
                else => writeClipboardPasteFailure(app, err),
            };
            defer loaded.deinit(app.alloc);
            switch (try insertImageAtCursor(App, app, loaded.takeAttachment(), .temporary)) {
                .inserted => app.shell.render_requests.request(.footer),
                .rejected => {},
                .input_full => try writeInputFullNotice(app),
            }
        }

        fn writeClipboardPasteFailure(app: *App, err: anyerror) !void {
            const line = try app.alloc.print("failed to paste clipboard image: {s}", .{@errorName(err)});
            defer app.alloc.free(line);
            try app.writeDomainNotice(.{ .topic = "images", .tone = .@"error", .body = line }, true);
        }

        fn writeImageTooLargeNotice(app: *App) !void {
            try app.writeDomainNotice(.{
                .topic = "images",
                .tone = .@"error",
                .body = image_attachments.image_too_large_notice,
            }, true);
        }

        pub fn dropClipboard(app: *App, outcome: *const clipboard_read.Outcome) !void {
            debug_trace.logf("images", "event=clipboard_read_dropped reason=agent_closed outcome={s}", .{@tagName(outcome.*)});
            if (outcome.* != .image) return;
            try app.writeDomainNotice(.{
                .topic = "images",
                .tone = .neutral,
                .body = "clipboard image not attached: the agent that asked has closed",
            }, true);
        }

        fn insertImageAtCursor(
            comptime A: type,
            app: *A,
            image: types.ImageAttachment,
            source_lifetime: ImageSourceLifetime,
        ) !InsertImageResult {
            return insertImageInto(A, app, &app.input_runtime, image, source_lifetime);
        }

        fn insertImageInto(
            comptime A: type,
            app: *A,
            composer: anytype,
            image: types.ImageAttachment,
            source_lifetime: ImageSourceLifetime,
        ) !InsertImageResult {
            var attached = image;
            var owns_attached = true;
            defer if (owns_attached) image_attachments.discardImageAttachment(app.alloc, attached);

            const id = app.peekNextImageId(agents.screenAgentOf(app));
            _ = try std.math.add(usize, id, 1);
            attached.id = id;

            var buf: [32]u8 = undefined;
            const placeholder = try image_attachments.formatImagePlaceholder(&buf, id);
            const max_input_len = if (comptime @hasDecl(A, "input_limits"))
                A.input_limits.composer_bytes
            else if (comptime @hasDecl(A, "input_byte_limit"))
                A.input_byte_limit
            else
                std.math.maxInt(usize);
            if (!composer.insertionState().canInsert(placeholder.len, max_input_len)) {
                return .input_full;
            }

            try composer.edit_state.input.ensureUnusedCapacity(
                app.alloc,
                placeholder.len,
            );
            try agents.screenAgentOf(app).pending_images.ensureUnusedCapacity(app.alloc, 1);
            if (comptime @hasField(@TypeOf(composer.*), "entities")) {
                try composer.entities.image_tokens.ensureUnusedCapacity(app.alloc, 1);
            }
            switch (try image_attachments.captureImageAttachmentForAdmission(A, app, &attached)) {
                .captured => {},
                .rejected => return .rejected,
            }
            if (source_lifetime == .temporary) {
                const snapshot_path = attached.snapshot_path orelse return error.MissingImageSnapshot;
                const display_path = try app.alloc.dupe(u8, snapshot_path);
                app.alloc.free(attached.path);
                attached.path = display_path;
            }

            const raw_start = composer.edit_state.cursor;
            composer.vertical_navigation.reset();
            composer.insertionState().insertSliceAssumeCapacity(
                app.alloc,
                placeholder,
            );
            if (comptime @hasField(@TypeOf(composer.*), "entities")) {
                composer.entities.registerImageTokenAssumeCapacity(.{
                    .id = id,
                    .span = .{
                        .raw_start = raw_start,
                        .raw_end = raw_start + placeholder.len,
                    },
                });
            }
            if (agents.screenAgentOf(app).pending_images.items.len > 0) {
                std.debug.assert(agents.screenAgentOf(app).pending_images.items[agents.screenAgentOf(app).pending_images.items.len - 1].id < attached.id);
            }
            agents.screenAgentOf(app).pending_images.appendAssumeCapacity(attached);
            const committed_id = app.nextImageId(agents.screenAgentOf(app));
            std.debug.assert(committed_id == id);
            if (comptime @hasDecl(@TypeOf(composer.*), "historyBoundary")) {
                composer.historyBoundary(app.alloc);
            }
            owns_attached = false;
            return .inserted;
        }
    };
}

const DraftComposer = struct {
    edit_state: *edit_contract.State,
    entities: *registered_entities.State,
    edit_history: *edit_history.State,
    vertical_navigation: *vertical_navigation.State,
    picker: picker_state.State = .{},
    input_limit_rejection: input_limit_rejection.State = .{},

    fn init(draft: *composer_stash.State) DraftComposer {
        return .{
            .edit_state = &draft.edit,
            .entities = &draft.entities,
            .edit_history = &draft.edit_history,
            .vertical_navigation = &draft.vertical_navigation,
        };
    }

    fn deinit(self: *DraftComposer, alloc: std.mem.Allocator) void {
        self.picker.deinit(alloc);
    }

    fn insertionState(self: *DraftComposer) composer_insertion.State {
        return .{
            .edit = self.edit_state,
            .history = self.edit_history,
            .picker = &self.picker,
            .entities = self.entities,
            .vertical_navigation = self.vertical_navigation,
            .input_limit_rejection = &self.input_limit_rejection,
        };
    }

    pub fn historyBoundary(self: *DraftComposer, alloc: std.mem.Allocator) void {
        self.edit_history.reset(alloc);
    }
};

fn noClipboardImage(_: ?*anyopaque, _: std.mem.Allocator, _: image_attachments.CaptureBudget) anyerror!image_attachments.ClipboardImageAttachment {
    return error.NoClipboardImage;
}

const FakeApp = struct {
    pub const input_byte_limit: usize = 4096;

    alloc: std.mem.Allocator,
    workspace_root: []const u8 = "/",
    main_agent: struct {
        pending_images: std.ArrayList(types.ImageAttachment) = .empty,
    } = .{},
    transcript: std.ArrayList(u8) = .empty,
    next_image_id_counter: usize = 1,
    input_runtime: FakeInput = .{},
    shell: struct {
        render_requests: render_request.RenderRequestState = .{},
    } = .{},
    last_tone: ?types.NoticeTone = null,
    notice_count: usize = 0,
    capture_error: ?anyerror = null,
    snapshot_dir: ?[]const u8 = null,
    clipboard_read: clipboard_read.Runtime = .{ .loader = .{ .load = noClipboardImage, .supported = builtin.target.os.tag == .macos } },
    terminal_clipboard_requests: usize = 0,
    clipboard_text_reads: usize = 0,
    clipboard_over_ssh: bool = false,
    paste_events_proven: bool = false,

    pub fn clipboardSshSession(self: *const FakeApp) bool {
        return self.clipboard_over_ssh;
    }

    pub fn terminalPasteEventsProven(self: *const FakeApp) bool {
        return self.paste_events_proven;
    }

    pub fn requestTerminalClipboardImage(self: *FakeApp) !void {
        self.terminal_clipboard_requests += 1;
    }

    pub fn readClipboardText(self: *FakeApp, _: std.mem.Allocator) !?[]u8 {
        self.clipboard_text_reads += 1;
        return null;
    }

    fn deinit(self: *FakeApp) void {
        self.clipboard_read.deinit(self.alloc);
        self.clearPendingImages(&self.main_agent);
        self.agent().pending_images.deinit(self.alloc);
        self.transcript.deinit(self.alloc);
        self.input_runtime.edit_state.deinit(self.alloc);
        self.input_runtime.entities.deinit(self.alloc);
    }

    fn clearPendingImages(self: *FakeApp, _: anytype) void {
        self.input_runtime.entities.image_tokens.clearRetainingCapacity();
        image_attachments.discardImageSnapshots(self.alloc, self.agent().pending_images.items);
        for (self.agent().pending_images.items) |image| types.freeImageAttachment(self.alloc, image);
        self.agent().pending_images.clearRetainingCapacity();
    }

    pub fn writeDomainNotice(self: *FakeApp, notice: types.SemanticNotice, _: bool) !void {
        self.notice_count += 1;
        self.last_tone = notice.tone;
        try self.transcript.appendSlice(self.alloc, notice.body);
        try self.transcript.append(self.alloc, '\n');
    }

    fn text(self: *const FakeApp) []const u8 {
        return self.transcript.items;
    }

    fn nextImageId(self: *FakeApp, _: anytype) usize {
        return image_attachments.allocateImageId(&self.next_image_id_counter);
    }

    fn peekNextImageId(self: *const FakeApp, _: anytype) usize {
        return self.next_image_id_counter;
    }

    pub fn captureImageAttachment(self: *FakeApp, _: anytype, attachment: *types.ImageAttachment) !void {
        if (self.capture_error) |err| return err;
        const snapshot_dir = self.snapshot_dir orelse return;
        try image_attachments.captureImageSnapshot(self.alloc, attachment, snapshot_dir);
    }

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};

const FakeInput = struct {
    edit_state: edit_contract.State = .{},
    entities: registered_entities.State = .{},
    vertical_navigation: FakeVerticalNavigation = .{},
    history_boundary_count: usize = 0,

    pub fn historyBoundary(self: *FakeInput, _: std.mem.Allocator) void {
        self.history_boundary_count += 1;
    }

    fn insertionState(self: *FakeInput) FakeInsertionState {
        return .{ .input = self };
    }
};

const FakeInsertionState = struct {
    input: *FakeInput,

    fn canInsert(
        self: FakeInsertionState,
        inserted_len: usize,
        max_len: usize,
    ) bool {
        return edit_contract.canInsert(self.input.edit_state.input.items.len, inserted_len, max_len);
    }

    fn insertSliceAssumeCapacity(
        self: FakeInsertionState,
        _: std.mem.Allocator,
        bytes: []const u8,
    ) void {
        if (bytes.len == 0) return;
        const insert_start = self.input.edit_state.cursor;
        self.input.edit_state.insertSliceAssumeCapacity(bytes);
        for (self.input.entities.image_tokens.items) |*token| {
            token.span = entity_spans.afterInsert(
                token.span,
                insert_start,
                bytes.len,
            ).?;
        }
    }
};

const FakeVerticalNavigation = struct {
    reset_count: usize = 0,

    fn reset(self: *FakeVerticalNavigation) void {
        self.reset_count += 1;
    }
};

const HeldClipboard = struct {
    release: std.atomic.Value(bool) = .init(false),
    calls: std.atomic.Value(u32) = .init(0),

    fn loader(self: *HeldClipboard) clipboard_read.Loader {
        return .{ .ctx = self, .load = load };
    }

    fn load(ctx: ?*anyopaque, alloc: std.mem.Allocator, budget: image_attachments.CaptureBudget) anyerror!image_attachments.ClipboardImageAttachment {
        const self: *HeldClipboard = @ptrCast(@alignCast(ctx.?));
        _ = self.calls.fetchAdd(1, .seq_cst);
        var waited_ms: usize = 0;
        while (!self.release.load(.seq_cst)) : (waited_ms += 1) {
            try budget.check();
            if (waited_ms > 10_000) return error.TestClipboardNotReleased;
            @import("../shared/io.zig").sleep(std.time.ns_per_ms);
        }
        const dir = try image_attachments.createTempSnapshotDir(alloc);
        errdefer {
            image_attachments.cleanupSnapshotDir(dir);
            alloc.free(dir);
        }
        const path = try std.Io.Dir.path.join(alloc, &.{ dir, "clipboard.png" });
        errdefer alloc.free(path);
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = "\x89PNG\r\n\x1a\nheld clipboard" });
        return .{
            .attachment = .{ .path = path, .media_type = try alloc.dupe(u8, "image/png") },
            .source_dir = dir,
        };
    }
};
