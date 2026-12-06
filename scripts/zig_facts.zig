//!      "imports": [[LINE, HEX], ...],      each @import and its decoded path
//! A file that Zig cannot parse, or whose @import path Zig rejects, has an

const std = @import("std");
const Ast = std.zig.Ast;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

const usage = "usage: zig run scripts/zig_facts.zig -- ROOT LIST OUTPUT [--code] [--calls]\n";

const Wanted = struct {
    code: bool = false,
    calls: bool = false,
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var wanted: Wanted = .{};
    var flags_known = args.len >= 4;
    if (flags_known) for (args[4..]) |flag| {
        if (std.mem.eql(u8, flag, "--code")) wanted.code = true else if (std.mem.eql(u8, flag, "--calls")) wanted.calls = true else flags_known = false;
    };
    if (!flags_known) {
        var stderr_buffer: [256]u8 = undefined;
        var stderr = std.Io.File.stderr().writer(io, &stderr_buffer);
        try stderr.interface.writeAll(usage);
        try stderr.interface.flush();
        std.process.exit(2);
    }
    const cwd = std.Io.Dir.cwd();
    var root = try cwd.openDir(io, args[1], .{});
    defer root.close(io);
    const list = try cwd.readFileAlloc(io, args[2], arena, .limited(max_file_bytes));
    var file = try cwd.createFile(io, args[3], .{});
    defer file.close(io);
    var buffer: [1 << 16]u8 = undefined;
    var file_writer = file.writer(io, &buffer);
    const out = &file_writer.interface;

    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    var paths = std.mem.splitScalar(u8, list, 0);
    while (paths.next()) |path| {
        if (path.len == 0) continue;
        _ = scratch.reset(.retain_capacity);
        const gpa = scratch.allocator();
        const source = readRegular(io, root, path, gpa) catch |err| {
            const message = switch (err) {
                error.NotRegularFile => "is not a regular file",
                else => try gpa.print("cannot be read: {s}", .{@errorName(err)}),
            };
            try writeError(out, path, message);
            continue;
        };
        try writeFacts(gpa, out, path, source, wanted);
    }
    try out.flush();
}

const max_file_bytes = 1 << 30;

fn readRegular(io: std.Io, root: std.Io.Dir, path: []const u8, gpa: Allocator) ![:0]u8 {
    if ((try root.statFile(io, path, .{})).kind != .file) return error.NotRegularFile;
    return root.readFileAllocOptions(io, path, gpa, .limited(max_file_bytes), .of(u8), 0);
}

const Decl = struct {
    first: Ast.TokenIndex,
    last: Ast.TokenIndex,
    value: Ast.Node.OptionalIndex,
};

const Value = union(enum) {
    import: []const []const u8,
    str: []const u8,
    other,
};

const Test = struct { first: Ast.TokenIndex, last: Ast.TokenIndex, name: ?Ast.TokenIndex };

