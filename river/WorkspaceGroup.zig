// SPDX-FileCopyrightText: © 2026 The River Developers
// SPDX-License-Identifier: GPL-3.0-only

const WorkspaceGroup = @This();

const std = @import("std");
const assert = std.debug.assert;
const wl = @import("wayland").server.wl;
const wlr = @import("wlroots");
const river = @import("wayland").server.river;
const ext = @import("wayland").server.ext;
const SlotMap = @import("slotmap").SlotMap;

const server = &@import("main.zig").server;
const util = @import("util.zig");

const Output = @import("Output.zig");
const Workspace = @import("Workspace.zig");
const WorkspaceManager = @import("WorkspaceManager.zig");

const log = std.log.scoped(.wm);

comptime {
    assert(std.meta.eql(
        @typeInfo(river.WorkspaceGroupV1.Capabilities),
        @typeInfo(ext.WorkspaceGroupHandleV1.GroupCapabilities),
    ));
}

const OutputSet = std.array_hash_map.Auto(Output.Ref, void);

pub const Ext = struct {
    group: *WorkspaceGroup,
    object: *ext.WorkspaceGroupHandleV1,
    /// Item is the requested workspace name
    create_workspace_requests: std.ArrayList([:0]const u8),
    /// WorkspaceGroup.exts
    link: wl.list.Link,
    /// WorkspaceManager.Ext.groups
    link_ext: wl.list.Link,

    pub fn destroy(group_ext: *Ext) void {
        group_ext.object.sendRemoved();
        group_ext.object.setHandler(?*anyopaque, handleRequestExtInert, null, null);
        for (group_ext.create_workspace_requests.items) |name| util.gpa.free(name);
        group_ext.create_workspace_requests.deinit(util.gpa);
        group_ext.link.remove();
        group_ext.link_ext.remove();
        util.gpa.destroy(group_ext);
    }
};

pub const Ref = packed struct {
    key: SlotMap(*WorkspaceGroup).Key,

    pub fn get(ref: Ref) ?*WorkspaceGroup {
        return server.workspace_manager.groups.get(ref.key);
    }
};

ref: Ref,

object: *river.WorkspaceGroupV1,
exts: wl.list.Head(Ext, .link),

/// Requests commited by ext-workspace-v1 clients that have not yet been sent to the window manager.
scheduled: struct {
    /// Item is the requested workspace name
    create_workspace_requests: std.ArrayList([:0]const u8),
},

requested: struct {
    capabilities: river.WorkspaceGroupV1.Capabilities,
    outputs: OutputSet,
},

workspaces: wl.list.Head(Workspace, .link),

pub fn create(
    client: *wl.Client,
    version: u32,
    id: u32,
    capabilities: river.WorkspaceGroupV1.Capabilities,
) !void {
    const group = try util.gpa.create(WorkspaceGroup);
    errdefer util.gpa.destroy(group);
    const object = try river.WorkspaceGroupV1.create(client, version, id);

    const key = try server.workspace_manager.groups.put(util.gpa, group);
    errdefer comptime unreachable;

    group.* = .{
        .ref = .{ .key = key },
        .object = object,
        .exts = undefined,
        .scheduled = .{ .create_workspace_requests = .empty },
        .requested = .{
            .capabilities = capabilities,
            .outputs = .empty,
        },
        .workspaces = undefined,
    };
    group.exts.init();
    group.workspaces.init();
    {
        var it = server.workspace_manager.exts.iterator(.forward);
        while (it.next()) |manager_ext| {
            group.createExt(manager_ext) catch {
                log.err("out of memory", .{});
                manager_ext.object.postNoMemory();
                return;
            };
        }
    }
    object.setHandler(*WorkspaceGroup, handleRequest, handleDestroy, group);
}

pub fn createExt(group: *WorkspaceGroup, manager_ext: *WorkspaceManager.Ext) !void {
    const group_ext = try util.gpa.create(WorkspaceGroup.Ext);
    errdefer util.gpa.destroy(group_ext);
    group_ext.* = .{
        .group = group,
        .object = try ext.WorkspaceGroupHandleV1.create(
            manager_ext.object.getClient(),
            manager_ext.object.getVersion(),
            0,
        ),
        .create_workspace_requests = .empty,
        .link = undefined,
        .link_ext = undefined,
    };
    errdefer comptime unreachable;
    group.exts.append(group_ext);
    manager_ext.groups.append(group_ext);
    manager_ext.object.sendWorkspaceGroup(group_ext.object);
    group_ext.object.sendCapabilities(@bitCast(group.requested.capabilities));
    for (group.requested.outputs.keys()) |output_ref| {
        if (output_ref.get()) |output| {
            if (output.wlr_output) |wlr_output| {
                var wl_output_it = wlr_output.resources.iterator(.forward);
                while (wl_output_it.next()) |wl_output| {
                    if (wl_output.getClient() == group_ext.object.getClient()) {
                        group_ext.object.sendOutputEnter(wl_output);
                    }
                }
            }
        }
    }
    group_ext.object.setHandler(*WorkspaceGroup.Ext, handleRequestExt, handleDestroyExt, group_ext);
}

pub fn getExt(group: *WorkspaceGroup, manager_ext: *WorkspaceManager.Ext) ?*WorkspaceGroup.Ext {
    var it = manager_ext.groups.iterator(.forward);
    while (it.next()) |group_ext| {
        if (group_ext.group == group) {
            return group_ext;
        }
    }
    return null;
}

