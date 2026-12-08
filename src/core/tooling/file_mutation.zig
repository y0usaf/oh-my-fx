const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const builtin = @import("builtin");
const diff_mod = @import("../output/diff.zig");
const file_mutation_contract = @import("file_mutation_contract.zig");
const io_mod = @import("../shared/io.zig");
const model_context_encoding = @import("../shared/model_context_encoding.zig");
const pathing = @import("../workspace/pathing.zig");
const text_utils = @import("../shared/text_utils.zig");
const types = @import("../shared/types.zig");

const Allocator = std.mem.Allocator;
const PreparedFileMutation = file_mutation_contract.PreparedFileMutation;
const PolicyEvaluatedFileTargets = file_mutation_contract.PolicyEvaluatedFileTargets;

const max_content_bytes: usize = 16 * 1024 * 1024;
const max_total_content_bytes: usize = 32 * 1024 * 1024;

pub const ParentCleanupResidueReason = enum {
    not_empty,
    identity_changed,
    remove_failed,
};

pub const CreatedParentResidue = struct {
    component_index: usize,
    path_end: usize,
    permission_target_index: usize,
    observed_identity: ?file_mutation_contract.FileIdentity,
    reason: ParentCleanupResidueReason,
};

pub const ApplyRejectionReason = enum {
    binding_mismatch,
    stale_preimage,
    cancelled,
    traversal_changed,
    staged_source_changed,
    io_failure,
};

pub const ApplyRejection = struct {
    reason: ApplyRejectionReason,
    created_parent_residue: []const CreatedParentResidue,
};

pub const ChangeTrackerHandoff = struct {
    kind: file_mutation_contract.Kind,
    raw_path: []const u8,
    previous_content: ?[]const u8,
    committed_at_ms: i64,
};

pub const FullViewSnapshot = struct {
    after_content: []const u8,
    lifecycle_id: types.ToolLifecycleId,
};

pub const CommittedFileHandoff = struct {
    preview: diff_mod.FileChangePreview,
    tracker: ChangeTrackerHandoff,
    full_view: ?FullViewSnapshot = null,

    pub fn init(
        preview: diff_mod.FileChangePreview,
        tracker: ChangeTrackerHandoff,
    ) CommittedFileHandoff {
        return .{
            .preview = preview,
            .tracker = tracker,
        };
    }

    pub fn deinit(self: CommittedFileHandoff, alloc: Allocator) void {
        alloc.free(@constCast(self.preview.path));
        for (self.preview.lines) |line| alloc.free(@constCast(line.text));
        alloc.free(@constCast(self.preview.lines));
        alloc.free(@constCast(self.tracker.raw_path));
        if (self.tracker.previous_content) |content| {
            alloc.free(@constCast(content));
        }
        if (self.full_view) |full_view| {
            alloc.free(@constCast(full_view.after_content));
            alloc.free(@constCast(full_view.lifecycle_id.call_id));
        }
    }

    pub fn attachFullView(
        self: *CommittedFileHandoff,
        alloc: Allocator,
        after_content: []const u8,
        lifecycle_id: types.ToolLifecycleId,
    ) Allocator.Error!void {
        const owned_after_content = try alloc.dupe(u8, after_content);
        errdefer alloc.free(owned_after_content);
        const owned_call_id = try alloc.dupe(u8, lifecycle_id.call_id);
        errdefer alloc.free(owned_call_id);

        self.full_view = .{
            .after_content = owned_after_content,
            .lifecycle_id = .{
                .turn_id = lifecycle_id.turn_id,
                .call_id = owned_call_id,
            },
        };
    }
};

pub const ApplyResult = union(enum) {
    rejected: ApplyRejection,
    committed: CommittedFileHandoff,
};

const target_mismatch_message =
    "file mutation preparation failed: approved target no longer matches the call";
const identity_changed_message =
    "file mutation preparation failed: approved filesystem identity changed";
const preview_too_large_message =
    "file mutation preparation failed: diff preview exceeds preparation limits";
const file_too_large_message = std.fmt.comptimePrint(
    "file mutation preparation failed: the file is larger than the {d} MiB limit for edit_file and write_file; make the change with a shell command instead",
    .{max_content_bytes / mib},
);
const edited_file_too_large_message = std.fmt.comptimePrint(
    "edit_file failed: the edit would make the file larger than the {d} MiB limit for edit_file; make the change with a shell command instead",
    .{max_content_bytes / mib},
);
const total_content_too_large_message = std.fmt.comptimePrint(
    "file mutation preparation failed: the old and new file together are larger than the {d} MiB limit for edit_file and write_file; make the change with a shell command instead",
    .{max_total_content_bytes / mib},
);
const mib = 1024 * 1024;

const FileMutationPrepareError = error{
    OutOfMemory,
    Canceled,
    Unexpected,
    SystemResources,
    ProcessFdQuotaExceeded,
    SystemFdQuotaExceeded,
};

const FileMutationApplyError = error{
    OutOfMemory,
    ResultContractViolation,
};

const PreimageResult = union(enum) {
    preimage: file_mutation_contract.Preimage,
    semantic_failure: []const u8,
};

const PostimageResult = union(enum) {
    content: []const u8,
    semantic_failure: []const u8,
};

const PreviewResult = union(enum) {
    preview: diff_mod.FileChangePreview,
    semantic_failure: []const u8,
};

const CommitClaim = struct {
    claimed: std.atomic.Value(bool) = .init(false),
};

var target_resolution_check_count: usize = 0;

pub fn resetTargetResolutionCheckCountForTest() void {
    if (builtin.is_test) target_resolution_check_count = 0;
}

pub fn targetResolutionCheckCountForTest() usize {
    return if (builtin.is_test) target_resolution_check_count else 0;
}

const AfterTargetStatHook = *const fn (dir: std.Io.Dir, name: []const u8) void;
var after_target_stat_hook_for_test: if (builtin.is_test) ?AfterTargetStatHook else void =
    if (builtin.is_test) null else {};

pub fn prepare(
    call_alloc: std.mem.Allocator,
    call: types.ToolCall,
    input: file_mutation_contract.FileMutationInput,
    policy_targets: file_mutation_contract.PolicyEvaluatedFileTargets,
    failure_detail: file_mutation_contract.EditFailureDetail,
) FileMutationPrepareError!file_mutation_contract.PrepareResult {
    return prepareInternal(call_alloc, call, input, policy_targets, true, failure_detail);
}

pub fn prepareResolvedTarget(
    call_alloc: std.mem.Allocator,
    call: types.ToolCall,
    input: file_mutation_contract.FileMutationInput,
    policy_targets: file_mutation_contract.PolicyEvaluatedFileTargets,
    failure_detail: file_mutation_contract.EditFailureDetail,
) FileMutationPrepareError!file_mutation_contract.PrepareResult {
    return prepareInternal(call_alloc, call, input, policy_targets, false, failure_detail);
}

