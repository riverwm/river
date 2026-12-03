// SPDX-FileCopyrightText: © 2026 The River Developers
// SPDX-License-Identifier: GPL-3.0-only

const Workspace = @This();

const std = @import("std");
const assert = std.debug.assert;
const mem = std.mem;
const wl = @import("wayland").server.wl;
const wlr = @import("wlroots");
const river = @import("wayland").server.river;
const ext = @import("wayland").server.ext;

const server = &@import("main.zig").server;
const util = @import("util.zig");

const WorkspaceGroup = @import("WorkspaceGroup.zig");
const WorkspaceManager = @import("WorkspaceManager.zig");

const log = std.log.scoped(.wm);

comptime {
    assert(std.meta.eql(
        @typeInfo(river.WorkspaceV1.Capabilities),
        @typeInfo(ext.WorkspaceHandleV1.WorkspaceCapabilities),
    ));
}

pub const Ext = struct {
    pub const Request = union(enum) {
        activate,
        deactivate,
        assign: WorkspaceGroup.Ref,
        remove,
    };
    manager_ext: *WorkspaceManager.Ext,
    workspace: *Workspace,
    object: *ext.WorkspaceHandleV1,
    requests: std.ArrayList(Request),
    /// Workspace.exts
    link: wl.list.Link,
    /// WorkspaceManager.Ext.workspaces
    link_ext: wl.list.Link,

    pub fn destroy(workspace_ext: *Ext) void {
        workspace_ext.workspace.group.getExt(workspace_ext.manager_ext).?.object.sendWorkspaceLeave(workspace_ext.object);
        workspace_ext.object.sendRemoved();
        workspace_ext.object.setHandler(?*anyopaque, handleRequestExtInert, null, null);
        workspace_ext.link.remove();
        workspace_ext.link_ext.remove();
        workspace_ext.requests.deinit(util.gpa);
        util.gpa.destroy(workspace_ext);
    }
};

object: *river.WorkspaceV1,
exts: wl.list.Head(Ext, .link),

group: *WorkspaceGroup,

/// Requests commited by ext-workspace-v1 clients that have not yet been sent to the window manager.
scheduled: struct {
    requests: std.ArrayList(Ext.Request),
},
/// State requested by the window manager
requested: struct {
    identifier: ?[:0]const u8,
    name: [:0]const u8,
    capabilities: river.WorkspaceV1.Capabilities,
    coordinates: []u32,
    state: river.WorkspaceV1.State,
},

/// WorkspaceGroup.workspaces
link: wl.list.Link,

pub fn create(
    group: *WorkspaceGroup,
    client: *wl.Client,
    version: u32,
    id: u32,
    identifier: ?[*:0]const u8,
    name: [*:0]const u8,
    capabilities: river.WorkspaceV1.Capabilities,
) !void {
    const workspace = try util.gpa.create(Workspace);
    errdefer util.gpa.destroy(workspace);
    const identifier_owned = if (identifier) |s| try util.gpa.dupeSentinel(u8, mem.sliceTo(s, 0), 0) else null;
    errdefer if (identifier_owned) |s| util.gpa.free(s);
    const name_owned = try util.gpa.dupeSentinel(u8, mem.sliceTo(name, 0), 0);
    errdefer util.gpa.free(name_owned);
    const object = try river.WorkspaceV1.create(client, version, id);
    workspace.* = .{
        .object = object,
        .exts = undefined,
        .group = group,
        .scheduled = .{ .requests = .empty },
        .requested = .{
            .identifier = identifier_owned,
            .name = name_owned,
            .capabilities = capabilities,
            .coordinates = &.{},
            .state = .{},
        },
        .link = undefined,
    };
    errdefer comptime unreachable;
    workspace.exts.init();
    group.workspaces.append(workspace);
    {
        var it = server.workspace_manager.exts.iterator(.forward);
        while (it.next()) |manager_ext| {
            workspace.createExt(manager_ext) catch {
                log.err("out of memory", .{});
                manager_ext.object.postNoMemory();
                return;
            };
        }
    }
    object.setHandler(*Workspace, handleRequest, handleDestroy, workspace);
}

