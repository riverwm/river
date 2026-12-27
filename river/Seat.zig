// SPDX-FileCopyrightText: © 2020 The River Developers
// SPDX-License-Identifier: GPL-3.0-only

const Seat = @This();

const build_options = @import("build_options");
const std = @import("std");
const assert = std.debug.assert;
const math = std.math;
const wlr = @import("wlroots");
const wayland = @import("wayland");
const wl = wayland.server.wl;
const river = wayland.server.river;
const ext = wayland.server.ext;
const xkb = @import("xkbcommon");

const server = &@import("main.zig").server;
const util = @import("util.zig");

const Cursor = @import("Cursor.zig");
const DragIcon = @import("DragIcon.zig");
const InputDevice = @import("InputDevice.zig");
const InputManager = @import("InputManager.zig");
const InputRelay = @import("InputRelay.zig");
const Keyboard = @import("Keyboard.zig");
const KeyboardGroup = @import("KeyboardGroup.zig");
const LayerShellSeat = @import("LayerShellSeat.zig");
const LayerSurface = @import("LayerSurface.zig");
const LockSurface = @import("LockSurface.zig");
const Output = @import("Output.zig");
const PointerBinding = @import("PointerBinding.zig");
const PointerConstraint = @import("PointerConstraint.zig");
const Scene = @import("Scene.zig");
const ShellSurface = @import("ShellSurface.zig");
const SlotMap = @import("slotmap").SlotMap;
const SyncedVirtKb = @import("SyncedVirtKb.zig");
const Tablet = @import("Tablet.zig");
const TouchGesture = @import("TouchGesture.zig");
const TouchGesturesSeat = @import("TouchGesturesSeat.zig");
const Window = @import("Window.zig");
const XkbBinding = @import("XkbBinding.zig");
const XkbBindingsSeat = @import("XkbBindingsSeat.zig");
const XwaylandOverrideRedirect = @import("XwaylandOverrideRedirect.zig");

const log = std.log.scoped(.input);

pub const Event = union(enum) {
    keyboard_key: struct {
        keyboard: *Keyboard,
        key: wlr.Keyboard.event.Key,
    },
    keyboard_modifiers: struct {
        keyboard: *Keyboard,
        modifiers: wlr.Keyboard.Modifiers,
    },
    /// This event is really just for virtual keyboards, which set their own keymaps.
    keyboard_keymap: struct {
        keyboard: *Keyboard,
        keymap: *xkb.Keymap,
    },

    pointer_position: PointerPosition,
    pointer_button: PointerButton,
    pointer_axis: PointerAxis,
    pointer_frame,

    pointer_swipe_begin: PointerSwipeBegin,
    pointer_swipe_update: PointerSwipeUpdate,
    pointer_swipe_end: PointerSwipeEnd,

    pointer_pinch_begin: PointerPinchBegin,
    pointer_pinch_update: PointerPinchUpdate,
    pointer_pinch_end: PointerPinchEnd,

    pointer_hold_begin: PointerHoldBegin,
    pointer_hold_end: PointerHoldEnd,

    touch_down: TouchDown,
    touch_motion: TouchMotion,
    touch_up: TouchUp,
    touch_cancel,
    touch_frame,

    pub const PointerPosition = struct {
        x: i32,
        y: i32,
        hovered: ?Window.Ref,
    };
    pub const PointerButton = struct {
        time_msec: u32,
        button: u32,
        state: wl.Pointer.ButtonState,
    };
    pub const PointerAxis = struct {
        time_msec: u32,
        source: wl.Pointer.AxisSource,
        orientation: wl.Pointer.Axis,
        relative_direction: wl.Pointer.AxisRelativeDirection,
        delta: f64,
        delta_discrete: i32,
    };

    pub const PointerSwipeBegin = struct {
        time_msec: u32,
        fingers: u32,
    };
    pub const PointerSwipeUpdate = struct {
        time_msec: u32,
        fingers: u32,
        dx: f64,
        dy: f64,
    };
    pub const PointerSwipeEnd = struct {
        time_msec: u32,
        cancelled: bool,
    };

    pub const PointerPinchBegin = struct {
        time_msec: u32,
        fingers: u32,
    };
    pub const PointerPinchUpdate = struct {
        time_msec: u32,
        fingers: u32,
        dx: f64,
        dy: f64,
        scale: f64,
        rotation: f64,
    };
    pub const PointerPinchEnd = struct {
        time_msec: u32,
        cancelled: bool,
    };
    pub const PointerHoldBegin = struct {
        time_msec: u32,
        fingers: u32,
    };
    pub const PointerHoldEnd = struct {
        time_msec: u32,
        cancelled: bool,
    };

    pub const TouchDown = struct {
        mapping: wlr.Box,
        time_msec: u32,
        touch_id: i32,
        x: f64,
        y: f64,
    };
    pub const TouchMotion = struct {
        mapping: wlr.Box,
        time_msec: u32,
        touch_id: i32,
        x: f64,
        y: f64,
    };
    pub const TouchUp = struct {
        time_msec: u32,
        touch_id: i32,
    };
};

pub const SyncedVirtKbEvent = struct {
    synced_virt_kb: *SyncedVirtKb,
    data: union(enum) {
        key: wlr.Keyboard.event.Key,
        modifiers: wlr.Keyboard.Modifiers,
        keymap: *xkb.Keymap,
    },
};

pub const Focus = union(enum) {
    none,
    window: *Window,
    shell_surface: *ShellSurface,
    override_redirect: if (build_options.xwayland) *XwaylandOverrideRedirect else noreturn,
    lock_surface: *LockSurface,
    layer_surface: *LayerSurface,

    pub fn surface(target: Focus) ?*wlr.Surface {
        return switch (target) {
            .window => |window| window.rootSurface(),
            .shell_surface => |shell_surface| shell_surface.surface,
            .override_redirect => |override_redirect| override_redirect.xsurface.surface,
            .lock_surface => |lock_surface| lock_surface.wlr_lock_surface.surface,
            .layer_surface => |layer_surface| layer_surface.wlr_layer_surface.surface,
            .none => null,
        };
    }
};

const TouchPoint = struct {
    lx: f64,
    ly: f64,
    /// Coordinates of the initial touch down event for this point.
    lx_down: f64,
    ly_down: f64,
    /// Values sent with the wl_touch.down event, if wl_touch.down was sent.
    sent_down: ?struct {
        serial: u32,
        sx: f64,
        sy: f64,
    },
    /// Millisecond timestamp of backend down event.
    msec_down: u32,
    /// Millisecond timestamp of last backend motion event.
    msec_motion: u32,
};

const TouchOp = struct {
    scheduled: enum {
        none,
        release,
        cancel,
    } = .none,
    requested: enum {
        none,
        start,
    },
};

const touch_points_max = 10;

pub const Ref = packed struct {
    key: SlotMap(*Seat).Key,

    pub fn get(ref: Ref) ?*Seat {
        return server.input_manager.seats.get(ref.key);
    }
};

