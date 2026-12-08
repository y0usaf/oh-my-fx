const std = @import("std");

pub const State = enum(u8) { running, handed, abandoned };

pub const JobAfterOpen = enum {
    hand_over,
    close_late,
};

pub const WaitMove = enum {
    wait,
    take,
};

pub const StopMove = enum {
    walk_away,
    close_handed,
};

pub const Handoff = struct {
    state: std.atomic.Value(State) = .init(.running),

    pub fn publish(self: *Handoff) JobAfterOpen {
        return if (self.state.cmpxchgStrong(.running, .handed, .acq_rel, .acquire) == null)
            .hand_over
        else
            .close_late;
    }

    pub fn poll(self: *Handoff) WaitMove {
        return if (self.state.load(.acquire) == .handed) .take else .wait;
    }

    pub fn abandoned(self: *const Handoff) bool {
        return self.state.load(.acquire) == .abandoned;
    }

    pub fn stop(self: *Handoff) StopMove {
        return if (self.state.cmpxchgStrong(.running, .abandoned, .acq_rel, .acquire) == null)
            .walk_away
        else
            .close_handed;
    }
};
