const std = @import("std");

const Allocator = std.mem.Allocator;

pub const BufPrintError = std.mem.PrintError;

const max_args: usize = 24;
const max_width: usize = 255;

const op_esc: u8 = 0x01;
const op_soh: u8 = 0x01;
const op_nul: u8 = 0x02;
const op_str: u8 = 0x03;
const op_u64_dec: u8 = 0x04;
const op_i64_dec: u8 = 0x05;
const op_u64_hex_lo: u8 = 0x06;
const op_u64_hex_hi: u8 = 0x07;
const op_i64_hex_lo: u8 = 0x08;
const op_i64_hex_hi: u8 = 0x09;
const op_hex_bytes_lo: u8 = 0x0a;
const op_hex_bytes_hi: u8 = 0x0b;
const op_char: u8 = 0x0c;
const op_padded: u8 = 0x0d;

const flag_base: u8 = 0x80;
const flag_zero_fill: u8 = 0x04;

const empty_words = [1]u64{0};

const ArgKind = enum {
    slice,
    u64_val,
    i64_val,
    u8_val,
};

const CompiledTemplate = struct {
    tmpl: [*:0]const u8,
    kinds: [max_args]ArgKind,
    arg_count: usize,
    word_count: usize,
};

const CompileResult = union(enum) {
    ok: CompiledTemplate,
    err: []const u8,
};

const ParsedPlaceholder = struct {
    spec: []const u8,
    fill: u8,
    alignment: std.fmt.Alignment,
    width: ?u8,
};

const PlaceholderResult = union(enum) {
    ok: ParsedPlaceholder,
    err: []const u8,
};

const SpecResult = union(enum) {
    ok: struct {
        op: u8,
        kind: ArgKind,
        words: usize,
    },
    err: []const u8,
};

const InvokeMode = enum {
    writer,
    alloc,
    buf,
};

pub inline fn print(writer: *std.Io.Writer, comptime fmt: []const u8, args: anytype) std.Io.Writer.Error!void {
    return invoke(.writer, writer, fmt, args);
}

pub inline fn allocPrint(alloc: Allocator, comptime fmt: []const u8, args: anytype) Allocator.Error![]u8 {
    return invoke(.alloc, alloc, fmt, args);
}

pub inline fn bufPrint(buf: []u8, comptime fmt: []const u8, args: anytype) BufPrintError![]u8 {
    return invoke(.buf, buf, fmt, args);
}

fn invokeReturnType(comptime mode: InvokeMode) type {
    return switch (mode) {
        .writer => std.Io.Writer.Error!void,
        .alloc => Allocator.Error![]u8,
        .buf => BufPrintError![]u8,
    };
}

inline fn invoke(comptime mode: InvokeMode, target: anytype, comptime fmt: []const u8, args: anytype) invokeReturnType(mode) {
    const ArgsType = @TypeOf(args);
    const compiled = comptime compileOrError(fmt, ArgsType);
    if (comptime compiled.word_count == 0) {
        return dispatchFormat(mode, target, compiled.tmpl, &empty_words);
    }
    const info = @typeInfo(ArgsType).@"struct";
    var words: [compiled.word_count]u64 = undefined;
    comptime var wi: usize = 0;
    inline for (0..compiled.arg_count) |idx| {
        const FieldType = info.field_types[idx];
        switch (compiled.kinds[idx]) {
            .slice => {
                const slice: []const u8 = switch (@typeInfo(FieldType)) {
                    .pointer => |p| switch (p.size) {
                        .slice, .one => @field(args, info.field_names[idx]),
                        .many => std.mem.span(@field(args, info.field_names[idx])),
                        else => comptime unreachable,
                    },
                    .array => if (info.field_attrs[idx].@"comptime") blk: {
                        const static = struct {
                            const data = info.field_attrs[idx].defaultValue(FieldType).?;
                        };
                        break :blk &static.data;
                    } else &@field(args, info.field_names[idx]),
                    else => comptime unreachable,
                };
                words[wi] = @intFromPtr(slice.ptr);
                words[wi + 1] = slice.len;
                wi += 2;
            },
            .u64_val => {
                words[wi] = @intCast(@field(args, info.field_names[idx]));
                wi += 1;
            },
            .i64_val => {
                const signed: i64 = @intCast(@field(args, info.field_names[idx]));
                words[wi] = @bitCast(signed);
                wi += 1;
            },
            .u8_val => {
                words[wi] = @intCast(@field(args, info.field_names[idx]));
                wi += 1;
            },
        }
    }
    return dispatchFormat(mode, target, compiled.tmpl, &words);
}

