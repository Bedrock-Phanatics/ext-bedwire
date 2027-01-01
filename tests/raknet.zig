const std = @import("std");
const bedwire = @import("bedwire");
const native = @import("native");
const raknet = @import("raknet");
const build_options = @import("build_options");
const packets = @import("packets.zig");
const support = @import("support.zig");
const integration = @import("integration.zig");

const testing = std.testing;
const gpa = testing.allocator;

fn start(overrides: anytype) !*native.Host {
    var config = support.config(overrides);
    config.raknet_address = support.loopback;
    // Every client here shares one address
    config.raknet_handshake_rate = 0;
    return native.Host.start(gpa, config);
}

fn connect(host: *native.Host) !*support.Client {
    return support.Client.connectRakNet(host.io(), host.raknet_address.?, host.config.raknet_encryption);
}

/// Up to the Login packet, which PHP has not accepted yet.
fn sendLogin(host: *native.Host, client: *support.Client, session: u64) !void {
    var a: [4096]u8 = undefined;
    var b: [64]u8 = undefined;
    const request = packets.request(&a);
    try client.send(&.{request});
    try support.expectPacket(host, session, request);
    try host.send(session, &.{packets.networkSettings(&b, .zlib, 1)});
    _ = try client.expectPackets(1, 5000);
    const login = packets.login(&a);
    try client.send(&.{login});
    try support.expectPacket(host, session, login);
    client.clear();
}

test "a RakNet player logs in with encryption and exchanges batched gameplay" {
    for ([_]packets.Compression{ .zlib, .snappy, .none }) |algorithm| {
        const host = try start(.{});
        defer host.destroy();
        const joined = try support.joinRakNet(host, algorithm);
        const client = joined.client;
        defer client.destroy();
        try testing.expect(client.session.encrypted());

        var a: [64]u8 = undefined;
        var b: [64]u8 = undefined;
        const first = packets.raw(&a, packets.text, "hello");
        const second = packets.raw(&b, packets.text, "world");
        try host.send(joined.session, &.{ first, second });
        const received = try client.expectPackets(2, 5000);
        try testing.expectEqualSlices(u8, first, received[0]);
        try testing.expectEqualSlices(u8, second, received[1]);
        try client.send(&.{ first, second });
        try support.expectPacket(host, joined.session, first);
        try support.expectPacket(host, joined.session, second);

        client.connection.raknet.closeNow();
        try support.expectDisconnect(host, joined.session, .remote);
    }
}

test "a RakNet session without encryption works for a server behind its proxy" {
    const host = try start(.{ .raknet_encryption = false });
    defer host.destroy();
    const joined = try support.joinRakNet(host, .zlib);
    defer joined.client.destroy();
    try testing.expect(!joined.client.session.encrypted());
    var a: [64]u8 = undefined;
    const text = packets.raw(&a, packets.text, "plain");
    try joined.client.send(&.{text});
    try support.expectPacket(host, joined.session, text);
    try host.send(joined.session, &.{text});
    try testing.expectEqualSlices(u8, text, (try joined.client.expectPackets(1, 5000))[0]);
}

test "the connect event names the transport" {
    const host = try start(.{});
    defer host.destroy();
    const rak = try connect(host);
    defer rak.destroy();
    var seen: usize = 0;
    const deadline = support.Deadline.in(host.io(), 5000);
    while (seen < 2) {
        if (deadline.expired()) return error.Timeout;
        const event = host.nextEvent() orelse {
            host.releaseEvents();
            host.waitEvents(5);
            continue;
        };
        const player = event.connect;
        try testing.expect(player.identity == null and !player.issuer_verified);
        if (seen == 0) try testing.expect(std.mem.startsWith(u8, player.address, "127.0.0.1:"));
        _ = try std.fmt.parseInt(u64, player.network_id, 10);
        try testing.expectEqual(if (seen == 0) native.Transport.raknet else .nethernet, player.transport);
        host.releaseEvents();
        seen += 1;
        if (seen == 1) {
            const net = try support.Client.connect(host.io(), host.local_address.getPort());
            net.destroy();
        }
    }
}

