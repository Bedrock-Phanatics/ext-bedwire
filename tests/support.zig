const std = @import("std");
const bedwire = @import("bedwire");
const nethernet = @import("nethernet");
const native = @import("native");
const raknet = @import("raknet");
const packets = @import("packets.zig");
const oidc_key = @import("oidc_key.zig");

const testing = std.testing;
pub const Ecdsa = bedwire.crypto.spki.Ecdsa;

pub const loopback = std.Io.net.IpAddress{ .ip4 = .loopback(0) };

pub fn config(overrides: anytype) native.Config {
    var result: native.Config = .{
        .address = loopback,
        .protocol_version = packets.protocol_version,
        .minecraft_version = packets.minecraft_version,
        .authentication = false,
        .max_sessions = 16,
        .max_batch_bytes = 64 * 1024,
        .event_queue_bytes = 1024 * 1024,
        .command_queue_bytes = 1024 * 1024,
        .stats_interval_ms = 50,
        .max_negotiations = 8,
        .http_workers = 8,
    };
    inline for (comptime std.meta.fieldNames(@TypeOf(overrides))) |name| @field(result, name) = @field(overrides, name);
    return result;
}

pub const Deadline = struct {
    io: std.Io,
    end: i96,

    pub fn in(io: std.Io, ms: u32) Deadline {
        return .{ .io = io, .end = std.Io.Clock.awake.now(io).nanoseconds + @as(i96, ms) * std.time.ns_per_ms };
    }

    pub fn expired(self: Deadline) bool {
        return std.Io.Clock.awake.now(self.io).nanoseconds >= self.end;
    }
};

pub const Owned = union(native.Event) {
    connect: u64,
    disconnect: struct { session: u64, reason: native.Reason },
    packet: struct { session: u64, bytes: []u8 },
    login: u64,
    unreliable: struct { session: u64, bytes: []u8 },
    receipt: struct { session: u64, id: u64 },

    pub fn deinit(self: Owned) void {
        switch (self) {
            .packet => |packet| testing.allocator.free(packet.bytes),
            .unreliable => |unreliable| testing.allocator.free(unreliable.bytes),
            else => {},
        }
    }
};

pub fn nextEvent(host: *native.Host, timeout_ms: u32) !Owned {
    const deadline = Deadline.in(host.io(), timeout_ms);
    while (!deadline.expired()) {
        if (host.nextEvent()) |event| {
            const owned: Owned = switch (event) {
                .connect => |c| .{ .connect = c.session },
                .disconnect => |d| .{ .disconnect = .{ .session = d.session, .reason = d.reason } },
                .packet => |p| .{ .packet = .{ .session = p.session, .bytes = try testing.allocator.dupe(u8, p.bytes) } },
                .login => |l| .{ .login = l.session },
                .unreliable => |u| .{ .unreliable = .{ .session = u.session, .bytes = try testing.allocator.dupe(u8, u.bytes) } },
                .receipt => |r| .{ .receipt = .{ .session = r.session, .id = r.id } },
            };
            host.releaseEvents();
            return owned;
        }
        host.releaseEvents();
        host.waitEvents(5);
    }
    return error.Timeout;
}

pub fn expectConnect(host: *native.Host) !u64 {
    const event = try nextEvent(host, 10_000);
    defer event.deinit();
    if (event != .connect) return error.UnexpectedEvent;
    return event.connect;
}

pub fn expectDisconnect(host: *native.Host, session: u64, reason: native.Reason) !void {
    while (true) {
        const event = try nextEvent(host, 10_000);
        defer event.deinit();
        switch (event) {
            .packet => continue,
            .disconnect => |d| {
                try testing.expectEqual(session, d.session);
                try testing.expectEqual(reason, d.reason);
                return;
            },
            else => return error.UnexpectedEvent,
        }
    }
}