ref: Ref,

wlr_seat: *wlr.Seat,

destroying: bool = false,

object: ?*river.SeatV1 = null,
layer_shell: LayerShellSeat = .{},
xkb_bindings_seat: XkbBindingsSeat = .{},
touch_gestures: TouchGesturesSeat,

event_queue: std.Deque(Event),

synced_virt_kb_queue: std.Deque(SyncedVirtKbEvent),
synced_virt_kbs: wl.list.Head(SyncedVirtKb, .link),

/// State to be sent to the wm in the next manage sequence.
wm_scheduled: struct {
    /// The window entered/hovered by the pointer, if any
    hovered: ?Window.Ref = null,
    /// The window clicked on, touched, etc.
    interaction: union(enum) {
        none,
        window: Window.Ref,
        shell_surface: *ShellSurface,
    } = .none,
    op_release: bool = false,
    keyboard_input: bool = false,
    /// These may be different from Cursor.wlr_cursor.x/y, the visual
    /// cursor position is not synced to the wm state machine.
    x: i32 = 0,
    y: i32 = 0,
} = .{},

/// State sent to the wm in the latest manage sequence.
wm_sent: struct {
    /// The window entered/hovered by the pointer, if any
    hovered: ?Window.Ref = null,
    x: i32 = 0,
    y: i32 = 0,
} = .{},
link_sent: wl.list.Link,

/// Windowing state requested by the wm.
wm_requested: struct {
    focus: union(enum) {
        none,
        clear,
        window: Window.Ref,
        shell_surface: *ShellSurface,
    } = .none,
    op: union(enum) {
        none,
        start_pointer,
        end,
    } = .none,
    pointer_warp: ?struct { x: i32, y: i32 } = null,
    /// Send keyboard_input to the wm on the next non-modifier key press.
    notify_next_keyboard_input: bool = false,
} = .{},

xkb_bindings: wl.list.Head(XkbBinding, .link),
pointer_bindings: wl.list.Head(PointerBinding, .link),

/// Multiple physical mice are handled by the same Cursor
cursor: Cursor,

/// Pointer operation
op_pointer: ?struct {
    sent_release: bool = false,
    /// Coordinates of the pointer cursor at the start of the operation.
    start_x: i32,
    start_y: i32,
} = null,

relay: InputRelay,

keyboard_groups: wl.list.Head(KeyboardGroup, .link),

focused: Focus = .none,

/// Input routing state
touch_state: enum {
    /// Initial state, no touch points
    init,
    /// Arbitration in progress, timeout started
    arbitration,
    /// Touch input routed to client surfaces
    passthrough,
    /// Touch input eaten due to an active gesture
    eat,
} = .init,
/// Touch points are stored in the order the down event was received from the backend.
/// Fixed capacity of touch_points_max
touch_points: std.array_hash_map.Auto(i32, TouchPoint) = .empty,
/// Fixed capacity of touch_points_max
touch_ops: std.array_hash_map.Auto(i32, TouchOp) = .empty,
touch_arbitration_timer: *wl.EventSource,

/// The currently in progress drag operation type.
drag: enum {
    none,
    pointer,
    touch,
} = .none,

transient: ?*ext.TransientSeatV1 = null,
request_set_selection: wl.Listener(*wlr.Seat.event.RequestSetSelection) = .init(handleRequestSetSelection),
request_start_drag: wl.Listener(*wlr.Seat.event.RequestStartDrag) = .init(handleRequestStartDrag),
start_drag: wl.Listener(*wlr.Drag) = .init(handleStartDrag),
drag_destroy: wl.Listener(*wlr.Drag) = .init(handleDragDestroy),
request_set_primary_selection: wl.Listener(*wlr.Seat.event.RequestSetPrimarySelection) = .init(handleRequestSetPrimarySelection),

pub fn create(name: [*:0]const u8, transient: ?*ext.TransientSeatV1) !void {
    const seat = try util.gpa.create(Seat);
    errdefer util.gpa.destroy(seat);

    // Empirically, this limit is not hit in practice unless the window manager hangs.
    // TODO have better reasoning for choosing this capacity.
    var event_queue: std.Deque(Event) = try .initCapacity(util.gpa, 1024);
    errdefer event_queue.deinit(util.gpa);

    const event_loop = server.wl_server.getEventLoop();
    const touch_arbitration_timer = try event_loop.addTimer(*Seat, touchArbitrationTimeout, seat);
    errdefer touch_arbitration_timer.remove();

    var synced_virt_kb_queue: std.Deque(SyncedVirtKbEvent) = try .initCapacity(util.gpa, 128);
    errdefer synced_virt_kb_queue.deinit(util.gpa);

    const key = try server.input_manager.seats.put(util.gpa, seat);
    errdefer server.input_manager.seats.remove(key);

    seat.* = .{
        .ref = .{ .key = key },
        .wlr_seat = try wlr.Seat.create(server.wl_server, name),
        .event_queue = event_queue,
        .touch_arbitration_timer = touch_arbitration_timer,
        .synced_virt_kb_queue = synced_virt_kb_queue,
        .link_sent = undefined,
        .xkb_bindings = undefined,
        .pointer_bindings = undefined,
        .touch_gestures = undefined,
        .cursor = undefined,
        .relay = undefined,
        .keyboard_groups = undefined,
        .transient = transient,
        .synced_virt_kbs = undefined,
    };
    errdefer seat.wlr_seat.destroy();

    seat.wlr_seat.data = seat;

    seat.link_sent.init();
    server.wm.dirtyWindowing();

    seat.xkb_bindings.init();
    seat.pointer_bindings.init();
    seat.touch_gestures.init();

    try seat.touch_points.ensureTotalCapacity(util.gpa, touch_points_max);
    errdefer seat.touch_points.deinit(util.gpa);

    try seat.touch_ops.ensureTotalCapacity(util.gpa, touch_points_max);
    errdefer seat.touch_ops.deinit(util.gpa);

    try seat.cursor.init(seat);
    errdefer comptime unreachable;

    seat.relay.init();

    seat.keyboard_groups.init();
    seat.synced_virt_kbs.init();

    seat.wlr_seat.events.request_set_selection.add(&seat.request_set_selection);
    seat.wlr_seat.events.request_start_drag.add(&seat.request_start_drag);
    seat.wlr_seat.events.start_drag.add(&seat.start_drag);
    seat.wlr_seat.events.request_set_primary_selection.add(&seat.request_set_primary_selection);

    log.debug("created new seat {s}", .{name});
}