fn prepareInternal(
    call_alloc: std.mem.Allocator,
    call: types.ToolCall,
    input: file_mutation_contract.FileMutationInput,
    policy_targets: file_mutation_contract.PolicyEvaluatedFileTargets,
    verify_target_resolution: bool,
    failure_detail: file_mutation_contract.EditFailureDetail,
) FileMutationPrepareError!file_mutation_contract.PrepareResult {
    if (policyIdentityBindingMismatch(policy_targets)) {
        return .{ .semantic_failure = identity_changed_message };
    }
    if (!policy_targets.proofValid()) {
        return .{ .semantic_failure = target_mismatch_message };
    }
    if (verify_target_resolution and !try resolvedTargetMatches(input, policy_targets)) {
        return .{ .semantic_failure = target_mismatch_message };
    }

    const preimage_result = try verifyAndReadPreimage(call_alloc, input, policy_targets);
    const preimage = switch (preimage_result) {
        .preimage => |preimage| preimage,
        .semantic_failure => |message| return .{ .semantic_failure = message },
    };

    const postimage_result = try derivePostimage(call_alloc, input, preimage, failure_detail);
    const after_content = switch (postimage_result) {
        .content => |content| content,
        .semantic_failure => |message| return .{ .semantic_failure = message },
    };
    const before_content = switch (preimage) {
        .absent => "",
        .present => |present| present.content,
    };
    const total_content_bytes = std.math.add(
        usize,
        before_content.len,
        after_content.len,
    ) catch return .{ .semantic_failure = total_content_too_large_message };
    if (total_content_bytes > max_total_content_bytes) {
        return .{ .semantic_failure = total_content_too_large_message };
    }

    const approval_path = switch (policy_targets.anchor.scope) {
        .external => policy_targets.canonical_target_path,
        .workspace => input.path(),
    };
    const encoded_path = text_utils.encodeTerminalSafePathTail(
        call_alloc,
        approval_path,
        diff_mod.max_encoded_path_bytes,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.PathBasenameTooLong => return .{
            .semantic_failure = preview_too_large_message,
        },
    };
    const preview_result = try buildPreview(
        call_alloc,
        encoded_path,
        preimage,
        before_content,
        after_content,
    );
    const preview = switch (preview_result) {
        .preview => |preview| preview,
        .semantic_failure => |message| return .{ .semantic_failure = message },
    };
    const review = diff_mod.FileReview.init(
        call_alloc,
        before_content,
        after_content,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ArithmeticOverflow => return .{
            .semantic_failure = preview_too_large_message,
        },
    };

    var arguments_hasher = std.crypto.hash.sha2.Sha256.init(.{});
    arguments_hasher.update(call.arguments_json);
    const commit_claim = try call_alloc.create(CommitClaim);
    commit_claim.* = .{};
    return .{ .prepared = .{
        .call_id = call.id,
        .tool_name = call.name,
        .arguments_hash = arguments_hasher.finalResult(),
        .target_path = policy_targets.canonical_target_path,
        .display_path = encoded_path.bytes,
        .policy_targets = policy_targets,
        .kind = std.meta.activeTag(input),
        .preimage = preimage,
        .after_content = after_content,
        .preview = preview,
        .review = review,
        .commit_token = commit_claim,
    } };
}

const ApplyTestControls = struct {
    ctx: ?*anyopaque = null,
    after_write_chunk: ?*const fn (?*anyopaque, usize) anyerror!void = null,
    after_stage: ?*const fn (?*anyopaque, std.Io.Dir, []const u8) anyerror!void = null,
    after_final_preimage_read: ?*const fn (?*anyopaque, std.Io.Dir, []const u8) anyerror!void = null,
    after_final_validation: ?*const fn (?*anyopaque) anyerror!void = null,
};

const CreatedParentRecord = struct {
    component_index: usize,
    path_end: usize,
    permission_target_index: usize,
    identity: file_mutation_contract.FileIdentity,
};

const PreimageValidation = union(enum) {
    valid: ?std.Io.File.Permissions,
    stale,
    io_failure,
};

const TraversalValidation = union(enum) {
    parent: std.Io.Dir,
    changed,
    io_failure,
};

const StagedSourceValidation = enum {
    valid,
    changed,
    io_failure,
};

const TargetEntryValidation = enum {
    valid,
    changed,
    io_failure,
};

const StagedWriteError = error{
    Canceled,
    IoFailure,
};

const ApplyResources = struct {
    policy: PolicyEvaluatedFileTargets,
    created: *[file_mutation_contract.max_file_target_components]CreatedParentRecord,
    realized: *[file_mutation_contract.max_file_target_components]file_mutation_contract.FileIdentity,
    residue_storage: []CreatedParentResidue,
    created_count: usize = 0,
    parent: ?std.Io.Dir = null,
    temp_name: ?[]const u8 = null,
    temp_identity: ?file_mutation_contract.FileIdentity = null,

    fn closeParent(self: *ApplyResources) void {
        if (self.parent) |parent| parent.close(io_mod.getIo());
        self.parent = null;
    }

    fn reject(
        self: *ApplyResources,
        reason: ApplyRejectionReason,
    ) ApplyResult {
        self.cleanupTemp();
        self.closeParent();
        const residues = self.cleanupCreatedParents();
        return .{ .rejected = .{
            .reason = reason,
            .created_parent_residue = residues,
        } };
    }

    fn cleanupTemp(self: *ApplyResources) void {
        const parent = self.parent orelse return;
        const temp_name = self.temp_name orelse return;
        const expected_identity = self.temp_identity orelse return;
        const actual_identity = observedFileIdentity(parent, temp_name) orelse return;
        if (!identityEql(actual_identity, expected_identity)) return;
        parent.deleteFile(io_mod.getIo(), temp_name) catch return;
        self.temp_name = null;
        self.temp_identity = null;
    }

    fn cleanupCreatedParents(
        self: *ApplyResources,
    ) []const CreatedParentResidue {
        var residue_count: usize = 0;
        var index = self.created_count;
        while (index > 0) {
            index -= 1;
            const created = self.created[index];
            if (cleanupCreatedParent(self.policy, self.realized, created)) |residue| {
                self.residue_storage[residue_count] = residue;
                residue_count += 1;
            }
        }
        return self.residue_storage[0..residue_count];
    }
};

pub fn verifyFreshness(
    call: types.ToolCall,
    authorization: file_mutation_contract.FileExecutionAuthorization,
) ?ApplyRejection {
    const prepared = authorization.prepared orelse {
        return .{ .reason = .binding_mismatch, .created_parent_residue = &.{} };
    };
    if (!applyBindingValid(call, authorization.policy_targets, prepared)) {
        return .{ .reason = .binding_mismatch, .created_parent_residue = &.{} };
    }

    var parent = switch (verifyExistingTraversal(prepared.policy_targets)) {
        .parent => |dir| dir,
        .rejected => |reason| return .{ .reason = reason, .created_parent_residue = &.{} },
    };
    defer parent.close(io_mod.getIo());

    const target_name = prepared.policy_targets.component(
        prepared.policy_targets.anchor.relative_components[
            prepared.policy_targets.anchor.relative_components.len - 1
        ],
    );

    return switch (validatePreimage(
        parent,
        target_name,
        prepared,
        null,
        null,
        null,
        false,
    )) {
        .valid => null,
        .stale => .{ .reason = .stale_preimage, .created_parent_residue = &.{} },
        .io_failure => .{ .reason = .io_failure, .created_parent_residue = &.{} },
    };
}

pub fn apply(
    call_alloc: std.mem.Allocator,
    result_alloc: std.mem.Allocator,
    call: types.ToolCall,
    authorization: file_mutation_contract.FileExecutionAuthorization,
    cancel_flag: *std.atomic.Value(bool),
) FileMutationApplyError!ApplyResult {
    return applyWithTestControls(
        call_alloc,
        result_alloc,
        call,
        authorization,
        cancel_flag,
        .{},
    );
}

