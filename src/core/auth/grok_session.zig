const profile_paths = @import("../shared/profile_paths.zig");
const types = @import("../shared/types.zig");
const subscription_session = @import("subscription_session.zig");

const store = subscription_session.Store(.{
    .auth_file_name = profile_paths.grok_auth_file_name,
    .mutation_lock_file_name = "grok-auth.lock",
    .trace_label = "Grok",
}, error.InvalidGrokAuthSession, error.GrokOAuthUnavailable);

pub const Session = store.Session;
pub const Mutation = store.Mutation;
pub const DeleteOutcome = subscription_session.DeleteOutcome;
pub const presence = store.presence;
pub const requireSignInStorage = store.requireSignInStorage;
pub const refreshDeadlineMs = subscription_session.refreshDeadlineMs;
pub const load = store.load;
pub const saveNewSession = store.saveNewSession;
pub const beginExistingMutation = store.beginExistingMutation;

pub fn validAccountId(account_id: []const u8) bool {
    return types.validCredentialAccountId(account_id);
}