const Source = struct {
    gpa: Allocator,
    tree: Ast,
    line_starts: []const u32,
    decls: std.StringHashMapUnmanaged(std.ArrayList(Decl)) = .empty,
    tests: std.ArrayList(Test) = .empty,

    fn line(source: *const Source, token: Ast.TokenIndex) u32 {
        const offset = source.tree.tokenStart(token);
        var low: usize = 0;
        var high: usize = source.line_starts.len;
        while (high - low > 1) {
            const middle = low + (high - low) / 2;
            if (source.line_starts[middle] <= offset) low = middle else high = middle;
        }
        return @intCast(low + 1);
    }

    fn name(source: *const Source, token: Ast.TokenIndex) Allocator.Error![]const u8 {
        const slice = source.tree.tokenSlice(token);
        if (slice.len < 2 or slice[0] != '@') return slice;
        return std.zig.string_literal.parseAlloc(source.gpa, slice[1..]) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidLiteral => slice,
        };
    }

    fn testName(source: *const Source, token: Ast.TokenIndex) Allocator.Error![]const u8 {
        if (source.tree.tokenTag(token) != .string_literal) return source.name(token);
        const slice = source.tree.tokenSlice(token);
        return std.zig.string_literal.parseAlloc(source.gpa, slice) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidLiteral => slice[1 .. slice.len - 1],
        };
    }

    fn declare(source: *Source, name_token: Ast.TokenIndex, first: Ast.TokenIndex, last: Ast.TokenIndex, value: Ast.Node.OptionalIndex) Allocator.Error!void {
        const entry = try source.decls.getOrPut(source.gpa, try source.name(name_token));
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        try entry.value_ptr.append(source.gpa, .{ .first = first, .last = last, .value = value });
    }

    fn lookup(source: *const Source, name_text: []const u8, token: Ast.TokenIndex) ?Decl {
        const decls = source.decls.get(name_text) orelse return null;
        var found: ?Decl = null;
        for (decls.items) |decl| {
            if (decl.first <= token and token <= decl.last and (found == null or decl.first > found.?.first)) found = decl;
        }
        return found;
    }

    fn inTest(source: *const Source, token: Ast.TokenIndex) bool {
        for (source.tests.items) |found| {
            if (found.first <= token and token <= found.last) return true;
        }
        return false;
    }

    fn resolve(source: *const Source, written: Ast.Node.Index, depth: u8) Allocator.Error!Value {
        if (depth > 64) return .other;
        const tree = &source.tree;
        const node = ungrouped(tree, written);
        switch (tree.nodeTag(node)) {
            .identifier => {
                const token = tree.nodeMainToken(node);
                const decl = source.lookup(try source.name(token), token) orelse return .other;
                const value = decl.value.unwrap() orelse return .other;
                return source.resolve(value, depth + 1);
            },
            .field_access => {
                const object, const field = tree.nodeData(node).node_and_token;
                switch (try source.resolve(object, depth + 1)) {
                    .import => |parts| {
                        const longer = try source.gpa.alloc([]const u8, parts.len + 1);
                        @memcpy(longer[0..parts.len], parts);
                        longer[parts.len] = try source.name(field);
                        return .{ .import = longer };
                    },
                    else => return .other,
                }
            },
            .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => {
                if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), "@import")) return .other;
                const path = (importPath(source, node) catch return .other) orelse return .other;
                const parts = try source.gpa.alloc([]const u8, 1);
                parts[0] = path;
                return .{ .import = parts };
            },
            .string_literal => {
                const text = std.zig.string_literal.parseAlloc(source.gpa, tree.tokenSlice(tree.nodeMainToken(node))) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.InvalidLiteral => return .other,
                };
                return .{ .str = text };
            },
            .multiline_string_literal => return .{ .str = try multilineText(source, node) },
            else => return .other,
        }
    }
};

fn ungrouped(tree: *const Ast, node: Ast.Node.Index) Ast.Node.Index {
    var inner = node;
    while (tree.nodeTag(inner) == .grouped_expression) inner = tree.nodeData(inner).node_and_token[0];
    return inner;
}

const ImportError = error{ OutOfMemory, NotOneString, BadEscape };

/// The decoded path of the @import call `node`, or null when the call is
fn importPath(source: *const Source, node: Ast.Node.Index) ImportError!?[]const u8 {
    const tree = &source.tree;
    if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), "@import")) return null;
    var buffer: [2]Ast.Node.Index = undefined;
    const params = tree.builtinCallParams(&buffer, node) orelse return null;
    if (params.len != 1 or tree.nodeTag(params[0]) != .string_literal) return error.NotOneString;
    return std.zig.string_literal.parseAlloc(source.gpa, tree.tokenSlice(tree.nodeMainToken(params[0]))) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidLiteral => error.BadEscape,
    };
}

fn multilineText(source: *const Source, node: Ast.Node.Index) Allocator.Error![]const u8 {
    const tree = &source.tree;
    const first, const last = tree.nodeData(node).token_and_token;
    var text: std.ArrayList(u8) = .empty;
    var token = first;
    while (token <= last) : (token += 1) {
        if (token != first) try text.append(source.gpa, '\n');
        try text.appendSlice(source.gpa, tree.tokenSlice(token)[2..]);
    }
    return text.items;
}