test "both transports share the sessions and keep each player's traffic apart" {
    const host = try start(.{});
    defer host.destroy();
    var clients: [6]*support.Client = undefined;
    var sessions: [6]u64 = undefined;
    var count: usize = 0;
    defer for (clients[0..count]) |client| client.destroy();
    while (count < clients.len) : (count += 1) {
        if (count % 2 == 0) {
            const joined = try support.join(host, .zlib);
            clients[count] = joined.client;
            sessions[count] = joined.session;
        } else {
            const joined = try support.joinRakNet(host, .zlib);
            clients[count] = joined.client;
            sessions[count] = joined.session;
        }
    }
    var storage: [16]u8 = undefined;
    for (0..50) |i| for (sessions, 0..) |session, c| try host.send(session, &.{packets.raw(&storage, packets.text, &.{ @intCast(c), @intCast(i) })});
    for (clients, 0..) |client, c| for (try client.expectPackets(50, 5000), 0..) |packet, i| {
        try testing.expectEqualSlices(u8, &.{ @intCast(c), @intCast(i) }, packet[packet.len - 2 ..]);
    };
}

test "what PHP sends during the encryption handshake follows it in order" {
    const host = try start(.{});
    defer host.destroy();
    const client = try connect(host);
    defer client.destroy();
    const session = try support.expectConnect(host);
    try sendLogin(host, client, session);

    const key = bedwire.crypto.spki.encode(client.key.public_key);
    try host.acceptLogin(session, &key);
    // Accepting twice changes nothing
    try host.acceptLogin(session, &key);
    var a: [64]u8 = undefined;
    var b: [64]u8 = undefined;
    var c: [64]u8 = undefined;
    try host.send(session, &.{packets.playStatus(&a)});
    try host.send(session, &.{packets.resourcePacksInfo(&b)});
    try host.sendReceipt(session, 1);
    const goodbye = packets.raw(&c, packets.id(.disconnect), "\x00\x00\x03bye\x00");
    try host.send(session, &.{goodbye});
    try host.disconnect(session);

    // Nothing may be answered while the player still has to prove its key
    try host.io().sleep(.fromMilliseconds(50), .awake);
    try testing.expect(host.nextEvent() == null);
    host.releaseEvents();

    const received = try client.expectPackets(3, 5000);
    try testing.expectEqualSlices(u8, packets.playStatus(&a), received[0]);
    try testing.expectEqualSlices(u8, packets.resourcePacksInfo(&b), received[1]);
    try testing.expectEqualSlices(u8, goodbye, received[2]);
    const receipt = try support.nextEvent(host, 5000);
    try testing.expectEqual(@as(u64, 1), receipt.receipt.id);
    try support.expectDisconnect(host, session, .server);
    try client.expectClosed(5000);
}

test "a login accepted with another key than the player's ends the session" {
    const host = try start(.{});
    defer host.destroy();
    const client = try connect(host);
    defer client.destroy();
    const session = try support.expectConnect(host);
    try sendLogin(host, client, session);
    // The player can't answer a handshake made for a key it does not hold, as with a login copied from someone else
    const other = support.Ecdsa.KeyPair.generate(host.io());
    try host.acceptLogin(session, &bedwire.crypto.spki.encode(other.public_key));
    try client.expectClosed(5000);
    try support.expectDisconnect(host, session, .protocol);
}

test "a signed login reaches PHP once its sender has proven the key" {
    const host = try start(.{ .authentication = true, .login_timeout_ms = 1500 });
    defer host.destroy();
    try support.trustTestIssuer(host);
    var a: [4096]u8 = undefined;
    var b: [64]u8 = undefined;
    for ([_]bool{ true, false }) |honest| {
        const client = try connect(host);
        defer client.destroy();
        const session = try support.expectConnect(host);
        const request = packets.request(&a);
        try client.send(&.{request});
        try support.expectPacket(host, session, request);
        try host.send(session, &.{packets.networkSettings(&b, .zlib, 1)});
        _ = try client.expectPackets(1, 5000);

        // Someone replaying a captured login can't answer the handshake
        client.answers_handshake = honest;
        const login = try support.signedLogin(host.io(), client.key, "Steve", "2535400000000001");
        defer gpa.free(login);
        try client.send(&.{login});
        if (honest) {
            const deadline = support.Deadline.in(host.io(), 5000);
            while (true) {
                if (deadline.expired()) return error.Timeout;
                client.pump(1);
                const event = host.nextEvent() orelse {
                    host.releaseEvents();
                    continue;
                };
                defer host.releaseEvents();
                try testing.expectEqual(session, event.login.session);
                try testing.expectEqualStrings("Steve", event.login.name);
                try testing.expectEqualStrings("2535400000000001", event.login.xuid);
                try testing.expectEqualSlices(u8, &bedwire.crypto.spki.encode(client.key.public_key), event.login.client_key);
                break;
            }
            try support.expectPacket(host, session, login);
            try host.disconnect(session);
            try support.expectDisconnect(host, session, .server);
        } else {
            client.pump(100);
            const event = try support.nextEvent(host, 10_000);
            defer event.deinit();
            try testing.expectEqual(native.Reason.timeout, event.disconnect.reason);
        }
    }
    try testing.expectEqual(@as(u64, 2), host.statistics().native_logins);
}

