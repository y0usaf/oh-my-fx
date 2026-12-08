const std = @import("std");

const UpdateChannel = enum { stable, dev };

const WasmSurface = enum {
    none,
    core,
    term,
};

const PgsoArtifact = enum {
    omfx,
    file_index,
    ui_activity,
    approval_review,
};

const NapiSurface = enum {
    none,
    core,
};

const rush_version = "0.1.0-dev";

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const pgso_artifact = b.option(
        PgsoArtifact,
        "pgso-artifact",
        "Emit ReleaseSafe LLVM bitcode for one PGO/PGSO artifact",
    );
    const wasm_surface = b.option(
        WasmSurface,
        "wasm-surface",
        "Build a WASI WebAssembly surface for JavaScript hosts (core or term)",
    ) orelse .none;
    const napi_surface = b.option(
        NapiSurface,
        "napi-surface",
        "Build a Node-API addon surface (core)",
    ) orelse .none;
    const libfx_symbols = b.option(
        bool,
        "libfx-symbols",
        "Keep function names in the WebAssembly surfaces and the Node-API addon, for size reports",
    ) orelse false;

    const sanitize_thread = b.option(
        bool,
        "sanitize-thread",
        "Build fx with ThreadSanitizer",
    ) orelse false;

    const git_commit = readGitCommit(b);
    const build_number = readBuildNumber(b);
    const app_version = readAppVersion(b);
    const update_channel = b.option(UpdateChannel, "update-channel", "Build update channel (stable or dev)") orelse .stable;

    const build_options = b.addOptions();
    build_options.addOption([]const u8, "git_commit", git_commit);
    build_options.addOption(u32, "build_number", build_number);
    build_options.addOption([]const u8, "app_version", app_version);
    build_options.addOption([]const u8, "update_channel", @tagName(update_channel));
    build_options.addOption(WasmSurface, "wasm_surface", .none);
    build_options.addOption(bool, "libfx", false);
    build_options.addOption(bool, "trace_log", true);
    build_options.addOption(bool, "builtin_tools", true);
    build_options.addOption(bool, "libfx_kernel", false);
    build_options.addOption([]const u8, "google_oauth_client_secret", readGoogleOAuthClientSecret(b));

    const exe = b.addExecutable(.{
        .name = "fx",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .stack_check = false,
            .stack_protector = false,
            .omit_frame_pointer = !sanitize_thread,
            .unwind_tables = .none,
            .error_tracing = false,
            .strip = optimize != .debug and !sanitize_thread,
            .sanitize_thread = sanitize_thread,
        }),
    });
    exe.root_module.addImport("build_options", build_options.createModule());
    const rush_mod = addRushModule(b, target, optimize);
    exe.root_module.addImport("rush_app", rush_mod);
    const session_manager = addSessionManager(b, exe.root_module, target, optimize, null);
    session_manager.sanitize_thread = sanitize_thread;

    attachColdBlobs(b, exe.root_module);
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();

    const run_step = b.step("run", "Run fx");
    run_step.dependOn(&run_cmd.step);

    if (sanitize_thread and target.result.os.tag == .linux and
        (target.result.cpu.arch == .x86_64 or target.result.cpu.arch == .aarch64))
    {
        const tsan_mremap = b.addObject(.{
            .name = "tsan_mremap",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/tsan_mremap.zig"),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
                .sanitize_thread = true,
            }),
        });
        session_manager.addObject(tsan_mremap);
    }

    if (wasm_surface != .none) {
        addWasmArtifact(b, wasm_surface, git_commit, app_version, update_channel, libfx_symbols);
    }
    if (napi_surface != .none) {
        addNapiArtifact(b, napi_surface, target, git_commit, app_version, update_channel, libfx_symbols);
    }

    const benchmark_exports_mod = b.createModule(.{
        .root_source_file = b.path("src/benchmark_exports.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    benchmark_exports_mod.addImport("build_options", build_options.createModule());
    const file_index_bench = b.addExecutable(.{
        .name = "file-index-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("benchmarks/file_index_bench.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    file_index_bench.root_module.addImport("file_index", benchmark_exports_mod);
    const install_bench = b.addInstallArtifact(file_index_bench, .{});
    const bench_step = b.step("bench-file-index", "Build file_index search benchmark");
    bench_step.dependOn(&install_bench.step);

    attachColdBlobs(b, benchmark_exports_mod);
    const run_bench = b.addRunArtifact(file_index_bench);
    run_bench.step.dependOn(&install_bench.step);
    run_bench.addPassthruArgs();
    const run_bench_step = b.step("run-bench-file-index", "Build and run file_index search benchmark");
    run_bench_step.dependOn(&run_bench.step);

    const grep_bench = b.addExecutable(.{
        .name = "grep-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("benchmarks/grep_bench.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    grep_bench.root_module.addImport("benchmark_exports", benchmark_exports_mod);
    const install_grep_bench = b.addInstallArtifact(grep_bench, .{});
    const bench_grep_step = b.step("bench-grep", "Build the grep_files scan benchmark");
    bench_grep_step.dependOn(&install_grep_bench.step);

    const run_grep_bench = b.addRunArtifact(grep_bench);
    run_grep_bench.step.dependOn(&install_grep_bench.step);
    run_grep_bench.addPassthruArgs();
    const run_bench_grep_step = b.step("run-bench-grep", "Build and run the grep_files scan benchmark");
    run_bench_grep_step.dependOn(&run_grep_bench.step);

    const ui_activity_bench = b.addExecutable(.{
        .name = "ui-activity-progress-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("benchmarks/activity_progress.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    ui_activity_bench.root_module.addImport(
        "benchmark_exports",
        benchmark_exports_mod,
    );
    const install_ui_activity_bench = b.addInstallArtifact(ui_activity_bench, .{});
    const ui_activity_bench_step = b.step(
        "bench-ui-activity",
        "Build the UI activity progress benchmark",
    );
    ui_activity_bench_step.dependOn(&install_ui_activity_bench.step);

    const run_ui_activity_bench = b.addRunArtifact(ui_activity_bench);
    run_ui_activity_bench.step.dependOn(&install_ui_activity_bench.step);
    const run_ui_activity_bench_step = b.step(
        "run-bench-ui-activity",
        "Build and run the UI activity progress benchmark",
    );
    run_ui_activity_bench_step.dependOn(&run_ui_activity_bench.step);

    const approval_review_bench = b.addExecutable(.{
        .name = "approval-review-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("benchmarks/approval_review.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    approval_review_bench.root_module.addImport(
        "benchmark_exports",
        benchmark_exports_mod,
    );
    const install_approval_review_bench = b.addInstallArtifact(
        approval_review_bench,
        .{},
    );
    const approval_review_bench_step = b.step(
        "bench-approval-review",
        "Build the file-diff approval review benchmark",
    );
    approval_review_bench_step.dependOn(&install_approval_review_bench.step);

    const run_approval_review_bench = b.addRunArtifact(approval_review_bench);
    run_approval_review_bench.step.dependOn(&install_approval_review_bench.step);
    run_approval_review_bench.addPassthruArgs();
    const run_approval_review_bench_step = b.step(
        "run-bench-approval-review",
        "Build and run the file-diff approval review benchmark",
    );
    run_approval_review_bench_step.dependOn(&run_approval_review_bench.step);

    const pgso_ir_step = b.step(
        "pgso-ir",
        "Emit selected ReleaseSafe LLVM bitcode for PGO/PGSO qualification",
    );
    if (pgso_artifact) |artifact| {
        const selected: *std.Build.Step.Compile = switch (artifact) {
            .omfx => exe,
            .file_index => file_index_bench,
            .ui_activity => ui_activity_bench,
            .approval_review => approval_review_bench,
        };
        const output_name = switch (artifact) {
            .omfx => "pgso/omfx.bc",
            .file_index => "pgso/file-index.bc",
            .ui_activity => "pgso/ui-activity.bc",
            .approval_review => "pgso/approval-review.bc",
        };
        const install_ir = b.addInstallFile(
            selected.getEmittedLlvmBc(),
            output_name,
        );
        pgso_ir_step.dependOn(&install_ir.step);
    } else {
        const missing_artifact = b.addFail(
            "pgso-ir requires -Dpgso-artifact",
        );
        pgso_ir_step.dependOn(&missing_artifact.step);
    }
}
fn addRushModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
) *std.Build.Module {
    const rush_build_config = b.addOptions();
    rush_build_config.addOption([]const u8, "version", rush_version);

    const uucode = b.dependency("rush_uucode", .{
        .target = target,
        .optimize = optimize,
        .fields = @as([]const []const u8, &.{"general_category"}),
    }).module("uucode");

    const module = b.createModule(.{
        .root_source_file = b.path("vendor/rush/src/embed.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .single_threaded = true,
        .imports = &.{
            .{ .name = "uucode", .module = uucode },
        },
    });
    module.addOptions("build_config", rush_build_config);
    return module;
}

fn addWasmArtifact(
    b: *std.Build,
    surface: WasmSurface,
    git_commit: []const u8,
    app_version: []const u8,
    update_channel: UpdateChannel,
    keep_symbols: bool,
) void {
    const wasm_target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .wasi,
    });
    const name = switch (surface) {
        .core => "omfx-core",
        .term => "omfx-term",
        .none => unreachable,
    };
    const description = switch (surface) {
        .core => "Build the headless fx WebAssembly artifact",
        .term => "Build the terminal fx WebAssembly artifact",
        .none => unreachable,
    };

    const wasm_options = b.addOptions();
    wasm_options.addOption([]const u8, "git_commit", git_commit);
    wasm_options.addOption([]const u8, "app_version", app_version);
    wasm_options.addOption([]const u8, "update_channel", @tagName(update_channel));
    wasm_options.addOption(WasmSurface, "wasm_surface", surface);
    wasm_options.addOption(bool, "libfx", true);
    wasm_options.addOption(bool, "trace_log", surface == .term);
    wasm_options.addOption(bool, "builtin_tools", surface == .term);
    wasm_options.addOption(bool, "libfx_kernel", surface == .core);
    wasm_options.addOption([]const u8, "google_oauth_client_secret", "");

    const wasm_root = switch (surface) {
        .core => "src/wasm_core_main.zig",
        .term => "src/wasm_term_main.zig",
        .none => unreachable,
    };
    const wasm_exe = b.addExecutable(.{
        .name = name,
        .root_module = b.createModule(.{
            .root_source_file = b.path(wasm_root),
            .target = wasm_target,
            .optimize = .small,
            .single_threaded = true,
            .link_libc = true,
            .stack_check = false,
            .stack_protector = false,
            .omit_frame_pointer = true,
            .unwind_tables = .none,
            .error_tracing = false,
            .strip = !keep_symbols,
        }),
    });
    if (surface == .core) wasm_exe.stack_size = 1024 * 1024;
    wasm_exe.root_module.addImport("build_options", wasm_options.createModule());
    _ = addSessionManager(b, wasm_exe.root_module, wasm_target, .small, true);

    const install_wasm = b.addInstallArtifact(wasm_exe, .{});
    attachColdBlobs(b, wasm_exe.root_module);
    const wasm_step = b.step(name ++ "-wasm", description);
    wasm_step.dependOn(&install_wasm.step);
    b.getInstallStep().dependOn(&install_wasm.step);
}

const napi_optimize: std.lang.Optimize = .safe;

fn addNapiArtifact(
    b: *std.Build,
    surface: NapiSurface,
    target: std.Build.ResolvedTarget,
    git_commit: []const u8,
    app_version: []const u8,
    update_channel: UpdateChannel,
    keep_symbols: bool,
) void {
    const napi_options = b.addOptions();
    napi_options.addOption([]const u8, "git_commit", git_commit);
    napi_options.addOption([]const u8, "app_version", app_version);
    napi_options.addOption([]const u8, "update_channel", @tagName(update_channel));
    napi_options.addOption(NapiSurface, "napi_surface", surface);
    napi_options.addOption(bool, "libfx", true);
    napi_options.addOption(bool, "trace_log", false);
    napi_options.addOption(bool, "builtin_tools", false);
    napi_options.addOption(bool, "libfx_kernel", true);
    napi_options.addOption([]const u8, "google_oauth_client_secret", "");

    const root = switch (surface) {
        .core => "src/napi_core_main.zig",
        .none => unreachable,
    };
    const lib = b.addLibrary(.{
        .name = "libfx",
        .linkage = .dynamic,
        .root_module = b.createModule(.{
            .root_source_file = b.path(root),
            .target = target,
            .optimize = napi_optimize,
            .link_libc = true,
            .stack_check = false,
            .stack_protector = false,
            .omit_frame_pointer = false,
            .unwind_tables = .none,
            .error_tracing = false,
            .strip = !keep_symbols,
        }),
    });
    lib.root_module.addImport("build_options", napi_options.createModule());
    _ = addSessionManager(b, lib.root_module, target, napi_optimize, null);
    const node_include = b.option(
        []const u8,
        "node-include-dir",
        "Directory containing node_api.h for the N-API addon",
    ) orelse discoverNodeIncludeDir(b);
    const node_api = b.addTranslateC(.{
        .root_source_file = .{ .cwd_relative = b.pathJoin(&.{ node_include, "node_api.h" }) },
        .target = target,
        .optimize = napi_optimize,
    });
    node_api.addSystemIncludePath(.{ .cwd_relative = node_include });
    lib.root_module.addImport("node_api", node_api.createModule());
    lib.linker_allow_shlib_undefined = true;
    attachColdBlobs(b, lib.root_module);

    const install = b.addInstallArtifact(lib, .{ .dest_sub_path = "libfx.node" });
    const step = b.step("libfx-napi", "Build the libfx Node-API core addon");
    step.dependOn(&install.step);
    b.getInstallStep().dependOn(&install.step);
}

fn discoverNodeIncludeDir(b: *std.Build) []const u8 {
    const out = switch (b.runFallible(
        &.{ "node", "-p", "require('node:path').join(require('node:path').dirname(process.execPath), '..', 'include', 'node')" },
        .{ .stderr_behavior = .ignore },
    )) {
        .success => |stdout| stdout,
        .spawn_failed, .crashed => std.process.fatal("Node.js is required to locate node_api.h; pass -Dnode-include-dir=<path>", .{}),
        .bad_exit_code => std.process.fatal("could not locate node_api.h; pass -Dnode-include-dir=<path>", .{}),
    };
    const trimmed = std.mem.trim(u8, out, " \t\r\n");
    return b.allocator.dupe(u8, trimmed) catch std.process.fatal("could not allocate Node include path", .{});
}

fn readGitCommit(b: *std.Build) []const u8 {
    b.graph.poisonCache();
    const out = switch (b.runFallible(
        &.{ "git", "rev-parse", "--short=12", "HEAD" },
        .{ .stderr_behavior = .ignore },
    )) {
        .success => |stdout| stdout,
        .spawn_failed, .bad_exit_code, .crashed => return "unknown",
    };
    const trimmed = std.mem.trim(u8, out, " \t\r\n");
    return b.allocator.dupe(u8, trimmed) catch "unknown";
}

fn readBuildNumber(b: *std.Build) u32 {
    const shallow = switch (b.runFallible(
        &.{ "git", "rev-parse", "--is-shallow-repository" },
        .{ .stderr_behavior = .ignore },
    )) {
        .success => |stdout| stdout,
        .spawn_failed, .bad_exit_code, .crashed => return 0,
    };
    if (!std.mem.eql(u8, std.mem.trim(u8, shallow, " \t\r\n"), "false")) return 0;
    const out = switch (b.runFallible(
        &.{ "git", "rev-list", "--count", "--first-parent", "HEAD" },
        .{ .stderr_behavior = .ignore },
    )) {
        .success => |stdout| stdout,
        .spawn_failed, .bad_exit_code, .crashed => return 0,
    };
    return std.fmt.parseInt(u32, std.mem.trim(u8, out, " \t\r\n"), 10) catch 0;
}

/// fx reaches it only through `@import("session_manager")`.
fn addSessionManager(
    b: *std.Build,
    importer: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    single_threaded: ?bool,
) *std.Build.Module {
    const module = sessionManagerModule(b, target, optimize, single_threaded, false);
    importer.addImport("session_manager", module);
    return module;
}

fn sessionManagerModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    single_threaded: ?bool,
    hooks: bool,
) *std.Build.Module {
    const options = b.addOptions();
    options.addOption(bool, "hooks", hooks);
    options.addOptionPathUntracked("trace_dir", b.graph.path(.install_prefix, "session-manager-traces"));
    options.addOptionPathUntracked("src_dir", b.path("src/core/session_manager"));
    const module = b.createModule(.{
        .root_source_file = b.path("src/core/session_manager/api.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .single_threaded = single_threaded,
    });
    module.addImport("build_options", options.createModule());
    return module;
}

fn readGoogleOAuthClientSecret(b: *std.Build) []const u8 {
    const value = b.option(
        []const u8,
        "google-oauth-client-secret",
        "fx's Google Desktop OAuth client secret, for Google AI Ultra plan sign-in",
    ) orelse b.graph.environ_map.get("FX_GOOGLE_OAUTH_CLIENT_SECRET") orelse readGoogleOAuthClientSecretFile(b);
    return std.mem.trim(u8, value, " \t\r\n");
}

fn readGoogleOAuthClientSecretFile(b: *std.Build) []const u8 {
    const path = b.pathJoin(&.{ b.root.sub_path, ".google-oauth-client-secret" });
    return b.root.root_dir.handle.readFileAlloc(b.graph.io, path, b.allocator, .limited(4096)) catch |err| switch (err) {
        error.FileNotFound => "",
        else => std.debug.panic("could not read .google-oauth-client-secret: {t}", .{err}),
    };
}

fn readAppVersion(b: *std.Build) []const u8 {
    b.dependOnFileContents(b.path("src/main.zig"));
    const main_path = b.pathJoin(&.{ b.root.sub_path, "src/main.zig" });
    const bytes = b.root.root_dir.handle.readFileAlloc(b.graph.io, main_path, b.allocator, .limited(1024 * 1024)) catch
        @panic("could not read src/main.zig to resolve app version");
    defer b.allocator.free(bytes);

    const prefix = "pub const version = \"";
    const start = (std.mem.find(u8, bytes, prefix) orelse
        @panic("could not find pub const version in src/main.zig")) + prefix.len;
    const end_rel = std.mem.findScalar(u8, bytes[start..], '"') orelse
        @panic("could not parse pub const version in src/main.zig");
    return b.allocator.dupe(u8, bytes[start .. start + end_rel]) catch
        @panic("could not allocate app version");
}

var cached_cold_blobs: ?*std.Build.Module = null;

fn attachColdBlobs(b: *std.Build, mod: *std.Build.Module) void {
    const cold_blobs = cached_cold_blobs orelse blk: {
        const created = @import("build_cold_blobs.zig").addModule(b);
        cached_cold_blobs = created;
        break :blk created;
    };
    mod.addImport("cold_blobs", cold_blobs);
}