fn declareDestructure(source: *Source, node: Ast.Node.Index, last: Ast.TokenIndex) Allocator.Error!void {
    const tree = &source.tree;
    const destructure = tree.assignDestructure(node);
    const variables = destructure.ast.variables;
    var buffer: [2]Ast.Node.Index = undefined;
    const elements: []const Ast.Node.Index = if (tree.fullArrayInit(&buffer, ungrouped(tree, destructure.ast.value_expr))) |list| list.ast.elements else &.{};
    for (variables, 0..) |variable, index| {
        const decl = tree.fullVarDecl(variable) orelse continue;
        const value: Ast.Node.OptionalIndex = if (elements.len == variables.len) elements[index].toOptional() else .none;
        try source.declare(decl.ast.mut_token + 1, decl.ast.mut_token, last, value);
    }
}

fn isBuiltinCall(tag: Ast.Node.Tag) bool {
    return switch (tag) {
        .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => true,
        else => false,
    };
}

fn isValue(tag: Ast.Node.Tag) bool {
    return switch (tag) {
        .identifier, .field_access, .string_literal, .multiline_string_literal => true,
        else => isBuiltinCall(tag),
    };
}

fn nodeAt(i: usize) Ast.Node.Index {
    return @fromBackingInt(@as(u32, @intCast(i)));
}