test "disconnecting a player that ignores the handshake doesn't wait for the login timeout" {
    const host = try start(.{ .login_timeout_ms = 30_000 });
    defer host.destroy();
    const client = try connect(host);
    defer client.destroy();
    client.answers_handshake = false;
    const session = try support.expectConnect(host);
    try sendLogin(host, client, session);
    try host.acceptLogin(session, &bedwire.crypto.spki.encode(client.key.public_key));
    try host.disconnect(session);
    try support.expectDisconnect(host, session, .server);
}

test "an unencrypted answer to the handshake is refused" {
    const host = try start(.{});
    defer host.destroy();
    const client = try connect(host);
    defer client.destroy();
    client.answers_handshake = false;
    const session = try support.expectConnect(host);
    try sendLogin(host, client, session);
    try host.acceptLogin(session, &bedwire.crypto.spki.encode(client.key.public_key));
    client.pump(200);
    try client.sendRaw("\xfe\x00\x01\x04");
    try support.expectDisconnect(host, session, .protocol);
}

test "a player that never answers the handshake times out" {
    const host = try start(.{ .login_timeout_ms = 400 });
    defer host.destroy();
    const client = try connect(host);
    defer client.destroy();
    client.answers_handshake = false;
    const session = try support.expectConnect(host);
    try sendLogin(host, client, session);
    try host.acceptLogin(session, &bedwire.crypto.spki.encode(client.key.public_key));
    var a: [64]u8 = undefined;
    try host.send(session, &.{packets.playStatus(&a)});
    try support.expectDisconnect(host, session, .timeout);
}

test "sends held back for the handshake count against the send buffer" {
    const host = try start(.{ .send_buffer_bytes = 256 * 1024, .command_queue_bytes = 4 * 1024 * 1024 });
    defer host.destroy();
    const client = try connect(host);
    defer client.destroy();
    client.answers_handshake = false;
    const session = try support.expectConnect(host);
    try sendLogin(host, client, session);
    try host.acceptLogin(session, &bedwire.crypto.spki.encode(client.key.public_key));
    const storage = try gpa.alloc(u8, 32 * 1024);
    defer gpa.free(storage);
    @memset(storage, 9);
    for (0..9) |_| host.send(session, &.{storage}) catch |err| if (err != error.Closed) return err;
    try support.expectDisconnect(host, session, .overload);
    try testing.expectEqual(@as(u64, 1), host.statistics().overload_send_buffer);
}

test "large frames cross RakNet intact in both directions" {
    const host = try start(.{ .max_batch_bytes = 2 * 1024 * 1024, .event_queue_bytes = 16 * 1024 * 1024, .command_queue_bytes = 8 * 1024 * 1024 });
    defer host.destroy();
    const joined = try support.joinRakNet(host, .none);
    defer joined.client.destroy();
    const body = try gpa.alloc(u8, 900 * 1024);
    defer gpa.free(body);
    const storage = try gpa.alloc(u8, body.len + 8);
    defer gpa.free(storage);
    const big = integration.numbered(storage, body, 7);
    try host.send(joined.session, &.{big});
    try testing.expectEqualSlices(u8, big, (try joined.client.expectPackets(1, 10_000))[0]);
    try joined.client.send(&.{big});
    const deadline = support.Deadline.in(host.io(), 10_000);
    while (host.nextEvent()) |_| unreachable;
    host.releaseEvents();
    while (true) {
        if (deadline.expired()) return error.Timeout;
        joined.client.pump(1);
        const event = host.nextEvent() orelse {
            host.releaseEvents();
            continue;
        };
        defer host.releaseEvents();
        try testing.expectEqualSlices(u8, big, event.packet.bytes);
        break;
    }
}