inline fn dispatchFormat(comptime mode: InvokeMode, target: anytype, tmpl: [*:0]const u8, words: [*]const u64) invokeReturnType(mode) {
    return switch (mode) {
        .writer => formatInto(target, tmpl, words),
        .alloc => allocFormat(target, tmpl, words),
        .buf => bufFormat(target, tmpl, words),
    };
}

fn compileOrError(comptime fmt: []const u8, comptime ArgsType: type) CompiledTemplate {
    return switch (comptime compileTemplate(fmt, ArgsType)) {
        .ok => |c| c,
        .err => |msg| @compileError(msg),
    };
}

noinline fn allocFormat(alloc: Allocator, tmpl: [*:0]const u8, words: [*]const u64) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    formatInto(&out.writer, tmpl, words) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

noinline fn bufFormat(buf: []u8, tmpl: [*:0]const u8, words: [*]const u64) BufPrintError![]u8 {
    var writer: std.Io.Writer = .fixed(buf);
    formatInto(&writer, tmpl, words) catch return error.NoSpaceLeft;
    return writer.buffered();
}

noinline fn formatInto(writer: *std.Io.Writer, tmpl: [*:0]const u8, words: [*]const u64) std.Io.Writer.Error!void {
    var i: usize = 0;
    var wi: usize = 0;
    while (tmpl[i] != 0) {
        const lit_start = i;
        while (tmpl[i] != 0 and tmpl[i] != op_esc) : (i += 1) {}
        if (i > lit_start) try writer.writeAll(tmpl[lit_start..i]);
        if (tmpl[i] == 0) break;

        i += 1;
        const op = tmpl[i];
        i += 1;
        switch (op) {
            op_soh => try writer.writeByte(op_esc),
            op_nul => try writer.writeByte(0),
            op_padded => {
                const base_op = tmpl[i];
                const flags = tmpl[i + 1];
                const fill_encoded = tmpl[i + 2];
                const width = tmpl[i + 3];
                i += 4;
                try emitOp(writer, base_op, decodePaddedOptions(flags, fill_encoded, width), words, &wi);
            },
            else => try emitOp(writer, op, .{}, words, &wi),
        }
    }
}

fn decodePaddedOptions(flags: u8, fill_encoded: u8, width: u8) std.fmt.Options {
    const alignment: std.fmt.Alignment = switch (flags & 0x03) {
        0 => .left,
        1 => .center,
        else => .right,
    };
    const fill: u8 = if ((flags & flag_zero_fill) != 0) 0 else fill_encoded;
    return .{
        .fill = fill,
        .alignment = alignment,
        .width = width,
        .precision = null,
    };
}

fn writeHexMag(buf: *[24]u8, value: u64, upper: bool) []const u8 {
    const digits = if (upper) "0123456789ABCDEF" else "0123456789abcdef";
    var n = value;
    var i: usize = buf.len;
    while (true) {
        i -= 1;
        buf[i] = digits[@as(usize, @intCast(n & 0x0f))];
        n >>= 4;
        if (n == 0) break;
    }
    return buf[i..];
}