/// A vanilla-shaped client. Over NetherNet it uses HTTP signaling, no batch header and no Bedrock encryption, and over
/// RakNet it has the batch header and answers the server's encryption handshake.
pub const Client = struct {
    pub const Link = union(native.Transport) { nethernet: *nethernet.Connection, raknet: *raknet.Client };

    io: std.Io,
    connection: Link,
    encrypted: bool = false,
    /// Off to leave the server's encryption handshake unanswered.
    answers_handshake: bool = true,
    arrived: std.ArrayList([]u8) = .empty,
    wakeup: nethernet.Wakeup = .{},
    pool: bedwire.BufferPool,
    session: bedwire.Session,
    key: Ecdsa.KeyPair,
    received: std.ArrayList([]u8) = .empty,
    unreliable: std.ArrayList([]u8) = .empty,
    closed: bool = false,

    pub fn connect(io: std.Io, port: u16) !*Client {
        return connectWith(io, port, options);
    }

    pub fn connectWith(io: std.Io, port: u16, connection_options: nethernet.ConnectionOptions) !*Client {
        var origin: [64]u8 = undefined;
        var random: [8]u8 = undefined;
        io.random(&random);
        const connection = try nethernet.dialEndpoint(
            testing.allocator,
            io,
            try std.fmt.bufPrint(&origin, "http://127.0.0.1:{d}", .{port}),
            std.mem.readInt(u64, &random, .little) | 1,
            connection_options,
        );
        return adopt(io, connection);
    }

    /// `encrypted` is whether the server is expected to ask for Bedrock's encryption.
    pub fn connectRakNet(io: std.Io, address: std.Io.net.IpAddress, encrypted: bool) !*Client {
        var client_options: raknet.ClientOptions = .{ .handshake_timeout_ms = 2000 };
        client_options.config.session.maximum_queued_outbound_packets = 64 * 1024;
        const client: *raknet.Client = try .connect(testing.allocator, io, address, client_options);
        return create(io, .{ .raknet = client }, encrypted);
    }

    pub const options: nethernet.ConnectionOptions = .{ .allow_anonymous = true, .maximum_message_size = 4 * 1024 * 1024 };

    /// Takes ownership of an established connection, also on failure.
    pub fn adopt(io: std.Io, connection: *nethernet.Connection) !*Client {
        return create(io, .{ .nethernet = connection }, false);
    }

    fn create(io: std.Io, connection: Link, encrypted: bool) !*Client {
        errdefer switch (connection) {
            inline else => |link| link.destroy(),
        };
        const self = try testing.allocator.create(Client);
        errdefer testing.allocator.destroy(self);
        var pool = try bedwire.BufferPool.init(testing.allocator, .{
            .max_frame_bytes = 4 * 1024 * 1024,
            .max_batch_bytes = 1024 * 1024,
            .max_packet_bytes = 1024 * 1024,
        }, .{ .rx_slots = 1, .tx_slots = 1 });
        errdefer pool.deinit();
        self.* = .{
            .io = io,
            .connection = connection,
            .encrypted = encrypted,
            .pool = pool,
            .session = undefined,
            .key = Ecdsa.KeyPair.generate(io),
        };
        self.session = try bedwire.Session.init(.client, .{
            .pool = &self.pool,
            .protocol_version = packets.protocol_version,
            .policy = .{ .encryption = if (encrypted) .required else .disabled, .batch_header = connection == .raknet },
        });
        if (connection == .nethernet) connection.nethernet.peer.subscribe(&self.wakeup);
        return self;
    }

    pub fn destroy(self: *Client) void {
        for (self.received.items) |packet| testing.allocator.free(packet);
        self.received.deinit(testing.allocator);
        for (self.unreliable.items) |message| testing.allocator.free(message);
        self.unreliable.deinit(testing.allocator);
        for (self.arrived.items) |message| testing.allocator.free(message);
        self.arrived.deinit(testing.allocator);
        self.session.deinit();
        switch (self.connection) {
            inline else => |link| link.destroy(),
        }
        self.pool.deinit();
        testing.allocator.destroy(self);
    }

    pub fn send(self: *Client, batch: []const []const u8) !void {
        const frame = try self.session.encode(batch);
        defer frame.release();
        try self.sendRaw(frame.bytes);
    }

    pub fn sendRaw(self: *Client, payload: []const u8) !void {
        switch (self.connection) {
            .nethernet => |connection| try connection.send(payload, .reliable),
            .raknet => |client| try client.send(payload, .reliable_ordered, 0),
        }
    }

    pub fn pump(self: *Client, ms: u32) void {
        const connection = switch (self.connection) {
            .nethernet => |connection| connection,
            .raknet => |client| return self.pumpRakNet(client, ms),
        };
        const token = self.wakeup.prepare();
        while (!self.closed) {
            const event = connection.poll() catch {
                self.closed = true;
                return;
            } orelse break;
            if (event != .message) continue;
            if (event.message.reliability == .unreliable) {
                const copy = testing.allocator.dupe(u8, event.message.data) catch return;
                self.unreliable.append(testing.allocator, copy) catch testing.allocator.free(copy);
                continue;
            }
            self.deliver(event.message.data) catch {
                self.closed = true;
                return;
            };
        }
        self.wakeup.wait(self.io, token, .{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake } }) catch {};
    }

    fn pumpRakNet(self: *Client, client: *raknet.Client, ms: u32) void {
        if (self.closed) return;
        _ = client.poll(.{ .duration = .{ .raw = .fromMilliseconds(@max(ms, 1)), .clock = .awake } }, self, keep) catch |err| if (err != error.Timeout) {
            self.closed = true;
        };
        if (client.isClosed()) self.closed = true;
        defer {
            for (self.arrived.items) |message| testing.allocator.free(message);
            self.arrived.clearRetainingCapacity();
        }
        for (self.arrived.items) |message| self.deliver(message) catch {
            self.closed = true;
            return;
        };
    }

    fn keep(context: *anyopaque, payload: raknet.BorrowedPayload) error{ApplicationFailure}!void {
        const self: *Client = @ptrCast(@alignCast(context));
        const copy = testing.allocator.dupe(u8, payload.bytes) catch return error.ApplicationFailure;
        self.arrived.append(testing.allocator, copy) catch {
            testing.allocator.free(copy);
            return error.ApplicationFailure;
        };
    }

    fn deliver(self: *Client, payload: []const u8) !void {
        var secured = false;
        {
            var batch = try self.session.ingest(payload);
            defer batch.deinit();
            while (batch.next()) |packet| {
                if (packet.kind == .network_settings) try self.session.negotiateFromSettings(packet);
                if (packet.kind == .server_to_client_handshake) {
                    if (!self.encrypted) return error.UnexpectedPacket;
                    if (!self.answers_handshake) continue;
                    try self.session.acceptServerHandshakePacket(testing.allocator, packet, self.key.secret_key);
                    secured = true;
                    continue;
                }
                const copy = try testing.allocator.dupe(u8, packet.bytes);
                errdefer testing.allocator.free(copy);
                try self.received.append(testing.allocator, copy);
            }
        }
        if (secured) {
            var storage: [8]u8 = undefined;
            try self.send(&.{try bedwire.control.encode(&storage, bedwire.control.ClientToServerHandshake{})});
            try self.session.advance(.resource_packs);
        }
    }

    pub fn expectPackets(self: *Client, count: usize, timeout_ms: u32) ![][]u8 {
        const deadline = Deadline.in(self.io, timeout_ms);
        while (self.received.items.len < count) {
            if (deadline.expired()) return error.Timeout;
            self.pump(5);
        }
        return self.received.items[0..count];
    }

    pub fn expectClosed(self: *Client, timeout_ms: u32) !void {
        const deadline = Deadline.in(self.io, timeout_ms);
        while (!self.closed) {
            if (deadline.expired()) return error.Timeout;
            self.pump(5);
        }
    }

    pub fn clear(self: *Client) void {
        for (self.received.items) |packet| testing.allocator.free(packet);
        self.received.clearRetainingCapacity();
    }
};

