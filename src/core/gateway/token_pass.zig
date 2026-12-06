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

fn testTeam(ids: []const []const u8) Team {
    var team: Team = .{ .has_pass = true };
    for (ids) |id| std.debug.assert(team.models.add(id));
    return team;
}

const test_pass_models = [_][]const u8{ "moonshotai/kimi-k3", "zai/glm-5.3", "zai/glm-5.3-flash", "deepseek/deepseek-v4.1-flash" };

test "token pass: a team's models match exactly, ignore case, and need the pass" {
    var team = testTeam(&test_pass_models);
    try std.testing.expect(team.paysFor("ZAI/GLM-5.3"));
    try std.testing.expect(!team.paysFor("zai/glm-5.3-fast"));
    try std.testing.expect(!team.paysFor("glm-5.3"));
    try std.testing.expect(!team.paysFor("openai/gpt-5.6-luna"));
    try std.testing.expect(!team.paysFor(""));
    team.has_pass = false;
    try std.testing.expect(!team.paysFor("zai/glm-5.3"));

    var models: TeamModels = .{};
    try std.testing.expect(models.add("zai/glm-5.3"));
    try std.testing.expect(models.add("ZAI/GLM-5.3"));
    try std.testing.expectEqual(@as(u8, 1), models.count);
    try std.testing.expect(!models.add(""));
    const too_long: [durable_model.max_bytes + 1]u8 = @splat('x');
    try std.testing.expect(!models.add(&too_long));
    var index: usize = 1;
    while (index < max_team_models) : (index += 1) {
        var buf: [16]u8 = undefined;
        try std.testing.expect(models.add(try std.mem.print(&buf, "acme/m{d}", .{index})));
    }
    try std.testing.expect(!models.add("acme/one-too-many"));
}

test "token pass: the set keeps a model ID of 300 and 1024 bytes and refuses 1025" {
    var models: TeamModels = .{};
    const mid: [300]u8 = @splat('m');
    const bound: [1024]u8 = @splat('b');
    const too_long: [1025]u8 = @splat('t');
    try std.testing.expect(models.add(&mid));
    try std.testing.expect(models.add(&bound));
    try std.testing.expect(!models.add(&too_long));
    try std.testing.expect(models.contains(&mid));
    try std.testing.expect(models.contains(&bound));
    try std.testing.expect(!models.contains(&too_long));

    var full: TeamModels = .{};
    for (0..max_team_model_bytes / 1024) |index| {
        var id: [1024]u8 = @splat('f');
        id[0] = 'a' + @as(u8, @intCast(index));
        try std.testing.expect(full.add(&id));
    }
    const ninth: [1024]u8 = @splat('z');
    try std.testing.expect(!full.add(&ninth));
    try std.testing.expect(!full.add("a"));
}

test "token pass: side calls stay on Token Pass models in a Token Pass session" {
    const fallback_model = "openai/gpt-5.6-luna";
    const team = testTeam(&test_pass_models);
    const no_pass: Team = .{ .models = team.models };
    for (test_pass_models) |session_model| {
        inline for (.{ SideCall.review, SideCall.title, SideCall.vision }) |call| {
            const chosen = modelForSideCall(call, session_model, fallback_model, &team);
            try std.testing.expect(team.paysFor(chosen));
            try std.testing.expectEqualStrings(fallback_model, modelForSideCall(call, session_model, fallback_model, &no_pass));
        }
    }
    try std.testing.expectEqualStrings(fallback_model, modelForSideCall(.review, "anthropic/claude-opus-4.8", fallback_model, &team));
    try std.testing.expectEqualStrings(fallback_model, modelForSideCall(.title, "zai/glm-5.3-fast", fallback_model, &team));

    const without_reviewer = testTeam(&.{ "zai/glm-5.3", "zai/glm-5.3-flash" });
    try std.testing.expectEqualStrings(fallback_model, modelForSideCall(.review, "zai/glm-5.3", fallback_model, &without_reviewer));
    try std.testing.expectEqualStrings("zai/glm-5.3-flash", modelForSideCall(.title, "zai/glm-5.3", fallback_model, &without_reviewer));
}

test "token pass: a compaction retry uses another Token Pass family" {
    const team = testTeam(&test_pass_models);
    const no_pass: Team = .{ .models = team.models };
    for (test_pass_models) |primary| {
        const fallback = compactionFallback(primary, &team).?;
        try std.testing.expect(team.paysFor(fallback));
        const family = primary[0 .. std.mem.findScalar(u8, primary, '/').? + 1];
        try std.testing.expect(!std.mem.startsWith(u8, fallback, family));
        try std.testing.expect(compactionFallback(primary, &no_pass) == null);
    }
    try std.testing.expect(compactionFallback("anthropic/claude-opus-4.8", &team) == null);
    try std.testing.expect(compactionFallback("zai/glm-5.3", &testTeam(&.{ "zai/glm-5.3", "zai/glm-5.3-flash" })) == null);
}

test "token pass: a team with Token Pass starts on the Token Pass default" {
    const builtin_default = "google/gemini-4-neon";
    try std.testing.expectEqualStrings(default_model, startModel(builtin_default, true));
    try std.testing.expectEqualStrings(builtin_default, startModel(builtin_default, false));

    for ([_][]const u8{ builtin_default, default_model }) |current| {
        try std.testing.expectEqualStrings(default_model, startModelFor(current, builtin_default, true).?);
        try std.testing.expectEqualStrings(builtin_default, startModelFor(current, builtin_default, false).?);
    }
    try std.testing.expect(startModelFor("zai/glm-5.3", builtin_default, false) == null);
    try std.testing.expect(startModelFor("openai/gpt-5.6-luna", builtin_default, true) == null);
}

