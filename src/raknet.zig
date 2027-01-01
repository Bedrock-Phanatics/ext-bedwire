//! RakNet beside NetherNet, for players and proxies that have no NetherNet connection.
//!
//! The listener runs on its own thread, so a long turn of the network thread never holds up acknowledgements. Both
//! threads share the RakNet state under `Listener.mutex`; it is never held while the listener waits for the network.
const std = @import("std");
const nethernet = @import("nethernet");
const raknet = @import("raknet");

const max_message_bytes = @import("host.zig").max_frame_bytes;

const Mutex = std.Io.Mutex;

// A send can arm a timer earlier than the one being waited for, so waits stay well under the smallest timeout.
const busy_wait_ms = 10;
const idle_wait_ms = 100;
const advertise_interval_ms = 1000;

fn milliseconds(ms: i64) std.Io.Timeout {
    return .{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake } };
}

/// Received messages, copied by the listener thread and read in order by the network thread.
const Inbox = struct {
    const pause_messages = 4 * 1024;
    const max_messages = 16 * 1024;
    /// What can still follow a pause: everything one connection may have waiting for an earlier message.
    const slack_bytes = 4 * max_message_bytes;
    /// Kept between bursts, the rest goes back to the allocator.
    const idle_bytes = 16 * 1024;

    const Buffer = struct {
        bytes: std.ArrayList(u8) = .empty,
        ends: std.ArrayList(u32) = .empty,

        fn deinit(self: *Buffer, allocator: std.mem.Allocator) void {
            self.bytes.deinit(allocator);
            self.ends.deinit(allocator);
        }

        fn reset(self: *Buffer, allocator: std.mem.Allocator) void {
            if (self.bytes.capacity > idle_bytes) self.bytes.clearAndFree(allocator) else self.bytes.clearRetainingCapacity();
            if (self.ends.capacity > idle_bytes / @sizeOf(u32)) self.ends.clearAndFree(allocator) else self.ends.clearRetainingCapacity();
        }
    };

    /// From here on the sender is held back.
    pause_bytes: usize,
    mutex: Mutex = .init,
    filling: Buffer = .{},
    closed: bool = false,
    // Network thread only
    reading: Buffer = .{},
    read: usize = 0,
    /// Whether the last `next` had read everything there was before it.
    emptied: bool = false,

    fn deinit(self: *Inbox, allocator: std.mem.Allocator) void {
        self.filling.deinit(allocator);
        self.reading.deinit(allocator);
    }

    /// True once the sender should wait until the reader catches up.
    fn push(self: *Inbox, allocator: std.mem.Allocator, io: std.Io, message: []const u8) error{ InboxFull, OutOfMemory }!bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const filling = &self.filling;
        if (filling.ends.items.len == max_messages or message.len > self.pause_bytes + slack_bytes - filling.bytes.items.len) return error.InboxFull;
        try filling.ends.ensureUnusedCapacity(allocator, 1);
        try filling.bytes.appendSlice(allocator, message);
        filling.ends.appendAssumeCapacity(@intCast(filling.bytes.items.len));
        return self.shouldPause();
    }

    fn shouldPause(self: *const Inbox) bool {
        const filling = &self.filling;
        return filling.bytes.items.len >= self.pause_bytes or filling.ends.items.len >= pause_messages;
    }

    fn close(self: *Inbox, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.closed = true;
    }

    /// Borrowed until the next call. Everything received before a close still comes first.
    fn next(self: *Inbox, allocator: std.mem.Allocator, io: std.Io) error{ConnectionClosed}!?[]const u8 {
        self.emptied = self.read == self.reading.ends.items.len;
        if (self.emptied) {
            self.reading.reset(allocator);
            self.read = 0;
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            if (self.filling.ends.items.len == 0) return if (self.closed) error.ConnectionClosed else null;
            std.mem.swap(Buffer, &self.filling, &self.reading);
        }
        const start = if (self.read == 0) 0 else self.reading.ends.items[self.read - 1];
        const end = self.reading.ends.items[self.read];
        self.read += 1;
        return self.reading.bytes.items[start..end];
    }
};

pub const Callback = struct {
    context: *anyopaque,
    call: *const fn (*anyopaque) void,
};

