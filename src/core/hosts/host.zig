const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const builtin = @import("builtin");
const wasm = @import("wasm.zig");

pub const TerminalSupport = enum {
    unsupported,
    supported,

    pub fn isSupported(self: TerminalSupport) bool {
        return self == .supported;
    }
};

pub const Capabilities = struct {
    process_control: bool,
    url_open: bool,
    native_url_open: bool,
    terminal: TerminalSupport,
};

pub const UrlOpenError = std.mem.Allocator.Error;

pub const UrlOpener = struct {
    context: ?*anyopaque = null,
    open_fn: *const fn (
        ?*anyopaque,
        std.mem.Allocator,
        []const u8,
    ) UrlOpenError!bool,

    pub fn open(
        self: UrlOpener,
        alloc: std.mem.Allocator,
        url: []const u8,
    ) UrlOpenError!bool {
        return self.open_fn(self.context, alloc, url);
    }
};

pub const unavailable_url_opener: UrlOpener = .{
    .open_fn = unavailableUrlOpen,
};

fn unavailableUrlOpen(
    _: ?*anyopaque,
    _: std.mem.Allocator,
    _: []const u8,
) UrlOpenError!bool {
    return false;
}

pub const TerminalTitle = struct {
    context: ?*anyopaque = null,
    set_fn: *const fn (?*anyopaque, []const u8) void,
    clear_fn: *const fn (?*anyopaque) void,

    pub fn set(self: TerminalTitle, label: []const u8) void {
        self.set_fn(self.context, label);
    }

    pub fn clear(self: TerminalTitle) void {
        self.clear_fn(self.context);
    }
};

pub const unavailable_terminal_title: TerminalTitle = .{
    .set_fn = ignoreTerminalTitleSet,
    .clear_fn = ignoreTerminalTitleClear,
};

fn ignoreTerminalTitleSet(_: ?*anyopaque, _: []const u8) void {}

fn ignoreTerminalTitleClear(_: ?*anyopaque) void {}

pub const SecretStoreLoadError = std.mem.Allocator.Error || error{
    StoredKeyInsecure,
    StoredKeyUnreadable,
};

pub const SecretStoreWriteError = std.mem.Allocator.Error || error{
    StoredKeyWriteFailed,
};

pub const SecretStorePresence = enum {
    present,
    missing,
    unavailable,
};

pub const SecretStore = struct {
    context: ?*anyopaque = null,
    backend_label: []const u8,
    is_disabled_fn: *const fn (?*anyopaque) bool,
    presence_fn: *const fn (?*anyopaque) SecretStorePresence = unavailableSecretStorePresence,
    load_fn: *const fn (
        ?*anyopaque,
        std.mem.Allocator,
    ) SecretStoreLoadError!?[]u8,
    store_fn: *const fn (
        ?*anyopaque,
        std.mem.Allocator,
        []const u8,
    ) SecretStoreWriteError!void,
    store_interactive_fn: *const fn (
        ?*anyopaque,
    ) SecretStoreWriteError!bool,

    pub fn isDisabled(self: SecretStore) bool {
        return self.is_disabled_fn(self.context);
    }

    pub fn presence(self: SecretStore) SecretStorePresence {
        return self.presence_fn(self.context);
    }

    pub fn load(
        self: SecretStore,
        alloc: std.mem.Allocator,
    ) SecretStoreLoadError!?[]u8 {
        return self.load_fn(self.context, alloc);
    }

    pub fn store(
        self: SecretStore,
        alloc: std.mem.Allocator,
        value: []const u8,
    ) SecretStoreWriteError!void {
        return self.store_fn(self.context, alloc, value);
    }

    pub fn storeInteractive(
        self: SecretStore,
    ) SecretStoreWriteError!bool {
        return self.store_interactive_fn(self.context);
    }
};

pub const unavailable_secret_store: SecretStore = .{
    .backend_label = "configured credential store",
    .is_disabled_fn = unavailableSecretStoreIsDisabled,
    .presence_fn = missingSecretStorePresence,
    .load_fn = unavailableSecretStoreLoad,
    .store_fn = unavailableSecretStoreWrite,
    .store_interactive_fn = unavailableSecretStoreInteractiveWrite,
};

fn unavailableSecretStoreIsDisabled(_: ?*anyopaque) bool {
    return false;
}