pub fn destroy(seat: *Seat) void {
    seat.makeInert();

    assert(seat.xkb_bindings.empty());
    assert(seat.pointer_bindings.empty());

    assert(seat.synced_virt_kb_queue.len == 0);
    assert(seat.synced_virt_kbs.empty());

    while (seat.event_queue.popFront()) |event| {
        switch (event) {
            .keyboard_key => |data| data.keyboard.dropEvent(),
            .keyboard_modifiers => |data| data.keyboard.dropEvent(),
            .keyboard_keymap => |data| {
                data.keyboard.dropEvent();
                data.keymap.unref();
            },
            .pointer_position,
            .pointer_button,
            .pointer_axis,
            .pointer_frame,
            .pointer_swipe_begin,
            .pointer_swipe_update,
            .pointer_swipe_end,
            .pointer_pinch_begin,
            .pointer_pinch_update,
            .pointer_pinch_end,
            .pointer_hold_begin,
            .pointer_hold_end,
            .touch_down,
            .touch_motion,
            .touch_up,
            .touch_cancel,
            .touch_frame,
            => {},
        }
    }

    {
        var it = server.input_manager.devices.iterator(.forward);
        while (it.next()) |device| {
            if (device.seat == seat) {
                device.assignToSeat(server.input_manager.defaultSeat());
            }
        }
    }
    {
        var it = server.input_manager.devices.iterator(.forward);
        while (it.next()) |device| assert(device.seat != seat);
    }
    assert(seat.keyboard_groups.empty());

    seat.link_sent.remove();

    seat.event_queue.deinit(util.gpa);
    seat.touch_points.deinit(util.gpa);
    seat.touch_ops.deinit(util.gpa);
    seat.touch_arbitration_timer.remove();
    seat.synced_virt_kb_queue.deinit(util.gpa);

    seat.cursor.deinit();

    seat.request_set_selection.link.remove();
    seat.request_start_drag.link.remove();
    seat.start_drag.link.remove();
    if (seat.drag != .none) seat.drag_destroy.link.remove();
    seat.request_set_primary_selection.link.remove();

    server.input_manager.seats.remove(seat.ref.key);
    seat.wlr_seat.destroy();
    util.gpa.destroy(seat);
}

pub fn queueEvent(seat: *Seat, event: Event) !void {
    seat.handleActivity();

    seat.event_queue.pushBackBounded(event) catch {
        log.err("dropping {s} event, no space in event queue", .{@tagName(event)});
        return error.QueueFull;
    };

    if (server.wm.state == .idle) {
        seat.processEvents();
    }
}

pub fn processEvents(seat: *Seat) void {
    assert(server.wm.state == .idle);

    // Only process events while there is no new state to be sent to the window manager.
    // The window manager might decide to change focus or redefine keyboard/pointer bindings
    // in response, which can affect further processing of events.
    while (!server.wm.scheduled.dirty) {
        assert(server.wm.state == .idle);

        const event = seat.event_queue.popFront() orelse break;

        const pg = server.input_manager.pointer_gestures;
        switch (event) {
            .keyboard_key => |ev| ev.keyboard.processKey(&ev.key),
            .keyboard_modifiers => |ev| ev.keyboard.processModifiers(ev.modifiers),
            .keyboard_keymap => |ev| ev.keyboard.processKeymap(ev.keymap),

            .pointer_position => |ev| {
                if (seat.wm_scheduled.hovered != ev.hovered) {
                    server.wm.dirtyWindowing();
                } else if (seat.op_pointer != null) {
                    server.wm.dirtyWindowingLazy();
                }
                seat.wm_scheduled.x = ev.x;
                seat.wm_scheduled.y = ev.y;
                seat.wm_scheduled.hovered = ev.hovered;
            },
            .pointer_button => |ev| seat.cursor.processButton(&ev),
            .pointer_axis => |ev| seat.cursor.processAxis(&ev),
            .pointer_frame => seat.wlr_seat.pointerNotifyFrame(),

            .pointer_swipe_begin => |ev| pg.sendSwipeBegin(seat.wlr_seat, ev.time_msec, ev.fingers),
            .pointer_swipe_update => |ev| pg.sendSwipeUpdate(seat.wlr_seat, ev.time_msec, ev.dx, ev.dy),
            .pointer_swipe_end => |ev| pg.sendSwipeEnd(seat.wlr_seat, ev.time_msec, ev.cancelled),

            .pointer_pinch_begin => |ev| pg.sendPinchBegin(seat.wlr_seat, ev.time_msec, ev.fingers),
            .pointer_pinch_update => |ev| pg.sendPinchUpdate(seat.wlr_seat, ev.time_msec, ev.dx, ev.dy, ev.scale, ev.rotation),
            .pointer_pinch_end => |ev| pg.sendPinchEnd(seat.wlr_seat, ev.time_msec, ev.cancelled),

            .pointer_hold_begin => |ev| pg.sendHoldBegin(seat.wlr_seat, ev.time_msec, ev.fingers),
            .pointer_hold_end => |ev| pg.sendHoldEnd(seat.wlr_seat, ev.time_msec, ev.cancelled),

            .touch_down => |ev| seat.processTouchDown(&ev),
            .touch_motion => |ev| seat.processTouchMotion(&ev),
            .touch_up => |ev| seat.processTouchUp(&ev),
            .touch_cancel => seat.processTouchCancel(),
            .touch_frame => seat.wlr_seat.touchNotifyFrame(),
        }
    }
    assert(server.wm.state == .idle);
}

pub fn processTouchDown(seat: *Seat, event: *const Seat.Event.TouchDown) void {
    const lx, const ly = util.absoluteToLayout(event.mapping, event.x, event.y);

    if (seat.touch_points.count() >= touch_points_max) {
        log.err("maximum {d} touch points supported", .{touch_points_max});
        return;
    }

    const gop = seat.touch_points.getOrPutAssumeCapacity(event.touch_id);
    assert(!gop.found_existing);
    const touch_point = gop.value_ptr;
    touch_point.* = .{
        .lx = lx,
        .ly = ly,
        .lx_down = lx,
        .ly_down = ly,
        .sent_down = null,
        .msec_down = event.time_msec,
        .msec_motion = event.time_msec,
    };

    state: switch (seat.touch_state) {
        .init => {
            const timeout = seat.touch_gestures.requested.arbitration_timeout;
            if (seat.touch_gestures.gestures.empty() or timeout == 0) {
                if (seat.touch_gestures.activate(&event.mapping)) {
                    seat.touch_state = .eat;
                    continue :state seat.touch_state;
                } else {
                    seat.touch_state = .passthrough;
                    continue :state seat.touch_state;
                }
            }
            log.debug("touch arbitration starting, timeout={d}", .{timeout});
            seat.touch_arbitration_timer.timerUpdate(math.lossyCast(c_int, timeout)) catch {
                log.err("failed to set touch arbitration timer", .{});
            };
            seat.touch_state = .arbitration;
            continue :state seat.touch_state;
        },
        .arbitration => {
            if (seat.touch_gestures.activate(&event.mapping)) {
                seat.touchEat();
            }
        },
        .passthrough => {
            seat.touchPointSendDown(event.touch_id, touch_point);
        },
        .eat => {
            if (seat.touch_gestures.active != null) {
                server.wm.dirtyWindowing();
            }
        },
    }
}