fn applyWithTestControls(
    call_alloc: std.mem.Allocator,
    result_alloc: std.mem.Allocator,
    call: types.ToolCall,
    authorization: file_mutation_contract.FileExecutionAuthorization,
    cancel_flag: *std.atomic.Value(bool),
    test_controls: ApplyTestControls,
) FileMutationApplyError!ApplyResult {
    const prepared = authorization.prepared orelse {
        return rejectedWithoutResidue(.binding_mismatch);
    };
    if (!applyBindingValid(call, authorization.policy_targets, prepared)) {
        return rejectedWithoutResidue(.binding_mismatch);
    }
    const commit_claim = preparedCommitClaim(prepared);
    if (commit_claim.claimed.load(.seq_cst)) {
        return error.ResultContractViolation;
    }
    if (cancel_flag.load(.seq_cst)) return rejectedWithoutResidue(.cancelled);

    const residue_storage = try call_alloc.alloc(
        CreatedParentResidue,
        prepared.policy_targets.traversal_directories.len,
    );
    const previous_content = switch (prepared.preimage) {
        .absent => null,
        .present => |present| present.content,
    };
    var handoff = try dupeCommittedFileHandoff(
        result_alloc,
        prepared.preview,
        prepared.kind,
        prepared.target_path,
        previous_content,
    );
    var handoff_owned = true;
    defer if (handoff_owned) handoff.deinit(result_alloc);

    var created: [file_mutation_contract.max_file_target_components]CreatedParentRecord =
        undefined;
    var realized: [file_mutation_contract.max_file_target_components]file_mutation_contract.FileIdentity =
        undefined;
    var resources: ApplyResources = .{
        .policy = prepared.policy_targets,
        .created = &created,
        .realized = &realized,
        .residue_storage = residue_storage,
    };
    defer resources.closeParent();

    io_mod.e2eFailIfDurableMutationAttempted();
    if (realizeTraversal(&resources)) |reason| return resources.reject(reason);
    const parent = resources.parent.?;
    const target_name = prepared.policy_targets.component(
        prepared.policy_targets.anchor.relative_components[
            prepared.policy_targets.anchor.relative_components.len - 1
        ],
    );

    const initial_preimage = validatePreimage(
        parent,
        target_name,
        prepared,
        null,
        null,
        null,
        true,
    );
    const destination_permissions = switch (initial_preimage) {
        .valid => |permissions| permissions,
        .stale => return resources.reject(.stale_preimage),
        .io_failure => return resources.reject(.io_failure),
    };

    var random_bytes: [16]u8 = undefined;
    io_mod.getIo().random(&random_bytes);
    const suffix = std.fmt.bytesToHex(random_bytes, .lower);
    var temp_name_buffer: [".fx-stage-".len + suffix.len]u8 = undefined;
    @memcpy(temp_name_buffer[0..".fx-stage-".len], ".fx-stage-");
    @memcpy(temp_name_buffer[".fx-stage-".len..], suffix[0..]);
    const temp_name = temp_name_buffer[0..];

    var stage = parent.createFile(io_mod.getIo(), temp_name, .{
        .read = true,
        .truncate = false,
        .exclusive = true,
        .permissions = destination_permissions orelse .default_file,
        .resolve_beneath = true,
    }) catch return resources.reject(.io_failure);
    resources.temp_name = temp_name;
    defer stage.close(io_mod.getIo());

    const initial_stage_stat = stage.stat(io_mod.getIo()) catch
        return resources.reject(.io_failure);
    if (initial_stage_stat.kind != .file or initial_stage_stat.nlink != 1) {
        return resources.reject(.staged_source_changed);
    }
    resources.temp_identity = pathing.fileIdentity(
        pathing.descriptorDevice(stage.handle) catch return resources.reject(.io_failure),
        initial_stage_stat,
    );
    if (destination_permissions) |permissions| {
        stage.setPermissions(io_mod.getIo(), permissions) catch
            return resources.reject(.io_failure);
    }
    writeStagedContent(
        &stage,
        prepared.after_content,
        cancel_flag,
        test_controls,
    ) catch |err| {
        return resources.reject(switch (err) {
            error.Canceled => .cancelled,
            error.IoFailure => .io_failure,
        });
    };
    stage.sync(io_mod.getIo()) catch return resources.reject(.io_failure);
    if (cancel_flag.load(.seq_cst)) return resources.reject(.cancelled);

    if (test_controls.after_stage) |after_stage| {
        after_stage(test_controls.ctx, parent, temp_name) catch
            return resources.reject(.io_failure);
    }
    if (!applyBindingValid(call, authorization.policy_targets, prepared)) {
        return resources.reject(.binding_mismatch);
    }
    if (cancel_flag.load(.seq_cst)) return resources.reject(.cancelled);

    switch (validatePreimage(
        parent,
        target_name,
        prepared,
        destination_permissions,
        test_controls.ctx,
        test_controls.after_final_preimage_read,
        true,
    )) {
        .valid => {},
        .stale => return resources.reject(.stale_preimage),
        .io_failure => return resources.reject(.io_failure),
    }
    switch (validateStagedSource(
        parent,
        temp_name,
        &stage,
        resources.temp_identity.?,
        prepared.after_content,
    )) {
        .valid => {},
        .changed => return resources.reject(.staged_source_changed),
        .io_failure => return resources.reject(.io_failure),
    }
    if (cancel_flag.load(.seq_cst)) return resources.reject(.cancelled);

    const revalidated = revalidateTraversal(&resources);
    var commit_parent = switch (revalidated) {
        .parent => |revalidated_parent| revalidated_parent,
        .changed => return resources.reject(.traversal_changed),
        .io_failure => return resources.reject(.io_failure),
    };
    defer commit_parent.close(io_mod.getIo());

    switch (validateTargetEntry(
        commit_parent,
        target_name,
        prepared.policy_targets.items[0].expected_identity,
    )) {
        .valid => {},
        .changed => return resources.reject(.stale_preimage),
        .io_failure => return resources.reject(.io_failure),
    }
    switch (validateStagedSourceIdentity(
        commit_parent,
        temp_name,
        &stage,
        resources.temp_identity.?,
        prepared.after_content.len,
    )) {
        .valid => {},
        .changed => return resources.reject(.staged_source_changed),
        .io_failure => return resources.reject(.io_failure),
    }
    if (cancel_flag.load(.seq_cst)) return resources.reject(.cancelled);
    if (test_controls.after_final_validation) |after_final_validation| {
        after_final_validation(test_controls.ctx) catch
            return resources.reject(.io_failure);
    }
    if (commit_claim.claimed.cmpxchgStrong(
        false,
        true,
        .seq_cst,
        .seq_cst,
    ) != null) {
        resources.cleanupTemp();
        resources.closeParent();
        _ = resources.cleanupCreatedParents();
        return error.ResultContractViolation;
    }

    commit_parent.rename(
        temp_name,
        commit_parent,
        target_name,
        io_mod.getIo(),
    ) catch return resources.reject(.io_failure);
    resources.temp_name = null;
    resources.temp_identity = null;
    resources.closeParent();

    handoff.tracker.committed_at_ms = io_mod.milliTimestamp();
    handoff_owned = false;
    return .{ .committed = handoff };
}

fn preparedCommitClaim(prepared: PreparedFileMutation) *CommitClaim {
    return @ptrCast(@alignCast(prepared.commit_token));
}

fn dupeCommittedFileHandoff(
    alloc: Allocator,
    preview: diff_mod.FileChangePreview,
    kind: file_mutation_contract.Kind,
    raw_path: []const u8,
    previous_content: ?[]const u8,
) Allocator.Error!CommittedFileHandoff {
    const owned_path = try alloc.dupe(u8, preview.path);
    errdefer alloc.free(owned_path);

    const owned_lines = try alloc.alloc(
        diff_mod.PreviewLine,
        preview.lines.len,
    );
    errdefer alloc.free(owned_lines);
    var initialized_lines: usize = 0;
    errdefer for (owned_lines[0..initialized_lines]) |line| {
        alloc.free(@constCast(line.text));
    };
    for (preview.lines, owned_lines) |source, *destination| {
        destination.* = source;
        destination.text = try alloc.dupe(u8, source.text);
        initialized_lines += 1;
    }

    const owned_raw_path = try alloc.dupe(u8, raw_path);
    errdefer alloc.free(owned_raw_path);
    const owned_previous_content = if (previous_content) |content|
        try alloc.dupe(u8, content)
    else
        null;
    errdefer if (owned_previous_content) |content| alloc.free(content);

    return CommittedFileHandoff.init(
        .{
            .path = owned_path,
            .lines = owned_lines,
            .additions = preview.additions,
            .deletions = preview.deletions,
            .truncated = preview.truncated,
        },
        .{
            .kind = kind,
            .raw_path = owned_raw_path,
            .previous_content = owned_previous_content,
            .committed_at_ms = 0,
        },
    );
}

fn writeStagedContent(
    stage: *std.Io.File,
    content: []const u8,
    cancel_flag: *std.atomic.Value(bool),
    test_controls: ApplyTestControls,
) StagedWriteError!void {
    const chunk_bytes: usize = 64 * 1024;
    var offset: usize = 0;
    while (offset < content.len) {
        if (cancel_flag.load(.seq_cst)) return error.Canceled;
        const end = @min(offset + chunk_bytes, content.len);
        stage.writeStreamingAll(io_mod.getIo(), content[offset..end]) catch
            return error.IoFailure;
        offset = end;
        if (test_controls.after_write_chunk) |after_write_chunk| {
            after_write_chunk(test_controls.ctx, offset) catch return error.IoFailure;
        }
    }
    if (cancel_flag.load(.seq_cst)) return error.Canceled;
}

fn rejectedWithoutResidue(
    reason: ApplyRejectionReason,
) ApplyResult {
    return .{ .rejected = .{
        .reason = reason,
        .created_parent_residue = &.{},
    } };
}

