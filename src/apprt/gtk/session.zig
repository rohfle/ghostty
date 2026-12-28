//! Saves and restores GTK session state across launches.
//!
//! When `window-save-state = always`, changes to windows, tabs, splits, and
//! pane directories are saved to `session.json` and restored on the next launch.
const std = @import("std");
const Allocator = std.mem.Allocator;
const adw = @import("adw");
const gio = @import("gio");
const glib = @import("glib");
const gobject = @import("gobject");
const gtk = @import("gtk");

const global = @import("../../global.zig");
const Application = @import("class/application.zig").Application;
const Window = @import("class/window.zig").Window;
const Tab = @import("class/tab.zig").Tab;
const Surface = @import("class/surface.zig").Surface;
const format = @import("session_format.zig");

const log = std.log.scoped(.gtk_session);

pub const Session = struct {
    enabled: bool = false,
    suspended: bool = false,
    restoring: bool = false,
    restore_attempted: bool = false,
    path: ?[]const u8 = null,
    timer: ?c_uint = null,

    pub fn deinit(self: *Session, alloc: Allocator) void {
        if (self.timer) |t| {
            if (glib.Source.remove(t) == 0) {
                log.warn("unable to remove session timer", .{});
            }
            self.timer = null;
        }
        if (self.path) |p| {
            alloc.free(p);
            self.path = null;
        }
    }

    /// Enables session saving and restoring for this launch.
    ///
    /// Call once after the GTK application registers. Leaves the session
    /// disabled when `window-save-state` is not `always`, a separate instance
    /// was requested, or an explicit command was launched. `default` and
    /// `never` also remove existing session state.
    pub fn startup(self: *Session, app: *Application) void {
        {
            const config_obj = app.getConfig();
            defer config_obj.unref();
            const config = config_obj.get();

            switch (config.@"window-save-state") {
                .never,
                .default,
                => {
                    self.enabled = false;
                    const path = format.pathAlloc(app.allocator()) catch |err| {
                        log.warn("unable to resolve session path err={}", .{err});
                        return;
                    };
                    defer app.allocator().free(path);
                    std.Io.Dir.deleteFileAbsolute(global.io(), path) catch |err| switch (err) {
                        error.FileNotFound => {},
                        else => log.warn(
                            "unable to delete session state path={s} err={}",
                            .{ path, err },
                        ),
                    };
                    return;
                },
                .always => {},
            }

            if (config.@"gtk-single-instance" == .false) {
                self.enabled = false;
                return;
            }

            // Explicit command launches leave existing session state untouched:
            // don't restore it, and don't save over it.
            if (config.@"initial-command" != null or
                config.@"_xdg-terminal-exec" or
                config.@"_command-explicit")
            {
                self.enabled = false;
                return;
            }
        }

        self.path = format.pathAlloc(app.allocator()) catch |err| {
            log.warn("unable to resolve session path err={}", .{err});
            self.enabled = false;
            return;
        };
        self.enabled = true;
    }

    /// Schedules a debounced save of live session state.
    pub fn markDirty(self: *Session) void {
        if (!self.enabled or self.suspended or self.restoring) return;
        if (self.timer != null) return;
        self.timer = glib.timeoutAdd(500, onTimer, self);
    }

    fn onTimer(ud: ?*anyopaque) callconv(.c) c_int {
        const self: *Session = @ptrCast(@alignCast(ud orelse return 0));
        self.timer = null;
        self.saveSnapshot(null);
        return 0;
    }

    /// Saves live session state, or writes the provided state.
    pub fn saveSnapshot(self: *Session, explicit: ?format.State) void {
        if (!self.enabled or self.suspended or self.restoring) return;
        const path = self.path orelse return;

        var arena = std.heap.ArenaAllocator.init(Application.default().allocator());
        defer arena.deinit();
        const a = arena.allocator();

        var state: format.State = undefined;
        if (explicit) |s| {
            state = s;
        } else {
            const snap = snapshotLive(a) catch |err| {
                log.warn("unable to snapshot session err={}", .{err});
                return;
            };
            state = snap orelse return;
        }

        format.save(a, path, &state) catch |err| {
            log.warn("unable to save session path={s} err={}", .{ path, err });
        };
    }

    /// Handles a window closing before `Window.dispose` destroys its tabs and
    /// surfaces.
    ///
    /// The last window is saved immediately; if other windows remain, a
    /// debounced save runs after this window is destroyed.
    pub fn windowClosing(self: *Session, win: *Window) void {
        if (!self.enabled or self.restoring or self.suspended or win.isQuickTerminal()) return;

        const app = Application.default();
        if (hasOtherWindow(app, win)) {
            // The debounced save runs after this window is destroyed, so it
            // saves the remaining windows without it.
            self.markDirty();
            return;
        }

        // Last window closing: save before teardown so the closing window is
        // still included.
        var arena = std.heap.ArenaAllocator.init(app.allocator());
        defer arena.deinit();
        const a = arena.allocator();
        var nodes: std.ArrayList(format.Node) = .empty;
        var windows: std.ArrayList(format.Window) = .empty;
        appendWindow(a, win, &nodes, &windows) catch |err| {
            log.warn("unable to snapshot closing window err={}", .{err});
            return;
        };
        self.saveSnapshot(.{
            .nodes = nodes.items,
            .windows = windows.items,
        });
    }

    /// Saves live session state before the application quits.
    ///
    /// Call at the start of `Application.quitNow`.
    pub fn flushForQuit(self: *Session) void {
        if (!self.enabled or self.restoring or self.suspended) return;

        // If no windows are live anymore, leave the state saved by
        // windowClosing in place instead of overwriting it with empty state.
        self.saveSnapshot(null);

        self.suspended = true;
        if (self.timer) |t| {
            if (glib.Source.remove(t) == 0) {
                log.warn("unable to remove session timer", .{});
            }
            self.timer = null;
        }
    }

    /// Restores saved windows and returns true if at least one was created.
    pub fn tryRestore(self: *Session, app: *Application) bool {
        if (!self.enabled or self.restore_attempted) return false;
        self.restore_attempted = true;

        const path = self.path orelse return false;
        var arena = std.heap.ArenaAllocator.init(app.allocator());
        defer arena.deinit();
        const a = arena.allocator();

        const loaded = format.load(a, path) catch |err| {
            log.warn("unable to read session path={s} err={}", .{ path, err });
            return false;
        };
        const state = loaded orelse return false;
        if (state.windows.len == 0) return false;

        const before = windowCount(app);
        self.restoring = true;
        defer self.restoring = false;
        for (state.windows) |*window_state| {
            app.restoreWindow(window_state, state.nodes) catch |err| {
                log.warn("unable to restore window err={}", .{err});
            };
        }

        if (windowCount(app) > before) {
            app.setRequestedWindow();
            return true;
        }
        return false;
    }
};

