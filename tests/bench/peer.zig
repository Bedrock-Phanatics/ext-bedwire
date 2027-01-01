//! A game client for benchmarks, over NetherNet or RakNet: it logs in like vanilla and timestamps its traffic.
const std = @import("std");
const bedwire = @import("bedwire");
const nethernet = @import("nethernet");
const raknet = @import("raknet");

const control = bedwire.control;
const Ecdsa = bedwire.crypto.spki.Ecdsa;

/// The version the bench clients announce; the native server never checks it.
pub const protocol_version: i32 = 2225;
pub const minecraft_version = "1.26.60";

/// Text packets that carry an 8-byte send timestamp, so round trips can be measured on echo.
pub const stamp_id = 9;

pub fn nowNs(io: std.Io) u64 {
    return @intCast(std.Io.Clock.awake.now(io).nanoseconds);
}

pub fn clientPool(allocator: std.mem.Allocator) !bedwire.BufferPool {
    return bedwire.BufferPool.init(allocator, .{
        .max_frame_bytes = 4 * 1024 * 1024,
        // Servers merge queued sends, so one batch can carry several 256 KiB pack chunks.
        .max_batch_bytes = 16 * 1024 * 1024,
        .max_packet_bytes = 1024 * 1024,
    }, .{ .rx_slots = 1, .tx_slots = 1 });
}

pub fn stamped(storage: []u8, io: std.Io, size: usize) []const u8 {
    storage[0] = stamp_id;
    std.mem.writeInt(u64, storage[1..9], nowNs(io), .little);
    @memset(storage[9..size], 'p');
    return storage[0..size];
}

/// The key every RakNet client here logs in with, so a server can accept it without reading the login.
pub fn raknetKey() Ecdsa.KeyPair {
    return Ecdsa.KeyPair.generateDeterministic(@splat(7)) catch unreachable;
}

/// Where a server listens on this machine: `<port>` for NetherNet or `raknet:<port>`.
pub const Target = union(enum) {
    nethernet: u16,
    raknet: u16,

    pub fn parse(text: []const u8) !Target {
        const prefix = "raknet:";
        if (std.mem.startsWith(u8, text, prefix)) return .{ .raknet = try std.fmt.parseInt(u16, text[prefix.len..], 10) };
        return .{ .nethernet = try std.fmt.parseInt(u16, text, 10) };
    }
};