fn writeFacts(gpa: Allocator, out: *Writer, path: []const u8, text: [:0]const u8, wanted: Wanted) !void {
    var source: Source = .{
        .gpa = gpa,
        .tree = try Ast.parse(gpa, text, .{ .mode = .zig }),
        .line_starts = try lineStarts(gpa, text),
    };
    const tree = &source.tree;
    if (tree.errors.len > 0) {
        var message: Writer.Allocating = .init(gpa);
        const first = tree.errors[0];
        try message.writer.print("Zig cannot parse it: line {d}: ", .{source.line(first.token)});
        try tree.renderError(first, &message.writer);
        return writeError(out, path, message.written());
    }
    const node_count = tree.nodes.len;
    const last_token: Ast.TokenIndex = @intCast(tree.tokens.len - 1);

    // Each @import, decoded as Zig decodes it.
    var imports: std.ArrayList(struct { u32, []const u8 }) = .empty;
    for (0..node_count) |i| {
        const node = nodeAt(i);
        if (!isBuiltinCall(tree.nodeTag(node))) continue;
        const target = importPath(&source, node) catch |err| {
            const line_number = source.line(tree.nodeMainToken(node));
            const message = switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.NotOneString => try gpa.print("Zig rejects the @import on line {d}: it takes one string literal", .{line_number}),
                error.BadEscape => try gpa.print("Zig rejects the @import on line {d}: its path has an escape that is not valid", .{line_number}),
            };
            return writeError(out, path, message);
        } orelse continue;
        try imports.append(gpa, .{ source.line(tree.nodeMainToken(node)), target });
    }
    std.mem.sort(struct { u32, []const u8 }, imports.items, {}, struct {
        fn lessThan(_: void, a: struct { u32, []const u8 }, b: struct { u32, []const u8 }) bool {
            return a[0] < b[0];
        }
    }.lessThan);

    var globals: std.ArrayList(struct { u32, u32 }) = .empty;
    for (0..node_count) |i| {
        const node = nodeAt(i);
        var buffer: [2]Ast.Node.Index = undefined;
        if (tree.fullContainerDecl(&buffer, node)) |container| {
            const first: Ast.TokenIndex = if (tree.nodeTag(node) == .root) 0 else tree.firstToken(node);
            const last = if (tree.nodeTag(node) == .root) last_token else tree.lastToken(node);
            for (container.ast.members) |member| {
                const decl = tree.fullVarDecl(member) orelse continue;
                try source.declare(decl.ast.mut_token + 1, first, last, decl.ast.init_node);
                if (std.mem.eql(u8, tree.tokenSlice(decl.ast.mut_token), "var")) {
                    try globals.append(gpa, .{ source.line(decl.firstToken()), tree.tokenStart(decl.firstToken()) });
                }
            }
        } else if (tree.blockStatements(&buffer, node)) |statements| {
            const last = tree.lastToken(node);
            for (statements) |statement| {
                if (tree.fullVarDecl(statement)) |decl| {
                    try source.declare(decl.ast.mut_token + 1, decl.ast.mut_token, last, decl.ast.init_node);
                } else if (tree.nodeTag(statement) == .assign_destructure) {
                    try declareDestructure(&source, statement, last);
                }
            }
        }
    }
    std.mem.sort(struct { u32, u32 }, globals.items, {}, struct {
        fn lessThan(_: void, a: struct { u32, u32 }, b: struct { u32, u32 }) bool {
            return a[1] < b[1];
        }
    }.lessThan);

    for (tree.rootDecls()) |decl| {
        if (tree.nodeTag(decl) == .test_decl) try source.tests.append(gpa, .{
            .first = tree.firstToken(decl),
            .last = tree.lastToken(decl),
            .name = tree.nodeData(decl).opt_token_and_node[0].unwrap(),
        });
    }

    var values: std.ArrayList(struct { Ast.TokenIndex, Ast.Node.Index }) = .empty;
    for (0..node_count) |i| {
        const node = nodeAt(i);
        if (isValue(tree.nodeTag(node))) try values.append(gpa, .{ tree.nodeMainToken(node), node });
    }
    std.mem.sort(struct { Ast.TokenIndex, Ast.Node.Index }, values.items, {}, struct {
        fn lessThan(_: void, a: struct { Ast.TokenIndex, Ast.Node.Index }, b: struct { Ast.TokenIndex, Ast.Node.Index }) bool {
            return a[0] < b[0];
        }
    }.lessThan);

    try out.writeAll("{\"path\":");
    try writeHex(out, path);
    try out.writeAll(",\"error\":null,\"imports\":[");
    for (imports.items, 0..) |entry, n| {
        if (n > 0) try out.writeByte(',');
        try out.print("[{d},", .{entry[0]});
        try writeHex(out, entry[1]);
        try out.writeByte(']');
    }
    try out.writeAll("],\"tests\":[");
    for (source.tests.items, 0..) |found, n| {
        if (n > 0) try out.writeByte(',');
        try out.print("[{d},{d},", .{ source.line(found.first), source.line(found.last) });
        if (found.name) |name| try writeHex(out, try source.testName(name)) else try out.writeAll("null");
        try out.writeByte(']');
    }
    try out.writeAll("],\"tests_start\":");
    if (source.tests.items.len > 0) {
        try out.print("{d}", .{tree.tokenStart(source.tests.items[0].first)});
    } else {
        try out.writeAll("null");
    }
    try out.writeAll(",\"globals\":[");
    for (globals.items, 0..) |global, n| {
        if (n > 0) try out.writeByte(',');
        try out.print("[{d},{d}]", .{ global[0], global[1] });
    }
    try out.writeAll("],\"eql\":[");
    var calls: std.ArrayList(struct { u32, Ast.Node.Index }) = .empty;
    for (0..node_count) |i| {
        const node = nodeAt(i);
        var buffer: [1]Ast.Node.Index = undefined;
        const call = tree.fullCall(&buffer, node) orelse continue;
        if (!isMemEql(try source.resolve(call.ast.fn_expr, 0))) continue;
        try calls.append(gpa, .{ source.line(tree.firstToken(node)), node });
    }
    std.mem.sort(struct { u32, Ast.Node.Index }, calls.items, {}, struct {
        fn lessThan(_: void, a: struct { u32, Ast.Node.Index }, b: struct { u32, Ast.Node.Index }) bool {
            return a[0] < b[0];
        }
    }.lessThan);
    for (calls.items, 0..) |entry, n| {
        if (n > 0) try out.writeByte(',');
        const node = entry[1];
        var buffer: [1]Ast.Node.Index = undefined;
        const call = tree.fullCall(&buffer, node).?;
        try out.print("[{d},{d},[", .{ entry[0], @intFromBool(source.inTest(tree.nodeMainToken(node))) });
        var written: usize = 0;
        for (call.ast.params) |param| {
            const low = tree.firstToken(param);
            const high = tree.lastToken(param);
            var at = lowerBound(values.items, low);
            while (at < values.items.len and values.items[at][0] <= high) : (at += 1) {
                if (written > 0) try out.writeByte(',');
                written += 1;
                try writeValue(out, try source.resolve(values.items[at][1], 0));
            }
        }
        try out.writeAll("]]");
    }
    try out.writeAll("],\"decls\":[");
    var top_names: std.StringHashMapUnmanaged(void) = .empty;
    for (tree.rootDecls(), 0..) |decl, n| {
        if (n > 0) try out.writeByte(',');
        const named = declName(tree, decl);
        try out.print("[{d},{d},{d},{d},", .{
            source.line(tree.firstToken(decl)),
            source.line(tree.lastToken(decl)),
            @intFromBool(tree.nodeTag(decl) == .test_decl),
            @intFromBool(named.public),
        });
        if (named.token) |token| {
            try writeHex(out, tree.tokenSlice(token));
            try top_names.put(gpa, tree.tokenSlice(token), {});
        } else {
            try out.writeAll("null");
        }
        try out.writeByte(']');
    }
    var field_names: std.AutoHashMapUnmanaged(Ast.Node.Index, void) = .empty;
    for (0..node_count) |i| {
        const node = nodeAt(i);
        var buffer: [2]Ast.Node.Index = undefined;
        const container = tree.fullContainerDecl(&buffer, node) orelse continue;
        if (tree.nodeTag(node) == .root) continue;
        switch (tree.tokenTag(container.ast.main_token)) {
            .keyword_enum, .keyword_union => {},
            else => continue,
        }
        for (container.ast.members) |member| {
            const field = tree.fullContainerField(member) orelse continue;
            if (!field.ast.tuple_like) continue;
            const type_expr = field.ast.type_expr.unwrap() orelse continue;
            if (tree.nodeTag(type_expr) == .identifier) try field_names.put(gpa, type_expr, {});
        }
    }
    try out.writeAll("],\"uses\":[");
    var uses: usize = 0;
    for (0..node_count) |i| {
        const node = nodeAt(i);
        if (tree.nodeTag(node) != .identifier or field_names.contains(node)) continue;
        const token = tree.nodeMainToken(node);
        if (!top_names.contains(tree.tokenSlice(token))) continue;
        if (uses > 0) try out.writeByte(',');
        uses += 1;
        try out.print("[{d},", .{source.line(token)});
        try writeHex(out, tree.tokenSlice(token));
        try out.writeByte(']');
    }
    try out.writeByte(']');
    try writeStarts(gpa, out, &source);
    if (wanted.calls) try writeCalls(gpa, out, &source);
    if (wanted.code) {
        try out.writeAll(",\"code\":");
        try writeHex(out, try codeView(gpa, text));
    }
    try out.writeAll("}\n");
}

