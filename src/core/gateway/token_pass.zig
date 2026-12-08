const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const durable_model = @import("../shared/durable_model.zig");

pub const default_model = "deepseek/deepseek-v4.1-flash";

pub const default_model_notice = "Token Pass is active, so fx uses " ++ default_model ++ ". Change it with /model.";

pub const max_team_models = 64;
pub const max_team_model_bytes = 8 * 1024;

pub const TeamModels = struct {
    bytes: [max_team_model_bytes]u8 = undefined,
    ends: [max_team_models]u16 = @splat(0),
    count: u8 = 0,

    pub fn add(self: *TeamModels, id: []const u8) bool {
        if (self.contains(id)) return true;
        if (self.count == max_team_models or id.len == 0 or id.len > durable_model.max_bytes) return false;
        const start = self.used();
        if (id.len > self.bytes.len - start) return false;
        @memcpy(self.bytes[start..][0..id.len], id);
        self.ends[self.count] = @intCast(start + id.len);
        self.count += 1;
        return true;
    }

    pub fn contains(self: *const TeamModels, id: []const u8) bool {
        for (0..self.count) |index| {
            if (std.ascii.eqlIgnoreCase(self.idAt(index), id)) return true;
        }
        return false;
    }

    fn used(self: *const TeamModels) usize {
        return if (self.count == 0) 0 else self.ends[self.count - 1];
    }

    fn idAt(self: *const TeamModels, index: usize) []const u8 {
        const start: usize = if (index == 0) 0 else self.ends[index - 1];
        return self.bytes[start..self.ends[index]];
    }
};

pub const Team = struct {
    has_pass: bool = false,
    models: TeamModels = .{},

    pub fn paysFor(self: *const Team, model: []const u8) bool {
        return self.has_pass and self.models.contains(model);
    }
};

pub const Answer = enum { has_pass, no_pass };

fn startModel(builtin_default: []const u8, has_pass: bool) []const u8 {
    return if (has_pass) default_model else builtin_default;
}

pub fn startModelFor(current: []const u8, builtin_default: []const u8, has_pass: bool) ?[]const u8 {
    if (!std.mem.eql(u8, current, builtin_default) and !std.mem.eql(u8, current, default_model)) return null;
    return startModel(builtin_default, has_pass);
}

pub fn offersFastMode(paid_by_pass: bool, supports_fast_mode: bool) bool {
    return supports_fast_mode and !paid_by_pass;
}

pub const IdentityKind = enum {
    login,
    api_key,
    oidc,
    session_token,
};

pub const identity_len = 32;

pub fn identity(buf: *[identity_len]u8, kind: IdentityKind, subject: []const u8, team: ?[]const u8) []const u8 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update(@tagName(kind));
    hash.update(&.{0});
    hash.update(subject);
    hash.update(&.{0});
    hash.update(team orelse "");
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    hash.final(&digest);
    buf.* = std.fmt.bytesToHex(digest[0 .. identity_len / 2].*, .lower);
    return buf;
}

const provider_slug = "token-pass";

pub const purchase_url = "https://vercel.com/get/token-pass";

pub const offer_line = "Get $150 of tokens for $30 with \x1b]8;;" ++ purchase_url ++ "\x1b\\Vercel Token Pass\x1b]8;;\x1b\\.";

pub const plain_offer_line = "Get $150 of tokens for $30 with Vercel Token Pass (" ++ purchase_url ++ ").";

pub const active_line = "Vercel Token Pass is active.";

pub const LinkStyle = enum { osc8, plain };

pub const TeamNotice = union(enum) {
    active: ?[]const u8,
    offer,
    none,
};

pub fn resolveTeamNotice(
    credits_answer: ?Answer,
    remaining: ?[]const u8,
    catalog_has_marks: bool,
) TeamNotice {
    if (credits_answer) |answer| return switch (answer) {
        .has_pass => .{ .active = remaining },
        .no_pass => .offer,
    };
    if (catalog_has_marks) return .{ .active = null };
    return .none;
}

pub fn formatCreditAmount(buf: []u8, raw: []const u8) ?[]const u8 {
    if (raw.len == 0 or raw.len > 32) return null;
    var dots: usize = 0;
    var digits: usize = 0;
    for (raw) |byte| {
        if (std.ascii.isDigit(byte)) {
            digits += 1;
        } else if (byte == '.' and dots == 0) {
            dots += 1;
        } else {
            return null;
        }
    }
    if (digits == 0) return null;
    const amount = std.fmt.parseFloat(f64, raw) catch return null;
    if (!std.math.isFinite(amount) or amount < 0 or amount >= 1e12) return null;
    return std.mem.print(buf, "${d:.2}", .{amount}) catch null;
}