pub const Peer = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    connection: union(enum) { nethernet: *nethernet.Connection, raknet: *raknet.Client },
    session: bedwire.Session,
    key: Ecdsa.KeyPair,
    received: usize = 0,
    closed: bool = false,
    latencies: ?*std.ArrayList(u64) = null,

    pub fn connect(allocator: std.mem.Allocator, io: std.Io, target: Target, pool: *bedwire.BufferPool, wakeup: ?*nethernet.Wakeup) !*Peer {
        const self = try allocator.create(Peer);
        errdefer allocator.destroy(self);
        const port = switch (target) {
            .nethernet => |port| port,
            .raknet => |port| {
                const client = try raknet.Client.connect(allocator, io, .{ .ip4 = .loopback(port) }, .{});
                errdefer client.destroy();
                self.* = .{
                    .allocator = allocator,
                    .io = io,
                    .connection = .{ .raknet = client },
                    .session = try bedwire.Session.init(.client, .{ .pool = pool }),
                    .key = raknetKey(),
                };
                return self;
            },
        };
        var origin: [64]u8 = undefined;
        var random: [8]u8 = undefined;
        io.random(&random);
        const connection = try nethernet.dialEndpoint(allocator, io, try std.fmt.bufPrint(&origin, "http://127.0.0.1:{d}", .{port}), std.mem.readInt(u64, &random, .little) | 1, .{
            .allow_anonymous = true,
            .maximum_message_size = 4 * 1024 * 1024,
        });
        errdefer connection.destroy();
        self.* = .{
            .allocator = allocator,
            .io = io,
            .connection = .{ .nethernet = connection },
            .session = try bedwire.Session.init(.client, .{ .pool = pool, .policy = .{ .encryption = .disabled, .batch_header = false } }),
            .key = Ecdsa.KeyPair.generate(io),
        };
        if (wakeup) |shared| connection.peer.subscribe(shared);
        return self;
    }

    pub fn destroy(self: *Peer) void {
        self.session.deinit();
        switch (self.connection) {
            inline else => |connection| connection.destroy(),
        }
        self.allocator.destroy(self);
    }

    pub fn send(self: *Peer, batch: []const []const u8) !void {
        const frame = try self.session.encode(batch);
        defer frame.release();
        switch (self.connection) {
            .nethernet => |connection| try connection.send(frame.bytes, .reliable),
            .raknet => |client| try client.send(frame.bytes, .reliable_ordered, 0),
        }
    }

    /// Handles everything already queued without blocking.
    pub fn pump(self: *Peer) void {
        const connection = switch (self.connection) {
            .nethernet => |connection| connection,
            .raknet => |client| {
                self.pumpRakNet(client, 0);
                return;
            },
        };
        while (!self.closed) {
            const event = connection.poll() catch {
                self.closed = true;
                return;
            } orelse return;
            if (event == .message) self.deliver(event.message.data) catch {
                self.closed = true;
            };
        }
    }

    fn pumpRakNet(self: *Peer, client: *raknet.Client, wait_ms: i64) void {
        // A poll may consume only an ACK. Drain ready datagrams without starving other peers.
        for (0..16) |_| {
            _ = client.poll(.{ .duration = .{ .raw = .fromMilliseconds(wait_ms), .clock = .awake } }, self, onMessage) catch |err| {
                if (err != error.Timeout) self.closed = true;
                return;
            };
            self.closed = client.isClosed();
            if (self.closed or wait_ms != 0) return;
        }
    }

    fn onMessage(context: *anyopaque, payload: raknet.BorrowedPayload) error{ApplicationFailure}!void {
        const self: *Peer = @ptrCast(@alignCast(context));
        self.deliver(payload.bytes) catch return error.ApplicationFailure;
    }

    fn deliver(self: *Peer, payload: []const u8) !void {
        if (try self.read(payload)) {
            var storage: [8]u8 = undefined;
            try self.send(&.{try control.encode(&storage, control.ClientToServerHandshake{})});
            try self.session.advance(.resource_packs);
        }
    }

    /// True when the server asked for encryption, which is then answered.
    fn read(self: *Peer, payload: []const u8) !bool {
        var secured = false;
        var batch = try self.session.ingest(payload);
        defer batch.deinit();
        while (batch.next()) |packet| {
            if (packet.kind == .server_to_client_handshake) {
                try self.session.acceptServerHandshakePacket(self.allocator, packet, self.key.secret_key);
                secured = true;
                continue;
            }
            self.received += 1;
            if (packet.kind == .network_settings) try self.session.negotiateFromSettings(packet);
            if (packet.id == stamp_id and packet.bytes.len >= 9) {
                if (self.latencies) |list| {
                    const sent = std.mem.readInt(u64, packet.bytes[1..9], .little);
                    try list.append(self.allocator, nowNs(self.io) -| sent);
                }
            }
        }
        return secured;
    }

    pub fn waitFor(self: *Peer, count: usize, timeout_ms: u32) !void {
        const end = nowNs(self.io) + @as(u64, timeout_ms) * std.time.ns_per_ms;
        while (self.received < count) {
            if (self.closed) return error.ConnectionClosed;
            if (nowNs(self.io) > end) return error.Timeout;
            const connection = switch (self.connection) {
                .nethernet => |connection| connection,
                .raknet => |client| {
                    self.pumpRakNet(client, 5);
                    continue;
                },
            };
            const token = connection.prepareWait();
            self.pump();
            if (self.received >= count) break;
            connection.peer.wakeup.wait(self.io, token, .{ .duration = .{ .raw = .fromMilliseconds(5), .clock = .awake } }) catch {};
        }
    }

    /// The client half of `serverLogin`: settings, login, packs and spawn.
    pub fn login(self: *Peer) !void {
        var storage: [512]u8 = undefined;
        try self.send(&.{try control.encode(&storage, control.RequestNetworkSettings{ .protocol_version = protocol_version })});
        try self.waitFor(1, 10_000);
        try self.send(&.{try control.encode(&storage, control.Login{ .protocol_version = protocol_version, .connection_request = "bench" })});
        try self.waitFor(4, 10_000);
        try self.send(&.{try control.encode(&storage, control.ResourcePackClientResponse{ .status = .resource_pack_stack_finished, .text = "resourcepackstackfinished" })});
        if (self.session.settle() != .waiting_for_start_game) return error.InvalidState;
        try self.waitFor(6, 10_000);
        if (self.session.settle() != .spawn_ready) return error.InvalidState;
        try self.send(&.{try control.encode(&storage, control.SetLocalPlayerAsInitialised{ .runtime_id = 1 })});
        if (self.session.settle() != .in_game) return error.InvalidState;
        self.received = 0;
    }
};

pub fn raw(storage: []u8, packet_id: u10, body: []const u8) []const u8 {
    const len = bedwire.framing.varint.writeU32(storage, packet_id) catch unreachable;
    @memmove(storage[len..][0..body.len], body);
    return storage[0 .. len + body.len];
}