fn declName(tree: *const Ast, decl: Ast.Node.Index) struct { token: ?Ast.TokenIndex, public: bool } {
    if (tree.fullVarDecl(decl)) |var_decl| return .{ .token = var_decl.ast.mut_token + 1, .public = var_decl.visib_token != null };
    var buffer: [1]Ast.Node.Index = undefined;
    if (tree.fullFnProto(&buffer, decl)) |proto| return .{ .token = proto.name_token, .public = proto.visib_token != null };
    return .{ .token = null, .public = false };
}

const max_call_text_bytes = 256;

fn writeCalls(gpa: Allocator, out: *Writer, source: *const Source) !void {
    const tree = &source.tree;
    const Function = struct { first: Ast.TokenIndex, last: Ast.TokenIndex, name: []const u8 };
    var functions: std.ArrayList(Function) = .empty;
    var calls: std.ArrayList(struct { u32, Ast.Node.Index }) = .empty;
    for (0..tree.nodes.len) |i| {
        const node = nodeAt(i);
        if (tree.nodeTag(node) == .fn_decl) {
            var buffer: [1]Ast.Node.Index = undefined;
            const proto = tree.fullFnProto(&buffer, node) orelse continue;
            const name_token = proto.name_token orelse continue;
            try functions.append(gpa, .{ .first = tree.firstToken(node), .last = tree.lastToken(node), .name = try source.name(name_token) });
            continue;
        }
        var buffer: [1]Ast.Node.Index = undefined;
        if (tree.fullCall(&buffer, node) == null) continue;
        try calls.append(gpa, .{ source.line(tree.firstToken(node)), node });
    }
    std.mem.sort(struct { u32, Ast.Node.Index }, calls.items, {}, struct {
        fn lessThan(_: void, a: struct { u32, Ast.Node.Index }, b: struct { u32, Ast.Node.Index }) bool {
            return a[0] < b[0] or (a[0] == b[0] and @backingInt(a[1]) < @backingInt(b[1]));
        }
    }.lessThan);
    try out.writeAll(",\"calls\":[");
    for (calls.items, 0..) |entry, n| {
        if (n > 0) try out.writeByte(',');
        const node = entry[1];
        var buffer: [1]Ast.Node.Index = undefined;
        const call = tree.fullCall(&buffer, node).?;
        const at = tree.firstToken(node);
        var inside: ?Function = null;
        for (functions.items) |function| {
            if (function.first > at or function.last < at) continue;
            if (inside == null or function.first > inside.?.first) inside = function;
        }
        try out.print("[{d},", .{entry[0]});
        try writeHex(out, if (inside) |function| function.name else "");
        try out.writeByte(',');
        try writeHex(out, try tokenText(gpa, tree, call.ast.fn_expr));
        try out.writeAll(",[");
        for (call.ast.params, 0..) |param, k| {
            if (k > 0) try out.writeByte(',');
            try writeHex(out, try tokenText(gpa, tree, param));
        }
        try out.writeAll("]]");
    }
    try out.writeByte(']');
}

