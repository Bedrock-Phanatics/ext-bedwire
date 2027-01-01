const std = @import("std");
const nethernet = @import("nethernet");
const raknet = @import("raknet.zig");

/// What the worker needs from a player's connection, whichever transport it came over.
pub const Connection = union(enum) {
    nethernet: *nethernet.Connection,
    raknet: *raknet.Connection,

    pub const Message = struct { bytes: []const u8, reliable: bool };

    /// Borrowed until the next call.
    pub fn next(self: Connection) !?Message {
        switch (self) {
            .nethernet => |connection| while (try connection.poll()) |event| switch (event) {
                .signal => {},
                .message => |message| return .{ .bytes = message.data, .reliable = message.reliability == .reliable },
            } else return null,
            // Vanilla has one ordered stream over RakNet, and encryption relies on it
            .raknet => |connection| return .{ .bytes = try connection.next() orelse return null, .reliable = true },
        }
    }

    pub fn send(self: Connection, bytes: []const u8) !void {
        switch (self) {
            .nethernet => |connection| try connection.send(bytes, .reliable),
            .raknet => |connection| try connection.send(bytes),
        }
    }

    pub fn sendUnreliable(self: Connection, bytes: []const u8) !void {
        switch (self) {
            .nethernet => |connection| try connection.send(bytes, .unreliable),
            .raknet => return error.Unsupported,
        }
    }

    pub fn setCallback(self: Connection, callback: raknet.Callback) void {
        switch (self) {
            .nethernet => |connection| connection.setCallback(.{ .context = callback.context, .call = callback.call }),
            .raknet => |connection| connection.setCallback(callback),
        }
    }

    /// Reliable bytes still waiting to be sent, including some framing.
    pub fn queuedBytes(self: Connection) usize {
        return switch (self) {
            .nethernet => |connection| connection.diagnostics().reliable.buffered_outgoing_bytes orelse 0,
            .raknet => |connection| connection.queuedBytes(),
        };
    }

    /// Whether the player has everything that was sent.
    pub fn drained(self: Connection) bool {
        return switch (self) {
            .nethernet => |connection| connection.diagnostics().bufferedOutgoingBytes() == 0 and connection.unackedAmount() == 0,
            .raknet => |connection| connection.drained(),
        };
    }

    pub fn waitDeadline(self: Connection) std.Io.Timeout {
        return switch (self) {
            .nethernet => |connection| connection.waitDeadline(),
            .raknet => .none,
        };
    }

    pub fn receivedBytes(self: Connection) u64 {
        return switch (self) {
            inline else => |connection| connection.received_bytes,
        };
    }

    pub fn sentBytes(self: Connection) u64 {
        return switch (self) {
            inline else => |connection| connection.sent_bytes,
        };
    }

    pub fn receivePauses(self: Connection) u64 {
        return switch (self) {
            .nethernet => |connection| connection.callbackStats().receive_pauses,
            .raknet => |connection| connection.receivePauses(),
        };
    }

    pub fn close(self: Connection) void {
        switch (self) {
            inline else => |connection| connection.close(),
        }
    }

    pub fn destroy(self: Connection) void {
        switch (self) {
            inline else => |connection| connection.destroy(),
        }
    }
};