pub fn processTouchMotion(seat: *Seat, event: *const Seat.Event.TouchMotion) void {
    if (seat.touch_points.getPtr(event.touch_id)) |touch_point| {
        touch_point.lx, touch_point.ly = util.absoluteToLayout(event.mapping, event.x, event.y);
        touch_point.msec_motion = event.time_msec;

        switch (seat.touch_state) {
            .init => unreachable,
            .arbitration => {
                if (seat.touch_gestures.activate(&event.mapping)) {
                    seat.touchEat();
                }
            },
            .passthrough => {
                if (seat.touch_ops.contains(event.touch_id)) {
                    server.wm.dirtyWindowingLazy();
                } else {
                    if (touch_point.sent_down) |down| {
                        const sx = down.sx + (touch_point.lx - touch_point.lx_down);
                        const sy = down.sy + (touch_point.ly - touch_point.ly_down);
                        seat.wlr_seat.touchNotifyMotion(touch_point.msec_motion, event.touch_id, sx, sy);
                    }
                }
            },
            .eat => {
                if (seat.touch_gestures.active != null) {
                    server.wm.dirtyWindowingLazy();
                }
            },
        }

        seat.updateDragIcons();
    }
}

pub fn processTouchUp(seat: *Seat, event: *const Seat.Event.TouchUp) void {
    if (!seat.touch_points.contains(event.touch_id)) return;

    log.debug("touch up, state: {s}, touch_points: {d}, gesture: {s}", .{
        @tagName(seat.touch_state),
        seat.touch_points.count(),
        if (seat.touch_gestures.active != null) "active" else "null",
    });

    state: switch (seat.touch_state) {
        .init => unreachable,
        .arbitration => {
            // Ending arbitration on the first touch up event is much simpler
            // than keeping track of touch points that already received an up
            // event until arbitration is completed, and it's not clear that
            // complexity would give any concrete benefit.
            // It also reduces latency for quick taps.
            seat.touchPassthrough();
            continue :state seat.touch_state;
        },
        .passthrough => {
            assert(seat.touch_gestures.active == null);
            assert(seat.touch_points.orderedRemove(event.touch_id));
            _ = seat.wlr_seat.touchNotifyUp(event.time_msec, event.touch_id);
        },
        .eat => {
            assert(seat.touch_points.orderedRemove(event.touch_id));
            if (seat.touch_gestures.active) |gesture| {
                server.wm.dirtyWindowing();
                if (seat.touch_points.count() == 0) {
                    gesture.end();
                }
            }
        },
    }
    if (seat.touch_points.count() == 0) {
        seat.touch_state = .init;
    }

    if (seat.touch_ops.getPtr(event.touch_id)) |op| {
        assert(op.scheduled == .none);
        op.scheduled = .release;
        server.wm.dirtyWindowing();
    }
}

pub fn processTouchCancel(seat: *Seat) void {
    // Cancel events are emitted by libinput when, for example, it is determined
    // that the touch input is actually from a palm and should be ignored.

    if (seat.touch_gestures.active) |gesture| gesture.cancel();

    seat.touch_points.clearRetainingCapacity();
    seat.touch_arbitration_timer.timerUpdate(0) catch {};
    seat.touch_state = .init;

    seat.touchOpCancel();
}

pub fn touchOpCancel(seat: *Seat) void {
    for (seat.touch_ops.values()) |*op| {
        assert(op.scheduled == .none);
        op.scheduled = .cancel;
        server.wm.dirtyWindowing();
    }

    const wlr_seat = seat.wlr_seat;
    while (wlr_seat.touch_state.touch_points.first()) |touch_point| {
        wlr_seat.touchNotifyCancel(touch_point.client);
    }
}

fn touchPointSendDown(seat: *Seat, touch_id: i32, touch_point: *TouchPoint) void {
    assert(touch_point.sent_down == null);
    if (server.scene.at(touch_point.lx_down, touch_point.ly_down)) |result| {
        seat.interact(result);

        if (result.surface) |surface| {
            touch_point.sent_down = .{
                .sx = result.sx,
                .sy = result.sy,
                .serial = seat.wlr_seat.touchNotifyDown(
                    surface,
                    touch_point.msec_down,
                    touch_id,
                    result.sx,
                    result.sy,
                ),
            };
        }
    }
    if (touch_point.sent_down) |down| {
        if (touch_point.lx != touch_point.lx_down or touch_point.ly != touch_point.ly_down) {
            const sx = down.sx + (touch_point.lx - touch_point.lx_down);
            const sy = down.sy + (touch_point.ly - touch_point.ly_down);
            seat.wlr_seat.touchNotifyMotion(touch_point.msec_motion, touch_id, sx, sy);
        }
    }
}

fn touchArbitrationTimeout(seat: *Seat) c_int {
    seat.touchPassthrough();
    return 0;
}

fn touchPassthrough(seat: *Seat) void {
    log.debug("touch passthrough started", .{});
    assert(seat.touch_state == .arbitration);
    seat.touch_arbitration_timer.timerUpdate(0) catch {};
    seat.touch_state = .passthrough;
    for (seat.touch_points.keys(), seat.touch_points.values()) |touch_id, *touch_point| {
        seat.touchPointSendDown(touch_id, touch_point);
    }
}

fn touchEat(seat: *Seat) void {
    switch (seat.touch_state) {
        .arbitration, .passthrough => {},
        .init, .eat => unreachable,
    }
    seat.touch_arbitration_timer.timerUpdate(0) catch {};
    seat.touch_state = .eat;
    seat.touchOpCancel();
}

/// Returns the ID of the matching touch point or null if invalid.
pub fn validateTouchSerial(seat: *Seat, serial: u32) ?i32 {
    for (seat.touch_points.keys(), seat.touch_points.values()) |touch_id, touch_point| {
        if (touch_point.sent_down) |down| {
            if (down.serial == serial) {
                return touch_id;
            }
        }
    }
    return null;
}

pub fn interact(seat: *Seat, result: Scene.AtResult) void {
    switch (result.data) {
        .window => |window| {
            seat.wm_scheduled.interaction = .{ .window = window.ref };
            server.wm.dirtyWindowing();
        },
        .shell_surface => |shell_surface| {
            seat.wm_scheduled.interaction = .{ .shell_surface = shell_surface };
            server.wm.dirtyWindowing();
        },
        .lock_surface => |lock_surface| {
            assert(server.lock_manager.state != .unlocked);
            seat.focus(.{ .lock_surface = lock_surface });
        },
        .layer_surface => |layer_surface| {
            switch (seat.layer_shell.scheduled.focus) {
                .none, .non_exclusive => {
                    if (layer_surface.wlr_layer_surface.current.keyboard_interactive == .on_demand) {
                        seat.layer_shell.scheduled.focus = .{
                            .non_exclusive = layer_surface.ref,
                        };
                        server.wm.dirtyWindowing();
                    }
                },
                .exclusive => {},
            }
        },
        .override_redirect => |override_redirect| {
            assert(server.lock_manager.state != .locked);
            override_redirect.focusIfDesired();
        },
    }
}