/// One player. The network thread owns it, except for what the listener thread does under the lock.
pub const Connection = struct {
    listener: *Listener,
    address: std.Io.net.IpAddress,
    guid: u64,
    inbox: Inbox,
    received_bytes: u64 = 0,
    sent_bytes: u64 = 0,
    // Under the lock
    session: ?*raknet.Session,
    callback: ?Callback = null,
    receive_pauses: u64 = 0,
    /// Set under the lock, the network thread checks it before taking that.
    paused: std.atomic.Value(bool) = .init(false),

    /// Calls back once right away, for what arrived before.
    pub fn setCallback(self: *Connection, callback: Callback) void {
        self.listener.lock();
        defer self.listener.unlock();
        self.callback = callback;
        callback.call(callback.context);
    }

    pub fn next(self: *Connection) error{ConnectionClosed}!?[]const u8 {
        const listener = self.listener;
        const received = try self.inbox.next(listener.allocator, listener.io);
        if (self.inbox.emptied and self.paused.load(.acquire)) {
            listener.lock();
            defer listener.unlock();
            // The producer may have refilled the inbox before we acquired its lock.
            if (!self.inbox.shouldPause()) self.holdSender(false);
        }
        const message = received orelse return null;
        self.received_bytes += message.len;
        return message;
    }

    pub fn send(self: *Connection, bytes: []const u8) !void {
        self.listener.lock();
        defer self.listener.unlock();
        const session = self.session orelse return error.ConnectionClosed;
        if (session.statistics().queued_payload_bytes + bytes.len > self.listener.send_buffer_bytes) return error.Backpressure;
        try session.send(bytes, .reliable_ordered, 0);
        self.sent_bytes += bytes.len;
    }

    /// Bytes RakNet has not sent for the first time yet.
    pub fn queuedBytes(self: *Connection) usize {
        self.listener.lock();
        defer self.listener.unlock();
        return if (self.session) |session| session.statistics().queued_payload_bytes else 0;
    }

    pub fn receivePauses(self: *Connection) u64 {
        self.listener.lock();
        defer self.listener.unlock();
        return self.receive_pauses;
    }

    /// Whether the player acknowledged everything.
    pub fn drained(self: *Connection) bool {
        self.listener.lock();
        defer self.listener.unlock();
        const session = self.session orelse return true;
        const statistics = session.statistics();
        return statistics.queued_payload_bytes == 0 and statistics.recovery_payload_bytes == 0;
    }

    /// Ends the connection at once and tells the player.
    pub fn close(self: *Connection) void {
        self.listener.lock();
        defer self.listener.unlock();
        if (self.session) |session| session.closeNow();
    }

    pub fn destroy(self: *Connection) void {
        const listener = self.listener;
        {
            listener.lock();
            defer listener.unlock();
            self.callback = null;
            if (self.session) |session| {
                session.setUserData(null);
                session.closeNow();
            }
        }
        self.inbox.deinit(listener.allocator);
        listener.allocator.destroy(self);
    }

    // Under the lock, as RakNet's callbacks are
    fn receive(self: *Connection, message: []const u8) !void {
        if (try self.inbox.push(self.listener.allocator, self.listener.io, message)) self.holdSender(true);
        self.wake();
    }

    fn holdSender(self: *Connection, paused: bool) void {
        if (paused and !self.paused.load(.monotonic)) self.receive_pauses += 1;
        self.paused.store(paused, .release);
        if (self.session) |session| session.setReceivePaused(paused);
    }

    fn wake(self: *Connection) void {
        if (self.callback) |callback| callback.call(callback.context);
    }
};

pub const StatusSource = struct {
    context: *anyopaque,
    /// Runs on the listener thread.
    get: *const fn (?*anyopaque) anyerror!nethernet.EndpointServerStatus,
};

pub const Options = struct {
    max_sessions: u32,
    receive_queue_bytes: usize,
    send_buffer_bytes: usize,
    /// Connection attempts per second from one address, 0 for any number.
    handshakes_per_second_per_address: u32,
    status: StatusSource,
    /// Signaled when a connection is waiting in `pollAccept`.
    wakeup: *nethernet.Wakeup,
};

