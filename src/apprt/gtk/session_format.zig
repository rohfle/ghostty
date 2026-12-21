//! On-disk session state format for GTK session restore.
//!
//! This module is intentionally free of GTK dependencies so it can be
//! unit-tested without a display.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const internal_os = @import("../../os/main.zig");
const global = @import("../../global.zig");

const log = std.log.scoped(.gtk_session);

pub const Layout = enum { horizontal, vertical };

pub const Node = struct {
    leaf: ?Leaf = null,
    split: ?Split = null,

    pub const Leaf = struct {
        cwd: ?[]const u8 = null,
    };

    pub const Split = struct {
        layout: Layout,
        ratio: f32,
        left: u32,
        right: u32,
    };
};

pub const Tab = struct {
    root: u32,
    focused_leaf: u32 = 0,
    zoomed_leaf: ?u32 = null,
    title_override: ?[]const u8 = null,
    color: ?i32 = null,
};

pub const Window = struct {
    tabs: []const Tab = &.{},
    focused_tab: u32 = 0,
    maximized: bool = false,
};

pub const State = struct {
    version: u32 = 1,
    nodes: []const Node = &.{},
    windows: []const Window = &.{},
};

/// Returns the path to the session state file. Caller owns the memory.
pub fn pathAlloc(alloc: Allocator) ![]const u8 {
    var environ_map = try global.environMap();
    defer environ_map.deinit();
    const state_dir = try internal_os.xdg.state(
        global.io(),
        alloc,
        &environ_map,
        .{ .subdir = "ghostty" },
    );
    defer alloc.free(state_dir);
    return try std.fs.path.join(alloc, &.{ state_dir, "session.json" });
}

/// Reads and validates the session state at `path`. Returns null if the
/// file does not exist. The returned state borrows from `alloc`; callers
/// should pass an arena.
pub fn load(alloc: Allocator, path: []const u8) !?State {
    const bytes = std.Io.Dir.cwd().readFileAlloc(
        global.io(),
        path,
        alloc,
        .unlimited,
    ) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };

    const state = try std.json.parseFromSliceLeaky(State, alloc, bytes, .{});
    if (state.version != 1) return error.UnsupportedVersion;
    try validate(alloc, state);
    return state;
}

/// Atomically writes the session state to `path`, creating parent
/// directories as needed.
pub fn save(alloc: Allocator, path: []const u8, state: *const State) !void {
    const parent = std.fs.path.dirname(path) orelse return error.InvalidPath;
    std.Io.Dir.cwd().createDirPath(global.io(), parent) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };

    const bytes = try std.json.Stringify.valueAlloc(alloc, state.*, .{
        .emit_null_optional_fields = false,
    });
    const tmp_path = try std.fmt.allocPrint(alloc, "{s}.tmp", .{path});

    const file = std.Io.Dir.createFileAbsolute(global.io(), tmp_path, .{
        .truncate = true,
        .permissions = if (builtin.target.os.tag != .windows and std.posix.mode_t != u0)
            .fromMode(0o600)
        else
            .default_file,
    }) catch |err| return err;
    file.writeStreamingAll(global.io(), bytes) catch |err| {
        file.close(global.io());
        std.Io.Dir.deleteFileAbsolute(global.io(), tmp_path) catch {};
        return err;
    };
    file.close(global.io());

    std.Io.Dir.renameAbsolute(tmp_path, path, global.io()) catch |err| {
        std.Io.Dir.deleteFileAbsolute(global.io(), tmp_path) catch {};
        return err;
    };
}