fn emitOp(
    writer: *std.Io.Writer,
    op: u8,
    options: std.fmt.Options,
    words: [*]const u64,
    wi: *usize,
) std.Io.Writer.Error!void {
    switch (op) {
        op_str => {
            const slice = readSlice(words, wi);
            if (options.width == null) return writer.writeAll(slice);
            try writer.alignBufferOptions(slice, options);
        },
        op_u64_dec => {
            const val = words[wi.*];
            wi.* += 1;
            try writer.printInt(val, 10, .lower, options);
        },
        op_i64_dec => {
            const val: i64 = @bitCast(words[wi.*]);
            wi.* += 1;
            try writer.printInt(val, 10, .lower, options);
        },
        op_u64_hex_lo, op_u64_hex_hi => {
            var buf: [24]u8 = undefined;
            const val = words[wi.*];
            wi.* += 1;
            const digits = writeHexMag(&buf, val, op == op_u64_hex_hi);
            if (options.width == null) return writer.writeAll(digits);
            try writer.alignBufferOptions(digits, options);
        },
        op_i64_hex_lo, op_i64_hex_hi => {
            var buf: [24]u8 = undefined;
            const val: i64 = @bitCast(words[wi.*]);
            wi.* += 1;
            const neg = val < 0;
            const mag: u64 = if (neg) @intCast(-@as(i128, val)) else @intCast(val);
            const digits = writeHexMag(&buf, mag, op == op_i64_hex_hi);
            const slice = if (!neg and options.width == null) digits else blk: {
                const start_idx = buf.len - digits.len - 1;
                buf[start_idx] = if (neg) '-' else '+';
                break :blk buf[start_idx..];
            };
            if (options.width == null) return writer.writeAll(slice);
            try writer.alignBufferOptions(slice, options);
        },
        op_hex_bytes_lo, op_hex_bytes_hi => {
            const slice = readSlice(words, wi);
            try writer.printHex(slice, if (op == op_hex_bytes_hi) .upper else .lower);
        },
        op_char => {
            const byte: u8 = @intCast(words[wi.*]);
            wi.* += 1;
            if (options.width == null) return writer.writeByte(byte);
            try writer.alignBufferOptions(&.{byte}, options);
        },
        else => unreachable,
    }
}

fn readSlice(words: [*]const u64, wi: *usize) []const u8 {
    const ptr_word = words[wi.*];
    const len_word = words[wi.* + 1];
    wi.* += 2;
    const len: usize = @intCast(len_word);
    if (len == 0) return "";
    const ptr: [*]const u8 = @ptrFromInt(@as(usize, @intCast(ptr_word)));
    return ptr[0..len];
}

fn isByteSliceType(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .pointer => |p| switch (p.size) {
            .slice => p.child == u8,
            .one => switch (@typeInfo(p.child)) {
                .array => |a| a.child == u8,
                else => false,
            },
            .many => p.child == u8 and p.sentinel() == @as(u8, 0),
            else => false,
        },
        .array => |a| a.child == u8,
        else => false,
    };
}

fn classifyIntArg(
    comptime FieldType: type,
    comptime attrs: std.lang.Type.Struct.FieldAttributes,
    comptime unsigned_op: u8,
    comptime signed_op: u8,
) SpecResult {
    return switch (@typeInfo(FieldType)) {
        .int => |info| blk: {
            if (info.bits > 64) break :blk .{ .err = "fmt_rt: integers wider than 64 bits are not supported" };
            if (info.signedness == .unsigned) {
                break :blk .{ .ok = .{ .op = unsigned_op, .kind = .u64_val, .words = 1 } };
            }
            break :blk .{ .ok = .{ .op = signed_op, .kind = .i64_val, .words = 1 } };
        },
        .comptime_int => blk: {
            const val = attrs.defaultValue(comptime_int).?;
            if (val >= 0 and val <= std.math.maxInt(u64)) {
                break :blk .{ .ok = .{ .op = unsigned_op, .kind = .u64_val, .words = 1 } };
            }
            if (val < 0 and val >= std.math.minInt(i64)) {
                break :blk .{ .ok = .{ .op = signed_op, .kind = .i64_val, .words = 1 } };
            }
            break :blk .{ .err = "fmt_rt: comptime_int out of 64-bit range" };
        },
        else => .{ .err = "fmt_rt: expected integer argument" },
    };
}