pub const Listener = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    server: *raknet.Server,
    guid: u64,
    status: StatusSource,
    wakeup: *nethernet.Wakeup,
    receive_queue_bytes: usize,
    send_buffer_bytes: usize,
    mutex: Mutex = .init,
    stopping: std.atomic.Value(bool) = .init(false),
    thread: std.Thread = undefined,
    /// For measuring the thread's CPU time.
    thread_id: std.atomic.Value(u64) = .init(0),
    /// Accepted and not yet taken by the network thread. As large as the server, so adding never fails.
    arrivals: std.Deque(*Connection) = .empty,
    /// Lets the network thread skip the lock while nobody joins.
    waiting: std.atomic.Value(usize) = .init(0),
    advertised_ms: i64 = 0,
    /// Socket errors, which don't stop the server for everyone else.
    failures: std.atomic.Value(u64) = .init(0),

    pub fn listen(allocator: std.mem.Allocator, io: std.Io, address: std.Io.net.IpAddress, options: Options) !*Listener {
        var config: raknet.Config = .{};
        config.listener.maximum_connections = options.max_sessions;
        config.protocol.maximum_split_bytes = max_message_bytes;
        config.session.maximum_split_bytes_per_connection = 2 * max_message_bytes;
        config.session.maximum_ordered_bytes = 2 * max_message_bytes;
        // `send_buffer_bytes` is the limit that counts, so even tiny messages must not run out of slots before it
        config.session.maximum_queued_outbound_packets = 256 * 1024;
        config.session.maximum_queued_outbound_bytes = options.send_buffer_bytes + max_message_bytes;

        const self = try allocator.create(Listener);
        errdefer allocator.destroy(self);
        var guid: u64 = 0;
        while (guid == 0) io.random(std.mem.asBytes(&guid));
        self.* = .{
            .allocator = allocator,
            .io = io,
            .server = undefined,
            .guid = guid,
            .status = options.status,
            .wakeup = options.wakeup,
            .receive_queue_bytes = options.receive_queue_bytes,
            .send_buffer_bytes = options.send_buffer_bytes,
        };
        try self.arrivals.ensureTotalCapacityPrecise(allocator, options.max_sessions);
        errdefer self.arrivals.deinit(allocator);
        const rate = if (options.handshakes_per_second_per_address == 0) std.math.maxInt(u32) else options.handshakes_per_second_per_address;
        self.server = try .listen(allocator, io, address, .{
            .config = config,
            .server_guid = guid,
            .advertisement = "",
            .offline_rate_per_second = rate,
            .offline_burst = rate *| 2,
        });
        errdefer self.server.destroy();
        self.advertise();
        self.thread = try std.Thread.spawn(.{ .stack_size = 1024 * 1024 }, run, .{self});
        return self;
    }

    /// Every connection has to be destroyed first, apart from those nobody took.
    pub fn destroy(self: *Listener) void {
        self.stopping.store(true, .release);
        self.thread.join();
        while (self.pollAccept()) |connection| connection.destroy();
        self.server.destroy();
        self.arrivals.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    pub fn localAddress(self: *const Listener) std.Io.net.IpAddress {
        return self.server.localAddress();
    }

    pub fn pollAccept(self: *Listener) ?*Connection {
        if (self.waiting.load(.acquire) == 0) return null;
        self.lock();
        defer self.unlock();
        const connection = self.arrivals.popFront() orelse return null;
        self.waiting.store(self.arrivals.len, .release);
        return connection;
    }

    fn lock(self: *Listener) void {
        self.mutex.lockUncancelable(self.io);
    }

    fn unlock(self: *Listener) void {
        self.mutex.unlock(self.io);
    }

    fn run(self: *Listener) void {
        self.thread_id.store(std.Thread.getCurrentId(), .release);
        const callbacks: raknet.Callbacks = .{ .context = self, .connected = onConnected, .message = onMessage, .disconnected = onDisconnected };
        while (!self.stopping.load(.acquire)) {
            const timeout = timeout: {
                self.lock();
                defer self.unlock();
                break :timeout self.server.pollTimeout(milliseconds(if (self.server.sessions.count() == 0) idle_wait_ms else busy_wait_ms));
            };
            const readable = if (self.server.waitReadable(timeout)) true else |err| switch (err) {
                error.Timeout => false,
                else => failed: {
                    self.failed();
                    self.io.sleep(.fromMilliseconds(busy_wait_ms), .awake) catch {};
                    break :failed false;
                },
            };
            self.lock();
            defer self.unlock();
            const now_ms = std.Io.Clock.awake.now(self.io).toMilliseconds();
            // A zero deadline can mean unread datagrams from the last batch, even on a quiet socket.
            _ = (if (readable or self.server.nextDeadline() == 0)
                self.server.poll(milliseconds(1), callbacks)
            else
                self.server.processTimers(@intCast(now_ms), callbacks)) catch self.failed();
            if (now_ms - self.advertised_ms >= advertise_interval_ms) self.advertise();
        }
    }

    // One bad datagram or a full socket buffer is no reason to stop serving everyone else
    fn failed(self: *Listener) void {
        _ = self.failures.fetchAdd(1, .monotonic);
    }

    fn advertise(self: *Listener) void {
        self.advertised_ms = std.Io.Clock.awake.now(self.io).toMilliseconds();
        const status = self.status.get(self.status.context) catch return;
        var buffer: [1500]u8 = undefined;
        const text = advertisement(&buffer, status, self.guid, self.localAddress().getPort()) catch return;
        // Only fails for a text larger than the buffer above
        self.server.setAdvertisement(text) catch {};
    }

    fn onConnected(context: *anyopaque, session: *raknet.Session) error{ApplicationFailure}!void {
        const self: *Listener = @ptrCast(@alignCast(context));
        if (self.arrivals.len == self.arrivals.buffer.len) return error.ApplicationFailure;
        const connection = self.allocator.create(Connection) catch return error.ApplicationFailure;
        connection.* = .{
            .listener = self,
            .address = session.address,
            .guid = session.client_guid,
            .inbox = .{ .pause_bytes = self.receive_queue_bytes },
            .session = session,
        };
        session.setUserData(connection);
        self.arrivals.pushBackAssumeCapacity(connection);
        self.waiting.store(self.arrivals.len, .release);
        self.wakeup.signal(self.io);
    }

    fn of(session: *raknet.Session) ?*Connection {
        return @ptrCast(@alignCast(session.userData()));
    }

    fn onMessage(_: *anyopaque, session: *raknet.Session, payload: raknet.BorrowedPayload) error{ApplicationFailure}!void {
        const connection = of(session) orelse return;
        connection.receive(payload.bytes) catch return error.ApplicationFailure;
    }

    fn onDisconnected(_: *anyopaque, session: *raknet.Session) void {
        const connection = of(session) orelse return;
        session.setUserData(null);
        connection.session = null;
        connection.inbox.close(connection.listener.io);
        connection.wake();
    }
};