pub fn expectPacket(host: *native.Host, session: u64, expected: []const u8) !void {
    const event = try nextEvent(host, 5000);
    defer event.deinit();
    if (event != .packet) return error.UnexpectedEvent;
    try testing.expectEqual(session, event.packet.session);
    try testing.expectEqualSlices(u8, expected, event.packet.bytes);
}

/// The same over RakNet, with whatever encryption the host asks for.
pub fn joinRakNet(host: *native.Host, compression: packets.Compression) !struct { client: *Client, session: u64 } {
    const client = try Client.connectRakNet(host.io(), host.raknet_address.?, host.config.raknet_encryption);
    errdefer client.destroy();
    const session = try expectConnect(host);
    try login(host, client, session, compression);
    return .{ .client = client, .session = session };
}

/// Connects and walks the vanilla NetherNet login with the host verifying the client key itself.
pub fn join(host: *native.Host, compression: packets.Compression) !struct { client: *Client, session: u64 } {
    const client = try Client.connect(host.io(), host.local_address.getPort());
    errdefer client.destroy();
    const session = try expectConnect(host);
    try login(host, client, session, compression);
    return .{ .client = client, .session = session };
}

pub fn login(host: *native.Host, client: *Client, session: u64, compression: packets.Compression) !void {
    var a: [4096]u8 = undefined;
    var b: [4096]u8 = undefined;

    const request = packets.request(&a);
    try client.send(&.{request});
    try expectPacket(host, session, request);

    try host.send(session, &.{packets.networkSettings(&b, compression, 1)});
    _ = try client.expectPackets(1, 5000);
    try testing.expectEqual(bedwire.State.authenticating, client.session.state);

    const login_packet = packets.login(&a);
    try client.send(&.{login_packet});
    try expectPacket(host, session, login_packet);
    try host.acceptLogin(session, &bedwire.crypto.spki.encode(client.key.public_key));

    var status: [16]u8 = undefined;
    try host.send(session, &.{ packets.playStatus(&status), packets.resourcePacksInfo(&b) });
    _ = try client.expectPackets(3, 5000);
    try testing.expectEqual(bedwire.State.resource_packs, client.session.state);

    try host.send(session, &.{packets.resourcePackStack(&b)});
    _ = try client.expectPackets(4, 5000);
    const finished = packets.stackFinished(&a);
    try client.send(&.{finished});
    try expectPacket(host, session, finished);
    try testing.expectEqual(bedwire.State.waiting_for_start_game, client.session.settle());

    var start: [16]u8 = undefined;
    var after: [16]u8 = undefined;
    var spawn: [16]u8 = undefined;
    try host.send(session, &.{ packets.startGame(&start), packets.raw(&after, 1020, "after-start"), packets.playerSpawn(&spawn) });
    _ = try client.expectPackets(7, 5000);
    try testing.expectEqual(bedwire.State.spawn_ready, client.session.settle());

    const initialised = packets.initialised(&a);
    try client.send(&.{initialised});
    try expectPacket(host, session, initialised);
    try testing.expectEqual(bedwire.State.in_game, client.session.settle());
    client.clear();
}