test "a stalled PHP side holds RakNet senders back and loses nothing" {
    const host = try start(.{ .packet_rate = 0, .byte_rate = 0, .event_queue_bytes = 512 * 1024, .receive_queue_bytes = 256 * 1024 });
    defer host.destroy();
    const joined = try support.joinRakNet(host, .none);
    const client = joined.client;
    defer client.destroy();

    // Far more than the event ring, the inbox and RakNet's windows hold together
    const count = 6000;
    var body: [1024]u8 = undefined;
    var storage: [body.len + 8]u8 = undefined;
    var sent: u32 = 0;
    var seen: u32 = 0;
    const quiet = support.Deadline.in(host.io(), 1000);
    const deadline = support.Deadline.in(host.io(), 30_000);
    while (seen < count) {
        if (deadline.expired()) return error.Timeout;
        while (sent < count and client.connection.raknet.statistics().queued_payload_bytes < 4 * 1024 * 1024) : (sent += 1) {
            try client.send(&.{integration.numbered(&storage, &body, sent)});
        }
        client.pump(1);
        if (client.closed) return error.ConnectionClosed;
        if (!quiet.expired()) continue;
        while (host.nextEvent()) |event| {
            defer host.releaseEvents();
            if (event != .packet) return error.UnexpectedEvent;
            try testing.expectEqual(seen, std.mem.readInt(u32, event.packet.bytes[1..5], .little));
            seen += 1;
        }
        host.releaseEvents();
    }
    const stats = host.statistics();
    try testing.expect(stats.event_stalls > 0);
    try testing.expectEqual(@as(u64, 0), stats.overload_disconnects);
}

test "a RakNet player that stops reading is disconnected once its send buffer is full" {
    const host = try start(.{ .send_buffer_bytes = 512 * 1024 });
    defer host.destroy();
    const joined = try support.joinRakNet(host, .none);
    defer joined.client.destroy();
    var body: [32 * 1024]u8 = undefined;
    var storage: [body.len + 8]u8 = undefined;
    for (0..512) |i| {
        if (!host.isLive(joined.session)) break;
        integration.sendPatiently(host, joined.session, integration.numbered(&storage, &body, @intCast(i)), null) catch |err| switch (err) {
            error.Closed => break,
            else => return err,
        };
    }
    try support.expectDisconnect(host, joined.session, .overload);
    try testing.expectEqual(@as(u64, 1), host.statistics().overload_send_buffer);
}

test "receipts pace a bulk sender to a slow RakNet reader" {
    const host = try start(.{ .send_buffer_bytes = 512 * 1024 });
    defer host.destroy();
    const joined = try support.joinRakNet(host, .none);
    const client = joined.client;
    defer client.destroy();
    const count = 256;
    const window = 256 * 1024;
    var body: [32 * 1024]u8 = undefined;
    var storage: [body.len + 8]u8 = undefined;
    var sent: u64 = 0;
    var answered: u64 = 0;
    var next: u32 = 0;
    const deadline = support.Deadline.in(host.io(), 30_000);
    while (next < count or answered < count) {
        if (deadline.expired()) return error.Timeout;
        while (sent < count and (sent - answered) * body.len < window) {
            try integration.sendPatiently(host, joined.session, integration.numbered(&storage, &body, @intCast(sent)), client);
            sent += 1;
            try integration.receiptPatiently(host, joined.session, sent);
        }
        client.pump(1);
        try integration.checkNumbered(client, &next);
        try integration.takeReceipts(host, joined.session, &answered);
    }
    try testing.expectEqual(@as(u64, 0), host.statistics().overload_disconnects);
}

test "unreliable sends are dropped, RakNet players have no channel for them" {
    const host = try start(.{ .unreliable_events = true });
    defer host.destroy();
    const joined = try support.joinRakNet(host, .none);
    defer joined.client.destroy();
    try host.sendUnreliable(joined.session, "voice");
    var a: [64]u8 = undefined;
    const text = packets.raw(&a, packets.text, "after");
    try host.send(joined.session, &.{text});
    try testing.expectEqualSlices(u8, text, (try joined.client.expectPackets(1, 5000))[0]);
    try testing.expectEqual(@as(u64, 1), host.statistics().unreliable_dropped);
}