fn snapshotLive(alloc: Allocator) !?format.State {
    const app = Application.default();
    var windows: std.ArrayList(format.Window) = .empty;
    var nodes: std.ArrayList(format.Node) = .empty;
    var live_windows: usize = 0;

    var list: ?*glib.List = @as(?*glib.List, app.as(gtk.Application).getWindows());
    while (list) |node| : (list = node.f_next) {
        const data = node.f_data orelse continue;
        const gtk_window: *gtk.Window = @ptrCast(@alignCast(data));
        const win = gobject.ext.cast(Window, gtk_window) orelse continue;
        // Quick terminal windows are transient and excluded from session state.
        if (win.isQuickTerminal()) continue;
        live_windows += 1;
        try appendWindow(alloc, win, &nodes, &windows);
    }

    if (live_windows == 0) return null;
    return .{
        .nodes = try alloc.dupe(format.Node, nodes.items),
        .windows = try alloc.dupe(format.Window, windows.items),
    };
}

fn appendWindow(
    alloc: Allocator,
    win: *Window,
    nodes: *std.ArrayList(format.Node),
    windows: *std.ArrayList(format.Window),
) !void {
    const tab_view = win.getTabView();
    const n = tab_view.getNPages();
    if (n <= 0) return;

    const selected_page = tab_view.getSelectedPage();
    var tabs: std.ArrayList(format.Tab) = .empty;
    var focused_tab: u32 = 0;
    for (0..@as(usize, @intCast(n))) |i| {
        const page = tab_view.getNthPage(@intCast(i));
        const child = page.getChild();
        const tab = gobject.ext.cast(Tab, child) orelse continue;
        const tab_state = try snapshotTab(alloc, tab, nodes) orelse continue;
        if (selected_page) |selected| {
            if (page == selected) focused_tab = @intCast(tabs.items.len);
        }
        try tabs.append(alloc, tab_state);
    }
    if (tabs.items.len == 0) return;

    try windows.append(alloc, .{
        .tabs = try alloc.dupe(format.Tab, tabs.items),
        .focused_tab = focused_tab,
        .maximized = win.isMaximized(),
    });
}