fn validateStagedSource(
    parent: std.Io.Dir,
    temp_name: []const u8,
    stage: *std.Io.File,
    expected_identity: file_mutation_contract.FileIdentity,
    expected_content: []const u8,
) StagedSourceValidation {
    switch (validateStagedSourceIdentity(
        parent,
        temp_name,
        stage,
        expected_identity,
        expected_content.len,
    )) {
        .valid => {},
        .changed => return .changed,
        .io_failure => return .io_failure,
    }

    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var reader_buffer: [8192]u8 = undefined;
    var reader = stage.reader(io_mod.getIo(), &reader_buffer);
    reader.seekTo(0) catch return .io_failure;
    var chunk: [8192]u8 = undefined;
    while (true) {
        const bytes_read = reader.interface.readSliceShort(&chunk) catch
            return .io_failure;
        hasher.update(chunk[0..bytes_read]);
        if (bytes_read < chunk.len) break;
    }

    var expected_hasher = std.crypto.hash.sha2.Sha256.init(.{});
    expected_hasher.update(expected_content);
    if (!std.mem.eql(
        u8,
        &hasher.finalResult(),
        &expected_hasher.finalResult(),
    )) return .changed;
    return .valid;
}

fn validateStagedSourceIdentity(
    parent: std.Io.Dir,
    temp_name: []const u8,
    stage: *std.Io.File,
    expected_identity: file_mutation_contract.FileIdentity,
    expected_size: usize,
) StagedSourceValidation {
    const zio = io_mod.getIo();
    const stat = stage.stat(zio) catch return .io_failure;
    if (stat.kind != .file or
        stat.nlink != 1 or
        stat.size != expected_size)
    {
        return .changed;
    }
    const handle_identity = pathing.fileIdentity(
        pathing.descriptorDevice(stage.handle) catch return .io_failure,
        stat,
    );
    if (!identityEql(handle_identity, expected_identity)) return .changed;

    const named_identity = observedFileIdentity(parent, temp_name) orelse
        return .changed;
    if (!identityEql(named_identity, expected_identity)) return .changed;
    return .valid;
}

fn applyBindingValid(
    call: types.ToolCall,
    policy: PolicyEvaluatedFileTargets,
    prepared: PreparedFileMutation,
) bool {
    if (!std.mem.eql(u8, call.id, prepared.call_id)) return false;
    if (!std.mem.eql(u8, call.name, prepared.tool_name)) return false;
    const expected_kind: file_mutation_contract.Kind =
        if (std.mem.eql(u8, call.name, "write_file"))
            .write
        else if (std.mem.eql(u8, call.name, "edit_file"))
            .edit
        else
            return false;
    if (prepared.kind != expected_kind) return false;

    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(call.arguments_json);
    if (!std.mem.eql(u8, &hasher.finalResult(), &prepared.arguments_hash)) {
        return false;
    }
    if (!PolicyEvaluatedFileTargets.authorizationEql(policy, prepared.policy_targets)) {
        return false;
    }
    if (!policy.proofValid()) return false;
    if (!std.mem.eql(u8, prepared.target_path, policy.canonical_target_path)) {
        return false;
    }
    if (!std.mem.eql(u8, prepared.display_path, prepared.preview.path)) return false;
    prepared.preview.validate() catch return false;
    if (prepared.after_content.len > max_content_bytes) return false;
    switch (prepared.preimage) {
        .absent => {},
        .present => |present| {
            if (present.content.len > max_content_bytes) return false;
            var content_hasher = std.crypto.hash.sha2.Sha256.init(.{});
            content_hasher.update(present.content);
            if (!std.mem.eql(
                u8,
                &content_hasher.finalResult(),
                &present.content_hash,
            )) return false;
        },
    }
    return true;
}

fn realizeTraversal(
    resources: *ApplyResources,
) ?ApplyRejectionReason {
    const zio = io_mod.getIo();
    var current = std.Io.Dir.openDirAbsolute(
        zio,
        resources.policy.anchorPath(),
        .{ .follow_symlinks = false },
    ) catch |err| return if (pathStateChanged(err)) .traversal_changed else .io_failure;

    const anchor_identity = pathing.directoryIdentity(current) catch {
        current.close(zio);
        return .io_failure;
    };
    if (!identityEql(anchor_identity, resources.policy.anchor.identity)) {
        current.close(zio);
        return .traversal_changed;
    }

    for (resources.policy.traversal_directories, 0..) |entry, index| {
        const component = resources.policy.component(
            resources.policy.anchor.relative_components[entry.component_index],
        );
        switch (entry.state) {
            .existing => |expected_identity| {
                const next = current.openDir(
                    zio,
                    component,
                    .{ .follow_symlinks = false },
                ) catch |err| {
                    current.close(zio);
                    return if (pathStateChanged(err)) .traversal_changed else .io_failure;
                };
                const actual_identity = pathing.directoryIdentity(next) catch {
                    next.close(zio);
                    current.close(zio);
                    return .io_failure;
                };
                if (!identityEql(actual_identity, expected_identity)) {
                    next.close(zio);
                    current.close(zio);
                    return .traversal_changed;
                }
                resources.realized[index] = actual_identity;
                current.close(zio);
                current = next;
            },
            .create => |create| {
                current.createDir(zio, component, .default_dir) catch |err| {
                    current.close(zio);
                    return if (pathStateChanged(err) or err == error.PathAlreadyExists)
                        .traversal_changed
                    else
                        .io_failure;
                };
                const next = current.openDir(
                    zio,
                    component,
                    .{ .follow_symlinks = false },
                ) catch {
                    current.deleteDir(zio, component) catch {};
                    current.close(zio);
                    return .io_failure;
                };
                const actual_identity = pathing.directoryIdentity(next) catch {
                    next.close(zio);
                    current.deleteDir(zio, component) catch {};
                    current.close(zio);
                    return .io_failure;
                };
                resources.realized[index] = actual_identity;
                resources.created[resources.created_count] = .{
                    .component_index = entry.component_index,
                    .path_end = entry.path_end,
                    .permission_target_index = create.permission_target_index,
                    .identity = actual_identity,
                };
                resources.created_count += 1;
                current.close(zio);
                current = next;
            },
        }
    }
    resources.parent = current;
    return null;
}

fn revalidateTraversal(resources: *ApplyResources) TraversalValidation {
    const zio = io_mod.getIo();
    var current = std.Io.Dir.openDirAbsolute(
        zio,
        resources.policy.anchorPath(),
        .{ .follow_symlinks = false },
    ) catch |err| return if (pathStateChanged(err)) .changed else .io_failure;

    const anchor_identity = pathing.directoryIdentity(current) catch {
        current.close(zio);
        return .io_failure;
    };
    if (!identityEql(anchor_identity, resources.policy.anchor.identity)) {
        current.close(zio);
        return .changed;
    }

    for (resources.policy.traversal_directories, 0..) |entry, index| {
        const component = resources.policy.component(
            resources.policy.anchor.relative_components[entry.component_index],
        );
        const next = current.openDir(
            zio,
            component,
            .{ .follow_symlinks = false },
        ) catch |err| {
            current.close(zio);
            return if (pathStateChanged(err)) .changed else .io_failure;
        };
        const actual_identity = pathing.directoryIdentity(next) catch {
            next.close(zio);
            current.close(zio);
            return .io_failure;
        };
        if (!identityEql(actual_identity, resources.realized[index])) {
            next.close(zio);
            current.close(zio);
            return .changed;
        }
        current.close(zio);
        current = next;
    }
    return .{ .parent = current };
}

fn verifyExistingTraversal(
    policy: PolicyEvaluatedFileTargets,
) union(enum) {
    parent: std.Io.Dir,
    rejected: ApplyRejectionReason,
} {
    const zio = io_mod.getIo();
    var current = std.Io.Dir.openDirAbsolute(
        zio,
        policy.anchorPath(),
        .{ .follow_symlinks = false },
    ) catch |err| return .{
        .rejected = if (pathStateChanged(err)) .traversal_changed else .io_failure,
    };

    const anchor_identity = pathing.directoryIdentity(current) catch {
        current.close(zio);
        return .{ .rejected = .io_failure };
    };
    if (!identityEql(anchor_identity, policy.anchor.identity)) {
        current.close(zio);
        return .{ .rejected = .traversal_changed };
    }

    for (policy.traversal_directories) |entry| {
        const component = policy.component(
            policy.anchor.relative_components[entry.component_index],
        );
        const expected_identity = switch (entry.state) {
            .existing => |identity| identity,
            .create => {
                current.close(zio);
                return .{ .rejected = .traversal_changed };
            },
        };
        const next = current.openDir(
            zio,
            component,
            .{ .follow_symlinks = false },
        ) catch |err| {
            current.close(zio);
            return .{
                .rejected = if (pathStateChanged(err)) .traversal_changed else .io_failure,
            };
        };
        const actual_identity = pathing.directoryIdentity(next) catch {
            next.close(zio);
            current.close(zio);
            return .{ .rejected = .io_failure };
        };
        if (!identityEql(actual_identity, expected_identity)) {
            next.close(zio);
            current.close(zio);
            return .{ .rejected = .traversal_changed };
        }
        current.close(zio);
        current = next;
    }
    return .{ .parent = current };
}