fn writeStarts(gpa: Allocator, out: *Writer, source: *const Source) !void {
    const tree = &source.tree;
    const node_count = tree.nodes.len;
    var functions: std.ArrayList(struct { Ast.TokenIndex, Ast.TokenIndex, Ast.TokenIndex }) = .empty;
    for (0..node_count) |i| {
        const node = nodeAt(i);
        if (tree.nodeTag(node) != .fn_decl) continue;
        var buffer: [1]Ast.Node.Index = undefined;
        const proto = tree.fullFnProto(&buffer, node) orelse continue;
        const name_token = proto.name_token orelse continue;
        _, const body = tree.nodeData(node).node_and_node;
        try functions.append(gpa, .{ tree.firstToken(body), tree.lastToken(body), name_token });
    }
    var starts: std.ArrayList(struct { u32, Ast.Node.Index, []const []const u8 }) = .empty;
    for (0..node_count) |i| {
        const node = nodeAt(i);
        var buffer: [1]Ast.Node.Index = undefined;
        const call = tree.fullCall(&buffer, node) orelse continue;
        const parts = switch (try source.resolve(call.ast.fn_expr, 0)) {
            .import => |parts| parts,
            else => continue,
        };
        if (!startsProcess(parts)) continue;
        try starts.append(gpa, .{ source.line(tree.firstToken(node)), node, parts });
    }
    std.mem.sort(struct { u32, Ast.Node.Index, []const []const u8 }, starts.items, {}, struct {
        fn lessThan(_: void, a: struct { u32, Ast.Node.Index, []const []const u8 }, b: struct { u32, Ast.Node.Index, []const []const u8 }) bool {
            return a[0] < b[0];
        }
    }.lessThan);
    try out.writeAll(",\"starts\":[");
    for (starts.items, 0..) |entry, n| {
        if (n > 0) try out.writeByte(',');
        const node = entry[1];
        const token = tree.nodeMainToken(node);
        try out.print("[{d},{d},", .{ entry[0], @intFromBool(source.inTest(token)) });
        var inner: ?struct { Ast.TokenIndex, Ast.TokenIndex } = null;
        for (functions.items) |function| {
            if (function[0] <= token and token <= function[1] and (inner == null or function[0] > inner.?[0])) inner = .{ function[0], function[2] };
        }
        if (inner) |function| try writeHex(out, try source.name(function[1])) else try out.writeAll("null");
        var buffer: [1]Ast.Node.Index = undefined;
        const call = tree.fullCall(&buffer, node).?;
        var testing = false;
        for (call.ast.params) |param| {
            switch (try source.resolve(param, 0)) {
                .import => |parts| if (parts.len >= 2 and std.mem.eql(u8, parts[0], "std") and std.mem.eql(u8, parts[1], "testing")) {
                    testing = true;
                },
                else => {},
            }
        }
        try out.print(",{d},[", .{@intFromBool(testing)});
        for (entry[2], 0..) |part, k| {
            if (k > 0) try out.writeByte(',');
            try writeHex(out, part);
        }
        try out.writeAll("]]");
    }
    try out.writeByte(']');
}

