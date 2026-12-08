const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const fuzzy_match = @import("../shared/fuzzy_match.zig");
const runtime = @import("runtime.zig");
const login_words = @import("login_words.zig");

pub const Screen = enum { list, server, confirm };

pub const Choice = enum {
    login,
    logout,
    approve,
    reject,
    remove,

    pub fn label(c: Choice) []const u8 {
        return switch (c) {
            .login => "Log in",
            .logout => "Log out",
            .approve => "Approve",
            .reject => "Reject",
            .remove => "Remove",
        };
    }

    pub fn verb(c: Choice) []const u8 {
        return @tagName(c);
    }

    pub fn asks(c: Choice) bool {
        return switch (c) {
            .remove, .approve, .reject => true,
            .login, .logout => false,
        };
    }

    pub fn asksOnRow(c: Choice) bool {
        return c == .remove or c == .reject;
    }
};

pub const Row = struct {
    status: runtime.Status,
    target: ?[]const u8 = null,
};

pub const max_choices = 4;

pub fn choices(row: Row, out: *[max_choices]Choice) []const Choice {
    const s = row.status;
    const project = s.source == .workspace;
    var n: usize = 0;
    if (s.state == .waiting_for_approval or s.state == .rejected) {
        out[n] = .approve;
        n += 1;
    } else if (s.needs_login) {
        out[n] = .login;
        n += 1;
    }
    if (s.signed_in and s.state != .waiting_for_approval and s.state != .rejected) {
        out[n] = .logout;
        n += 1;
    }
    if (project and s.state != .rejected) {
        out[n] = .reject;
        n += 1;
    }
    if (s.source != .mod) {
        out[n] = .remove;
        n += 1;
    }
    return out[0..n];
}

const ServerMatches = struct {
    rows: []const Row,
    filter: []const u8,

    pub fn matchAt(self: ServerMatches, position: usize) ?fuzzy_match.Match {
        return fuzzy_match.match(self.filter, &.{.{ .text = self.rows[position].status.name }});
    }
};

pub const Tools = union(enum) {
    loading,
    needs_login,
    needs_approval,
    failed: []const u8,
    ready: []const Tool,
};

pub const Tool = struct { name: []const u8, description: []const u8 };

const ToolMatches = struct {
    tools: []const Tool,
    filter: []const u8,

    pub fn matchAt(self: ToolMatches, position: usize) ?fuzzy_match.Match {
        const t = self.tools[position];
        return fuzzy_match.match(self.filter, &.{ .{ .text = t.name }, .{ .text = t.description, .kind = .text } });
    }
};

fn toolFilter(tools: []const Tool, filter: []const u8) fuzzy_match.Filter(ToolMatches) {
    return .init(.{ .tools = tools, .filter = filter }, tools.len);
}

pub fn toolCount(tools: Tools, filter: []const u8) usize {
    const all = switch (tools) {
        .ready => |t| t,
        else => return 0,
    };
    return toolFilter(all, filter).count();
}

pub fn nthTool(tools: []const Tool, filter: []const u8, n: usize) ?Tool {
    return tools[toolFilter(tools, filter).at(n) orelse return null];
}

pub const Layout = struct {
    lead: usize,
    choices: usize,
    gap: usize,
    tools: usize,
    window: usize,
    waiting: usize = 0,

    pub fn lines(l: Layout) usize {
        return l.lead + l.choices + l.gap + l.waiting + l.tools;
    }

    pub fn selectable(l: Layout) usize {
        return l.choices + l.tools;
    }

    pub fn line(l: Layout, cursor: usize) usize {
        return if (cursor < l.choices) l.lead + cursor else l.lead + l.choices + l.gap + l.waiting + (cursor - l.choices);
    }

    pub fn shown(l: Layout) usize {
        return if (l.lines() <= l.window) l.lines() else @max(l.window -| 1, 1);
    }
};