fn validatePreimage(
    parent: std.Io.Dir,
    target_name: []const u8,
    prepared: PreparedFileMutation,
    expected_permissions: ?std.Io.File.Permissions,
    test_control_ctx: ?*anyopaque,
    after_present_read: ?*const fn (?*anyopaque, std.Io.Dir, []const u8) anyerror!void,
    require_writable: bool,
) PreimageValidation {
    const zio = io_mod.getIo();
    return switch (prepared.preimage) {
        .absent => blk: {
            _ = parent.statFile(
                zio,
                target_name,
                .{ .follow_symlinks = false },
            ) catch |err| switch (err) {
                error.FileNotFound => break :blk .{ .valid = null },
                else => break :blk if (pathStateChanged(err)) .stale else .io_failure,
            };
            break :blk .stale;
        },
        .present => |expected| blk: {
            const path_stat = parent.statFile(
                zio,
                target_name,
                .{ .follow_symlinks = false },
            ) catch |err| break :blk if (pathStateChanged(err)) .stale else .io_failure;
            if (path_stat.kind != .file) break :blk .stale;

            var file = io_mod.openExistingReadOnlyRegularFile(
                parent,
                target_name,
                .no_follow,
            ) catch |err| break :blk if (err == error.DurablePathUnsafe or pathStateChanged(err))
                .stale
            else
                .io_failure;
            defer file.close(zio);

            const stat = file.stat(zio) catch break :blk .io_failure;
            if (stat.kind != .file or stat.size != expected.content.len) {
                break :blk .stale;
            }
            const actual_identity = pathing.fileIdentity(
                pathing.descriptorDevice(file.handle) catch break :blk .io_failure,
                stat,
            );
            const expected_identity = prepared.policy_targets.items[0].expected_identity orelse
                break :blk .stale;
            if (!identityEql(actual_identity, expected_identity)) break :blk .stale;
            if (require_writable and stat.permissions.toMode() & 0o222 == 0) break :blk .io_failure;
            if (expected_permissions) |permissions| {
                if (stat.permissions.toMode() != permissions.toMode()) break :blk .stale;
            }

            var hasher = std.crypto.hash.sha2.Sha256.init(.{});
            var read_buffer: [8192]u8 = undefined;
            var reader = file.reader(zio, &read_buffer);
            var chunk: [8192]u8 = undefined;
            while (true) {
                const bytes_read = reader.interface.readSliceShort(&chunk) catch
                    break :blk .io_failure;
                hasher.update(chunk[0..bytes_read]);
                if (bytes_read < chunk.len) break;
            }
            if (!std.mem.eql(u8, &hasher.finalResult(), &expected.content_hash)) {
                break :blk .stale;
            }
            if (after_present_read) |after_read| {
                after_read(test_control_ctx, parent, target_name) catch
                    break :blk .io_failure;
            }
            switch (validateTargetEntry(parent, target_name, actual_identity)) {
                .valid => {},
                .changed => break :blk .stale,
                .io_failure => break :blk .io_failure,
            }
            break :blk .{ .valid = stat.permissions };
        },
    };
}

fn validateTargetEntry(
    parent: std.Io.Dir,
    name: []const u8,
    expected_identity: ?file_mutation_contract.FileIdentity,
) TargetEntryValidation {
    const zio = io_mod.getIo();
    if (expected_identity == null) {
        _ = parent.statFile(
            zio,
            name,
            .{ .follow_symlinks = false },
        ) catch |err| return switch (err) {
            error.FileNotFound => .valid,
            else => if (pathStateChanged(err)) .changed else .io_failure,
        };
        return .changed;
    }

    var file = io_mod.openExistingReadOnlyRegularFile(parent, name, .no_follow) catch |err| return switch (err) {
        error.DurablePathUnsafe => .changed,
        else => if (pathStateChanged(err)) .changed else .io_failure,
    };
    defer file.close(zio);
    const stat = file.stat(zio) catch return .io_failure;
    if (stat.kind != .file) return .changed;
    const actual_identity = pathing.fileIdentity(
        pathing.descriptorDevice(file.handle) catch return .io_failure,
        stat,
    );
    return if (identityEql(actual_identity, expected_identity.?))
        .valid
    else
        .changed;
}

fn observedFileIdentity(
    parent: std.Io.Dir,
    name: []const u8,
) ?file_mutation_contract.FileIdentity {
    var file = io_mod.openExistingReadOnlyRegularFile(parent, name, .no_follow) catch return null;
    defer file.close(io_mod.getIo());
    const stat = file.stat(io_mod.getIo()) catch return null;
    if (stat.kind != .file or stat.nlink != 1) return null;
    return pathing.fileIdentity(
        pathing.descriptorDevice(file.handle) catch return null,
        stat,
    );
}

fn cleanupCreatedParent(
    policy: PolicyEvaluatedFileTargets,
    realized: *const [file_mutation_contract.max_file_target_components]file_mutation_contract.FileIdentity,
    created: CreatedParentRecord,
) ?CreatedParentResidue {
    const zio = io_mod.getIo();
    var current = std.Io.Dir.openDirAbsolute(
        zio,
        policy.anchorPath(),
        .{ .follow_symlinks = false },
    ) catch return createdParentResidue(created, null, .identity_changed);

    const anchor_identity = pathing.directoryIdentity(current) catch {
        current.close(zio);
        return createdParentResidue(created, null, .identity_changed);
    };
    if (!identityEql(anchor_identity, policy.anchor.identity)) {
        current.close(zio);
        return createdParentResidue(created, null, .identity_changed);
    }

    for (policy.traversal_directories[0..created.component_index], 0..) |entry, index| {
        const component = policy.component(
            policy.anchor.relative_components[entry.component_index],
        );
        const next = current.openDir(
            zio,
            component,
            .{ .follow_symlinks = false },
        ) catch {
            current.close(zio);
            return createdParentResidue(created, null, .identity_changed);
        };
        const actual_identity = pathing.directoryIdentity(next) catch {
            next.close(zio);
            current.close(zio);
            return createdParentResidue(created, null, .identity_changed);
        };
        if (!identityEql(actual_identity, realized[index])) {
            next.close(zio);
            current.close(zio);
            return createdParentResidue(created, null, .identity_changed);
        }
        current.close(zio);
        current = next;
    }
    defer current.close(zio);

    const component = policy.component(
        policy.anchor.relative_components[created.component_index],
    );
    const child = current.openDir(
        zio,
        component,
        .{ .follow_symlinks = false },
    ) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return createdParentResidue(created, null, .identity_changed),
    };
    const observed = pathing.directoryIdentity(child) catch {
        child.close(zio);
        return createdParentResidue(created, null, .identity_changed);
    };
    child.close(zio);
    if (!identityEql(observed, created.identity)) {
        return createdParentResidue(created, observed, .identity_changed);
    }

    current.deleteDir(zio, component) catch |err| return createdParentResidue(
        created,
        observed,
        if (err == error.DirNotEmpty) .not_empty else .remove_failed,
    );
    return null;
}

fn createdParentResidue(
    created: CreatedParentRecord,
    observed_identity: ?file_mutation_contract.FileIdentity,
    reason: ParentCleanupResidueReason,
) CreatedParentResidue {
    return .{
        .component_index = created.component_index,
        .path_end = created.path_end,
        .permission_target_index = created.permission_target_index,
        .observed_identity = observed_identity,
        .reason = reason,
    };
}

fn pathStateChanged(err: anyerror) bool {
    return switch (err) {
        error.FileNotFound,
        error.NotDir,
        error.SymLinkLoop,
        error.PathAlreadyExists,
        error.IsDir,
        => true,
        else => false,
    };
}

