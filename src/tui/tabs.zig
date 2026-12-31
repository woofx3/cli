//! The tabs, in the order they are shown and numbered.

const std = @import("std");
const View = @import("view.zig").View;

pub const Tab = enum {
    overview,
    stream,
    alerts,
    workflows,
    modules,
    keys,

    pub const all = std.enums.values(Tab);

    pub fn view(tab: Tab) *const View {
        return switch (tab) {
            .overview => &@import("views/overview.zig").view,
            .stream => &@import("views/stream.zig").view,
            .alerts => &@import("views/alerts.zig").view,
            .workflows => &@import("views/workflows.zig").view,
            .modules => &@import("views/modules.zig").view,
            .keys => &@import("views/keys.zig").view,
        };
    }
};

test {
    for (Tab.all) |tab| {
        _ = tab.view();
    }
}