fn validate(alloc: Allocator, state: State) !void {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    const nodes = state.nodes;
    for (nodes, 0..) |node, i| {
        _ = i;
        if ((node.leaf != null) == (node.split != null)) return error.InvalidSession;
        const split = node.split orelse continue;
        if (!std.math.isFinite(split.ratio) or split.ratio < 0 or split.ratio > 1) {
            return error.InvalidSession;
        }
        if (split.left >= nodes.len or split.right >= nodes.len) {
            return error.InvalidSession;
        }
    }

    // Detect cycles anywhere in the split graph (including unreachable
    // nodes) using an iterative three-color DFS.
    const color = try a.alloc(u8, nodes.len);
    @memset(color, 0);
    const Entry = struct { idx: u32, exit: bool };
    var stack: std.ArrayList(Entry) = .empty;
    defer stack.deinit(a);
    for (0..nodes.len) |start| {
        if (color[start] != 0) continue;
        try stack.append(a, .{ .idx = @intCast(start), .exit = false });
        while (stack.pop()) |entry| {
            if (entry.exit) {
                color[entry.idx] = 2;
                continue;
            }
            if (color[entry.idx] == 2) continue;
            if (color[entry.idx] == 1) return error.InvalidSession;
            color[entry.idx] = 1;
            try stack.append(a, .{ .idx = entry.idx, .exit = true });
            if (nodes[entry.idx].split) |split| {
                try stack.append(a, .{ .idx = split.left, .exit = false });
                try stack.append(a, .{ .idx = split.right, .exit = false });
            }
        }
    }

    // Each node may be reachable from at most one tab root.
    const used = try a.alloc(bool, nodes.len);
    @memset(used, false);
    var walk: std.ArrayList(u32) = .empty;
    defer walk.deinit(a);

    for (state.windows) |window| {
        for (window.tabs) |tab| {
            if (tab.root >= nodes.len) return error.InvalidSession;
            walk.clearRetainingCapacity();
            try walk.append(a, tab.root);
            var leaf_count: u32 = 0;
            while (walk.pop()) |idx| {
                if (used[idx]) return error.InvalidSession;
                used[idx] = true;
                const node = nodes[idx];
                if (node.leaf != null) {
                    leaf_count += 1;
                } else if (node.split) |split| {
                    try walk.append(a, split.left);
                    try walk.append(a, split.right);
                }
            }
            if (leaf_count == 0) return error.InvalidSession;
            if (tab.focused_leaf >= leaf_count) return error.InvalidSession;
            if (tab.zoomed_leaf) |z| {
                if (z >= leaf_count) return error.InvalidSession;
            }
        }
    }
}

test "session format roundtrip" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const state: State = .{
        .nodes = &.{
            .{ .split = .{
                .layout = .horizontal,
                .ratio = 0.25,
                .left = 1,
                .right = 2,
            } },
            .{ .leaf = .{ .cwd = "/tmp/one" } },
            .{ .leaf = .{ .cwd = null } },
        },
        .windows = &.{
            .{
                .maximized = true,
                .focused_tab = 0,
                .tabs = &.{
                    .{
                        .root = 0,
                        .focused_leaf = 1,
                        .zoomed_leaf = 1,
                        .title_override = "build",
                        .color = 2,
                    },
                },
            },
        },
    };

    const bytes = try std.json.Stringify.valueAlloc(alloc, state, .{
        .emit_null_optional_fields = false,
    });
    defer alloc.free(bytes);

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const parsed = try std.json.parseFromSliceLeaky(State, a, bytes, .{});
    try testing.expectEqual(@as(u32, 1), parsed.version);
    try testing.expectEqual(@as(usize, 3), parsed.nodes.len);
    try testing.expectEqual(Layout.horizontal, parsed.nodes[0].split.?.layout);
    try testing.expectEqual(@as(f32, 0.25), parsed.nodes[0].split.?.ratio);
    try testing.expectEqualStrings("/tmp/one", parsed.nodes[1].leaf.?.cwd.?);
    try testing.expect(parsed.nodes[2].leaf.?.cwd == null);
    try testing.expectEqual(@as(usize, 1), parsed.windows.len);
    try testing.expect(parsed.windows[0].maximized);
    try testing.expectEqual(@as(u32, 0), parsed.windows[0].focused_tab);
    const tab = parsed.windows[0].tabs[0];
    try testing.expectEqual(@as(u32, 0), tab.root);
    try testing.expectEqual(@as(u32, 1), tab.focused_leaf);
    try testing.expectEqual(@as(?u32, 1), tab.zoomed_leaf);
    try testing.expectEqualStrings("build", tab.title_override.?);
    try testing.expectEqual(@as(?i32, 2), tab.color);
}

test "session format save and load" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(testing.io, &buf);
    const path = try std.fs.path.join(alloc, &.{
        buf[0..dir_len],
        "state",
        "session.json",
    });
    defer alloc.free(path);

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const state: State = .{
        .nodes = &.{
            .{ .split = .{
                .layout = .vertical,
                .ratio = 0.5,
                .left = 1,
                .right = 2,
            } },
            .{ .leaf = .{ .cwd = "/tmp/one" } },
            .{ .leaf = .{ .cwd = "/tmp/two" } },
        },
        .windows = &.{
            .{
                .tabs = &.{
                    .{
                        .root = 0,
                        .focused_leaf = 1,
                        .title_override = "build",
                        .color = 2,
                    },
                },
            },
        },
    };

    try save(a, path, &state);

    const loaded = (try load(a, path)).?;
    try testing.expectEqual(@as(usize, 1), loaded.windows.len);
    try testing.expectEqual(@as(usize, 1), loaded.windows[0].tabs.len);
    try testing.expectEqual(Layout.vertical, loaded.nodes[0].split.?.layout);
    try testing.expectEqual(@as(f32, 0.5), loaded.nodes[0].split.?.ratio);
    try testing.expectEqualStrings("/tmp/two", loaded.nodes[2].leaf.?.cwd.?);
    const tab = loaded.windows[0].tabs[0];
    try testing.expectEqual(@as(u32, 1), tab.focused_leaf);
    try testing.expectEqualStrings("build", tab.title_override.?);
    try testing.expectEqual(@as(?i32, 2), tab.color);

    // save creates the file with owner-only permissions.
    if (builtin.target.os.tag != .windows and std.posix.mode_t != u0) {
        const stat = try std.Io.Dir.cwd().statFile(
            testing.io,
            path,
            .{},
        );
        try testing.expectEqual(@as(u32, 0o600), stat.permissions.toMode() & 0o777);
    }
}

