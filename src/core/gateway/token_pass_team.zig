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