fn snapshotTab(
    alloc: Allocator,
    tab: *Tab,
    nodes: *std.ArrayList(format.Node),
) !?format.Tab {
    const tree = tab.getSplitTree().getTree() orelse return null;
    if (tree.isEmpty()) return null;

    var leaves: std.ArrayList(*Surface) = .empty;
    defer leaves.deinit(alloc);
    const root_handle: Surface.Tree.Node.Handle = .root;
    const root = try appendTree(alloc, tree, root_handle, &leaves, nodes) orelse return null;

    const focused_leaf: u32 = if (tab.getActiveSurface()) |active|
        @intCast(findSurface(leaves.items, active) orelse 0)
    else
        0;

    const zoomed_leaf: ?u32 = zoomed: {
        const handle = tree.zoomed orelse break :zoomed null;
        if (handle.idx() >= tree.nodes.len) break :zoomed null;
        const surface = switch (tree.nodes[handle.idx()]) {
            .leaf => |s| s,
            .split => break :zoomed null,
        };
        const idx = findSurface(leaves.items, surface) orelse break :zoomed null;
        break :zoomed @intCast(idx);
    };

    const title_override: ?[]const u8 = title: {
        const t = tab.getTitleOverride() orelse break :title null;
        if (t.len == 0) break :title null;
        break :title try alloc.dupe(u8, t);
    };

    const color: ?i32 = if (tab.getTabColor()) |c| @intCast(@backingInt(c)) else null;

    return .{
        .root = root,
        .focused_leaf = focused_leaf,
        .zoomed_leaf = zoomed_leaf,
        .title_override = title_override,
        .color = color,
    };
}

fn appendTree(
    alloc: Allocator,
    tree: *const Surface.Tree,
    handle: Surface.Tree.Node.Handle,
    leaves: *std.ArrayList(*Surface),
    nodes: *std.ArrayList(format.Node),
) !?u32 {
    if (handle.idx() >= tree.nodes.len) return null;
    return switch (tree.nodes[handle.idx()]) {
        .leaf => |surface| leaf: {
            if (surface.core()) |core| {
                if (core.has_custom_command) break :leaf null;
            } else if (surface.hasCommandOverride()) {
                break :leaf null;
            }
            const cwd: ?[]const u8 = cwd: {
                if (surface.getPwd()) |pwd| {
                    if (pwd.len > 0) break :cwd try alloc.dupe(u8, pwd);
                }
                if (surface.getWorkingDirectoryOverride()) |wd| {
                    if (wd.len > 0) break :cwd try alloc.dupe(u8, wd);
                }
                break :cwd null;
            };
            const idx: u32 = @intCast(nodes.items.len);
            try nodes.append(alloc, .{ .leaf = .{ .cwd = cwd } });
            try leaves.append(alloc, surface);
            break :leaf idx;
        },
        .split => |split| split: {
            const left = try appendTree(alloc, tree, split.left, leaves, nodes);
            const right = try appendTree(alloc, tree, split.right, leaves, nodes);
            if (left != null and right != null) {
                const idx: u32 = @intCast(nodes.items.len);
                try nodes.append(alloc, .{ .split = .{
                    .layout = switch (split.layout) {
                        .horizontal => .horizontal,
                        .vertical => .vertical,
                    },
                    .ratio = @floatCast(split.ratio),
                    .left = left.?,
                    .right = right.?,
                } });
                break :split idx;
            }
            break :split left orelse right;
        },
    };
}

fn findSurface(leaves: []const *Surface, surface: *Surface) ?usize {
    for (leaves, 0..) |s, i| {
        if (s == surface) return i;
    }
    return null;
}

fn hasOtherWindow(app: *Application, exclude: *Window) bool {
    var list: ?*glib.List = @as(?*glib.List, app.as(gtk.Application).getWindows());
    while (list) |node| : (list = node.f_next) {
        const data = node.f_data orelse continue;
        const gtk_window: *gtk.Window = @ptrCast(@alignCast(data));
        if (gtk_window == exclude.as(gtk.Window)) continue;
        const win = gobject.ext.cast(Window, gtk_window) orelse continue;
        if (win.isQuickTerminal()) continue;
        return true;
    }
    return false;
}

fn windowCount(app: *Application) usize {
    var count: usize = 0;
    var list: ?*glib.List = @as(?*glib.List, app.as(gtk.Application).getWindows());
    while (list) |node| : (list = node.f_next) {
        const data = node.f_data orelse continue;
        const gtk_window: *gtk.Window = @ptrCast(@alignCast(data));
        const win = gobject.ext.cast(Window, gtk_window) orelse continue;
        if (win.isQuickTerminal()) continue;
        count += 1;
    }
    return count;
}
