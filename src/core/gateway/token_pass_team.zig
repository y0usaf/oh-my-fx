const std = @import("std");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const model_catalog = @import("model_catalog.zig");
const token_pass = @import("token_pass.zig");

pub const catalog_source = "catalog";

var mutex: std.Io.Mutex = .init;
var answer: ?token_pass.Answer = null;
var heard_this_run = false;
var models: token_pass.TeamModels = .{};

pub fn publishAnswer(new_answer: ?token_pass.Answer, heard: bool) void {
    mutex.lockUncancelable(io_mod.getIo());
    defer mutex.unlock(io_mod.getIo());
    answer = new_answer;
    if (heard) heard_this_run = true;
}

pub fn publishCatalog(entries: []const model_catalog.ModelCatalogEntry) void {
    var marked: token_pass.TeamModels = .{};
    for (entries) |entry| {
        if (!entry.token_pass) continue;
        if (!marked.add(entry.id)) debug_trace.logf("token_pass", "catalog mark dropped id_len={d} reason=set_full_or_id_too_long", .{entry.id.len});
    }
    mutex.lockUncancelable(io_mod.getIo());
    defer mutex.unlock(io_mod.getIo());
    models = marked;
}

pub fn catalogAnswers() bool {
    mutex.lockUncancelable(io_mod.getIo());
    defer mutex.unlock(io_mod.getIo());
    return catalogAnswersLocked();
}

fn catalogAnswersLocked() bool {
    return !heard_this_run and models.count > 0;
}

pub fn clear() void {
    mutex.lockUncancelable(io_mod.getIo());
    defer mutex.unlock(io_mod.getIo());
    answer = null;
    heard_this_run = false;
    models = .{};
}

pub fn snapshot() token_pass.Team {
    mutex.lockUncancelable(io_mod.getIo());
    defer mutex.unlock(io_mod.getIo());
    return .{ .has_pass = answer == .has_pass or catalogAnswersLocked(), .models = models };
}

pub fn modelForSideCall(call: token_pass.SideCall, session_model: []const u8, fallback_model: []const u8) []const u8 {
    const current = snapshot();
    return token_pass.modelForSideCall(call, session_model, fallback_model, &current);
}

pub fn compactionFallback(primary: []const u8) ?[]const u8 {
    const current = snapshot();
    return token_pass.compactionFallback(primary, &current);
}

pub fn paysFor(model: []const u8) bool {
    const current = snapshot();
    return current.paysFor(model);
}

test "token pass team: marks answer until AI Gateway does, and an answer from this run wins" {
    defer clear();
    clear();
    var entries = [_]model_catalog.ModelCatalogEntry{
        .{ .id = @constCast("zai/glm-5.3"), .model_type = @constCast("language"), .token_pass = true },
        .{ .id = @constCast("acme/new-pass-model"), .model_type = @constCast("language"), .token_pass = true },
        .{ .id = @constCast("openai/gpt-6-sol"), .model_type = @constCast("language") },
    };

    publishAnswer(.no_pass, false);
    publishCatalog(&entries);
    try std.testing.expect(catalogAnswers());
    try std.testing.expect(paysFor("zai/glm-5.3"));
    try std.testing.expect(paysFor("acme/new-pass-model"));
    try std.testing.expect(!paysFor("openai/gpt-6-sol"));

    publishAnswer(.no_pass, true);
    try std.testing.expect(!catalogAnswers());
    try std.testing.expect(!snapshot().has_pass);
    try std.testing.expect(!paysFor("zai/glm-5.3"));
    try std.testing.expectEqual(@as(u8, 2), snapshot().models.count);

    clear();
    publishAnswer(.has_pass, false);
    entries[0].token_pass = false;
    entries[1].token_pass = false;
    publishCatalog(&entries);
    try std.testing.expect(!catalogAnswers());
    try std.testing.expect(snapshot().has_pass);
    try std.testing.expect(!paysFor("zai/glm-5.3"));

    clear();
    try std.testing.expect(!snapshot().has_pass);
    try std.testing.expectEqual(@as(u8, 0), snapshot().models.count);
}