pub fn showsError(row: Row) bool {
    return row.status.last_error != null and !row.status.needs_login;
}

pub fn toolsFor(row: Row, tools: Tools) Tools {
    if (tools == .ready) return tools;
    if (row.status.state == .waiting_for_approval) return .needs_approval;
    return if (row.status.needs_login) .needs_login else tools;
}

pub fn serverLayout(row: Row, tools: Tools, filter: []const u8, window: usize) Layout {
    var buf: [max_choices]Choice = undefined;
    return .{
        .lead = 3 + @as(usize, @intFromBool(row.status.version != null)) + @intFromBool(row.status.dropped.total() > 0) + @intFromBool(showsError(row)) + 1,
        .choices = choices(row, &buf).len,
        .gap = 2,
        .tools = toolCount(tools, filter),
        .window = window,
    };
}

pub const name_capacity = 256;

pub const State = struct {
    active: bool = false,
    screen: Screen = .list,
    selected_len: usize = 0,
    selected_buf: [name_capacity]u8 = undefined,
    cursor: usize = 0,
    top: usize = 0,
    window: usize = server_window,
    confirm: ?Choice = null,
    answer_no: bool = false,
    list_filter_len: usize = 0,
    list_filter_buf: [name_capacity]u8 = undefined,

    pub fn selectedName(s: *const State) []const u8 {
        return s.selected_buf[0..s.selected_len];
    }

    pub fn listFilter(s: *const State) []const u8 {
        return s.list_filter_buf[0..s.list_filter_len];
    }

    pub fn keepListFilter(s: *State, filter: []const u8) void {
        var n = @min(filter.len, name_capacity);
        while (n > 0 and n < filter.len and filter[n] & 0xC0 == 0x80) n -= 1;
        s.list_filter_len = n;
        @memcpy(s.list_filter_buf[0..n], filter[0..n]);
    }

    fn select(s: *State, name: []const u8) void {
        s.selected_len = @min(name.len, name_capacity);
        @memcpy(s.selected_buf[0..s.selected_len], name[0..s.selected_len]);
    }

    pub fn selectedIndex(s: *const State, rows: []const Row) ?usize {
        if (rows.len == 0) return null;
        for (rows, 0..) |r, i| if (std.mem.eql(u8, r.status.name, s.selectedName())) return i;
        return 0;
    }
};

pub const Key = enum { up, down, left, right, enter, escape };

pub const Effect = union(enum) {
    none,
    close,
    open: []const u8,
    back,
    run: struct { choice: Choice, server: []const u8 },
};

pub const View = struct {
    rows: []const Row,
    attention_start: ?usize = null,
    open: ?Row = null,
    layout: Layout = .{ .lead = 0, .choices = 0, .gap = 0, .tools = 0, .window = 1 },
};

pub const server_window: usize = 12;

pub fn viewOf(s: *const State, rows: []const Row, filter: []const u8, tools: Tools, buf: []Row) View {
    var n: usize = 0;
    var open_row: ?Row = null;
    var attention_start: usize = 0;
    const servers: fuzzy_match.Filter(ServerMatches) = .init(.{ .rows = rows, .filter = filter }, rows.len);
    for ([_]bool{ false, true }) |attention_pass| {
        if (attention_pass) attention_start = n;
        const group_start = n;
        for (rows, 0..) |r, position| {
            if (needsAttention(r.status) != attention_pass) continue;
            if (s.screen != .list and std.mem.eql(u8, r.status.name, s.selectedName())) open_row = r;
            if (n == buf.len or !servers.keeps(position)) continue;
            buf[n] = r;
            n += 1;
        }
        std.sort.insertion(Row, buf[group_start..n], {}, byName);
    }
    var v: View = .{ .rows = buf[0..n], .attention_start = if (attention_start < n) attention_start else null, .open = open_row };
    if (open_row) |r| v.layout = serverLayout(r, tools, filter, s.window);
    return v;
}

