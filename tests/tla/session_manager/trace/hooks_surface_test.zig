const std = @import("std");
const sm = @import("session_manager");

// import through `@import("session_manager")`. This lives in an external
test "external hooks consumer sees every driver symbol" {
    const hooks = sm.hooks;

    comptime {
        std.debug.assert(@hasDecl(sm, "hooks"));
        std.debug.assert(@hasDecl(sm.Manager, "setTracing"));
        std.debug.assert(@hasDecl(sm.Manager, "setFault"));
        std.debug.assert(@hasDecl(hooks, "Fault"));
        std.debug.assert(@hasDecl(hooks, "flipBit"));
        std.debug.assert(@hasDecl(hooks, "Dir"));
        std.debug.assert(@hasDecl(hooks, "Recorder"));
        std.debug.assert(@hasDecl(hooks, "trace"));
        std.debug.assert(@hasDecl(hooks, "session"));
        std.debug.assert(@hasDecl(hooks, "log"));
        std.debug.assert(@hasDecl(hooks, "schema"));

        std.debug.assert(@hasDecl(hooks.Fault, "WritePlan"));
        std.debug.assert(@hasDecl(hooks.Fault, "isNamePending"));

        std.debug.assert(@hasDecl(hooks.trace.Trace, "append"));
        std.debug.assert(@hasDecl(hooks.trace.Trace, "createAt"));
        std.debug.assert(@hasDecl(hooks.trace.SessionLogTracer, "Status"));
        std.debug.assert(@hasDecl(hooks.trace.TurnTraces, "pathFor"));
        std.debug.assert(@hasDecl(hooks.trace.TurnTraces, "adoptAfterKill"));

        std.debug.assert(@hasDecl(hooks.log, "Hook"));
        std.debug.assert(@hasDecl(hooks.log.Log, "sync"));

        std.debug.assert(!@hasDecl(sm.State, "setting"));
    }

    _ = &sm.Manager.setTracing;
    _ = &sm.Manager.setFault;
    _ = hooks.Fault;
    _ = &hooks.flipBit;
    _ = hooks.Dir;
    _ = hooks.Recorder;
    _ = hooks.trace;
    _ = hooks.session;
    _ = hooks.log;
    _ = hooks.schema;
    _ = hooks.Fault.WritePlan;
    _ = &hooks.Fault.isNamePending;
    _ = &hooks.trace.Trace.append;
    _ = &hooks.trace.Trace.createAt;
    _ = hooks.trace.SessionLogTracer.Status;
    _ = &hooks.trace.TurnTraces.pathFor;
    _ = &hooks.trace.TurnTraces.adoptAfterKill;
    _ = hooks.log.Hook;
    _ = &hooks.log.Log.sync;
}