pub fn manageStart(seat: *Seat) void {
    if (seat.destroying) {
        seat.destroy();
        return;
    }

    seat.layer_shell.manageStart();
    seat.xkb_bindings_seat.manageStart();
    seat.touch_gestures.manageStart();

    if (server.wm.object) |wm_v1| {
        const new = seat.object == null;
        const seat_v1 = seat.object orelse blk: {
            assert(seat.op_pointer == null);
            assert(seat.layer_shell.object == null);
            assert(seat.xkb_bindings_seat.object == null);
            assert(seat.xkb_bindings.empty());
            assert(seat.pointer_bindings.empty());
            assert(seat.synced_virt_kb_queue.len == 0);
            assert(seat.synced_virt_kbs.empty());

            const seat_v1 = river.SeatV1.create(wm_v1.getClient(), wm_v1.getVersion(), 0) catch {
                log.err("out of memory", .{});
                return; // try again next update
            };
            seat.object = seat_v1;

            seat_v1.setHandler(*Seat, handleRequest, handleDestroy, seat);
            wm_v1.sendSeat(seat_v1);

            seat.link_sent.remove();
            server.wm.sent.seats.append(seat);

            break :blk seat_v1;
        };
        errdefer comptime unreachable;

        if (new) {
            seat_v1.sendWlSeat(seat.wlr_seat.global.getName(seat_v1.getClient()));
        }

        if (new) if (seat.transient) |ts| ts.sendReady(seat.wlr_seat.global.getName(ts.getClient()));

        if (new) {
            if (seat.wm_scheduled.hovered) |ref| {
                if (ref.get()) |window| {
                    if (window.object) |window_v1| {
                        seat_v1.sendPointerEnter(window_v1);
                        seat.wm_sent.hovered = seat.wm_scheduled.hovered;
                    }
                }
            }
        } else if (seat.wm_scheduled.hovered != seat.wm_sent.hovered) {
            if (seat.wm_sent.hovered != null) {
                seat_v1.sendPointerLeave();
                seat.wm_sent.hovered = null;
            }
            if (seat.wm_scheduled.hovered) |ref| {
                if (ref.get()) |window| {
                    if (window.object) |window_v1| {
                        seat_v1.sendPointerEnter(window_v1);
                        seat.wm_sent.hovered = seat.wm_scheduled.hovered;
                    }
                }
            }
        }

        {
            if (new or
                seat.wm_scheduled.x != seat.wm_sent.x or
                seat.wm_scheduled.y != seat.wm_sent.y)
            {
                if (seat_v1.getVersion() >= 2) {
                    seat_v1.sendPointerPosition(seat.wm_scheduled.x, seat.wm_scheduled.y);
                }
                seat.wm_sent.x = seat.wm_scheduled.x;
                seat.wm_sent.y = seat.wm_scheduled.y;
            }
        }

        switch (seat.wm_scheduled.interaction) {
            .none => {},
            .window => |ref| {
                if (ref.get()) |window| {
                    if (window.object) |window_v1| {
                        seat_v1.sendWindowInteraction(window_v1);
                    }
                }
            },
            .shell_surface => |shell_surface| {
                seat_v1.sendShellSurfaceInteraction(shell_surface.object);
            },
        }

        if (seat.wm_scheduled.keyboard_input) {
            assert(seat_v1.getVersion() >= 7);
            seat_v1.sendKeyboardInput();
        }

        if (seat.op_pointer) |*op| {
            seat_v1.sendOpDelta(
                seat.wm_scheduled.x - op.start_x,
                seat.wm_scheduled.y - op.start_y,
            );

            if (seat.wm_scheduled.op_release and !op.sent_release) {
                seat_v1.sendOpRelease();
                seat.wm_scheduled.op_release = false;
                op.sent_release = true;
            }
        }

        {
            var i: usize = 0;
            while (i < seat.touch_ops.count()) {
                const touch_id = seat.touch_ops.keys()[i];
                const op = seat.touch_ops.values()[i];
                assert(seat_v1.getVersion() >= 6);
                if (seat.touch_points.get(touch_id)) |touch_point| {
                    seat_v1.sendOpDeltaTouch(
                        touch_id,
                        @intFromFloat(touch_point.lx - touch_point.lx_down),
                        @intFromFloat(touch_point.ly - touch_point.ly_down),
                    );
                }
                switch (op.scheduled) {
                    .none => {},
                    .release => {
                        seat_v1.sendOpReleaseTouch(touch_id);
                        seat.touch_ops.swapRemoveAt(i);
                        continue; // Don't increment i
                    },
                    .cancel => {
                        seat_v1.sendOpCancelTouch(touch_id);
                        seat.touch_ops.swapRemoveAt(i);
                        continue; // Don't increment i
                    },
                }
                i += 1;
            }
        }

        {
            var it = seat.xkb_bindings.iterator(.forward);
            while (it.next()) |binding| {
                switch (binding.wm_scheduled.state_change) {
                    .none => {},
                    .pressed => {
                        assert(!binding.sent_pressed);
                        binding.sent_pressed = true;
                        binding.object.sendPressed();
                    },
                    .stop_repeat => {
                        assert(binding.sent_pressed);
                        if (binding.object.getVersion() >= 2) {
                            binding.object.sendStopRepeat();
                        }
                    },
                    .released => {
                        assert(binding.sent_pressed);
                        binding.sent_pressed = false;
                        binding.object.sendReleased();
                    },
                }
                binding.wm_scheduled.state_change = .none;
            }
        }
        {
            var it = seat.pointer_bindings.iterator(.forward);
            while (it.next()) |binding| {
                switch (binding.wm_scheduled.state_change) {
                    .none => {},
                    .pressed => {
                        assert(!binding.sent_pressed);
                        binding.sent_pressed = true;
                        binding.object.sendPressed();
                    },
                    .released => {
                        assert(binding.sent_pressed);
                        binding.sent_pressed = false;
                        binding.object.sendReleased();
                    },
                }
                binding.wm_scheduled.state_change = .none;
            }
        }
    }

    // Ensure we don't store an interaction that happens while no window manager
    // is connected until a new window manager connects.
    seat.wm_scheduled.interaction = .none;
    seat.wm_scheduled.keyboard_input = false;
}

pub fn makeInert(seat: *Seat) void {
    if (seat.object) |seat_v1| {
        seat_v1.sendRemoved();
        seat_v1.setHandler(?*anyopaque, handleRequestInert, null, null);
        handleDestroy(seat_v1, seat);
    } else {
        assert(seat.op_pointer == null);
        assert(seat.layer_shell.object == null);
        assert(seat.xkb_bindings_seat.object == null);
        assert(seat.xkb_bindings.empty());
        assert(seat.pointer_bindings.empty());
        assert(seat.synced_virt_kb_queue.len == 0);
        assert(seat.synced_virt_kbs.empty());
    }
}

fn handleRequestInert(
    seat_v1: *river.SeatV1,
    request: river.SeatV1.Request,
    _: ?*anyopaque,
) void {
    if (request == .destroy) seat_v1.destroy();
}