pub fn formatTeamNotice(
    alloc: std.mem.Allocator,
    notice: TeamNotice,
    link_style: LinkStyle,
) std.mem.Allocator.Error!?[]u8 {
    return switch (notice) {
        .active => |remaining| blk: {
            if (remaining) |raw| {
                var amount_buf: [32]u8 = undefined;
                if (formatCreditAmount(&amount_buf, raw)) |formatted| {
                    break :blk try fmt_rt.allocPrint(alloc, "Vercel Token Pass is active ({s} remaining).", .{formatted});
                }
            }
            break :blk try alloc.dupe(u8, active_line);
        },
        .offer => try alloc.dupe(u8, switch (link_style) {
            .osc8 => offer_line,
            .plain => plain_offer_line,
        }),
        .none => null,
    };
}

pub const dashboard_url = "https://vercel.com/d?to=%2F%5Bteam%5D%2F%7E%2Fai-gateway%2Ftoken-pass";

pub fn isTokenPassProvider(provider: []const u8) bool {
    return std.ascii.eqlIgnoreCase(provider, provider_slug);
}

pub const SideCall = enum {
    review,
    title,
    vision,
};

fn sideCallModel(call: SideCall) []const u8 {
    return switch (call) {
        .review => "deepseek/deepseek-v4.1-flash",
        .title, .vision => "zai/glm-5.3-flash",
    };
}

pub fn modelForSideCall(call: SideCall, session_model: []const u8, fallback_model: []const u8, team: *const Team) []const u8 {
    const chosen = sideCallModel(call);
    return if (team.paysFor(session_model) and team.paysFor(chosen)) chosen else fallback_model;
}

pub fn compactionFallback(primary: []const u8, team: *const Team) ?[]const u8 {
    if (!team.paysFor(primary)) return null;
    const fallback = if (std.ascii.startsWithIgnoreCase(primary, "zai/")) "deepseek/deepseek-v4.1-flash" else "zai/glm-5.3";
    return if (team.paysFor(fallback)) fallback else null;
}

pub const Status = enum { unknown, active };

pub const Tracker = struct {
    status: Status = .unknown,

    pub fn fromSaved(saved: ?Answer) Tracker {
        return .{ .status = if (saved == .has_pass) .active else .unknown };
    }

    pub fn hasPass(self: Tracker) bool {
        return self.status == .active;
    }

    pub fn observeCredit(self: *Tracker) bool {
        return self.markActive();
    }

    pub fn observeNoPass(self: *Tracker) bool {
        if (self.status == .unknown) return false;
        self.status = .unknown;
        return true;
    }

    fn markActive(self: *Tracker) bool {
        if (self.status == .active) return false;
        self.status = .active;
        return true;
    }
};

pub const DeniedCause = enum {
    credit_used_up,
    scoped_key_model,
    no_active_pass,
};

const DeniedMarker = struct { text: []const u8, cause: DeniedCause };

const denied_markers = [_]DeniedMarker{
    .{ .text = "Token Pass credits are used up", .cause = .credit_used_up },
    .{ .text = "scoped to Vercel Token Pass", .cause = .scoped_key_model },
    .{ .text = "requires an active Vercel Token Pass", .cause = .no_active_pass },
};

pub fn deniedCause(message: []const u8) ?DeniedCause {
    for (denied_markers) |marker| {
        if (std.ascii.findIgnoreCase(message, marker.text) != null) return marker.cause;
    }
    return null;
}

pub fn deniedHint(cause: DeniedCause) []const u8 {
    return switch (cause) {
        .credit_used_up => "This API key spends only Token Pass credit, so it does not fall back to AI Gateway credits. " ++
            "Wait for the next billing period, or use a standard API key or fx login.",
        .scoped_key_model => "This API key works only with Token Pass models at standard speed. " ++
            "Choose one under Token Pass in /models, or use a standard API key.",
        .no_active_pass => "Subscribe in the Token Pass tab at " ++ dashboard_url ++
            ", or switch to the team that has Token Pass with fx teams or /login.",
    };
}

pub fn deniedActionRows(cause: DeniedCause) []const u8 {
    return switch (cause) {
        .credit_used_up => "└ This API key spends only Token Pass credit. Wait for the next billing period, or use a standard API key or /login.",
        .scoped_key_model => "└ This API key works only with Token Pass models at standard speed. Choose one under Token Pass in /models, or use a standard API key.",
        .no_active_pass => "├ \x1b]8;;" ++ dashboard_url ++ "\x1b\\Subscribe to Token Pass\x1b]8;;\x1b\\\n└ Or switch to the team that has Token Pass: /login",
    };
}
