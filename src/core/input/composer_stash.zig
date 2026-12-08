const std = @import("std");
const composer_history = @import("composer_history.zig");
const edit_history = @import("edit_history.zig");
const editor_state = @import("editor_state.zig");
const registered_entities = @import("registered_entities.zig");
const vertical_navigation = @import("vertical_navigation.zig");

const Allocator = std.mem.Allocator;

pub const State = struct {
    edit: editor_state.State = .{},
    entities: registered_entities.State = .{},
    edit_history: edit_history.State = .{},
    vertical_navigation: vertical_navigation.State = .{},
    history_nav: composer_history.State.NavigationSnapshot = .{},

    pub const ComposerView = struct {
        edit: *editor_state.State,
        entities: *registered_entities.State,
        edit_history: *edit_history.State,
        vertical_navigation: *vertical_navigation.State,
        composer_history: *composer_history.State,
    };

    pub fn capture(view: ComposerView) State {
        const stash: State = .{
            .edit = view.edit.*,
            .entities = view.entities.*,
            .edit_history = view.edit_history.*,
            .vertical_navigation = view.vertical_navigation.*,
            .history_nav = view.composer_history.takeNavigation(),
        };
        view.edit.* = .{};
        view.entities.* = .{};
        view.edit_history.* = .{};
        view.vertical_navigation.* = .{};
        return stash;
    }

    pub fn restore(self: *State, alloc: Allocator, view: ComposerView) void {
        view.edit.deinit(alloc);
        view.entities.deinit(alloc);
        view.edit_history.deinit(alloc);
        view.edit.* = self.edit;
        view.entities.* = self.entities;
        view.edit_history.* = self.edit_history;
        view.vertical_navigation.* = self.vertical_navigation;
        view.composer_history.restoreNavigation(alloc, &self.history_nav);
        self.* = .{};
    }

    pub fn holdsInput(self: *const State) bool {
        return inputHeld(&self.edit, &self.entities, self.history_nav.draftView());
    }

    pub fn composerHoldsInput(
        edit: *const editor_state.State,
        entities: *const registered_entities.State,
        history: *const composer_history.State,
    ) bool {
        return inputHeld(edit, entities, history.draftView());
    }

    fn inputHeld(
        edit: *const editor_state.State,
        entities: *const registered_entities.State,
        browsed_draft: ?composer_history.EntryView,
    ) bool {
        if (edit.input.items.len > 0) return true;
        if (entities.pasted_blocks.items.len > 0 or
            entities.image_tokens.items.len > 0 or
            entities.skill_tokens.items.len > 0) return true;
        const browsed = browsed_draft orelse return false;
        return browsed.text.len > 0 or
            browsed.pasted_blocks.len > 0 or
            browsed.images.len > 0 or
            browsed.image_tokens.len > 0 or
            browsed.skill_tokens.len > 0;
    }

    pub fn fillEmpty(self: *State, alloc: Allocator, text: []const u8) Allocator.Error!void {
        try self.edit.setText(alloc, text);
        self.edit_history.reset(alloc);
        self.vertical_navigation.reset();
        self.history_nav.deinit(alloc);
        self.entities.discardPendingAutoSeparator();
    }

    pub fn deinit(self: *State, alloc: Allocator) void {
        self.edit.deinit(alloc);
        self.entities.deinit(alloc);
        self.edit_history.deinit(alloc);
        self.history_nav.deinit(alloc);
        self.* = .{};
    }
};