pub fn destroy(group: *WorkspaceGroup) void {
    group.object.setHandler(?*anyopaque, handleRequestInert, null, null);
    while (group.workspaces.first()) |workspace| workspace.destroy();
    while (group.exts.first()) |group_ext| group_ext.destroy();
    for (group.scheduled.create_workspace_requests.items) |name| util.gpa.free(name);
    group.scheduled.create_workspace_requests.deinit(util.gpa);
    server.workspace_manager.groups.remove(group.ref.key);
    util.gpa.destroy(group);
}

fn handleDestroy(_: *river.WorkspaceGroupV1, group: *WorkspaceGroup) void {
    group.destroy();
}

fn handleRequestInert(
    object: *river.WorkspaceGroupV1,
    request: river.WorkspaceGroupV1.Request,
    _: ?*anyopaque,
) void {
    if (request == .destroy) object.destroy();
}

fn handleRequest(
    object: *river.WorkspaceGroupV1,
    request: river.WorkspaceGroupV1.Request,
    group: *WorkspaceGroup,
) void {
    handleRequestFallible(object, request, group) catch |err| switch (err) {
        error.OutOfMemory => {
            log.err("out of memory", .{});
            object.postNoMemory();
        },
    };
}

fn handleRequestFallible(
    object: *river.WorkspaceGroupV1,
    request: river.WorkspaceGroupV1.Request,
    group: *WorkspaceGroup,
) !void {
    switch (request) {
        .destroy => object.destroy(),
        .set_capabilities => |args| {
            if (!server.wm.ensureWindowing()) return;
            group.requested.capabilities = args.capabilities;
            var it = group.exts.iterator(.forward);
            while (it.next()) |group_ext| {
                group_ext.object.sendCapabilities(@bitCast(args.capabilities));
            }
        },
        .output_add => |args| {
            if (!server.wm.ensureWindowing()) return;
            const output: *Output = @ptrCast(@alignCast(args.output.getUserData() orelse return));
            try group.requested.outputs.put(util.gpa, output.ref, {});
            if (output.wlr_output) |wlr_output| {
                var it = group.exts.iterator(.forward);
                while (it.next()) |group_ext| {
                    var wl_output_it = wlr_output.resources.iterator(.forward);
                    while (wl_output_it.next()) |wl_output| {
                        if (wl_output.getClient() == group_ext.object.getClient()) {
                            group_ext.object.sendOutputEnter(wl_output);
                        }
                    }
                }
            }
        },
        .output_remove => |args| {
            if (!server.wm.ensureWindowing()) return;
            const output: *Output = @ptrCast(@alignCast(args.output.getUserData() orelse return));
            if (!group.requested.outputs.swapRemove(output.ref)) return;
            if (output.wlr_output) |wlr_output| {
                var it = group.exts.iterator(.forward);
                while (it.next()) |group_ext| {
                    var wl_output_it = wlr_output.resources.iterator(.forward);
                    while (wl_output_it.next()) |wl_output| {
                        if (wl_output.getClient() == group_ext.object.getClient()) {
                            group_ext.object.sendOutputLeave(wl_output);
                        }
                    }
                }
            }
        },
        .create_workspace => |args| {
            if (!server.wm.ensureWindowing()) return;
            Workspace.create(
                group,
                object.getClient(),
                object.getVersion(),
                args.id,
                args.identifier,
                args.name,
                args.capabilities,
            ) catch {
                object.postNoMemory();
                log.err("out of memory", .{});
                return;
            };
        },
    }
}

fn handleDestroyExt(_: *ext.WorkspaceGroupHandleV1, group_ext: *WorkspaceGroup.Ext) void {
    group_ext.destroy();
}

fn handleRequestExtInert(
    object_ext: *ext.WorkspaceGroupHandleV1,
    request: ext.WorkspaceGroupHandleV1.Request,
    _: ?*anyopaque,
) void {
    if (request == .destroy) object_ext.destroy();
}

fn handleRequestExt(
    object_ext: *ext.WorkspaceGroupHandleV1,
    request: ext.WorkspaceGroupHandleV1.Request,
    group_ext: *WorkspaceGroup.Ext,
) void {
    handleRequestExtFallible(object_ext, request, group_ext) catch |err| switch (err) {
        error.OutOfMemory => {
            log.err("out of memory", .{});
            object_ext.postNoMemory();
        },
    };
}
fn handleRequestExtFallible(
    object_ext: *ext.WorkspaceGroupHandleV1,
    request: ext.WorkspaceGroupHandleV1.Request,
    group_ext: *WorkspaceGroup.Ext,
) !void {
    switch (request) {
        .destroy => object_ext.destroy(),
        .create_workspace => |args| {
            const name = try util.gpa.dupeSentinel(u8, std.mem.sliceTo(args.workspace, 0), 0);
            try group_ext.create_workspace_requests.append(util.gpa, name);
        },
    }
}

pub fn manageStart(group: *WorkspaceGroup) void {
    for (group.scheduled.create_workspace_requests.items) |name| {
        group.object.sendCreateWorkspaceRequested(name);
        util.gpa.free(name);
    }
    group.scheduled.create_workspace_requests.clearRetainingCapacity();
    {
        var it = group.workspaces.iterator(.forward);
        while (it.next()) |workspace| workspace.manageStart();
    }
    // Clean up stale references to removed outputs to avoid unbounded growth of the hash map.
    {
        var i: usize = 0;
        while (i < group.requested.outputs.count()) {
            if (group.requested.outputs.keys()[i].get() == null) {
                group.requested.outputs.swapRemoveAt(i);
            } else {
                i += 1;
            }
        }
    }
}