fn policyIdentityBindingMismatch(policy: PolicyEvaluatedFileTargets) bool {
    if (policy.items.len < 2) return false;
    const parent_item = policy.items[1];
    if (parent_item.kind != .parent) return false;

    if (policy.traversal_directories.len == 0) {
        if (parent_item.disposition != .existing_parent or
            parent_item.path_end != policy.anchor.path_end)
        {
            return false;
        }
        return !optionalIdentityEql(
            parent_item.expected_identity,
            policy.anchor.identity,
        );
    }

    const parent = policy.traversal_directories[
        policy.traversal_directories.len - 1
    ];
    return switch (parent.state) {
        .existing => |identity| parent_item.disposition == .existing_parent and
            parent_item.path_end == parent.path_end and
            !optionalIdentityEql(parent_item.expected_identity, identity),
        .create => parent_item.disposition == .create_parent and
            parent_item.path_end == parent.path_end and
            parent_item.expected_identity != null,
    };
}

fn checkedCharge(base: usize, count: usize, item_size: usize) ?usize {
    const bytes = std.math.mul(usize, count, item_size) catch return null;
    return std.math.add(usize, base, bytes) catch null;
}

fn resolvedTargetMatches(
    input: file_mutation_contract.FileMutationInput,
    policy: PolicyEvaluatedFileTargets,
) FileMutationPrepareError!bool {
    if (builtin.is_test) target_resolution_check_count += 1;
    var primary_path_scratch: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var secondary_path_scratch: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var component_scratch: [file_mutation_contract.max_file_target_components]pathing.BoundedFileTargetComponent =
        undefined;
    const resolved = pathing.resolveFileMutationTargetBounded(
        policy.anchorPath(),
        input.path(),
        switch (input) {
            .write => .create,
            .edit => .existing,
        },
        &primary_path_scratch,
        &secondary_path_scratch,
        &component_scratch,
    ) catch |err| {
        if (operationalError(err)) |operational| return operational;
        return false;
    };

    if (!std.mem.eql(
        u8,
        resolved.canonical_target_path,
        policy.canonical_target_path,
    )) return false;
    if (resolved.anchor_path_end != policy.anchor.path_end) return false;
    if (resolved.relative_components.len != policy.anchor.relative_components.len) {
        return false;
    }
    for (resolved.relative_components, policy.anchor.relative_components) |actual, expected| {
        if (actual.start != expected.start or actual.end != expected.end) return false;
    }
    return true;
}

fn verifyAndReadPreimage(
    alloc: Allocator,
    input: file_mutation_contract.FileMutationInput,
    policy: PolicyEvaluatedFileTargets,
) FileMutationPrepareError!PreimageResult {
    const zio = io_mod.getIo();
    var current_dir = std.Io.Dir.openDirAbsolute(
        zio,
        policy.anchorPath(),
        .{ .follow_symlinks = false },
    ) catch |err| {
        if (operationalError(err)) |operational| return operational;
        return .{ .semantic_failure = identity_changed_message };
    };
    defer current_dir.close(zio);

    const anchor_identity = pathing.directoryIdentity(current_dir) catch |err| {
        if (operationalError(err)) |operational| return operational;
        return .{ .semantic_failure = identity_changed_message };
    };
    if (!identityEql(anchor_identity, policy.anchor.identity)) {
        return .{ .semantic_failure = identity_changed_message };
    }

    var missing_parent_seen = false;
    for (policy.traversal_directories) |entry| {
        const component = policy.component(
            policy.anchor.relative_components[entry.component_index],
        );
        switch (entry.state) {
            .existing => |expected_identity| {
                if (missing_parent_seen) {
                    return .{ .semantic_failure = identity_changed_message };
                }
                const next_dir = current_dir.openDir(
                    zio,
                    component,
                    .{ .follow_symlinks = false },
                ) catch |err| {
                    if (operationalError(err)) |operational| return operational;
                    return .{ .semantic_failure = identity_changed_message };
                };
                const actual_identity = pathing.directoryIdentity(next_dir) catch |err| {
                    next_dir.close(zio);
                    if (operationalError(err)) |operational| return operational;
                    return .{ .semantic_failure = identity_changed_message };
                };
                if (!identityEql(actual_identity, expected_identity)) {
                    next_dir.close(zio);
                    return .{ .semantic_failure = identity_changed_message };
                }
                current_dir.close(zio);
                current_dir = next_dir;
            },
            .create => {
                if (missing_parent_seen) continue;
                _ = current_dir.statFile(
                    zio,
                    component,
                    .{ .follow_symlinks = false },
                ) catch |err| switch (err) {
                    error.FileNotFound => {
                        missing_parent_seen = true;
                        continue;
                    },
                    else => {
                        if (operationalError(err)) |operational| return operational;
                        return .{ .semantic_failure = identity_changed_message };
                    },
                };
                return .{ .semantic_failure = identity_changed_message };
            },
        }
    }

    const target_span = policy.anchor.relative_components[
        policy.anchor.relative_components.len - 1
    ];
    const target_name = policy.component(target_span);
    const expected_target_identity = policy.items[0].expected_identity;
    if (missing_parent_seen) {
        if (expected_target_identity != null or input != .write) {
            return .{ .semantic_failure = identity_changed_message };
        }
        return .{ .preimage = .absent };
    }

    const path_stat = current_dir.statFile(
        zio,
        target_name,
        .{ .follow_symlinks = false },
    ) catch |err| switch (err) {
        error.FileNotFound => {
            if (expected_target_identity != null or input != .write) {
                return .{ .semantic_failure = identity_changed_message };
            }
            return .{ .preimage = .absent };
        },
        else => {
            if (operationalError(err)) |operational| return operational;
            return .{ .semantic_failure = identity_changed_message };
        },
    };
    if (builtin.is_test) {
        if (after_target_stat_hook_for_test) |hook| hook(current_dir, target_name);
    }
    const expected_identity = expected_target_identity orelse {
        return .{ .semantic_failure = identity_changed_message };
    };
    if (path_stat.kind != .file or expected_identity.kind != .file) {
        return .{ .semantic_failure = "file mutation preparation failed: target is not a regular file" };
    }

    var file = io_mod.openExistingReadOnlyRegularFile(
        current_dir,
        target_name,
        .no_follow,
    ) catch |err| {
        if (err == error.DurablePathUnsafe) {
            return .{ .semantic_failure = identity_changed_message };
        }
        if (operationalError(err)) |operational| return operational;
        return .{ .semantic_failure = identity_changed_message };
    };
    defer file.close(zio);

    const file_stat = file.stat(zio) catch |err| {
        if (operationalError(err)) |operational| return operational;
        return .{ .semantic_failure = identity_changed_message };
    };
    const actual_identity: file_mutation_contract.FileIdentity = .{
        .device = try pathing.descriptorDevice(file.handle),
        .inode = @intCast(file_stat.inode),
        .kind = file_stat.kind,
    };
    if (!identityEql(actual_identity, expected_identity)) {
        return .{ .semantic_failure = identity_changed_message };
    }

    var reader_err: ?anyerror = null;
    const content = io_mod.readFileToEndWithReaderErr(
        alloc,
        &file,
        max_content_bytes + 1,
        &reader_err,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => return .{ .semantic_failure = file_too_large_message },
        error.ReadFailed => {
            const root = reader_err orelse return error.Unexpected;
            if (operationalError(root)) |operational| return operational;
            return .{ .semantic_failure = "file mutation preparation failed: unable to read the approved preimage" };
        },
    };

    var content_hasher = std.crypto.hash.sha2.Sha256.init(.{});
    content_hasher.update(content);
    return .{ .preimage = .{ .present = .{
        .content = content,
        .content_hash = content_hasher.finalResult(),
    } } };
}