pub fn createExt(workspace: *Workspace, manager_ext: *WorkspaceManager.Ext) !void {
    const workspace_ext = try util.gpa.create(Workspace.Ext);
    errdefer util.gpa.destroy(workspace_ext);
    const group_ext = workspace.group.getExt(manager_ext).?;
    workspace_ext.* = .{
        .manager_ext = manager_ext,
        .workspace = workspace,
        .object = try ext.WorkspaceHandleV1.create(
            manager_ext.object.getClient(),
            manager_ext.object.getVersion(),
            0,
        ),
        .requests = .empty,
        .link = undefined,
        .link_ext = undefined,
    };
    errdefer comptime unreachable;
    workspace.exts.append(workspace_ext);
    manager_ext.workspaces.append(workspace_ext);

    manager_ext.object.sendWorkspace(workspace_ext.object);
    if (workspace.requested.identifier) |id| workspace_ext.object.sendId(id);
    workspace_ext.object.sendName(workspace.requested.name);
    workspace_ext.object.sendCapabilities(@bitCast(workspace.requested.capabilities));
    if (workspace.requested.coordinates.len > 0) {
        var coordinates: wl.Array = .{
            .size = workspace.requested.coordinates.len * @sizeOf(u32),
            .alloc = workspace.requested.coordinates.len * @sizeOf(u32),
            .data = workspace.requested.coordinates.ptr,
        };
        workspace_ext.object.sendCoordinates(&coordinates);
    }
    workspace_ext.object.sendState(.{
        .active = workspace.requested.state.active,
        .urgent = workspace.requested.state.urgent,
        .hidden = workspace.requested.state.hidden,
    });
    group_ext.object.sendWorkspaceEnter(workspace_ext.object);

    workspace_ext.object.setHandler(*Workspace.Ext, handleRequestExt, handleDestroyExt, workspace_ext);
}

pub fn destroy(workspace: *Workspace) void {
    workspace.object.setHandler(?*anyopaque, handleRequestInert, null, null);
    while (workspace.exts.first()) |workspace_ext| workspace_ext.destroy();
    workspace.scheduled.requests.deinit(util.gpa);
    if (workspace.requested.identifier) |s| util.gpa.free(s);
    util.gpa.free(workspace.requested.name);
    workspace.link.remove();
    util.gpa.destroy(workspace);
}

fn handleDestroy(_: *river.WorkspaceV1, workspace: *Workspace) void {
    workspace.destroy();
}

fn handleRequestInert(
    object: *river.WorkspaceV1,
    request: river.WorkspaceV1.Request,
    _: ?*anyopaque,
) void {
    if (request == .destroy) object.destroy();
}

fn handleRequest(
    object: *river.WorkspaceV1,
    request: river.WorkspaceV1.Request,
    workspace: *Workspace,
) void {
    handleRequestFallible(object, request, workspace) catch |err| switch (err) {
        error.OutOfMemory => {
            log.err("out of memory", .{});
            object.postNoMemory();
            return;
        },
    };
}