/// Replaces Microsoft's signing keys with the test one.
pub fn trustTestIssuer(host: *native.Host) !void {
    const authority = host.worker.authority.?;
    while (true) {
        // The download at startup would overwrite them
        authority.mutex.lockUncancelable(host.io());
        defer authority.mutex.unlock(host.io());
        if (authority.refreshed == null or authority.fetching) {
            authority.mutex.unlock(host.io());
            defer authority.mutex.lockUncancelable(host.io());
            try host.io().sleep(.fromMilliseconds(5), .awake);
            continue;
        }
        if (authority.keys) |keys| keys.deinit();
        authority.keys = null;
        authority.keys = try @typeInfo(@TypeOf(authority.keys)).optional.child.init(testing.allocator, oidc_key.jwks_json, "https://authorization.franchise.minecraft-services.net/", "api://auth-minecraft-services/multiplayer");
        return;
    }
}

/// A Login packet as Microsoft signs it for the holder of `key`.
pub fn signedLogin(io: std.Io, key: Ecdsa.KeyPair, name: []const u8, xuid: []const u8) ![]u8 {
    const allocator = testing.allocator;
    const claims = try std.fmt.allocPrint(
        allocator,
        "{{\"iss\":\"https://authorization.franchise.minecraft-services.net/\",\"aud\":\"api://auth-minecraft-services/multiplayer\",\"exp\":{d},\"cpk\":\"{s}\",\"xname\":\"{s}\",\"xid\":\"{s}\"}}",
        .{ std.Io.Clock.real.now(io).toSeconds() + 3600, bedwire.auth.login.encodedPublicKey(key.public_key), name, xuid },
    );
    defer allocator.free(claims);
    const token = try signRsa(allocator, "{\"alg\":\"RS256\",\"kid\":\"" ++ oidc_key.kid ++ "\"}", claims);
    defer allocator.free(token);
    const client_data = try bedwire.auth.login.sign(allocator, key, "{\"alg\":\"ES384\"}", "{\"ServerAddress\":\"test\"}", .{});
    defer allocator.free(client_data);
    const envelope = try std.fmt.allocPrint(allocator, "{{\"AuthenticationType\":0,\"Token\":\"{s}\"}}", .{token});
    defer allocator.free(envelope);
    const connection_request = try bedwire.auth.encodeConnectionRequest(allocator, .{ .chain_data = envelope, .client_data = client_data }, .{});
    defer allocator.free(connection_request);
    const storage = try allocator.alloc(u8, connection_request.len + 32);
    defer allocator.free(storage);
    return allocator.dupe(u8, try bedwire.auth.login.encodeLoginPacket(@intCast(packets.protocol_version), storage, connection_request, .{}));
}