fn derivePostimage(
    alloc: Allocator,
    input: file_mutation_contract.FileMutationInput,
    preimage: file_mutation_contract.Preimage,
    failure_detail: file_mutation_contract.EditFailureDetail,
) error{OutOfMemory}!PostimageResult {
    return switch (input) {
        .write => |write| .{
            .content = try alloc.dupe(u8, write.content),
        },
        .edit => |edit| blk: {
            if (std.mem.eql(u8, edit.old_string, edit.new_string)) {
                break :blk .{ .semantic_failure = "edit_file failed: old_string and new_string are identical" };
            }
            const before = switch (preimage) {
                .absent => break :blk .{ .semantic_failure = identity_changed_message },
                .present => |present| present.content,
            };
            var old_string = edit.old_string;
            var new_string = edit.new_string;
            var occurrence_count = countOccurrences(before, old_string);
            var shown_old: ?[]u8 = null;
            defer if (shown_old) |text| alloc.free(text);
            var shown_new: ?[]u8 = null;
            defer if (shown_new) |text| alloc.free(text);
            if (occurrence_count == 0) {
                shown_old = try model_context_encoding.unescapeCarried(alloc, old_string);
                if (shown_old) |shown| {
                    const shown_count = countOccurrences(before, shown);
                    if (shown_count > 0) {
                        shown_new = try model_context_encoding.unescapeCarried(alloc, new_string);
                        old_string = shown;
                        new_string = shown_new orelse new_string;
                        occurrence_count = shown_count;
                    }
                }
            }
            if (occurrence_count != 1) {
                break :blk .{ .semantic_failure = try matchFailureMessage(alloc, failure_detail, before, old_string, occurrence_count) };
            }

            const match_start = std.mem.find(
                u8,
                before,
                old_string,
            ).?;
            const prefix_len = match_start;
            const suffix_start = match_start + old_string.len;
            var after_len = std.math.add(
                usize,
                prefix_len,
                new_string.len,
            ) catch break :blk .{ .semantic_failure = edited_file_too_large_message };
            after_len = std.math.add(
                usize,
                after_len,
                before.len - suffix_start,
            ) catch break :blk .{ .semantic_failure = edited_file_too_large_message };
            if (after_len > max_content_bytes) {
                break :blk .{ .semantic_failure = edited_file_too_large_message };
            }

            const after = try alloc.alloc(u8, after_len);
            @memcpy(after[0..prefix_len], before[0..prefix_len]);
            const replacement_end = prefix_len + new_string.len;
            @memcpy(after[prefix_len..replacement_end], new_string);
            @memcpy(after[replacement_end..], before[suffix_start..]);
            break :blk .{ .content = after };
        },
    };
}

fn countOccurrences(haystack: []const u8, needle: []const u8) usize {
    if (needle.len == 0) return 0;
    var count: usize = 0;
    var index: usize = 0;
    while (std.mem.find(u8, haystack[index..], needle)) |relative| {
        count += 1;
        index += relative + needle.len;
    }
    return count;
}

const not_found_message = "edit_file failed: old_string not found in file. Re-read the file to see its current contents; if the change is already applied, do not retry this edit.";
const max_hint_lines = 40;
const max_hint_bytes = 4096;
const max_snippet_bytes = max_hint_bytes / 2;
const min_anchor_bytes = 4;
const min_shared_bytes = 8;
const min_shared_divisor = 2;
const max_listed_lines = 5;
const max_shown_occurrences = 3;
const context_lines_before = 2;
const max_compared_lines = 256;
const max_hint_file_lines = 100_000;

fn matchFailureMessage(
    alloc: Allocator,
    detail: file_mutation_contract.EditFailureDetail,
    content: []const u8,
    old_string: []const u8,
    occurrence_count: usize,
) error{OutOfMemory}![]const u8 {
    if (occurrence_count == 0) return switch (detail) {
        .plain => not_found_message,
        .file_lines => try notFoundMessage(alloc, content, old_string),
    };
    return switch (detail) {
        .plain => try fmt_rt.allocPrint(
            alloc,
            "edit_file failed: old_string is not unique (found {d} occurrences), provide more context",
            .{occurrence_count},
        ),
        .file_lines => try notUniqueMessage(alloc, content, old_string, occurrence_count),
    };
}

fn notFoundMessage(alloc: Allocator, content: []const u8, old_string: []const u8) error{OutOfMemory}![]const u8 {
    const span = (try closestLines(alloc, content, old_string)) orelse return not_found_message;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    if (span.first == span.last) {
        try out.print(alloc, "edit_file failed: old_string not found in file; the closest match is line {d}.\nIt currently reads:\n", .{span.first + 1});
    } else {
        try out.print(alloc, "edit_file failed: old_string not found in file; the closest match is lines {d}-{d}.\nThey currently read:\n", .{ span.first + 1, span.last + 1 });
    }
    try out.appendSlice(alloc, content[span.start..span.end]);
    try out.appendSlice(alloc, "\nIf the change is already applied, do not retry this edit.");
    return out.toOwnedSlice(alloc);
}

fn notUniqueMessage(alloc: Allocator, content: []const u8, old_string: []const u8, occurrence_count: usize) error{OutOfMemory}![]const u8 {
    const found = occurrenceLines(content, old_string);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.print(alloc, "edit_file failed: old_string is not unique (found {d} occurrences, on line{s} ", .{ occurrence_count, if (found.count == 1) "" else "s" });
    for (found.numbers[0..found.count], 0..) |number, i| {
        try out.print(alloc, "{s}{d}", .{ if (i == 0) "" else ", ", number });
    }
    if (found.more) try out.appendSlice(alloc, ", ...");
    try out.appendSlice(alloc, "), provide more context");
    try appendOccurrenceSnippets(alloc, &out, content, old_string);
    return out.toOwnedSlice(alloc);
}

const OccurrenceLines = struct {
    numbers: [max_listed_lines]usize = undefined,
    count: usize = 0,
    more: bool = false,
};

fn occurrenceLines(content: []const u8, old_string: []const u8) OccurrenceLines {
    var found: OccurrenceLines = .{};
    var line: usize = 1;
    var scanned: usize = 0;
    var index: usize = 0;
    while (std.mem.find(u8, content[index..], old_string)) |relative| {
        const position = index + relative;
        line += std.mem.count(u8, content[scanned..position], "\n");
        scanned = position;
        index = position + old_string.len;
        if (found.count > 0 and found.numbers[found.count - 1] == line) continue;
        if (found.count == found.numbers.len) {
            found.more = true;
            break;
        }
        found.numbers[found.count] = line;
        found.count += 1;
    }
    return found;
}

fn appendOccurrenceSnippets(alloc: Allocator, out: *std.ArrayList(u8), content: []const u8, old_string: []const u8) error{OutOfMemory}!void {
    var shown: usize = 0;
    var shown_bytes: usize = 0;
    var previous_end: usize = 0;
    var search: usize = 0;
    while (shown < max_shown_occurrences) {
        const relative = std.mem.find(u8, content[search..], old_string) orelse return;
        const position = search + relative;
        search = position + old_string.len;
        if (shown > 0 and position < previous_end) continue;
        var begin = contextStart(content, position);
        if (shown > 0) begin = @min(@max(begin, previous_end + 1), position);
        const line_end = if (old_string[old_string.len - 1] == '\n')
            search - 1
        else
            std.mem.findScalarPos(u8, content, search, '\n') orelse content.len;
        const end = withoutCarriageReturn(content, begin, line_end);
        if (shown_bytes + (end - begin) > max_snippet_bytes) return;
        const first_line = 1 + std.mem.count(u8, content[0..begin], "\n");
        const last_line = first_line + std.mem.count(u8, content[begin..end], "\n");
        if (first_line == last_line) {
            try out.print(alloc, "\nLine {d} reads:\n", .{first_line});
        } else {
            try out.print(alloc, "\nLines {d}-{d} read:\n", .{ first_line, last_line });
        }
        try out.appendSlice(alloc, content[begin..end]);
        shown += 1;
        shown_bytes += end - begin;
        previous_end = line_end;
    }
}

fn contextStart(content: []const u8, position: usize) usize {
    var begin = position;
    var lines_back: usize = 0;
    while (begin > 0) : (begin -= 1) {
        if (content[begin - 1] != '\n') continue;
        if (lines_back == context_lines_before) break;
        lines_back += 1;
    }
    return begin;
}

fn withoutCarriageReturn(content: []const u8, begin: usize, end: usize) usize {
    return if (end > begin and content[end - 1] == '\r') end - 1 else end;
}

const LineSpan = struct {
    first: usize,
    last: usize,
    start: usize,
    end: usize,
};

fn trimmedLine(line: []const u8) []const u8 {
    return std.mem.trim(u8, line, " \t\r");
}