fn unavailableSecretStorePresence(_: ?*anyopaque) SecretStorePresence {
    return .unavailable;
}

fn missingSecretStorePresence(_: ?*anyopaque) SecretStorePresence {
    return .missing;
}

fn unavailableSecretStoreLoad(
    _: ?*anyopaque,
    _: std.mem.Allocator,
) SecretStoreLoadError!?[]u8 {
    return null;
}

fn unavailableSecretStoreWrite(
    _: ?*anyopaque,
    _: std.mem.Allocator,
    _: []const u8,
) SecretStoreWriteError!void {
    return error.StoredKeyWriteFailed;
}

fn unavailableSecretStoreInteractiveWrite(
    _: ?*anyopaque,
) SecretStoreWriteError!bool {
    return false;
}

pub const ClipboardError = error{
    CopyFailed,
    ReadFailed,
    ReadTimedOut,
    ReadTooLarge,
    OutOfMemory,
};

pub const unavailable_clipboard = Clipboard{
    .copy_fn = copyUnavailable,
};

fn copyUnavailable(_: ?*anyopaque, _: []const u8) ClipboardError!bool {
    return false;
}

fn copy_file_unavailable(_: ?*anyopaque, _: std.mem.Allocator, _: []const u8) ClipboardError!bool {
    return false;
}

fn read_text_unavailable(_: ?*anyopaque, _: std.mem.Allocator) ClipboardError!?[]u8 {
    return null;
}

pub const Clipboard = struct {
    context: ?*anyopaque = null,
    copy_fn: *const fn (
        ?*anyopaque,
        []const u8,
    ) ClipboardError!bool,
    copy_file_fn: *const fn (
        ?*anyopaque,
        std.mem.Allocator,
        []const u8,
    ) ClipboardError!bool = copy_file_unavailable,
    read_text_fn: *const fn (
        ?*anyopaque,
        std.mem.Allocator,
    ) ClipboardError!?[]u8 = read_text_unavailable,

    pub fn copy(
        self: Clipboard,
        text: []const u8,
    ) ClipboardError!bool {
        return self.copy_fn(self.context, text);
    }

    pub fn copy_file(
        self: Clipboard,
        alloc: std.mem.Allocator,
        path: []const u8,
    ) ClipboardError!bool {
        return self.copy_file_fn(self.context, alloc, path);
    }

    pub fn readText(
        self: Clipboard,
        alloc: std.mem.Allocator,
    ) ClipboardError!?[]u8 {
        return self.read_text_fn(self.context, alloc);
    }
};

pub fn current() Capabilities {
    return capabilitiesForTarget(builtin.target.cpu.arch, builtin.target.os.tag);
}

fn capabilitiesForTarget(
    arch: std.Target.Cpu.Arch,
    os_tag: std.Target.Os.Tag,
) Capabilities {
    if (wasm.isTarget(arch)) {
        return .{
            .process_control = wasm.process_control,
            .url_open = false,
            .native_url_open = false,
            .terminal = terminalSupportForOs(os_tag),
        };
    }
    return nativeForOs(os_tag);
}

pub fn terminalSupportForOs(os_tag: std.Target.Os.Tag) TerminalSupport {
    return if (os_tag == .macos or os_tag == .linux)
        .supported
    else
        .unsupported;
}

pub fn nativeForOs(os_tag: std.Target.Os.Tag) Capabilities {
    return .{
        .process_control = os_tag != .windows and os_tag != .wasi,
        .url_open = os_tag == .macos or os_tag == .linux,
        .native_url_open = os_tag == .macos,
        .terminal = terminalSupportForOs(os_tag),
    };
}

pub fn operatingSystemText(alloc: std.mem.Allocator) std.mem.Allocator.Error![]u8 {
    if (comptime wasm.isTarget(builtin.target.cpu.arch)) {
        return wasm.operatingSystemText(alloc, builtin.target.os.tag);
    }
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) {
        return alloc.dupe(u8, @tagName(builtin.target.os.tag));
    }

    const uts = std.posix.uname();
    const sysname = std.mem.sliceTo(&uts.sysname, 0);
    const release = std.mem.sliceTo(&uts.release, 0);
    if (release.len == 0) return alloc.dupe(u8, sysname);
    return fmt_rt.allocPrint(alloc, "{s} {s}", .{ sysname, release });
}