fn classifyCharArg(comptime FieldType: type, comptime attrs: std.lang.Type.Struct.FieldAttributes) SpecResult {
    return switch (@typeInfo(FieldType)) {
        .int => |info| blk: {
            if (info.signedness != .unsigned or info.bits > 8) {
                break :blk .{ .err = "fmt_rt: {c} requires unsigned integer <= 8 bits" };
            }
            break :blk .{ .ok = .{ .op = op_char, .kind = .u8_val, .words = 1 } };
        },
        .comptime_int => blk: {
            const val = attrs.defaultValue(comptime_int).?;
            if (val < 0 or val > 255) break :blk .{ .err = "fmt_rt: {c} comptime_int must be in 0..255" };
            break :blk .{ .ok = .{ .op = op_char, .kind = .u8_val, .words = 1 } };
        },
        else => .{ .err = "fmt_rt: {c} requires u8 argument" },
    };
}

fn classifySpec(
    comptime ph: ParsedPlaceholder,
    comptime FieldType: type,
    comptime attrs: std.lang.Type.Struct.FieldAttributes,
) SpecResult {
    if (ph.spec.len != 1) return .{ .err = "fmt_rt: unsupported format specifier" };
    return switch (ph.spec[0]) {
        's' => if (isByteSliceType(FieldType))
            .{ .ok = .{ .op = op_str, .kind = .slice, .words = 2 } }
        else
            .{ .err = "fmt_rt: {s} requires a byte slice or u8 array" },
        'd' => classifyIntArg(FieldType, attrs, op_u64_dec, op_i64_dec),
        'x' => classifyHexArg(ph, FieldType, attrs, op_u64_hex_lo, op_i64_hex_lo, op_hex_bytes_lo),
        'X' => classifyHexArg(ph, FieldType, attrs, op_u64_hex_hi, op_i64_hex_hi, op_hex_bytes_hi),
        'c' => classifyCharArg(FieldType, attrs),
        else => .{ .err = "fmt_rt: unsupported format specifier" },
    };
}

fn classifyHexArg(
    comptime ph: ParsedPlaceholder,
    comptime FieldType: type,
    comptime attrs: std.lang.Type.Struct.FieldAttributes,
    comptime u_op: u8,
    comptime i_op: u8,
    comptime bytes_op: u8,
) SpecResult {
    if (isByteSliceType(FieldType)) {
        if (ph.width != null or ph.alignment != .right or ph.fill != ' ') {
            return .{ .err = "fmt_rt: format options are forbidden on byte-slice {x}/{X}" };
        }
        return .{ .ok = .{ .op = bytes_op, .kind = .slice, .words = 2 } };
    }
    return classifyIntArg(FieldType, attrs, u_op, i_op);
}

fn parsePlaceholder(comptime body: []const u8) PlaceholderResult {
    if (body.len == 0) return .{ .err = "fmt_rt: empty {} specifier is not supported" };
    if (body[0] == '[' or (body[0] >= '0' and body[0] <= '9')) {
        return .{ .err = "fmt_rt: positional and named arguments are not supported" };
    }

    const colon = std.mem.findScalar(u8, body, ':');
    const spec = if (colon) |c| body[0..c] else body;
    if (spec.len != 1) return .{ .err = "fmt_rt: unsupported format specifier" };
    if (colon == null) {
        return .{ .ok = .{ .spec = spec, .fill = ' ', .alignment = .right, .width = null } };
    }

    const opts = body[colon.? + 1 ..];
    var p: usize = 0;
    var fill: ?u8 = null;
    if (p + 1 < opts.len and (opts[p + 1] == '<' or opts[p + 1] == '^' or opts[p + 1] == '>')) {
        fill = opts[p];
        p += 1;
    }

    var alignment: ?std.fmt.Alignment = null;
    if (p < opts.len) {
        alignment = switch (opts[p]) {
            '<' => .left,
            '^' => .center,
            '>' => .right,
            else => null,
        };
        if (alignment != null) p += 1;
    }

    if (fill == null and alignment == null and p < opts.len and opts[p] == '0') {
        fill = '0';
    }

    var width: ?usize = null;
    while (p < opts.len and opts[p] >= '0' and opts[p] <= '9') : (p += 1) {
        const digit: usize = opts[p] - '0';
        const next = (width orelse 0) * 10 + digit;
        if (next > max_width) return .{ .err = "fmt_rt: format width exceeds 255" };
        width = next;
    }

    if (p < opts.len) {
        if (opts[p] == '.') return .{ .err = "fmt_rt: precision specifiers are not supported" };
        if (opts[p] == '[') return .{ .err = "fmt_rt: dynamic width is not supported" };
        return .{ .err = "fmt_rt: invalid format options" };
    }

    return .{ .ok = .{
        .spec = spec,
        .fill = fill orelse ' ',
        .alignment = alignment orelse .right,
        .width = if (width) |w| @intCast(w) else null,
    } };
}