fn handleDestroy(_: *river.SeatV1, seat: *Seat) void {
    seat.object = null;
    seat.cursor.opEndPointer();

    seat.layer_shell.makeInert();
    seat.xkb_bindings_seat.makeInert();
    seat.touch_gestures.makeInert();

    while (seat.xkb_bindings.first()) |binding| binding.destroy();
    while (seat.pointer_bindings.first()) |binding| binding.destroy();

    while (seat.synced_virt_kb_queue.popFront()) |event| {
        event.synced_virt_kb.dropEvent();
        if (event.data == .keymap) event.data.keymap.unref();
    }
    while (seat.synced_virt_kbs.first()) |synced_virt_kb| synced_virt_kb.destroy();

    seat.wm_requested = .{};
    seat.wm_scheduled.keyboard_input = false;

    seat.object = null;
}

fn handleRequest(
    seat_v1: *river.SeatV1,
    request: river.SeatV1.Request,
    seat: *Seat,
) void {
    assert(seat.object == seat_v1);
    switch (request) {
        .destroy => {
            seat_v1.destroy();
        },
        .focus_window => |args| {
            if (!server.wm.ensureWindowing()) return;
            const data = args.window.getUserData() orelse return;
            const window: *Window = @ptrCast(@alignCast(data));
            seat.wm_requested.focus = .{ .window = window.ref };
        },
        .focus_shell_surface => |args| {
            if (!server.wm.ensureWindowing()) return;
            const data = args.shell_surface.getUserData() orelse return;
            const shell_surface: *ShellSurface = @ptrCast(@alignCast(data));
            seat.wm_requested.focus = .{ .shell_surface = shell_surface };
        },
        .clear_focus => seat.wm_requested.focus = .clear,

        .op_start_pointer => {
            if (!server.wm.ensureWindowing()) return;
            seat.wm_requested.op = .start_pointer;
        },
        .op_end => {
            if (!server.wm.ensureWindowing()) return;
            seat.wm_requested.op = .end;
        },
        .get_pointer_binding => |args| {
            PointerBinding.create(
                seat,
                seat_v1.getClient(),
                seat_v1.getVersion(),
                args.id,
                args.button,
                args.modifiers,
            ) catch {
                seat_v1.getClient().postNoMemory();
                log.err("out of memory", .{});
                return;
            };
        },
        .set_xcursor_theme => |args| {
            seat.cursor.setTheme(args.name, args.size) catch |err| switch (err) {
                error.OutOfMemory => {
                    seat_v1.getClient().postNoMemory();
                    log.err("out of memory", .{});
                    return;
                },
            };
        },
        .pointer_warp => |args| {
            if (!server.wm.ensureWindowing()) return;
            seat.wm_requested.pointer_warp = .{ .x = args.x, .y = args.y };
        },
        .op_start_touch => |args| {
            if (!server.wm.ensureWindowing()) return;
            if (!seat.touch_points.contains(args.touch_point)) return;
            const gop = seat.touch_ops.getOrPutAssumeCapacity(args.touch_point);
            if (gop.found_existing) return;
            gop.value_ptr.* = .{ .requested = .start };
        },
        .op_end_touch => |args| {
            if (!server.wm.ensureWindowing()) return;
            _ = seat.touch_ops.swapRemove(args.touch_point);
        },
        .notify_next_keyboard_input => {
            if (!server.wm.ensureWindowing()) return;
            seat.wm_requested.notify_next_keyboard_input = true;
        },
    }
}

pub fn manageFinish(seat: *Seat) void {
    seat.xkb_bindings_seat.manageFinish();

    if (server.lock_manager.state != .unlocked) return;

    switch (seat.layer_shell.sent.focus) {
        .exclusive => |ref| if (ref.get()) |layer_surface| {
            seat.focus(.{ .layer_surface = layer_surface });
        },
        .non_exclusive, .none => {
            if (seat.wm_requested.focus == .none) {
                switch (seat.layer_shell.sent.focus) {
                    .exclusive => unreachable,
                    .non_exclusive => |ref| if (ref.get()) |layer_surface| {
                        seat.focus(.{ .layer_surface = layer_surface });
                    },
                    .none => {},
                }
            } else {
                switch (seat.wm_requested.focus) {
                    .none => unreachable,
                    .clear => seat.focus(.none),
                    .window => |ref| if (ref.get()) |window| seat.focus(.{ .window = window }),
                    .shell_surface => |shell_surface| seat.focus(.{ .shell_surface = shell_surface }),
                }
                switch (seat.layer_shell.sent.focus) {
                    .exclusive => unreachable,
                    .non_exclusive => {
                        seat.layer_shell.scheduled.focus = .none;
                        server.wm.dirtyWindowing();
                    },
                    .none => {},
                }
            }
        },
    }
    seat.wm_requested.focus = .none;

    if (seat.wm_requested.pointer_warp) |target| {
        seat.wm_requested.pointer_warp = null;
        seat.cursor.wlr_cursor.warpClosest(null, @floatFromInt(target.x), @floatFromInt(target.y));
        seat.wm_scheduled.x = target.x;
        seat.wm_scheduled.y = target.y;
        seat.cursor.updateState();
    }

    switch (seat.wm_requested.op) {
        .none => {},
        .start_pointer => if (seat.op_pointer == null) {
            log.debug("start seat op pointer", .{});
            seat.op_pointer = .{
                .start_x = seat.wm_scheduled.x,
                .start_y = seat.wm_scheduled.y,
            };
            seat.cursor.opStartPointer();
        },
        .end => seat.cursor.opEndPointer(),
    }
    seat.wm_requested.op = .none;

    for (seat.touch_ops.keys(), seat.touch_ops.values()) |touch_id, *op| {
        switch (op.requested) {
            .none => {},
            .start => {
                if (seat.touch_gestures.active == null) {
                    // This wlroots function has no effect if wl_touch.down was never sent.
                    _ = seat.wlr_seat.touchNotifyUp(util.msecTimestamp(), touch_id);
                } else {
                    // Gestures have priority over ops, cancel the op
                    assert(op.scheduled == .none);
                    op.scheduled = .cancel;
                    server.wm.dirtyWindowing();
                }
            },
        }
        op.requested = .none;
    }

    while (seat.synced_virt_kb_queue.popFront()) |event| {
        switch (event.data) {
            .key => |key| event.synced_virt_kb.processKey(&key),
            .modifiers => |modifiers| event.synced_virt_kb.processModifiers(modifiers),
            .keymap => |keymap| event.synced_virt_kb.processKeymap(keymap),
        }
    }
}

