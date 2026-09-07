const std = @import("std");

pub const terminal = @import("terminal.zig");
pub const view = @import("view.zig");
pub const app = @import("app.zig");
pub const layout = @import("layout.zig");
pub const pane = @import("pane.zig");
pub const vim = @import("vim.zig");
pub const tab_bar = @import("tab_bar.zig");
pub const action_bar = @import("action_bar.zig");
pub const status_bar = @import("status_bar.zig");
pub const command_dock = @import("command_dock.zig");
pub const cells = @import("cells.zig");
pub const theme = @import("theme.zig");
pub const search = @import("search.zig");
pub const editor = @import("editor/mod.zig");
pub const command = @import("command.zig");
pub const selection = @import("selection.zig");
pub const clipboard = @import("clipboard.zig");
pub const highlight = @import("../highlight/mod.zig");

pub const Key = terminal.Key;
pub const KeyEvent = terminal.KeyEvent;
pub const Terminal = terminal.Terminal;
pub const ANSI = view.ANSI;
pub const formatSize = view.formatSize;
pub const renderFrame = view.renderFrame;
pub const renderFullFrame = view.renderFullFrame;
pub const App = app.App;

pub const Rect = layout.Rect;
pub const Layout = layout.Layout;
pub const Constraint = layout.Constraint;
pub const Direction = layout.Direction;
pub const computeLayout = layout.computeLayout;

pub const Pane = pane.Pane;
pub const PaneType = pane.PaneType;
pub const FocusRing = pane.FocusRing;

pub const Tab = tab_bar.Tab;
pub const Theme = theme.Theme;
pub const Role = theme.Role;
pub const TelemetryInfo = status_bar.TelemetryInfo;
pub const ActionItem = action_bar.ActionItem;
pub const ActionScope = action_bar.ActionScope;
pub const ProxyState = action_bar.ProxyState;
pub const CommandDock = command_dock.CommandDock;
pub const SearchState = search.SearchState;

test {
    std.testing.refAllDecls(@This());
    _ = terminal;
    _ = view;
    _ = app;
    _ = layout;
    _ = pane;
    _ = vim;
    _ = tab_bar;
    _ = action_bar;
    _ = status_bar;
    _ = command_dock;
    _ = theme;
    _ = search;
    _ = editor;
    _ = selection;
    _ = clipboard;
    _ = @import("tui_test.zig");
    _ = @import("layout_test.zig");
    _ = @import("vim_test.zig");
    _ = @import("search_test.zig");
    _ = @import("command_tests.zig");
    _ = @import("visual_test.zig");
}