fn signRsa(allocator: std.mem.Allocator, header: []const u8, payload: []const u8) ![]u8 {
    const encoder = std.base64.url_safe_no_pad.Encoder;
    const header_len = encoder.calcSize(header.len);
    const payload_len = encoder.calcSize(payload.len);
    const bytes = try allocator.alloc(u8, header_len + 1 + payload_len + 1 + encoder.calcSize(256));
    errdefer allocator.free(bytes);
    _ = encoder.encode(bytes[0..header_len], header);
    bytes[header_len] = '.';
    _ = encoder.encode(bytes[header_len + 1 ..][0..payload_len], payload);
    const signed_len = header_len + 1 + payload_len;

    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes[0..signed_len], &hash, .{});
    const digest_info = "\x30\x31\x30\x0d\x06\x09\x60\x86\x48\x01\x65\x03\x04\x02\x01\x05\x00\x04\x20";
    var em: [256]u8 = @splat(0xff);
    em[0] = 0;
    em[1] = 1;
    em[256 - 52] = 0;
    @memcpy(em[256 - 51 ..][0..19], digest_info);
    @memcpy(em[256 - 32 ..], &hash);

    const Modulus = std.crypto.ff.Modulus(4096);
    const n = try Modulus.fromBytes(&oidc_key.n, .big);
    const d = try Modulus.Fe.fromBytes(n, &oidc_key.d, .big);
    const signature = try n.powPublic(try Modulus.Fe.fromBytes(n, &em, .big), d);
    var signature_bytes: [256]u8 = undefined;
    try signature.toBytes(&signature_bytes, .big);
    bytes[signed_len] = '.';
    _ = encoder.encode(bytes[signed_len + 1 ..], &signature_bytes);
    return bytes;
}