fn tokenText(gpa: Allocator, tree: *const Ast, node: Ast.Node.Index) Allocator.Error![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    var token = tree.firstToken(node);
    const last = tree.lastToken(node);
    while (token <= last and text.items.len < max_call_text_bytes) : (token += 1) {
        try text.appendSlice(gpa, tree.tokenSlice(token));
    }
    return text.items[0..@min(text.items.len, max_call_text_bytes)];
}

fn startsProcess(parts: []const []const u8) bool {
    if (parts.len < 3 or !std.mem.eql(u8, parts[0], "std")) return false;
    const last = parts[parts.len - 1];
    if (std.mem.eql(u8, parts[1], "process")) {
        for ([_][]const u8{ "spawn", "spawnPath", "run", "replace", "replacePath" }) |name| {
            if (parts.len == 3 and std.mem.eql(u8, last, name)) return true;
        }
        return false;
    }
    for ([_][]const u8{ "posix", "c", "os" }) |place| {
        if (!std.mem.eql(u8, parts[1], place)) continue;
        if (std.mem.startsWith(u8, last, "exec")) return true;
        for ([_][]const u8{ "fork", "vfork", "clone", "clone3", "posix_spawn", "posix_spawnp", "system", "popen" }) |name| {
            if (std.mem.eql(u8, last, name)) return true;
        }
    }
    return false;
}

fn isMemEql(value: Value) bool {
    const parts = switch (value) {
        .import => |parts| parts,
        else => return false,
    };
    return parts.len == 3 and std.mem.eql(u8, parts[0], "std") and std.mem.eql(u8, parts[1], "mem") and std.mem.eql(u8, parts[2], "eql");
}

fn lowerBound(items: []const struct { Ast.TokenIndex, Ast.Node.Index }, token: Ast.TokenIndex) usize {
    var low: usize = 0;
    var high: usize = items.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        if (items[middle][0] < token) low = middle + 1 else high = middle;
    }
    return low;
}

fn lineStarts(gpa: Allocator, text: []const u8) Allocator.Error![]const u32 {
    var starts: std.ArrayList(u32) = .empty;
    try starts.append(gpa, 0);
    for (text, 0..) |byte, i| {
        if (byte == '\n') try starts.append(gpa, @intCast(i + 1));
    }
    return starts.items;
}

fn codeView(gpa: Allocator, text: [:0]const u8) Allocator.Error![]const u8 {
    const view = try gpa.alloc(u8, text.len);
    for (text, view) |byte, *shown| shown.* = if (byte == '\n') '\n' else ' ';
    var tokenizer = std.zig.Tokenizer.init(text);
    while (true) {
        const token = tokenizer.next();
        switch (token.tag) {
            .eof => break,
            .string_literal, .char_literal, .multiline_string_literal_line, .doc_comment, .container_doc_comment => {},
            else => @memcpy(view[token.loc.start..token.loc.end], text[token.loc.start..token.loc.end]),
        }
    }
    return view;
}

fn writeValue(out: *Writer, value: Value) Writer.Error!void {
    switch (value) {
        .import => |parts| {
            try out.writeAll("[\"import\"");
            for (parts) |part| {
                try out.writeByte(',');
                try writeHex(out, part);
            }
            try out.writeByte(']');
        },
        .str => |text| {
            try out.writeAll("[\"str\",");
            try writeHex(out, text);
            try out.writeByte(']');
        },
        .other => try out.writeAll("[\"other\"]"),
    }
}

fn writeError(out: *Writer, path: []const u8, message: []const u8) Writer.Error!void {
    try out.writeAll("{\"path\":");
    try writeHex(out, path);
    try out.writeAll(",\"error\":");
    try writeHex(out, message);
    try out.writeAll("}\n");
}

fn writeHex(out: *Writer, bytes: []const u8) Writer.Error!void {
    try out.writeByte('"');
    for (bytes) |byte| try out.print("{x:0>2}", .{byte});
    try out.writeByte('"');
}