fn byName(_: void, a: Row, b: Row) bool {
    return std.ascii.lessThanIgnoreCase(a.status.name, b.status.name);
}

pub fn filterChanged(s: *State, view: View, filtering: bool) void {
    if (s.screen != .server) return;
    const l = view.layout;
    s.cursor = if (filtering and l.tools > 0) l.choices else 0;
    s.top = 0;
    keepVisible(s, l);
}

pub fn open(s: *State) void {
    s.* = .{ .active = true };
}

pub fn settle(s: *State, view: View) Effect {
    if (s.screen == .list) return .none;
    if (view.open == null) {
        s.screen = .list;
        s.confirm = null;
        s.cursor = 0;
        s.top = 0;
        return .back;
    }
    const l = view.layout;
    if (l.selectable() > 0) s.cursor = @min(s.cursor, l.selectable() - 1) else s.cursor = 0;
    keepVisible(s, l);
    return .none;
}

pub fn press(s: *State, view: View, key: Key) Effect {
    switch (s.screen) {
        .list => {
            const i = s.selectedIndex(view.rows) orelse return if (key == .escape) .close else .none;
            switch (key) {
                .up => s.select(view.rows[i -| 1].status.name),
                .down => s.select(view.rows[@min(i + 1, view.rows.len - 1)].status.name),
                .left, .right => {},
                .enter => {
                    const name = view.rows[i].status.name;
                    s.select(name);
                    s.screen = .server;
                    s.cursor = 0;
                    s.top = 0;
                    return .{ .open = name };
                },
                .escape => return .close,
            }
            return .none;
        },
        .server => {
            const r = view.open orelse return settle(s, view);
            const l = view.layout;
            if (key == .up or key == .down) keepVisible(s, l);
            switch (key) {
                .up => s.cursor -|= 1,
                .down => if (s.cursor + 1 < l.selectable()) {
                    s.cursor += 1;
                },
                .left, .right => {},
                .enter => {
                    var buf: [max_choices]Choice = undefined;
                    const cs = choices(r, &buf);
                    if (s.cursor >= cs.len) return .none;
                    const c = cs[s.cursor];
                    if (!c.asks()) return .{ .run = .{ .choice = c, .server = r.status.name } };
                    s.screen = .confirm;
                    s.confirm = c;
                    s.answer_no = false;
                    return .none;
                },
                .escape => {
                    s.screen = .list;
                    s.cursor = 0;
                    s.top = 0;
                    return .back;
                },
            }
            keepVisible(s, l);
            return .none;
        },
        .confirm => {
            const r = view.open orelse return settle(s, view);
            const c = s.confirm.?;
            switch (key) {
                .left => if (c.asksOnRow()) {
                    s.answer_no = false;
                },
                .right => if (c.asksOnRow()) {
                    s.answer_no = true;
                },
                .enter => if (c.asksOnRow() and s.answer_no) {
                    s.screen = .server;
                    s.confirm = null;
                    s.answer_no = false;
                } else {
                    s.screen = if (c == .remove) .list else .server;
                    s.confirm = null;
                    if (c == .remove) {
                        s.cursor = 0;
                        s.top = 0;
                    }
                    return .{ .run = .{ .choice = c, .server = r.status.name } };
                },
                .escape => {
                    s.screen = .server;
                    s.confirm = null;
                    s.answer_no = false;
                },
                .up, .down => {},
            }
            return .none;
        },
    }
}

fn keepVisible(s: *State, l: Layout) void {
    if (l.lines() <= l.window or s.cursor == 0) {
        s.top = 0;
        return;
    }
    const at = l.line(s.cursor);
    const shown = l.shown();
    if (at < s.top) s.top = at;
    if (at >= s.top + shown) s.top = at + 1 - shown;
    s.top = @min(s.top, l.lines() - shown);
}

pub const news_ms: i64 = 5000;

pub const sign_in_link_label = "Open the sign-in page";