fn encodeFlags(comptime alignment: std.fmt.Alignment, comptime fill: u8) u8 {
    const align_bits: u8 = switch (alignment) {
        .left => 0,
        .center => 1,
        .right => 2,
    };
    return flag_base | align_bits | (if (fill == 0) flag_zero_fill else 0);
}

fn compileTemplate(comptime fmt: []const u8, comptime ArgsType: type) CompileResult {
    @setEvalBranchQuota(20_000);
    const ti = @typeInfo(ArgsType);
    if (ti != .@"struct" or !ti.@"struct".is_tuple) {
        return .{ .err = "fmt_rt: args must be a tuple" };
    }
    const field_types = ti.@"struct".field_types;
    const field_attrs = ti.@"struct".field_attrs;
    if (field_types.len > max_args) return .{ .err = "fmt_rt: too many format arguments" };

    var buf: [fmt.len * 5 + 8]u8 = undefined;
    var out_len: usize = 0;
    var kinds: [max_args]ArgKind = undefined;
    var arg_idx: usize = 0;
    var word_count: usize = 0;

    var i: usize = 0;
    while (i < fmt.len) {
        const b = fmt[i];
        if (b == '{') {
            if (i + 1 < fmt.len and fmt[i + 1] == '{') {
                buf[out_len] = '{';
                out_len += 1;
                i += 2;
                continue;
            }
            const end = std.mem.findScalarPos(u8, fmt, i + 1, '}') orelse {
                return .{ .err = "fmt_rt: unclosed '{' in format string" };
            };
            const ph = switch (parsePlaceholder(fmt[i + 1 .. end])) {
                .ok => |p| p,
                .err => |msg| return .{ .err = msg },
            };
            if (arg_idx >= field_types.len) return .{ .err = "fmt_rt: too few arguments for format string" };
            const spec = switch (classifySpec(ph, field_types[arg_idx], field_attrs[arg_idx])) {
                .ok => |s| s,
                .err => |msg| return .{ .err = msg },
            };
            kinds[arg_idx] = spec.kind;
            arg_idx += 1;
            word_count += spec.words;

            buf[out_len] = op_esc;
            out_len += 1;
            if (ph.width != null and ph.width.? > 0) {
                buf[out_len] = op_padded;
                buf[out_len + 1] = spec.op;
                buf[out_len + 2] = encodeFlags(ph.alignment, ph.fill);
                buf[out_len + 3] = if (ph.fill == 0) 0x01 else ph.fill;
                buf[out_len + 4] = ph.width.?;
                out_len += 5;
            } else {
                buf[out_len] = spec.op;
                out_len += 1;
            }
            i = end + 1;
            continue;
        }
        if (b == '}') {
            if (i + 1 < fmt.len and fmt[i + 1] == '}') {
                buf[out_len] = '}';
                out_len += 1;
                i += 2;
                continue;
            }
            return .{ .err = "fmt_rt: unmatched '}' in format string" };
        }
        if (b == op_esc) {
            buf[out_len] = op_esc;
            buf[out_len + 1] = op_soh;
            out_len += 2;
        } else if (b == 0) {
            buf[out_len] = op_esc;
            buf[out_len + 1] = op_nul;
            out_len += 2;
        } else {
            buf[out_len] = b;
            out_len += 1;
        }
        i += 1;
    }

    if (arg_idx != field_types.len) return .{ .err = "fmt_rt: unused arguments in format string" };

    buf[out_len] = 0;
    const final_len = out_len;
    const final_bytes: [final_len:0]u8 = buf[0..final_len :0].*;
    const static = struct {
        const bytes: [final_len:0]u8 = final_bytes;
    };
    return .{ .ok = .{
        .tmpl = &static.bytes,
        .kinds = kinds,
        .arg_count = arg_idx,
        .word_count = word_count,
    } };
}