/// The server list entry Minecraft reads from a RakNet ping.
fn advertisement(buffer: []u8, status: nethernet.EndpointServerStatus, guid: u64, port: u16) error{WriteFailed}![]const u8 {
    var w: std.Io.Writer = .fixed(buffer);
    try w.writeAll("MCPE;");
    try writeField(&w, status.name);
    try w.print(";{d};", .{status.protocol});
    try writeField(&w, status.version);
    try w.print(";{d};{d};{d};", .{ status.players, status.max_players, guid });
    try writeField(&w, status.level);
    const mode = switch (status.game_type) {
        1 => "Creative",
        2 => "Adventure",
        else => "Survival",
    };
    try w.print(";{s};1;{d};{d};", .{ mode, port, port });
    return w.buffered();
}

// The client splits on every semicolon a backslash doesn't escape
fn writeField(w: *std.Io.Writer, text: []const u8) !void {
    for (text) |byte| {
        if (byte == ';' or byte == '\\') try w.writeByte('\\');
        try w.writeByte(byte);
    }
}

const testing = std.testing;

test "server list entries escape separators" {
    var buffer: [256]u8 = undefined;
    const status: nethernet.EndpointServerStatus = .{ .name = "a;b\\", .protocol = 2259, .version = "1.26.70", .level = "world", .players = 7, .max_players = 20, .game_type = 1 };
    try testing.expectEqualStrings("MCPE;a\\;b\\\\;2259;1.26.70;7;20;42;world;Creative;1;19132;19132;", try advertisement(&buffer, status, 42, 19132));
    try testing.expectError(error.WriteFailed, advertisement(buffer[0..16], status, 42, 19132));
}

test "an inbox keeps order across swaps, bounds itself and drains before it closes" {
    const allocator = testing.allocator;
    const io = testing.io;
    var inbox: Inbox = .{ .pause_bytes = 1024 };
    defer inbox.deinit(allocator);
    try testing.expect(try inbox.next(allocator, io) == null);
    try testing.expect(!try inbox.push(allocator, io, "one"));
    try testing.expect(!try inbox.push(allocator, io, "two"));
    try testing.expectEqualStrings("one", (try inbox.next(allocator, io)).?);
    try testing.expect(!try inbox.push(allocator, io, "three"));
    try testing.expectEqualStrings("two", (try inbox.next(allocator, io)).?);
    const large = try allocator.alloc(u8, inbox.pause_bytes + Inbox.slack_bytes);
    defer allocator.free(large);
    @memset(large, 1);
    try testing.expectError(error.InboxFull, inbox.push(allocator, io, large));
    inbox.close(io);
    try testing.expectEqualStrings("three", (try inbox.next(allocator, io)).?);
    try testing.expectError(error.ConnectionClosed, inbox.next(allocator, io));

    inbox.closed = false;
    try testing.expect(try inbox.push(allocator, io, large));
    try testing.expectEqual(large.len, (try inbox.next(allocator, io)).?.len);
    try testing.expect(try inbox.next(allocator, io) == null);
    try testing.expect(inbox.reading.bytes.capacity <= Inbox.idle_bytes);

    // A refill between the worker's swap and its resume check must keep the sender paused.
    for (0..Inbox.pause_messages) |_| _ = try inbox.push(allocator, io, "");
    try testing.expect(inbox.emptied and inbox.shouldPause());
    _ = try inbox.next(allocator, io);
    try testing.expect(!inbox.shouldPause());
}