fn lineAt(content: []const u8, starts: []const usize, index: usize) []const u8 {
    const begin = starts[index];
    const finish = if (index + 1 < starts.len) starts[index + 1] - 1 else content.len;
    const line = std.mem.trimEnd(u8, content[begin..finish], "\n");
    return line[0..withoutCarriageReturn(line, 0, line.len)];
}

fn closestLines(alloc: Allocator, content: []const u8, old_string: []const u8) error{OutOfMemory}!?LineSpan {
    var old_lines: std.ArrayList([]const u8) = .empty;
    defer old_lines.deinit(alloc);
    var old_iter = std.mem.splitScalar(u8, std.mem.trimEnd(u8, old_string, "\n"), '\n');
    while (old_iter.next()) |line| {
        if (old_lines.items.len == max_compared_lines) break;
        try old_lines.append(alloc, trimmedLine(line));
    }
    if (old_lines.items.len == 0) return null;

    const ends_with_newline = content.len > 0 and content[content.len - 1] == '\n';
    const line_count = 1 + std.mem.count(u8, content, "\n") - @intFromBool(ends_with_newline);
    if (line_count > max_hint_file_lines) return null;
    var starts: std.ArrayList(usize) = .empty;
    defer starts.deinit(alloc);
    try starts.ensureTotalCapacityPrecise(alloc, line_count);
    starts.appendAssumeCapacity(0);
    for (content, 0..) |byte, i| {
        if (byte == '\n' and i + 1 < content.len) starts.appendAssumeCapacity(i + 1);
    }
    const first = (try votedWindowStart(alloc, content, starts.items, old_lines.items)) orelse
        loneLineWindowStart(content, starts.items, old_lines.items) orelse
        return null;
    return boundedSpan(content, starts.items, first, old_lines.items.len);
}

fn votedWindowStart(
    alloc: Allocator,
    content: []const u8,
    starts: []const usize,
    old_lines: []const []const u8,
) error{OutOfMemory}!?usize {
    const old_count = old_lines.len;
    const votes = try alloc.alloc(u32, starts.len + old_count);
    defer alloc.free(votes);
    @memset(votes, 0);
    var best: ?usize = null;
    for (0..starts.len) |file_index| {
        const file_line = trimmedLine(lineAt(content, starts, file_index));
        if (file_line.len < min_anchor_bytes) continue;
        for (old_lines, 0..) |old_line, old_index| {
            if (!std.mem.eql(u8, file_line, old_line)) continue;
            const slot = file_index + old_count - 1 - old_index;
            votes[slot] += 1;
            if (best == null or votes[slot] > votes[best.?]) best = slot;
        }
    }
    const slot = best orelse return null;
    return (slot + 1) -| old_count;
}

fn loneLineWindowStart(content: []const u8, starts: []const usize, old_lines: []const []const u8) ?usize {
    var anchor_index: usize = 0;
    for (old_lines, 0..) |line, i| {
        if (line.len > old_lines[anchor_index].len) anchor_index = i;
    }
    const anchor = old_lines[anchor_index];
    if (anchor.len < min_shared_bytes) return null;
    var best_shared: usize = 0;
    var best_line: usize = 0;
    for (0..starts.len) |file_index| {
        const shared = sharedEdgeBytes(trimmedLine(lineAt(content, starts, file_index)), anchor);
        if (shared > best_shared) {
            best_shared = shared;
            best_line = file_index;
        }
    }
    if (best_shared < min_shared_bytes or best_shared * min_shared_divisor < anchor.len) return null;
    return best_line -| anchor_index;
}

fn sharedEdgeBytes(file_line: []const u8, anchor: []const u8) usize {
    const limit = @min(file_line.len, anchor.len);
    var prefix: usize = 0;
    while (prefix < limit and file_line[prefix] == anchor[prefix]) prefix += 1;
    var suffix: usize = 0;
    while (suffix < limit and file_line[file_line.len - 1 - suffix] == anchor[anchor.len - 1 - suffix]) suffix += 1;
    return @max(prefix, suffix);
}

fn boundedSpan(content: []const u8, starts: []const usize, first: usize, old_count: usize) ?LineSpan {
    var last = @min(first + old_count - 1, starts.len - 1);
    last = @min(last, first + max_hint_lines - 1);
    const start = starts[first];
    while (true) {
        const end = starts[last] + lineAt(content, starts, last).len;
        if (end - start <= max_hint_bytes) return .{ .first = first, .last = last, .start = start, .end = end };
        if (last == first) return null;
        last -= 1;
    }
}

fn buildPreview(
    alloc: Allocator,
    display_path: text_utils.EncodedPathTail,
    preimage: file_mutation_contract.Preimage,
    before_content: []const u8,
    after_content: []const u8,
) error{OutOfMemory}!PreviewResult {
    var projection = diff_mod.buildBoundedPreview(
        alloc,
        before_content,
        after_content,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidPreviewOptions,
        error.PreviewBudgetExceeded,
        error.ArithmeticOverflow,
        => return .{ .semantic_failure = preview_too_large_message },
    };

    const lines = if (projection.additions == 0 and projection.deletions == 0) blk: {
        projection.deinit(alloc);
        const notice = switch (preimage) {
            .absent => if (after_content.len == 0) "empty file" else "no content changes",
            .present => "no content changes",
        };
        const notice_text = try alloc.dupe(u8, notice);
        errdefer alloc.free(notice_text);
        const notice_lines = try alloc.alloc(diff_mod.PreviewLine, 1);
        notice_lines[0] = .{ .op = .notice, .text = notice_text };
        break :blk notice_lines;
    } else blk: {
        const preview_lines = alloc.alloc(
            diff_mod.PreviewLine,
            projection.lines.len,
        ) catch |err| {
            projection.deinit(alloc);
            return err;
        };
        for (projection.lines, preview_lines) |source, *destination| {
            destination.* = .{
                .op = switch (source.op) {
                    .context => .context,
                    .addition => .addition,
                    .deletion => .deletion,
                    .elision => .elision,
                    .notice => .notice,
                },
                .old_line = source.old_line,
                .new_line = source.new_line,
                .text = source.text,
            };
        }
        alloc.free(projection.lines);
        break :blk preview_lines;
    };

    const preview: diff_mod.FileChangePreview = .{
        .path = display_path.bytes,
        .path_basename_start = display_path.basename_start,
        .path_source_truncated = display_path.source_truncated,
        .lines = lines,
        .additions = projection.additions,
        .deletions = projection.deletions,
        .truncated = projection.truncated,
    };
    preview.validate() catch return .{ .semantic_failure = preview_too_large_message };

    var projection_charge = display_path.bytes.len;
    projection_charge = checkedCharge(
        projection_charge,
        lines.len,
        @sizeOf(diff_mod.PreviewLine),
    ) orelse return .{ .semantic_failure = preview_too_large_message };
    for (lines) |line| {
        projection_charge = std.math.add(
            usize,
            projection_charge,
            line.text.len,
        ) catch return .{ .semantic_failure = preview_too_large_message };
    }
    if (projection_charge > diff_mod.max_request_projection_bytes) {
        return .{ .semantic_failure = preview_too_large_message };
    }
    return .{ .preview = preview };
}

fn identityEql(
    a: file_mutation_contract.FileIdentity,
    b: file_mutation_contract.FileIdentity,
) bool {
    return a.device == b.device and a.inode == b.inode and a.kind == b.kind;
}

fn optionalIdentityEql(
    a: ?file_mutation_contract.FileIdentity,
    b: ?file_mutation_contract.FileIdentity,
) bool {
    if (a) |actual| {
        const expected = b orelse return false;
        return identityEql(actual, expected);
    }
    return b == null;
}

fn operationalError(err: anyerror) ?FileMutationPrepareError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Canceled => error.Canceled,
        error.Unexpected => error.Unexpected,
        error.SystemResources => error.SystemResources,
        error.ProcessFdQuotaExceeded => error.ProcessFdQuotaExceeded,
        error.SystemFdQuotaExceeded => error.SystemFdQuotaExceeded,
        else => null,
    };
}

fn createFile(
    tmp: *std.testing.TmpDir,
    sub_path: []const u8,
    content: []const u8,
) !void {
    var file = try tmp.dir.createFile(std.testing.io, sub_path, .{});
    defer file.close(std.testing.io);
    try file.writeStreamingAll(std.testing.io, content);
}