pub fn focus(seat: *Seat, new_focus: Focus) void {
    var target = new_focus;
    if (target == .window) {
        switch (target.window.state) {
            .init => unreachable,
            .ready, .initialized, .mapped => {},
            // This branch can be hit if e.g. the river_window_v1 outlives the xdg_toplevel
            .closing => target = .none,
        }
    }

    // If the target is already focused, do nothing
    if (std.meta.eql(target, seat.focused)) return;

    const target_surface = target.surface();

    // First clear the current focus
    switch (seat.focused) {
        .window => |window| window.destroyPopups(),
        .layer_surface => |layer_surface| layer_surface.destroyPopups(),
        .shell_surface, .override_redirect, .lock_surface, .none => {},
    }

    // Set the new focus
    switch (target) {
        .window, .shell_surface, .layer_surface => assert(server.lock_manager.state != .locked),
        .lock_surface => assert(server.lock_manager.state != .unlocked),
        .override_redirect, .none => {},
    }
    seat.focused = target;

    if (seat.cursor.constraint) |constraint| {
        if (constraint.wlr_constraint.surface != target_surface) {
            if (constraint.state == .active) {
                log.info("deactivating pointer constraint for surface, keyboard focus lost", .{});
                constraint.deactivate();
            }
            seat.cursor.constraint = null;
        }
    }

    seat.keyboardEnterOrLeave(target_surface);
    seat.relay.focus(target_surface);

    if (target_surface) |surface| {
        const pointer_constraints = server.input_manager.pointer_constraints;
        if (pointer_constraints.constraintForSurface(surface, seat.wlr_seat)) |wlr_constraint| {
            if (seat.cursor.constraint) |constraint| {
                assert(constraint.wlr_constraint == wlr_constraint);
            } else {
                seat.cursor.constraint = @ptrCast(@alignCast(wlr_constraint.data));
                assert(seat.cursor.constraint != null);
            }
        }
    }
}

/// Send keyboard enter/leave events and handle pointer constraints
/// This should never normally be called from outside of focus(), but we make an exception for
/// XwaylandOverrideRedirect surfaces as they don't conform to the Wayland focus model.
pub fn keyboardEnterOrLeave(seat: *Seat, target_surface: ?*wlr.Surface) void {
    if (target_surface) |wlr_surface| {
        seat.keyboardNotifyEnter(wlr_surface);
    } else {
        seat.wlr_seat.keyboardNotifyClearFocus();
    }
}

fn keyboardNotifyEnter(seat: *Seat, wlr_surface: *wlr.Surface) void {
    if (seat.wlr_seat.getKeyboard()) |wlr_keyboard| {
        const group: *KeyboardGroup = @ptrCast(@alignCast(wlr_keyboard.data));

        var buffer: [KeyboardGroup.pressed_count_max]u32 = undefined;
        var keycodes: std.ArrayList(u32) = .initBuffer(&buffer);
        for (group.pressed.keys(), group.pressed.values()) |keycode, press| {
            if (press.consumer == .focus) keycodes.appendAssumeCapacity(keycode);
        }

        seat.wlr_seat.keyboardNotifyEnter(
            wlr_surface,
            keycodes.items,
            &group.state.modifiers,
        );
    } else {
        seat.wlr_seat.keyboardNotifyEnter(wlr_surface, &.{}, null);
    }
}

pub fn sendModsToPointerFocus(seat: *Seat) void {
    const wlr_seat = seat.wlr_seat;
    const wlr_surface = wlr_seat.pointer_state.focused_surface orelse return;
    const wlr_keyboard = wlr_seat.keyboard_state.keyboard orelse return;
    const seat_client = wlr_seat.clientForWlClient(wlr_surface.resource.getClient()) orelse return;

    // Client has keyboard focus and is already being notified of keyboard modifiers.
    if (seat_client == wlr_seat.keyboard_state.focused_client) return;

    const serial = seat_client.nextSerial();
    {
        var it = seat_client.keyboards.iterator(.forward);
        while (it.next()) |wl_keyboard| {
            wl_keyboard.sendModifiers(
                serial,
                wlr_keyboard.modifiers.depressed,
                wlr_keyboard.modifiers.latched,
                wlr_keyboard.modifiers.locked,
                wlr_keyboard.modifiers.group,
            );
        }
    }
}

pub fn handleActivity(seat: Seat) void {
    server.input_manager.idle_notifier.notifyActivity(seat.wlr_seat);
}

/// Handle any user-defined mapping for passed keycode, modifiers and keyboard state
/// Returns true if a mapping was run
pub fn matchXkbBinding(
    seat: *Seat,
    keycode: xkb.Keycode,
    modifiers: wlr.Keyboard.ModifierMask,
    xkb_state: *xkb.State,
) ?*XkbBinding {
    // It is possible for more than one binding to be matched due to the
    // existence of layout-independent bindings. It is also possible due to
    // translation by xkbcommon consuming modifiers. On the swedish layout
    // for example, translating Super+Shift+Space may consume the Shift
    // modifier and confict with a binding for Super+Space. For this reason,
    // matching wihout xkbcommon translation is done first and after a match
    // has been found all further matches are ignored.
    var found: ?*XkbBinding = null;

    // First check for matches without translating keysyms with xkbcommon.
    // That is, if the physical keys Mod+Shift+1 are pressed on a US layout don't
    // translate the keysym 1 to an exclamation mark. This behavior is generally
    // what is desired.
    {
        var it = seat.xkb_bindings.iterator(.forward);
        while (it.next()) |binding| {
            if (binding.match(keycode, modifiers, xkb_state, .no_translate)) {
                if (found == null) {
                    found = binding;
                } else {
                    log.debug("already found a matching xkb_binding, ignoring additional match", .{});
                }
            }
        }
    }

    // There are however some cases where it is necessary to translate keysyms
    // with xkbcommon for intuitive behavior. For example, layouts may require
    // translation with the numlock modifier to obtain keypad number keysyms
    // (e.g. KP_1).
    {
        var it = seat.xkb_bindings.iterator(.forward);
        while (it.next()) |binding| {
            if (binding.match(keycode, modifiers, xkb_state, .translate)) {
                if (found == null) {
                    found = binding;
                } else {
                    log.debug("already found a matching xkb_binding, ignoring additional match", .{});
                }
            }
        }
    }

    return found;
}

pub fn matchPointerBinding(seat: *Seat, button: u32) ?*PointerBinding {
    const wlr_keyboard = seat.wlr_seat.getKeyboard() orelse return null;
    const modifiers = wlr_keyboard.getModifiers();

    var found: ?*PointerBinding = null;
    {
        var it = seat.pointer_bindings.iterator(.forward);
        while (it.next()) |binding| {
            if (binding.match(button, modifiers)) {
                if (found == null) {
                    found = binding;
                } else {
                    log.debug("already found a matching pointer binding, ignoring additional match", .{});
                }
            }
        }
    }

    return found;
}

pub fn attachNewDevice(seat: *Seat, wlr_device: *wlr.InputDevice, options: InputDevice.Options) void {
    const device = seat.createDevice(wlr_device, options) catch |err| switch (err) {
        error.OutOfMemory => {
            log.err("out of memory", .{});
            return;
        },
    };
    if (device) |d| {
        seat.attachDevice(d);
        seat.updateCapabilities();
    }
}