fn handleRequestFallible(
    object: *river.WorkspaceV1,
    request: river.WorkspaceV1.Request,
    workspace: *Workspace,
) !void {
    switch (request) {
        .destroy => object.destroy(),
        .assign => |args| {
            if (!server.wm.ensureWindowing()) return;
            const old = workspace.group;
            const new: *WorkspaceGroup = @ptrCast(@alignCast(args.group.getUserData().?));
            var it = workspace.exts.iterator(.forward);
            while (it.next()) |workspace_ext| {
                old.getExt(workspace_ext.manager_ext).?.object.sendWorkspaceLeave(workspace_ext.object);
                new.getExt(workspace_ext.manager_ext).?.object.sendWorkspaceEnter(workspace_ext.object);
            }
            workspace.link.remove();
            new.workspaces.append(workspace);
            workspace.group = new;
        },
        .set_capabilities => |args| {
            if (!server.wm.ensureWindowing()) return;
            workspace.requested.capabilities = args.capabilities;
            var it = workspace.exts.iterator(.forward);
            while (it.next()) |workspace_ext| {
                workspace_ext.object.sendCapabilities(@bitCast(args.capabilities));
            }
        },
        .set_name => |args| {
            if (!server.wm.ensureWindowing()) return;
            const owned_name = try util.gpa.dupeSentinel(u8, mem.sliceTo(args.name, 0), 0);
            errdefer comptime unreachable;
            util.gpa.free(workspace.requested.name);
            workspace.requested.name = owned_name;
            var it = workspace.exts.iterator(.forward);
            while (it.next()) |workspace_ext| {
                workspace_ext.object.sendName(owned_name);
            }
        },
        .set_coordinates => |args| {
            if (!server.wm.ensureWindowing()) return;
            if (args.coordinates.size % @sizeOf(u32) != 0) {
                object.postError(.invalid_coordinates, "coordinates must be an array of 32-bit unsigned integers");
            }
            const owned_coordinates = try util.gpa.dupe(u32, args.coordinates.slice(u32));
            errdefer comptime unreachable;
            util.gpa.free(workspace.requested.coordinates);
            workspace.requested.coordinates = owned_coordinates;
            var it = workspace.exts.iterator(.forward);
            while (it.next()) |workspace_ext| {
                workspace_ext.object.sendCoordinates(args.coordinates);
            }
        },
        .set_state => |args| {
            if (!server.wm.ensureWindowing()) return;
            workspace.requested.state = args.state;
            var it = workspace.exts.iterator(.forward);
            while (it.next()) |workspace_ext| {
                workspace_ext.object.sendState(.{
                    .active = args.state.active,
                    .urgent = args.state.urgent,
                    .hidden = args.state.hidden,
                });
            }
        },
    }
}

fn handleDestroyExt(_: *ext.WorkspaceHandleV1, workspace_ext: *Workspace.Ext) void {
    workspace_ext.destroy();
}

fn handleRequestExtInert(
    object_ext: *ext.WorkspaceHandleV1,
    request: ext.WorkspaceHandleV1.Request,
    _: ?*anyopaque,
) void {
    if (request == .destroy) object_ext.destroy();
}

fn handleRequestExt(
    object_ext: *ext.WorkspaceHandleV1,
    request: ext.WorkspaceHandleV1.Request,
    workspace_ext: *Workspace.Ext,
) void {
    handleRequestExtFallible(object_ext, request, workspace_ext) catch |err| switch (err) {
        error.OutOfMemory => {
            log.err("out of memory", .{});
            object_ext.postNoMemory();
            return;
        },
    };
}

fn handleRequestExtFallible(
    object_ext: *ext.WorkspaceHandleV1,
    request: ext.WorkspaceHandleV1.Request,
    workspace_ext: *Workspace.Ext,
) !void {
    switch (request) {
        .destroy => object_ext.destroy(),
        .activate => try workspace_ext.requests.append(util.gpa, .activate),
        .deactivate => try workspace_ext.requests.append(util.gpa, .deactivate),
        .assign => |args| {
            // Note that the ext_workspace_group_handle_v1 object may be inert
            const group_ext: *WorkspaceGroup.Ext = @ptrCast(@alignCast(args.workspace_group.getUserData() orelse return));
            try workspace_ext.requests.append(util.gpa, .{ .assign = group_ext.group.ref });
        },
        .remove => try workspace_ext.requests.append(util.gpa, .remove),
    }
}

pub fn manageStart(workspace: *Workspace) void {
    for (workspace.scheduled.requests.items) |request| {
        switch (request) {
            .activate => workspace.object.sendActivateRequested(),
            .deactivate => workspace.object.sendDeactivateRequested(),
            .assign => |target_ref| {
                if (target_ref.get()) |target| {
                    workspace.object.sendAssignRequested(target.object);
                }
            },
            .remove => workspace.object.sendRemoveRequested(),
        }
    }
    workspace.scheduled.requests.clearRetainingCapacity();
}