test "a RakNet ping shows the status" {
    const host = try start(.{ .stats_interval_ms = 50 });
    defer host.destroy();
    host.setStatus("Name; here", "world", 40, 1);
    const joined = try support.joinRakNet(host, .none);
    defer joined.client.destroy();
    const deadline = support.Deadline.in(host.io(), 5000);
    while (true) {
        if (deadline.expired()) return error.Timeout;
        var buffer: [2048]u8 = undefined;
        const pong = try raknet.ping(host.io(), host.raknet_address.?, &buffer, 2000);
        if (std.mem.startsWith(u8, pong.advertisement, "MCPE;Name\\; here;2259;1.26.70;1;40;") and
            std.mem.indexOf(u8, pong.advertisement, ";world;Creative;1;") != null) return;
        joined.client.pump(50);
    }
}

test "a full server refuses RakNet players and takes them again afterwards" {
    const host = try start(.{ .max_sessions = 1 });
    defer host.destroy();
    const first = try support.joinRakNet(host, .none);
    {
        defer first.client.destroy();
        try testing.expectError(error.NoFreeIncomingConnections, connect(host));
    }
    try support.expectDisconnect(host, first.session, .remote);
    const second = try support.joinRakNet(host, .none);
    defer second.client.destroy();
    try testing.expect(second.session != first.session);
}

test "malformed RakNet traffic only ends its own session" {
    const host = try start(.{});
    defer host.destroy();
    const good = try support.joinRakNet(host, .none);
    defer good.client.destroy();
    const bad = try support.joinRakNet(host, .none);
    defer bad.client.destroy();
    try bad.client.sendRaw("\xfe\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff");
    try support.expectDisconnect(host, bad.session, .protocol);
    var a: [64]u8 = undefined;
    const text = packets.raw(&a, packets.text, "still here");
    try good.client.send(&.{text});
    try support.expectPacket(host, good.session, text);
}

test "stopping delivers what was sent to RakNet players and closes them" {
    const host = try start(.{});
    defer host.destroy();
    const joined = try support.joinRakNet(host, .none);
    defer joined.client.destroy();
    var a: [64]u8 = undefined;
    const goodbye = packets.raw(&a, packets.id(.disconnect), "\x00\x00\x03bye\x00");
    try host.send(joined.session, &.{goodbye});
    const Stopper = struct {
        fn run(target: *native.Host) void {
            target.stop(2000);
        }
    };
    const thread = try std.Thread.spawn(.{}, Stopper.run, .{host});
    const received = joined.client.expectPackets(1, 5000);
    const closed = joined.client.expectClosed(5000);
    thread.join();
    try testing.expectEqualSlices(u8, goodbye, (try received)[0]);
    try closed;
    try support.expectDisconnect(host, joined.session, .shutdown);
}

test "RakNet options that would weaken authentication are refused" {
    var config = support.config(.{ .authentication = true });
    config.raknet_address = support.loopback;
    config.raknet_encryption = false;
    try testing.expectError(error.InvalidRakNetConfig, native.Host.start(gpa, config));
    const key = bedwire.crypto.spki.encode(support.Ecdsa.KeyPair.generate(testing.io).public_key);
    const keys = [_][]const u8{&key};
    config = support.config(.{ .trusted_identities_only = true, .trusted_identity_keys = &keys });
    config.raknet_address = support.loopback;
    try testing.expectError(error.InvalidRakNetConfig, native.Host.start(gpa, config));
}

test "a RakNet port already in use fails the start and leaves nothing behind" {
    const host = try start(.{});
    defer host.destroy();
    var config = support.config(.{});
    config.raknet_address = host.raknet_address;
    try testing.expectError(error.AddressInUse, native.Host.start(gpa, config));
}

test "RakNet connection churn leaves nothing behind" {
    const host = try start(.{ .max_sessions = 8 });
    defer host.destroy();
    for (0..build_options.stress_rounds * 8) |_| {
        const joined = try support.joinRakNet(host, .zlib);
        joined.client.destroy();
        try support.expectDisconnect(host, joined.session, .remote);
    }
    try testing.expectEqual(@as(u64, 0), host.statistics().sessions);
}

test "stopping during a RakNet flood neither deadlocks nor leaks" {
    const host = try start(.{ .packet_rate = 0 });
    defer host.destroy();
    const joined = try support.joinRakNet(host, .none);
    defer joined.client.destroy();
    var a: [256]u8 = undefined;
    const text = packets.raw(&a, packets.text, &@as([200]u8, @splat('x')));
    for (0..500) |_| {
        joined.client.send(&.{text}) catch break;
        host.send(joined.session, &.{text}) catch {};
    }
    host.stop(0);
    try testing.expect(!host.running());
}