fn createDevice(seat: *Seat, wlr_device: *wlr.InputDevice, options: InputDevice.Options) !?*InputDevice {
    switch (wlr_device.type) {
        .keyboard => {
            const keyboard = try Keyboard.create(seat, wlr_device, options);
            return &keyboard.device;
        },
        .pointer, .touch => {
            const device = try util.gpa.create(InputDevice);
            errdefer util.gpa.destroy(device);
            try device.init(seat, wlr_device, options);
            return device;
        },
        .tablet => {
            const tablet = try Tablet.create(seat, wlr_device, options);
            return &tablet.device;
        },
        .@"switch", .tablet_pad => return null, // unsupported
    }
}

pub fn attachDevice(seat: *Seat, device: *InputDevice) void {
    device.seat = seat;
    switch (device.wlr_device.type) {
        .keyboard => {
            const keyboard: *Keyboard = @fieldParentPtr("device", device);
            keyboard.setGroup();
            if (keyboard.group) |group| {
                seat.wlr_seat.setKeyboard(&group.state);
                if (seat.wlr_seat.keyboard_state.focused_surface) |wlr_surface| {
                    seat.keyboardNotifyEnter(wlr_surface);
                }
            }
        },
        // River implements pointer mappings without help from wlroots
        .pointer => seat.cursor.wlr_cursor.attachInputDevice(device.wlr_device),
        .touch, .tablet => {
            seat.cursor.wlr_cursor.attachInputDevice(device.wlr_device);
            seat.cursor.wlr_cursor.mapInputToOutput(device.wlr_device, device.config.map_to_output);
            seat.cursor.wlr_cursor.mapInputToRegion(device.wlr_device, &device.config.map_to_rectangle);
        },
        .@"switch", .tablet_pad => unreachable, // unsupported
    }
}

pub fn detachDevice(seat: *Seat, device: *InputDevice) void {
    seat.cursor.wlr_cursor.detachInputDevice(device.wlr_device);

    if (device.wlr_device.type == .keyboard) {
        const keyboard: *Keyboard = @fieldParentPtr("device", device);
        if (keyboard.group) |group| {
            group.unref(keyboard.pressed.keys());
            keyboard.group = null;
        }
    }
}

pub fn attachSyncedVirtKb(seat: *Seat, wlr_virt_kb: *wlr.VirtualKeyboardV1) void {
    SyncedVirtKb.create(seat, wlr_virt_kb) catch |err| switch (err) {
        error.OutOfMemory => {
            wlr_virt_kb.resource.postNoMemory();
            return;
        },
    };
}

pub fn updateCapabilities(seat: *Seat) void {
    const previous = seat.wlr_seat.capabilities;
    var current: wl.Seat.Capability = .{};

    var it = server.input_manager.devices.iterator(.forward);
    while (it.next()) |device| {
        if (device.seat == seat) {
            switch (device.wlr_device.type) {
                .keyboard => current.keyboard = true,
                .touch => current.touch = true,
                .pointer => current.pointer = true,
                .@"switch", .tablet => {},
                .tablet_pad => unreachable,
            }
        }
    }

    // setImage() is a noop when the seat lacks the pointer capability
    if (!current.pointer) {
        seat.cursor.setImage(.none);
    }
    seat.wlr_seat.setCapabilities(current);
    if (current.pointer and !previous.pointer) {
        seat.cursor.setImage(seat.cursor.wm_image);
    }
}

fn handleRequestSetSelection(
    listener: *wl.Listener(*wlr.Seat.event.RequestSetSelection),
    event: *wlr.Seat.event.RequestSetSelection,
) void {
    const seat: *Seat = @fieldParentPtr("request_set_selection", listener);
    seat.wlr_seat.setSelection(event.source, event.serial);
}

fn handleRequestStartDrag(
    listener: *wl.Listener(*wlr.Seat.event.RequestStartDrag),
    event: *wlr.Seat.event.RequestStartDrag,
) void {
    const seat: *Seat = @fieldParentPtr("request_start_drag", listener);

    // The start_drag request is ignored by wlroots if a drag is currently in progress.
    assert(seat.drag == .none);

    if (seat.wlr_seat.validatePointerGrabSerial(event.origin, event.serial)) {
        log.debug("starting pointer drag", .{});
        seat.wlr_seat.startPointerDrag(event.drag, event.serial);
        return;
    }

    var point: *wlr.TouchPoint = undefined;
    if (seat.wlr_seat.validateTouchGrabSerial(event.origin, event.serial, &point)) {
        log.debug("starting touch drag", .{});
        seat.wlr_seat.startTouchDrag(event.drag, event.serial, point);
        return;
    }

    log.debug("ignoring request to start drag, " ++
        "failed to validate pointer or touch serial {}", .{event.serial});
    if (event.drag.source) |source| source.destroy();
}

fn handleStartDrag(listener: *wl.Listener(*wlr.Drag), wlr_drag: *wlr.Drag) void {
    const seat: *Seat = @fieldParentPtr("start_drag", listener);

    assert(seat.drag == .none);
    switch (wlr_drag.grab_type) {
        .keyboard_pointer => {
            seat.drag = .pointer;
            seat.cursor.mode = .drag;
        },
        .keyboard_touch => seat.drag = .touch,
        .keyboard => unreachable,
    }
    wlr_drag.events.destroy.add(&seat.drag_destroy);

    if (wlr_drag.icon) |wlr_drag_icon| {
        DragIcon.create(wlr_drag_icon, seat) catch {
            log.err("out of memory", .{});
            wlr_drag.seat_client.client.postNoMemory();
            return;
        };
    }
}

pub fn updateDragIcons(seat: *Seat) void {
    var it = server.scene.drag_icons.children.iterator(.forward);
    while (it.next()) |node| {
        const icon = @as(*DragIcon, @ptrCast(@alignCast(node.data)));

        if (icon.wlr_drag_icon.drag.seat == seat.wlr_seat) {
            icon.updatePosition(seat);
        }
    }
}

fn handleDragDestroy(listener: *wl.Listener(*wlr.Drag), _: *wlr.Drag) void {
    const seat: *Seat = @fieldParentPtr("drag_destroy", listener);
    seat.drag_destroy.link.remove();

    // wlroots drops keyboard enter events during a drag, so send the focus
    // the window manager set in the meantime now that the grab has ended.
    seat.keyboardEnterOrLeave(seat.focused.surface());

    switch (seat.drag) {
        .none => unreachable,
        .pointer => {
            seat.cursor.updateState();
        },
        .touch => {},
    }
    seat.drag = .none;
}

fn handleRequestSetPrimarySelection(
    listener: *wl.Listener(*wlr.Seat.event.RequestSetPrimarySelection),
    event: *wlr.Seat.event.RequestSetPrimarySelection,
) void {
    const seat: *Seat = @fieldParentPtr("request_set_primary_selection", listener);
    seat.wlr_seat.setPrimarySelection(event.source, event.serial);
}
