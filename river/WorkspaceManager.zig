// SPDX-FileCopyrightText: © 2026 The River Developers
// SPDX-License-Identifier: GPL-3.0-only

const WorkspaceManager = @This();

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
const WorkspaceGroup = @import("WorkspaceGroup.zig");
const Workspace = @import("Workspace.zig");

const log = std.log.scoped(.wm);

pub const Ext = struct {
    object: *ext.WorkspaceManagerV1,
    groups: wl.list.Head(WorkspaceGroup.Ext, .link_ext),
    workspaces: wl.list.Head(Workspace.Ext, .link_ext),
    /// WorkspaceManager.exts
    link: wl.list.Link,

    fn destroy(manager_ext: *Ext) void {
        while (manager_ext.workspaces.first()) |workspace_ext| workspace_ext.destroy();
        while (manager_ext.groups.first()) |group_ext| group_ext.destroy();
        manager_ext.link.remove();
    }
};

global: *wl.Global,
/// Object bound by the active window manager, if any.
object: ?*river.WorkspaceManagerV1,

global_ext: *wl.Global,
exts: wl.list.Head(Ext, .link),

groups: SlotMap(*WorkspaceGroup),

pub fn init(manager: *WorkspaceManager) !void {
    manager.* = .{
        .global = try wl.Global.create(server.wl_server, river.WorkspaceManagerV1, 1, *WorkspaceManager, manager, bind),
        .global_ext = try wl.Global.create(server.wl_server, ext.WorkspaceManagerV1, 1, *WorkspaceManager, manager, bindExt),
        .groups = .empty,
        .object = null,
        .exts = undefined,
    };
    manager.exts.init();
}

pub fn deinit(manager: *WorkspaceManager) void {
    assert(manager.groups.count == 0);
    assert(manager.exts.empty());
    manager.global.destroy();
    manager.global_ext.destroy();
}

pub fn makeInert(manager: *WorkspaceManager) void {
    if (manager.object) |object| {
        object.setHandler(?*anyopaque, handleRequestInert, null, null);
        manager.object = null;
    }
    {
        var it = manager.groups.iterator();
        while (it.next()) |group| group.destroy();
    }
    if (server.wm.state != .manage) {
        var it = manager.exts.iterator(.forward);
        while (it.next()) |manager_ext| manager_ext.object.sendDone();
    }
}

fn bind(client: *wl.Client, manager: *WorkspaceManager, version: u32, id: u32) void {
    bindFallible(client, manager, version, id) catch |err| switch (err) {
        error.ResourceCreateFailed => {
            client.postNoMemory();
            log.err("out of memory", .{});
            return;
        },
        error.NotActiveWm => {
            log.info("river_workspace_manager_v1 bound by non-active window manager, ignoring", .{});
            return;
        },
        error.AlreadyBound => {
            log.info("river_workspace_manager_v1 already bound by active window manager, ignoring", .{});
            return;
        },
    };
}

fn bindFallible(client: *wl.Client, manager: *WorkspaceManager, version: u32, id: u32) !void {
    const object = try river.WorkspaceManagerV1.create(client, version, id);
    object.setHandler(?*anyopaque, handleRequestInert, null, null);

    const wm_v1 = server.wm.object orelse return error.NotActiveWm;
    if (wm_v1.getClient() != client) return error.NotActiveWm;

    if (manager.object != null) return error.AlreadyBound;

    manager.object = object;

    object.setHandler(*WorkspaceManager, handleRequest, handleDestroy, manager);
}

fn handleDestroy(_: *river.WorkspaceManagerV1, manager: *WorkspaceManager) void {
    manager.object = null;
}

fn handleRequestInert(
    object: *river.WorkspaceManagerV1,
    request: river.WorkspaceManagerV1.Request,
    _: ?*anyopaque,
) void {
    if (request == .destroy) object.destroy();
}

fn handleRequest(
    object: *river.WorkspaceManagerV1,
    request: river.WorkspaceManagerV1.Request,
    _: *WorkspaceManager,
) void {
    switch (request) {
        .destroy => object.destroy(),
        .create_workspace_group => |args| {
            WorkspaceGroup.create(
                object.getClient(),
                object.getVersion(),
                args.id,
                args.capabilities,
            ) catch {
                object.postNoMemory();
                log.err("out of memory", .{});
                return;
            };
        },
    }
}