test "token pass: a model the pass pays for offers no Fast mode" {
    try std.testing.expect(!offersFastMode(true, true));
    try std.testing.expect(offersFastMode(false, true));
    try std.testing.expect(!offersFastMode(false, false));
}

test "token pass: an identity names the team without the secret" {
    var first: [identity_len]u8 = undefined;
    var again: [identity_len]u8 = undefined;
    const key = "vck_example_secret_key";
    const named = identity(&first, .api_key, key, null);
    try std.testing.expectEqual(identity_len, named.len);
    try std.testing.expect(std.mem.find(u8, named, key) == null);
    for (named) |c| try std.testing.expect(std.ascii.isDigit(c) or (c >= 'a' and c <= 'f'));
    try std.testing.expectEqualStrings(named, identity(&again, .api_key, key, null));

    var other: [identity_len]u8 = undefined;
    try std.testing.expect(!std.mem.eql(u8, named, identity(&other, .api_key, key, "example-team")));
    try std.testing.expect(!std.mem.eql(u8, named, identity(&other, .login, key, null)));
    try std.testing.expect(!std.mem.eql(u8, named, identity(&other, .oidc, key, null)));
    try std.testing.expect(!std.mem.eql(u8, named, identity(&other, .api_key, "vck_other_key", null)));
}

test "token pass: a tracker starts from the saved answer" {
    try std.testing.expect(Tracker.fromSaved(.has_pass).hasPass());
    try std.testing.expect(!Tracker.fromSaved(.no_pass).hasPass());
    try std.testing.expect(!Tracker.fromSaved(null).hasPass());
}

test "token pass: the tracker follows what AI Gateway says about the team" {
    try std.testing.expect(isTokenPassProvider("token-pass"));
    try std.testing.expect(isTokenPassProvider("Token-Pass"));
    try std.testing.expect(!isTokenPassProvider("baseten"));

    var from_credits: Tracker = .{};
    try std.testing.expect(from_credits.observeCredit());
    try std.testing.expect(!from_credits.observeCredit());
    try std.testing.expectEqual(Status.active, from_credits.status);

    try std.testing.expect(from_credits.observeNoPass());
    try std.testing.expectEqual(Status.unknown, from_credits.status);
    try std.testing.expect(!from_credits.observeNoPass());
    try std.testing.expect(from_credits.observeCredit());
}

test "token pass: denied causes come from the documented messages" {
    try std.testing.expectEqual(
        DeniedCause.credit_used_up,
        deniedCause("Your Vercel Token Pass credits are used up until your next billing cycle.").?,
    );
    try std.testing.expectEqual(
        DeniedCause.scoped_key_model,
        deniedCause("This API key is scoped to Vercel Token Pass and can only be used with Token Pass models.").?,
    );
    try std.testing.expectEqual(
        DeniedCause.no_active_pass,
        deniedCause("This request requires an active Vercel Token Pass.").?,
    );
    try std.testing.expect(deniedCause("Your team has restricted access to this provider.") == null);
    try std.testing.expect(deniedCause("") == null);
}

test "token pass: the hints point at the picker and the dashboard" {
    try std.testing.expect(std.mem.find(u8, deniedHint(.scoped_key_model), "Token Pass in /models") != null);
    try std.testing.expect(std.mem.find(u8, deniedHint(.no_active_pass), dashboard_url) != null);
}

test "denied action rows never read as a denial" {
    const causes = [_]DeniedCause{ .credit_used_up, .scoped_key_model, .no_active_pass };
    for (causes) |cause| {
        try std.testing.expect(deniedCause(deniedActionRows(cause)) == null);
    }
}

test "token pass: team notice resolves credits, catalog marks, and unknown safely" {
    const active_with_credit = resolveTeamNotice(.has_pass, "79.92906", false);
    try std.testing.expectEqualStrings("79.92906", active_with_credit.active.?);

    const active_from_marks = resolveTeamNotice(null, null, true);
    try std.testing.expect(active_from_marks == .active);
    try std.testing.expect(active_from_marks.active == null);

    try std.testing.expectEqual(TeamNotice.offer, resolveTeamNotice(.no_pass, null, true));
    try std.testing.expectEqual(TeamNotice.none, resolveTeamNotice(null, null, false));
}

test "token pass: team notice formats active credit, active fallback, and offers" {
    const alloc = std.testing.allocator;

    const with_credit = (try formatTeamNotice(alloc, .{ .active = "79.92906" }, .osc8)).?;
    defer alloc.free(with_credit);
    try std.testing.expectEqualStrings("Vercel Token Pass is active ($79.93 remaining).", with_credit);

    const zero_credit = (try formatTeamNotice(alloc, .{ .active = "0" }, .plain)).?;
    defer alloc.free(zero_credit);
    try std.testing.expectEqualStrings("Vercel Token Pass is active ($0.00 remaining).", zero_credit);

    const no_balance = (try formatTeamNotice(alloc, .{ .active = null }, .osc8)).?;
    defer alloc.free(no_balance);
    try std.testing.expectEqualStrings(active_line, no_balance);

    const bad_balance = (try formatTeamNotice(alloc, .{ .active = "\x1b[31m99" }, .osc8)).?;
    defer alloc.free(bad_balance);
    try std.testing.expectEqualStrings(active_line, bad_balance);

    const osc8_offer = (try formatTeamNotice(alloc, .offer, .osc8)).?;
    defer alloc.free(osc8_offer);
    try std.testing.expectEqualStrings(offer_line, osc8_offer);

    const plain_offer = (try formatTeamNotice(alloc, .offer, .plain)).?;
    defer alloc.free(plain_offer);
    try std.testing.expectEqualStrings(plain_offer_line, plain_offer);

    try std.testing.expect((try formatTeamNotice(alloc, .none, .osc8)) == null);
}