pub const startup_quiet_ms: i64 = 10_000;

pub fn startupSettled(statuses: []const runtime.Status, since_start_ms: i64) bool {
    if (since_start_ms >= startup_quiet_ms) return true;
    for (statuses) |s| switch (s.state) {
        .idle, .connecting, .retrying => if (!needsAttention(s)) return false,
        else => {},
    };
    return true;
}

pub const Seen = struct {
    pub const capacity = 128;
    hashes: [capacity]u64 = undefined,
    len: usize = 0,
    overflowed: bool = false,

    pub fn record(seen: *Seen, statuses: []const runtime.Status) void {
        seen.* = .{};
        for (statuses) |s| {
            if (!needsAttention(s)) continue;
            if (seen.len == capacity) {
                seen.overflowed = true;
                return;
            }
            seen.hashes[seen.len] = nameHash(s.name);
            seen.len += 1;
        }
    }

    pub fn contains(seen: *const Seen, name: []const u8) bool {
        if (seen.overflowed) return true;
        const h = nameHash(name);
        for (seen.hashes[0..seen.len]) |x| if (x == h) return true;
        return false;
    }

    fn nameHash(name: []const u8) u64 {
        return std.hash.Wyhash.hash(0, name);
    }
};

pub fn unseen(statuses: []const runtime.Status, seen: *const Seen, out: []runtime.Status) []runtime.Status {
    var n: usize = 0;
    for (statuses) |s| {
        if (n == out.len) break;
        if (!needsAttention(s) or seen.contains(s.name)) continue;
        out[n] = s;
        n += 1;
    }
    return out[0..n];
}

pub fn statusLine(buf: []u8, statuses: []const runtime.Status, signing_in: ?[]const u8, news: ?[]const u8, notes: usize) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    if (news) |text| {
        writeSafe(&w, text);
        return whole(w.buffered());
    }
    if (signing_in) |name| {
        w.writeAll("Signing in to ") catch {};
        writeSafe(&w, name);
        w.writeAll(" · /mcp") catch {};
        return whole(w.buffered());
    }
    var needs: usize = 0;
    var first: ?runtime.Status = null;
    for (statuses) |s| {
        if (!needsAttention(s)) continue;
        if (needs == 0) first = s;
        needs += 1;
    }
    if (needs == 1) {
        writeSafe(&w, first.?.name);
        fmt_rt.print(&w, " {s} · /mcp", .{attention(first.?).?}) catch {};
    } else if (needs > 1) {
        fmt_rt.print(&w, "{d} MCP need attention · /mcp", .{needs}) catch {};
    } else if (notes > 0) {
        fmt_rt.print(&w, "MCP config has {d} problem{s} · /mcp list", .{ notes, if (notes == 1) "" else "s" }) catch {};
    }
    return whole(w.buffered());
}

pub fn needsAttention(s: runtime.Status) bool {
    return s.state != .disabled and s.state != .rejected and attention(s) != null;
}

fn attention(s: runtime.Status) ?[]const u8 {
    if (s.needs_login) return login_words.attention(s.reason);
    return switch (s.state) {
        .waiting_for_approval => "is waiting for approval",
        .failed => "failed",
        .missing_env => "needs a variable",
        .invalid_env => "can't use a variable",
        else => null,
    };
}

fn writeSafe(w: *std.Io.Writer, text: []const u8) void {
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        const c1 = c == 0xc2 and i + 1 < text.len and text[i + 1] >= 0x80 and text[i + 1] <= 0x9f;
        if (c < 0x20 or c == 0x7f or c1) {
            w.writeByte('?') catch return;
            if (c1) i += 1;
        } else w.writeByte(c) catch return;
    }
}

fn whole(bytes: []const u8) []const u8 {
    var end = bytes.len;
    while (end > 0 and !std.unicode.utf8ValidateSlice(bytes[0..end])) end -= 1;
    return bytes[0..end];
}

const testing = std.testing;