test "session format missing file returns null" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(testing.io, &buf);
    const path = try std.fs.path.join(testing.allocator, &.{
        buf[0..dir_len],
        "missing.json",
    });
    defer testing.allocator.free(path);

    try testing.expect((try load(testing.allocator, path)) == null);
}

test "session format malformed json" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(testing.io, &buf);
    const path = try std.fs.path.join(testing.allocator, &.{
        buf[0..dir_len],
        "bad.json",
    });
    defer testing.allocator.free(path);

    try std.Io.Dir.cwd().writeFile(testing.io, .{
        .sub_path = path,
        .data = "{ not json",
    });

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    if (load(arena.allocator(), path)) |_| {
        return error.TestUnexpectedResult;
    } else |_| {}
}

test "session format unsupported version" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(testing.io, &buf);
    const path = try std.fs.path.join(testing.allocator, &.{
        buf[0..dir_len],
        "v2.json",
    });
    defer testing.allocator.free(path);

    try std.Io.Dir.cwd().writeFile(testing.io, .{
        .sub_path = path,
        .data = \\{"version":2,"nodes":[],"windows":[]}
        ,
    });

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(
        error.UnsupportedVersion,
        load(arena.allocator(), path),
    );
}

test "session format invalid node index" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(testing.io, &buf);
    const path = try std.fs.path.join(testing.allocator, &.{
        buf[0..dir_len],
        "badidx.json",
    });
    defer testing.allocator.free(path);

    try std.Io.Dir.cwd().writeFile(testing.io, .{
        .sub_path = path,
        .data = \\{"version":1,"nodes":[{"split":{"layout":"horizontal","ratio":0.5,"left":1,"right":9}}],"windows":[]}
        ,
    });

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(
        error.InvalidSession,
        load(arena.allocator(), path),
    );
}

test "session format cycle" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(testing.io, &buf);
    const path = try std.fs.path.join(testing.allocator, &.{
        buf[0..dir_len],
        "cycle.json",
    });
    defer testing.allocator.free(path);

    try std.Io.Dir.cwd().writeFile(testing.io, .{
        .sub_path = path,
        .data = \\{"version":1,"nodes":[{"split":{"layout":"horizontal","ratio":0.5,"left":1,"right":1}},{"leaf":{"cwd":null}}],"windows":[{"tabs":[{"root":0}]}]}
        ,
    });

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(
        error.InvalidSession,
        load(arena.allocator(), path),
    );
}

test "session format shared child rejected" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(testing.io, &buf);
    const path = try std.fs.path.join(testing.allocator, &.{
        buf[0..dir_len],
        "shared.json",
    });
    defer testing.allocator.free(path);

    // Node 1 (leaf) is referenced by two separate tab roots.
    try std.Io.Dir.cwd().writeFile(testing.io, .{
        .sub_path = path,
        .data = \\{"version":1,"nodes":[{"leaf":{"cwd":null}}],"windows":[{"tabs":[{"root":0},{"root":0}]}]}
        ,
    });

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(
        error.InvalidSession,
        load(arena.allocator(), path),
    );
}

test "session format focused leaf out of range" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(testing.io, &buf);
    const path = try std.fs.path.join(testing.allocator, &.{
        buf[0..dir_len],
        "focused.json",
    });
    defer testing.allocator.free(path);

    try std.Io.Dir.cwd().writeFile(testing.io, .{
        .sub_path = path,
        .data = \\{"version":1,"nodes":[{"leaf":{"cwd":null}}],"windows":[{"tabs":[{"root":0,"focused_leaf":1}]}]}
        ,
    });

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(
        error.InvalidSession,
        load(arena.allocator(), path),
    );
}