fn bindExt(client: *wl.Client, manager: *WorkspaceManager, version: u32, id: u32) void {
    manager.createExt(client, version, id) catch {
        client.postNoMemory();
        log.err("out of memory", .{});
        return;
    };
}

fn createExt(manager: *WorkspaceManager, client: *wl.Client, version: u32, id: u32) !void {
    const manager_ext = try util.gpa.create(WorkspaceManager.Ext);
    errdefer util.gpa.destroy(manager_ext);
    manager_ext.* = .{
        .object = try ext.WorkspaceManagerV1.create(client, version, id),
        .groups = undefined,
        .workspaces = undefined,
        .link = undefined,
    };
    manager_ext.groups.init();
    manager_ext.workspaces.init();
    manager.exts.append(manager_ext);
    manager_ext.object.setHandler(*WorkspaceManager.Ext, handleRequestExt, handleDestroyExt, manager_ext);
    {
        var group_it = manager.groups.iterator();
        while (group_it.next()) |group| {
            try group.createExt(manager_ext);
            var workspace_it = group.workspaces.iterator(.forward);
            while (workspace_it.next()) |workspace| {
                try workspace.createExt(manager_ext);
            }
        }
    }
}

fn handleDestroyExt(_: *ext.WorkspaceManagerV1, manager_ext: *WorkspaceManager.Ext) void {
    manager_ext.destroy();
}

fn handleRequestExt(
    object_ext: *ext.WorkspaceManagerV1,
    request: ext.WorkspaceManagerV1.Request,
    manager_ext: *WorkspaceManager.Ext,
) void {
    handleRequestExtFallible(object_ext, request, manager_ext) catch |err| switch (err) {
        error.OutOfMemory => {
            log.err("out of memory", .{});
            object_ext.postNoMemory();
            return;
        },
    };
}

fn handleRequestExtFallible(
    object_ext: *ext.WorkspaceManagerV1,
    request: ext.WorkspaceManagerV1.Request,
    manager_ext: *WorkspaceManager.Ext,
) !void {
    switch (request) {
        .stop => object_ext.destroySendFinished(),
        .commit => {
            {
                var it = manager_ext.groups.iterator(.forward);
                while (it.next()) |group_ext| {
                    try group_ext.group.scheduled.create_workspace_requests.appendSlice(util.gpa, group_ext.create_workspace_requests.items);
                    group_ext.create_workspace_requests.clearRetainingCapacity();
                }
            }
            {
                var it = manager_ext.workspaces.iterator(.forward);
                while (it.next()) |workspace_ext| {
                    try workspace_ext.workspace.scheduled.requests.appendSlice(util.gpa, workspace_ext.requests.items);
                    workspace_ext.requests.clearRetainingCapacity();
                }
            }
            server.wm.dirtyWindowing();
        },
    }
}

pub fn handleOutputBind(manager: *WorkspaceManager, output: *Output, wl_output: *wl.Output) void {
    var manager_it = manager.exts.iterator(.forward);
    while (manager_it.next()) |manager_ext| {
        if (manager_ext.object.getClient() == wl_output.getClient()) {
            var group_it = manager_ext.groups.iterator(.forward);
            while (group_it.next()) |group_ext| {
                if (group_ext.group.requested.outputs.contains(output.ref)) {
                    group_ext.object.sendOutputEnter(wl_output);
                }
            }
            // If a manage sequence is in progress the done event will be sent by manageFinish().
            if (server.wm.state != .manage) {
                manager_ext.object.sendDone();
            }
        }
    }
}

pub fn manageStart(manager: *WorkspaceManager) void {
    var it = manager.groups.iterator();
    while (it.next()) |group| group.manageStart();
}

pub fn manageFinish(manager: *WorkspaceManager) void {
    // State requested by the window manager is sent directly to the
    // ext-workspace-v1 clients as it is processed. All that is left to do at
    // the end of the manage sequence is to send the done event.
    var it = manager.exts.iterator(.forward);
    while (it.next()) |manager_ext| manager_ext.object.sendDone();
}
