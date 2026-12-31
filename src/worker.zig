//! The network thread. It owns every connection and Bedwire session and never touches Zend.
const std = @import("std");
const bedwire = @import("bedwire");
const nethernet = @import("nethernet");

const host_mod = @import("host.zig");
const raknet = @import("raknet.zig");
const Connection = @import("connection.zig").Connection;

const Config = host_mod.Config;
const Shared = host_mod.Shared;
const Statistics = host_mod.Statistics;
const Event = host_mod.Event;
const Command = host_mod.Command;
const Reason = host_mod.Reason;
const Overload = host_mod.Overload;
const Authority = nethernet.identity_issuer.Authority;

const Phase = enum { free, open, draining };

const Receipt = struct { id: u64, sent_at: u64 };
/// Receipts a session can have waiting. Past this the newest one absorbs the next, which only delays its event.
const max_receipts = 16;

/// The encryption handshake RakNet needs after the login, which PHP never sees.
const Securing = enum {
    /// Not started, or none is needed.
    none,
    /// The player's key is known, so the handshake can go out.
    due,
    /// Waiting for the player's answer, with PHP's commands held back in `Slot.held`.
    waiting,
};

const Slot = struct {
    owner: *Worker = undefined,
    generation: u32 = 0,
    phase: Phase = .free,
    /// Has a deadline to meet, so it is polled even when nothing arrived.
    timed: bool = false,
    /// Position in `Worker.active`.
    position: u32 = 0,
    connection: Connection = undefined,
    session: bedwire.Session = undefined,
    reason: Reason = .remote,
    logged_in: bool = false,
    opened_ms: u64 = 0,
    drain_deadline_ms: u64 = 0,
    tokens: u32 = 0,
    refilled_ms: u64 = 0,
    byte_tokens: u64 = 0,
    bytes_refilled_ms: u64 = 0,
    /// Compressed bytes handed to the reliable channel, which receipts measure the send buffer against.
    reliable_sent: u64 = 0,
    /// Oldest first, so `sent_at` only grows along the list.
    receipts: [max_receipts]Receipt = undefined,
    receipts_len: u8 = 0,
    /// Whether Bedrock's own encryption runs on top of the transport.
    encrypted: bool = false,
    securing: Securing = .none,
    /// Commands for after the handshake, each behind its tag and length.
    held: std.ArrayList(u8) = .empty,
    /// When a disconnect held back in there stops waiting for the player's answer.
    held_disconnect_ms: ?u64 = null,
    /// A login verified here but not yet proven to be the sender's, as the events PHP gets once it is.
    unproven: ?Unproven = null,
};

const Unproven = struct {
    login: []u8,
    packet: []u8,

    fn deinit(self: Unproven, allocator: std.mem.Allocator) void {
        allocator.free(self.login);
        allocator.free(self.packet);
    }
};

/// Bedwire's view of the JWKS that nethernet's authority last fetched.
const Keys = struct {
    source: []u8 = &.{},
    set: ?bedwire.auth.KeySet = null,

    fn deinit(self: *Keys, allocator: std.mem.Allocator) void {
        if (self.set) |*set| set.deinit();
        allocator.free(self.source);
        self.* = .{};
    }
};

/// LAN discovery and signaling, which vanilla clients use to find servers on the local network.
const Lan = struct {
    discovery: *nethernet.Discovery,
    listener: *nethernet.LanListener,
    version: u32 = 0,
    players: u32 = std.math.maxInt(u32),

    fn open(allocator: std.mem.Allocator, io: std.Io, config: *const Config, connection: nethernet.ConnectionOptions, wakeup: *nethernet.Wakeup) !Lan {
        const address: std.Io.net.IpAddress = switch (config.address) {
            .ip4 => .{ .ip4 = .unspecified(config.lan_port) },
            .ip6 => .{ .ip6 = .unspecified(config.lan_port) },
        };
        const discovery = try nethernet.Discovery.listen(allocator, io, address, .{ .keep_responses = false });
        errdefer discovery.destroy();
        const listener = try nethernet.LanListener.listen(allocator, discovery, .{
            .connection = connection,
            .maximum_negotiations = config.max_negotiations,
            .wakeup = wakeup,
        });
        return .{ .discovery = discovery, .listener = listener };
    }

    fn close(self: *Lan) void {
        self.listener.destroy();
        self.discovery.destroy();
    }
};

/// Decides which client identities signaling accepts: those Minecraft's keys signed, and self-signed ones
/// whose key is configured as trusted, such as a proxy's. With `only`, just the trusted ones.
const Trust = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    authority: ?*Authority,
    keys: []const []const u8,
    only: bool,

    /// Without authentication every client is accepted, and the identity digest still lets PHP recognise proxies.
    /// LAN offers are verified on the network thread, so they never wait on downloading Minecraft's keys.
    fn verifier(self: *Trust, comptime cached: bool) ?nethernet.sdp_identity.Verifier {
        if (self.authority == null and !self.only) return null;
        return .{ .context = self, .verify = if (cached) verifyCached else verify };
    }

    fn verify(context: ?*anyopaque, token: []const u8) anyerror!?nethernet.sdp_identity.Key {
        const self: *Trust = @ptrCast(@alignCast(context.?));
        if (try self.listed(token)) |key| return key;
        if (self.only) return error.UntrustedIssuer;
        const authority = self.authority.?;
        return authority.verifier().verify(authority, token);
    }

    fn verifyCached(context: ?*anyopaque, token: []const u8) anyerror!?nethernet.sdp_identity.Key {
        const self: *Trust = @ptrCast(@alignCast(context.?));
        if (try self.listed(token)) |key| return key;
        if (self.only) return error.UntrustedIssuer;
        const authority = self.authority.?;
        return authority.cachedVerifier().verify(authority, token);
    }

    /// Listed keys are checked first, since it is cheap and never waits on fetching Minecraft's keys.
    fn listed(self: *Trust, token: []const u8) !?nethernet.sdp_identity.Key {
        if (self.keys.len == 0) return null;
        const key = try nethernet.identity.claimPublicKey(self.allocator, token, std.Io.Clock.real.now(self.io).toSeconds(), .client);
        const der = bedwire.crypto.spki.encode(key);
        for (self.keys) |trusted| if (std.mem.eql(u8, trusted, &der)) return key;
        return null;
    }
};

pub const Worker = struct {
    /// Event space held back so every live session's disconnect is always delivered.
    pub const obligation_bytes = 32;
    /// One disconnect may wrap the ring and pad up to 16 bytes, which a lone session's 8 bytes of slack can't cover.
    const obligation_wrap_bytes = 16;
    /// What one frame's events take beyond its bytes: a header and padding for each packet, and a login.
    pub const message_slack = 32 * 1024;
    const commands_per_turn = 4096;
    /// Sends are compressed here, so a turn takes a bounded share of them before it reads the network again.
    const command_bytes_per_turn = 1024 * 1024;
    const messages_per_turn = 64;
    const drain_poll_ms = 10;
    /// What a closing session gets to receive what was already sent.
    const drain_timeout_ms = 2000;
    /// Nothing signals when SCTP takes data out of the send buffer, so waiting receipts are checked on a timer.
    const receipt_poll_ms = 2;

    allocator: std.mem.Allocator,
    io: std.Io,
    shared: *Shared,
    config: *const Config,
    listener: *nethernet.EndpointListener,
    lan: ?Lan,
    raknet_listener: ?*raknet.Listener,
    /// Proves the server's side of a session's encryption.
    identity_key: nethernet.IdentityKeyPair,
    trust: *Trust,
    authority: ?*Authority,
    keys: Keys = .{},
    ice_servers: [][*:0]const u8,
    pool: bedwire.BufferPool,
    limits: bedwire.Limits,
    slots: []Slot,
    /// One bit per slot with something to read, set from NetherNet's threads so a turn skips idle sessions.
    ready: []std.atomic.Value(usize),
    /// Slots with `Slot.timed` set.
    timed: usize = 0,
    /// Poll every session on the next turn.
    sweep: bool = true,
    free: []u32,
    free_len: usize,
    active: []u32,
    active_len: usize = 0,
    draining: usize = 0,
    /// Slots with receipts waiting.
    receipting: usize = 0,
    group: [host_mod.max_packets_per_batch][]const u8 = undefined,
    /// Sessions point here, so it lives as long as the worker.
    directions: ?bedwire.Directions,

    stats: Statistics = .{},
    closed_bytes_received: u64 = 0,
    closed_bytes_sent: u64 = 0,
    next_tick_ms: u64 = 0,
    next_drain_ms: u64 = 0,
    next_receipt_ms: u64 = 0,
    shutdown_deadline: ?u64 = null,
    stalled: bool = false,
    dirty: bool = false,

    pub fn create(allocator: std.mem.Allocator, io: std.Io, shared: *Shared, config: *const Config) !*Worker {
        const self = try allocator.create(Worker);
        errdefer allocator.destroy(self);

        var limits: bedwire.Limits = .{
            .max_frame_bytes = host_mod.max_frame_bytes,
            .max_batch_bytes = config.max_batch_bytes,
            .max_packet_bytes = config.max_batch_bytes,
        };
        limits.max_connection_request_bytes = @min(limits.max_connection_request_bytes, config.max_batch_bytes);
        // Sessions are served one at a time, so one receive and one send buffer cover all of them.
        // Level 1 halves the time a batch takes to compress and makes game traffic about 6% larger than level 3
        var pool = try bedwire.BufferPool.init(allocator, limits, .{ .rx_slots = 1, .tx_slots = 1, .deflate_level = 1 });
        errdefer pool.deinit();

        const slots = try allocator.alloc(Slot, config.max_sessions);
        errdefer allocator.free(slots);
        @memset(slots, .{});
        const ready = try allocator.alloc(std.atomic.Value(usize), (slots.len + @bitSizeOf(usize) - 1) / @bitSizeOf(usize));
        errdefer allocator.free(ready);
        @memset(ready, .init(0));
        const free = try allocator.alloc(u32, config.max_sessions);
        errdefer allocator.free(free);
        for (free, 0..) |*index, i| index.* = @intCast(config.max_sessions - 1 - i);
        const active = try allocator.alloc(u32, config.max_sessions);
        errdefer allocator.free(active);

        const authority: ?*Authority = if (config.authentication) blk: {
            const value = try allocator.create(Authority);
            value.* = .init(allocator, io);
            value.refreshInBackground();
            break :blk value;
        } else null;
        errdefer if (authority) |value| {
            value.deinit();
            allocator.destroy(value);
        };

        const trust = try allocator.create(Trust);
        errdefer allocator.destroy(trust);
        trust.* = .{ .allocator = allocator, .io = io, .authority = authority, .keys = config.trusted_identity_keys, .only = config.trusted_identities_only };
        const ice_servers = try allocator.alloc([*:0]const u8, config.ice_servers.len);
        errdefer allocator.free(ice_servers);
        for (ice_servers, config.ice_servers) |*pointer, server| pointer.* = server.ptr;

        // One identity for HTTP and LAN signaling, so a player confirms the server once.
        const identity_key = if (config.identity_file) |path| try nethernet.identity_file.loadOrCreate(io, allocator, path) else nethernet.IdentityKeyPair.generate(io);
        const connection: nethernet.ConnectionOptions = .{
            .server_identity_key = identity_key,
            .allow_anonymous = authority == null,
            .verify_client = trust.verifier(false),
            .maximum_message_size = host_mod.max_frame_bytes,
            .native = .{
                .queue_bytes = config.receive_queue_bytes,
                .maximum_buffered_send = config.send_buffer_bytes,
                .port_range_begin = config.port_range_begin,
                .port_range_end = config.port_range_end,
                .enable_ice_udp_mux = config.udp_mux,
                .ice_servers = ice_servers,
                .bind_address = config.bind_address,
            },
        };
        const listener = try nethernet.EndpointListener.listen(allocator, io, config.address, .{
            .connection = connection,
            .maximum_negotiations = config.max_negotiations,
            .maximum_negotiations_per_address = if (config.max_negotiations_per_address == 0) null else config.max_negotiations_per_address,
            .maximum_connections_per_address = if (config.max_connections_per_address == 0) null else config.max_connections_per_address,
            .maximum_http_workers = config.http_workers,
            .request_read_timeout_ms = 2000,
            .maximum_pending_accepts = config.max_negotiations,
            .status_provider = .{ .context = shared, .get = status },
            .advertise_addresses = config.advertise_addresses,
            .wakeup = &shared.wakeup,
        });
        errdefer listener.destroy();
        var lan_connection = connection;
        lan_connection.verify_client = trust.verifier(true);
        var lan: ?Lan = if (config.lan_port != 0) try Lan.open(allocator, io, config, lan_connection, &shared.wakeup) else null;
        errdefer if (lan) |*value| value.close();
        const raknet_listener: ?*raknet.Listener = if (config.raknet_address) |address| try .listen(allocator, io, address, .{
            .max_sessions = config.max_sessions,
            .receive_queue_bytes = config.receive_queue_bytes,
            .send_buffer_bytes = config.send_buffer_bytes,
            .handshakes_per_second_per_address = config.raknet_handshake_rate,
            .status = .{ .context = shared, .get = status },
            .wakeup = &shared.wakeup,
        }) else null;
        errdefer comptime unreachable;

        self.* = .{
            .allocator = allocator,
            .io = io,
            .shared = shared,
            .config = config,
            .listener = listener,
            .lan = lan,
            .raknet_listener = raknet_listener,
            .identity_key = identity_key,
            .trust = trust,
            .ice_servers = ice_servers,
            .authority = authority,
            .pool = pool,
            .limits = limits,
            .slots = slots,
            .ready = ready,
            .free = free,
            .free_len = free.len,
            .active = active,
            .directions = if (config.serverbound_packets) |ids| .{ .client = ids } else null,
        };
        self.next_tick_ms = self.clock() + config.stats_interval_ms;
        self.advertise();
        return self;
    }

    pub fn destroy(self: *Worker) void {
        self.listener.destroy();
        if (self.lan) |*lan| lan.close();
        if (self.raknet_listener) |listener| listener.destroy();
        self.allocator.destroy(self.trust);
        self.allocator.free(self.ice_servers);
        self.keys.deinit(self.allocator);
        if (self.authority) |authority| {
            authority.deinit();
            self.allocator.destroy(authority);
        }
        self.allocator.free(self.active);
        self.allocator.free(self.free);
        self.allocator.free(self.ready);
        self.allocator.free(self.slots);
        self.pool.deinit();
        self.allocator.destroy(self);
    }

    pub fn run(self: *Worker) void {
        self.shared.worker_thread.store(std.Thread.getCurrentId(), .release);
        defer self.finish();
        while (true) {
            const token = self.shared.wakeup.prepare();
            // Set again below while the event ring is still short, otherwise a past stall would keep the loop from spinning.
            self.stalled = false;
            const commands_left = self.processCommands();
            self.acceptConnections();
            const messages_left = self.pumpConnections();

            const now = self.clock();
            if (self.draining != 0 and now >= self.next_drain_ms) {
                self.drainClosing(now);
                self.next_drain_ms = now + drain_poll_ms;
            }
            if (self.receipting != 0 and now >= self.next_receipt_ms) {
                self.pollReceipts();
                self.next_receipt_ms = now + receipt_poll_ms;
            }
            if (now >= self.next_tick_ms) {
                self.tick(now);
                self.next_tick_ms = now + self.config.stats_interval_ms;
            }
            self.publishStats();
            self.publishEvents();

            if (self.shutdown_deadline == null and self.shared.stop_requested.load(.seq_cst)) {
                // PHP is waiting in stop by now, so what it queued before is all there will be
                if (self.shared.stop_timeout_ms.load(.monotonic) != 0) while (self.processCommands()) {};
                self.beginShutdown(now);
            }
            if (self.shutdown_deadline) |end| {
                if (self.active_len == 0 or now >= end) return;
            }
            // A full event ring only holds back reading, sends still go out
            if (commands_left or (messages_left and !self.stalled)) continue;

            self.shared.wakeup.wait(self.io, token, self.waitUntil(now)) catch {};
        }
    }

    fn waitUntil(self: *Worker, now: u64) std.Io.Timeout {
        var until = self.next_tick_ms;
        if (self.draining != 0) until = @min(until, now + drain_poll_ms);
        if (self.receipting != 0) until = @min(until, self.next_receipt_ms);
        if (self.shutdown_deadline) |end| until = @min(until, end);
        var earliest = std.Io.Clock.awake.now(self.io).addDuration(.fromMilliseconds(@intCast(until -| now)));
        // A stalled session isn't polled, so its deadline would only wake the loop to find it still due
        if (self.timed != 0 and !self.stalled) for (self.active[0..self.active_len]) |index| earlier(&earliest, self.slots[index].connection.waitDeadline());
        if (self.lan) |lan| {
            earlier(&earliest, lan.discovery.tickDeadline());
            for (lan.listener.pending) |pending| if (pending) |connection| earlier(&earliest, connection.waitDeadline());
        }
        return .{ .deadline = .{ .raw = earliest, .clock = .awake } };
    }

    fn earlier(earliest: *std.Io.Timestamp, timeout: std.Io.Timeout) void {
        switch (timeout) {
            .deadline => |at| if (at.raw.nanoseconds < earliest.nanoseconds) {
                earliest.* = at.raw;
            },
            else => {},
        }
    }

    fn finish(self: *Worker) void {
        while (self.active_len != 0) self.release(&self.slots[self.active[self.active_len - 1]]);
        self.sumTraffic();
        self.publishStats();
        self.publishEvents();
        self.shared.exited.store(true, .seq_cst);
        self.shared.notifyConsumer(self.io);
    }

    fn beginShutdown(self: *Worker, now: u64) void {
        for (self.active[0..self.active_len]) |index| self.close(&self.slots[index], .shutdown, now);
        self.shutdown_deadline = now + self.shared.stop_timeout_ms.load(.monotonic);
    }

    fn clock(self: *Worker) u64 {
        const ns = std.Io.Clock.awake.now(self.io).nanoseconds;
        return @intCast(@divTrunc(ns, std.time.ns_per_ms));
    }

    fn status(context: ?*anyopaque) anyerror!nethernet.EndpointServerStatus {
        const shared: *Shared = @ptrCast(@alignCast(context.?));
        const Copy = struct {
            threadlocal var name: host_mod.Status.Text = .{};
            threadlocal var level: host_mod.Status.Text = .{};
            threadlocal var version: host_mod.Status.Text = .{};
        };
        const current = &shared.status;
        // Copied per HTTP thread so PHP can change the status while a response is being written.
        current.mutex.lockUncancelable(current.io);
        defer current.mutex.unlock(current.io);
        Copy.name = current.name;
        Copy.level = current.level;
        Copy.version = current.minecraft_version;
        return .{
            .name = Copy.name.slice(),
            .protocol = current.protocol,
            .version = Copy.version.slice(),
            .level = Copy.level.slice(),
            .players = @intCast(@min(shared.stats[0].load(.monotonic), current.max_players)),
            .max_players = current.max_players,
            .game_type = current.game_type,
        };
    }

    fn reserveObligations(self: *const Worker, extra: usize) usize {
        return (self.active_len + extra) * obligation_bytes + obligation_wrap_bytes;
    }

    /// Event space one more frame may take, counting the padding a wrap inside it leaves behind.
    fn frameRoom(self: *const Worker) usize {
        const frame = self.config.max_batch_bytes + message_slack;
        const tail = self.shared.events.untilWrap();
        return self.reserveObligations(0) + frame + if (tail < frame) tail else 0;
    }

    fn emit(self: *Worker, event: Event, len: usize) ?[]u8 {
        return self.shared.events.reserve(@backingInt(event), len, self.reserveObligations(0));
    }

    fn commitEvent(self: *Worker) void {
        self.shared.events.commit();
        self.dirty = true;
    }

    fn publishEvents(self: *Worker) void {
        if (!self.dirty) return;
        self.dirty = false;
        self.shared.events.publish();
        self.shared.notifyConsumer(self.io);
    }

    /// Counters are published every turn, while live byte totals are summed only on the tick.
    fn publishStats(self: *Worker) void {
        self.stats.sessions = self.active_len;
        self.shared.storeStats(self.stats);
    }

    fn sumTraffic(self: *Worker) void {
        var received = self.closed_bytes_received;
        var sent = self.closed_bytes_sent;
        for (self.active[0..self.active_len]) |index| {
            const connection = self.slots[index].connection;
            received += connection.receivedBytes();
            sent += connection.sentBytes();
        }
        self.stats.bytes_received = received;
        self.stats.bytes_sent = sent;
    }

    fn sessionId(self: *const Worker, slot: *const Slot) u64 {
        return host_mod.sessionId(self.indexOf(slot), slot.generation);
    }

    fn indexOf(self: *const Worker, slot: *const Slot) u32 {
        return @intCast((@intFromPtr(slot) - @intFromPtr(self.slots.ptr)) / @sizeOf(Slot));
    }

    fn resolve(self: *Worker, id: u64) ?*Slot {
        const parts = host_mod.sessionParts(id) orelse return null;
        if (parts.index >= self.slots.len) return null;
        const slot = &self.slots[parts.index];
        if (slot.phase != .open or slot.generation != parts.generation) return null;
        return slot;
    }

    fn acceptConnections(self: *Worker) void {
        while (self.listener.pollAccept() catch null) |connection| self.open(.{ .nethernet = connection });
        if (self.lan) |lan| while (lan.listener.pollAccept() catch null) |connection| self.open(.{ .nethernet = connection });
        if (self.raknet_listener) |listener| while (listener.pollAccept()) |connection| self.open(.{ .raknet = connection });
    }

    /// Keeps the LAN advertisement in step with the status PHP sets and the live player count.
    fn advertise(self: *Worker) void {
        const lan = &(self.lan orelse return);
        const current = &self.shared.status;
        current.mutex.lockUncancelable(self.io);
        defer current.mutex.unlock(self.io);
        const players: u32 = @intCast(@min(self.active_len, current.max_players));
        if (lan.version == current.version and lan.players == players) return;
        lan.discovery.setServerData(.{
            .server_name = current.name.slice(),
            .protocol = @intCast(self.config.protocol_version),
            .version = self.config.minecraft_version,
            .level_name = current.level.slice(),
            .game_type = current.game_type,
            .player_count = @intCast(players),
            .max_player_count = @intCast(@min(current.max_players, std.math.maxInt(i32))),
            .accepts_online_auth = self.authority != null,
            .accepts_self_signed_auth = self.authority == null,
        }) catch return;
        lan.version = current.version;
        lan.players = players;
    }

    fn open(self: *Worker, connection: Connection) void {
        var address_buffer: [256]u8 = undefined;
        var unused: [256]u8 = undefined;
        var id_buffer: [20]u8 = undefined;
        const address: []const u8, const network_id: []const u8, const public_key, const issuer_verified = switch (connection) {
            .nethernet => |value| .{
                if (value.selectedIceAddresses(&unused, &address_buffer) catch null) |pair| pair.remote else "",
                value.remote_id[0..@min(value.remote_id.len, 256)],
                value.public_key,
                value.identity_issuer_verified,
            },
            .raknet => |value| .{
                std.fmt.bufPrint(&address_buffer, "{f}", .{value.address}) catch unreachable,
                std.fmt.bufPrint(&id_buffer, "{d}", .{value.guid}) catch unreachable,
                null,
                false,
            },
        };
        var digest: [32]u8 = undefined;
        const identity: []const u8 = if (public_key) |key| blk: {
            std.crypto.hash.sha2.Sha256.hash(&bedwire.crypto.spki.encode(key), &digest, .{});
            break :blk &digest;
        } else &.{};

        const len = 12 + address.len + identity.len + network_id.len;
        const refused = self.shutdown_deadline != null or self.free_len == 0;
        const bytes = if (refused) null else self.shared.events.reserve(@backingInt(Event.connect), len, self.reserveObligations(1));
        const record = bytes orelse {
            self.stats.connections_refused += 1;
            connection.destroy();
            return;
        };
        const encrypted = connection == .raknet and self.config.raknet_encryption;
        const session = bedwire.Session.init(.server, .{
            .pool = &self.pool,
            .protocol_version = self.config.protocol_version,
            .policy = .{
                // NetherNet frames have no 0xfe header, and DTLS stands in for Bedrock's own encryption
                .encryption = if (encrypted) .required else .disabled,
                .batch_header = connection == .raknet,
                .directions = if (self.directions) |*directions| directions else null,
            },
        }) catch {
            self.stats.connections_refused += 1;
            connection.destroy();
            return;
        };
        const index = self.free[self.free_len - 1];
        self.free_len -= 1;
        const slot = &self.slots[index];
        const generation = if (slot.generation +% 1 == 0) 1 else slot.generation +% 1;
        const now = self.clock();
        slot.* = .{
            .owner = self,
            .generation = generation,
            .phase = .open,
            .position = @intCast(self.active_len),
            .connection = connection,
            .session = session,
            .opened_ms = now,
            .tokens = self.config.packet_rate,
            .refilled_ms = now,
            .byte_tokens = host_mod.max_frame_bytes,
            .bytes_refilled_ms = now,
            .encrypted = encrypted,
        };
        self.active[self.active_len] = index;
        self.active_len += 1;
        connection.setCallback(.{ .context = slot, .call = onReady });

        std.mem.writeInt(u64, record[0..8], self.sessionId(slot), .little);
        std.mem.writeInt(u16, record[8..10], @intCast(address.len), .little);
        record[10] = @intCast(identity.len);
        record[11] = @intFromBool(issuer_verified) | @as(u8, @backingInt(host_mod.Transport.of(connection))) << 1;
        @memcpy(record[12..][0..address.len], address);
        @memcpy(record[12 + address.len ..][0..identity.len], identity);
        @memcpy(record[12 + address.len + identity.len ..], network_id);
        self.commitEvent();
        self.shared.live[index].store(slot.generation, .release);
    }

    /// Ends a session; the disconnect event uses space reserved for it, so it is never lost.
    fn release(self: *Worker, slot: *Slot) void {
        const index = self.indexOf(slot);
        if (self.shared.events.reserve(@backingInt(Event.disconnect), 9, 0)) |out| {
            std.mem.writeInt(u64, out[0..8], self.sessionId(slot), .little);
            out[8] = @backingInt(slot.reason);
            self.commitEvent();
        }
        self.shared.live[index].store(0, .release);
        self.dropReceipts(slot);
        if (slot.phase == .draining) self.draining -= 1;
        if (slot.timed) self.timed -= 1;

        self.stats.receive_pauses += slot.connection.receivePauses();
        self.closed_bytes_received += slot.connection.receivedBytes();
        self.closed_bytes_sent += slot.connection.sentBytes();
        slot.held.deinit(self.allocator);
        if (slot.unproven) |unproven| unproven.deinit(self.allocator);
        slot.session.deinit();
        slot.connection.destroy();

        const last = self.active[self.active_len - 1];
        self.active[slot.position] = last;
        self.slots[last].position = slot.position;
        self.active_len -= 1;
        slot.phase = .free;
        self.free[self.free_len] = index;
        self.free_len += 1;
    }

    /// Stops accepting commands for the session and lets queued data drain before closing.
    fn close(self: *Worker, slot: *Slot, reason: Reason, now: u64) void {
        if (slot.phase != .open) return;
        slot.reason = reason;
        switch (reason) {
            .protocol => self.stats.protocol_disconnects += 1,
            .overload => self.stats.overload_disconnects += 1,
            .authentication => self.stats.authentication_failures += 1,
            .timeout => self.stats.timeouts += 1,
            else => {},
        }
        // PHP forgets a closed session's receipts, so none are answered after its disconnect
        self.dropReceipts(slot);
        slot.session.beginClose();
        slot.phase = .draining;
        slot.drain_deadline_ms = now + drain_timeout_ms;
        self.draining += 1;
        self.shared.live[self.indexOf(slot)].store(0, .release);
    }

    fn fail(self: *Worker, slot: *Slot, reason: Reason) void {
        self.close(slot, reason, self.clock());
        slot.connection.close();
    }

    fn overload(self: *Worker, slot: *Slot, cause: Overload) void {
        if (slot.phase == .open) switch (cause) {
            .send_buffer => self.stats.overload_send_buffer += 1,
            .packet_rate => self.stats.overload_packet_rate += 1,
            .byte_rate => self.stats.overload_byte_rate += 1,
            .event_queue => self.stats.overload_event_queue += 1,
        };
        self.fail(slot, .overload);
    }

    fn queueReceipt(self: *Worker, slot: *Slot, id: u64) void {
        const receipt: Receipt = .{ .id = id, .sent_at = slot.reliable_sent };
        if (slot.receipts_len == max_receipts) {
            slot.receipts[max_receipts - 1] = receipt;
        } else {
            if (slot.receipts_len == 0) self.receipting += 1;
            slot.receipts[slot.receipts_len] = receipt;
            slot.receipts_len += 1;
        }
        self.settleReceipts(slot);
    }

    /// A receipt is answered once the reliable send buffer holds no more than what was sent after it. The buffer
    /// counts framing on top of these bytes and drains in order, so by then everything ahead of the receipt is gone.
    fn settleReceipts(self: *Worker, slot: *Slot) void {
        const len = slot.receipts_len;
        if (len == 0) return;
        const buffered = slot.connection.queuedBytes();
        var done: usize = 0;
        while (done < len and buffered <= slot.reliable_sent - slot.receipts[done].sent_at) done += 1;
        if (done == 0) return;
        // A full event ring keeps them waiting for the next poll
        const out = self.emit(.receipt, 16) orelse return;
        std.mem.writeInt(u64, out[0..8], self.sessionId(slot), .little);
        std.mem.writeInt(u64, out[8..16], slot.receipts[done - 1].id, .little);
        self.commitEvent();
        std.mem.copyForwards(Receipt, slot.receipts[0 .. len - done], slot.receipts[done..len]);
        slot.receipts_len = @intCast(len - done);
        if (slot.receipts_len == 0) self.receipting -= 1;
    }

    fn pollReceipts(self: *Worker) void {
        // Settling can only lower the count, so the slots seen with receipts end the scan once they are all found
        var left = self.receipting;
        for (self.active[0..self.active_len]) |index| {
            const slot = &self.slots[index];
            if (slot.receipts_len == 0) continue;
            self.settleReceipts(slot);
            left -= 1;
            if (left == 0) return;
        }
    }

    fn dropReceipts(self: *Worker, slot: *Slot) void {
        if (slot.receipts_len == 0) return;
        slot.receipts_len = 0;
        self.receipting -= 1;
    }

    fn pumpConnections(self: *Worker) bool {
        var busy = false;
        // A deadline passes without an event, and the periodic sweep covers a mark that was ever missed.
        if (self.sweep or self.timed != 0) {
            self.sweep = false;
            var i: usize = 0;
            while (i < self.active_len) {
                switch (self.pumpSlot(&self.slots[self.active[i]])) {
                    .idle => i += 1,
                    .busy => {
                        busy = true;
                        i += 1;
                    },
                    .released => {},
                }
            }
            return busy;
        }
        for (self.ready, 0..) |*word, base| {
            if (word.load(.monotonic) == 0) continue;
            var bits = word.swap(0, .acquire);
            while (bits != 0) : (bits &= bits - 1) {
                const slot = &self.slots[base * @bitSizeOf(usize) + @ctz(bits)];
                if (slot.phase != .free and self.pumpSlot(slot) == .busy) busy = true;
            }
        }
        return busy;
    }

    fn markReady(self: *Worker, slot: *const Slot) void {
        const index = self.indexOf(slot);
        _ = self.ready[index / @bitSizeOf(usize)].fetchOr(@as(usize, 1) << @intCast(index % @bitSizeOf(usize)), .release);
    }

    /// Runs on a NetherNet thread with the connection locked. The mark comes first, a wakeup ahead of it could be lost.
    fn onReady(context: *anyopaque) void {
        const slot: *Slot = @ptrCast(@alignCast(context));
        const self = slot.owner;
        self.markReady(slot);
        self.shared.wakeup.signal(self.io);
    }

    fn pumpSlot(self: *Worker, slot: *Slot) Pumped {
        const result = self.pump(slot);
        if (result == .released) return result;
        // Whatever is left queued must be polled again without waiting for another arrival.
        if (result == .busy or self.stalled) self.markReady(slot);
        const timed = slot.connection.waitDeadline() != .none;
        if (timed != slot.timed) {
            slot.timed = timed;
            if (timed) self.timed += 1 else self.timed -= 1;
        }
        return result;
    }

    const Pumped = enum { idle, busy, released };

    fn pump(self: *Worker, slot: *Slot) Pumped {
        for (0..messages_per_turn) |_| {
            if (slot.phase == .open and self.shared.events.available() < self.frameRoom()) {
                // The request stays set if this recheck passes, since another session may be waiting on it
                self.shared.wants_events_space.store(true, .seq_cst);
                if (self.shared.events.available() < self.frameRoom()) {
                    // Leave messages queued so NetherNet pauses the sender until PHP catches up.
                    self.stats.event_stalls += 1;
                    self.stalled = true;
                    return .idle;
                }
            }
            const message = slot.connection.next() catch {
                self.release(slot);
                return .released;
            } orelse return .idle;
            if (slot.phase != .open) continue;
            if (!message.reliable) {
                self.deliverUnreliable(slot, message.bytes);
                continue;
            }
            if (!self.takeBytes(slot, message.bytes.len)) {
                self.overload(slot, .byte_rate);
                continue;
            }
            self.ingest(slot, message.bytes) catch |err| {
                switch (err) {
                    error.EventQueueFull => self.overload(slot, .event_queue),
                    error.PacketRate => self.overload(slot, .packet_rate),
                    error.Unauthenticated => self.fail(slot, .authentication),
                    else => self.fail(slot, .protocol),
                }
                continue;
            };
            if (slot.securing == .due) self.startEncryption(slot);
        }
        return .busy;
    }

    /// Unreliable messages carry no ordering, so they bypass the session and reach PHP as they arrived.
    fn deliverUnreliable(self: *Worker, slot: *Slot, payload: []const u8) void {
        if (!self.config.unreliable_events or payload.len == 0 or !self.takeToken(slot)) {
            self.stats.unreliable_dropped += 1;
            return;
        }
        const bytes = self.emit(.unreliable, 8 + payload.len) orelse {
            self.stats.unreliable_dropped += 1;
            return;
        };
        std.mem.writeInt(u64, bytes[0..8], self.sessionId(slot), .little);
        @memcpy(bytes[8..], payload);
        self.commitEvent();
    }

    /// Every packet is copied into the event queue before the connection is polled again, so the message can be borrowed.
    fn ingest(self: *Worker, slot: *Slot, payload: []const u8) !void {
        var packets = try slot.session.ingestBorrowed(payload);
        defer packets.deinit();
        const id = self.sessionId(slot);
        var secured = false;

        while (packets.next()) |packet| {
            if (!self.takeToken(slot)) return error.PacketRate;
            if (slot.securing == .waiting) {
                // Only the holder of the login's key could have encrypted this, so the player is who the login says
                if (packet.kind != .client_to_server_handshake) return error.UnexpectedPacket;
                secured = true;
                continue;
            }
            self.stats.packets_received += 1;
            if (packet.kind == .login and self.authority != null) {
                const login = try self.authenticate(slot, packet);
                if (slot.encrypted) if (login) |event| {
                    // Signed for the player, but anyone who has seen it could have sent it
                    errdefer self.allocator.free(event);
                    slot.unproven = .{ .login = event, .packet = try self.allocator.dupe(u8, packet.bytes) };
                    continue;
                };
                if (login) |event| {
                    defer self.allocator.free(event);
                    try self.emitSession(.login, id, event);
                }
            }
            try self.emitSession(.packet, id, packet.bytes);
        }
        if (secured) return self.finishEncryption(slot);
        _ = slot.session.settle();
    }

    fn emitSession(self: *Worker, event: Event, id: u64, bytes: []const u8) !void {
        const out = self.emit(event, 8 + bytes.len) orelse return error.EventQueueFull;
        std.mem.writeInt(u64, out[0..8], id, .little);
        @memcpy(out[8..], bytes);
        self.commitEvent();
    }

    /// Once a login's key is known, the player has to prove it holds it before anything else is sent.
    fn keyVerified(slot: *Slot) void {
        if (slot.encrypted) {
            if (slot.securing == .none and !slot.session.encrypted()) slot.securing = .due;
        } else slot.logged_in = true;
    }

    fn startEncryption(self: *Worker, slot: *Slot) void {
        self.sendHandshake(slot) catch return self.fail(slot, .remote);
        slot.securing = .waiting;
    }

    fn sendHandshake(self: *Worker, slot: *Slot) !void {
        var salt: [16]u8 = undefined;
        self.io.random(&salt);
        const token = try bedwire.auth.login.serverHandshake(self.allocator, self.identity_key, salt, self.limits);
        defer self.allocator.free(token);
        const buffer = try self.allocator.alloc(u8, token.len + 16);
        defer self.allocator.free(buffer);
        {
            const frame = try slot.session.encode(&.{try bedwire.control.encode(buffer, bedwire.control.ServerToClientHandshake{ .token = token })});
            defer frame.release();
            try slot.connection.send(frame.bytes);
            slot.reliable_sent += frame.bytes.len;
            self.stats.batches_sent += 1;
        }
        try slot.session.installServerCrypto(self.identity_key.secret_key, salt);
    }

    /// Sends what PHP queued while the handshake was under way.
    fn finishEncryption(self: *Worker, slot: *Slot) !void {
        try slot.session.advance(.resource_packs);
        slot.securing = .none;
        slot.logged_in = true;
        if (slot.unproven) |login| {
            slot.unproven = null;
            defer login.deinit(self.allocator);
            const id = self.sessionId(slot);
            try self.emitSession(.login, id, login.login);
            try self.emitSession(.packet, id, login.packet);
        }
        slot.held_disconnect_ms = null;
        var held = slot.held;
        slot.held = .empty;
        defer held.deinit(self.allocator);
        var records: Held = .{ .bytes = held.items };
        while (slot.phase == .open) {
            const record = records.next() orelse return;
            self.apply(slot, record.tag, record.bytes, &records);
        }
    }

    /// Reads `Slot.held` the way the command ring is read.
    const Held = struct {
        bytes: []u8,
        offset: usize = 0,

        fn next(self: *Held) ?struct { tag: u32, bytes: []u8 } {
            if (self.offset == self.bytes.len) return null;
            const header = self.bytes[self.offset..][0..8];
            const bytes = self.bytes[self.offset + 8 ..][0..std.mem.readInt(u32, header[4..8], .little)];
            self.offset += 8 + bytes.len;
            return .{ .tag = std.mem.readInt(u32, header[0..4], .little), .bytes = bytes };
        }

        fn position(self: *const Held) usize {
            return self.offset;
        }

        fn rewind(self: *Held, mark: usize) void {
            self.offset = mark;
        }
    };

    fn hold(self: *Worker, slot: *Slot, tag: u32, bytes: []const u8) void {
        if (tag == @backingInt(Command.accept_login)) {
            // Accepting a login that was already verified here changes nothing
            const accepted = bedwire.crypto.spki.decode(bytes[8..]) catch return self.fail(slot, .authentication);
            const verified = slot.session.peer_key.?;
            if (!std.mem.eql(u8, &accepted.toUncompressedSec1(), &verified.toUncompressedSec1())) self.fail(slot, .protocol);
            return;
        }
        // The player gets what was sent before, but one that never answers doesn't keep its session for longer
        if (tag == @backingInt(Command.disconnect) and slot.held_disconnect_ms == null) slot.held_disconnect_ms = self.clock() + drain_timeout_ms;
        const held = &slot.held;
        if (held.items.len + 8 + bytes.len > self.config.send_buffer_bytes) return self.overload(slot, .send_buffer);
        held.ensureUnusedCapacity(self.allocator, 8 + bytes.len) catch return self.fail(slot, .remote);
        var header: [8]u8 = undefined;
        std.mem.writeInt(u32, header[0..4], tag, .little);
        std.mem.writeInt(u32, header[4..8], @intCast(bytes.len), .little);
        held.appendSliceAssumeCapacity(&header);
        held.appendSliceAssumeCapacity(bytes);
    }

    /// Session ID, name length, UUID and the client key's DER, ahead of the name and XUID.
    pub const login_header = 46 + @sizeOf(@TypeOf(bedwire.crypto.spki.encode(undefined)));

    /// Verifies Microsoft-signed logins here and returns the event PHP gets before the Login packet, without its
    /// session ID. Others, such as offline or proxy logins, are left to PHP, and the session cannot pass the login
    /// stage until it calls acceptLogin.
    fn authenticate(self: *Worker, slot: *Slot, packet: bedwire.Packet) !?[]u8 {
        var identity = self.verifyLogin(slot, packet) catch {
            self.stats.login_fallbacks += 1;
            return null;
        };
        defer identity.deinit();
        try slot.session.installVerifiedClientKey(identity.public_key);
        self.stats.native_logins += 1;

        const name = identity.display_name[0..@min(identity.display_name.len, std.math.maxInt(u16))];
        const key = bedwire.crypto.spki.encode(identity.public_key);
        var length: [2]u8 = undefined;
        std.mem.writeInt(u16, &length, @intCast(name.len), .little);
        const event = try std.mem.concat(self.allocator, u8, &.{ &length, identity.uuid, &key, name, identity.xuid });
        std.debug.assert(8 + event.len == login_header + name.len + identity.xuid.len);
        keyVerified(slot);
        return event;
    }

    fn verifyLogin(self: *Worker, slot: *Slot, packet: bedwire.Packet) !bedwire.Identity {
        // Players over RakNet never pass signaling, where the keys are refreshed otherwise. Rate limited there.
        const keys = self.currentKeys() catch |err| {
            self.authority.?.refreshInBackground();
            return err;
        };
        const login = try slot.session.decodeControl(bedwire.control.Login, packet);
        const request = try bedwire.auth.decodeConnectionRequest(login.connection_request, self.limits);
        var envelope = try bedwire.auth.parseChainEnvelope(self.allocator, request.chain_data, self.limits);
        defer envelope.deinit();
        if (envelope.authentication_type != 0) return error.Unauthenticated;
        const token = envelope.token orelse return error.Unauthenticated;
        const now = std.Io.Clock.real.now(self.io).toSeconds();
        var identity = bedwire.auth.verifyOidc(self.allocator, token, request.client_data, .{ .now = now, .keys = keys }, self.limits) catch |err| {
            if (err == error.UnknownKey) self.authority.?.refreshInBackground();
            return err;
        };
        errdefer identity.deinit();
        if (identity.uuid.len != 36) return error.Unauthenticated;
        return identity;
    }

    /// Parses the authority's key snapshot again only when its contents changed.
    fn currentKeys(self: *Worker) !*const bedwire.auth.KeySet {
        const authority = self.authority.?;
        authority.mutex.lockUncancelable(self.io);
        defer authority.mutex.unlock(self.io);
        const snapshot = authority.keys orelse return error.Unauthenticated;
        if (self.keys.set == null or !std.mem.eql(u8, self.keys.source, snapshot.source)) {
            self.keys.deinit(self.allocator);
            const source = self.allocator.dupe(u8, snapshot.source) catch return error.Unauthenticated;
            self.keys.set = bedwire.auth.KeySet.parse(self.allocator, source, self.limits) catch {
                self.allocator.free(source);
                return error.Unauthenticated;
            };
            self.keys.source = source;
        }
        return &self.keys.set.?;
    }

    fn takeToken(self: *Worker, slot: *Slot) bool {
        const rate = self.config.packet_rate;
        if (rate == 0) return true;
        if (slot.tokens == 0) {
            const now_ms = self.clock();
            const refill = @min(@as(u64, rate), (now_ms -| slot.refilled_ms) * rate / 1000);
            if (refill == 0) return false;
            slot.tokens = @intCast(refill);
            slot.refilled_ms = now_ms;
        }
        slot.tokens -= 1;
        return true;
    }

    /// Decompressing costs CPU even when it yields nothing, so compressed input is budgeted per second too. The
    /// bucket holds one largest frame, which a login needs.
    fn takeBytes(self: *Worker, slot: *Slot, len: usize) bool {
        const rate = self.config.byte_rate;
        if (rate == 0) return true;
        if (slot.byte_tokens < len) {
            const now_ms = self.clock();
            const refill = (now_ms -| slot.bytes_refilled_ms) *| rate / 1000;
            if (refill != 0) {
                slot.byte_tokens = @min(host_mod.max_frame_bytes, slot.byte_tokens +| refill);
                slot.bytes_refilled_ms = now_ms;
            }
            if (slot.byte_tokens < len) return false;
        }
        slot.byte_tokens -= len;
        return true;
    }

    fn tick(self: *Worker, now: u64) void {
        var i: usize = 0;
        while (i < self.active_len) : (i += 1) {
            const slot = &self.slots[self.active[i]];
            if (slot.phase == .open and !slot.logged_in and now -| slot.opened_ms >= self.config.login_timeout_ms) {
                self.fail(slot, .timeout);
            }
            if (slot.phase == .open) if (slot.held_disconnect_ms) |due| if (now >= due) self.close(slot, .server, now);
        }
        self.sumTraffic();
        self.advertise();
        self.drainClosing(now);
        self.sweep = true;
    }

    fn drainClosing(self: *Worker, now: u64) void {
        if (self.draining == 0) return;
        var i: usize = 0;
        while (i < self.active_len) {
            const slot = &self.slots[self.active[i]];
            const done = slot.phase == .draining and
                (now >= slot.drain_deadline_ms or slot.connection.drained());
            if (done) self.release(slot) else i += 1;
        }
    }

    fn processCommands(self: *Worker) bool {
        const ring = &self.shared.commands;
        defer ring.release();
        var bytes: usize = 0;
        for (0..commands_per_turn) |done| {
            const record = ring.next() orelse return false;
            bytes += record.bytes.len;
            self.dispatch(record.tag, record.bytes);
            if (bytes >= command_bytes_per_turn) break;
            // PHP gets the space back while the rest is still being sent
            if (done % 64 == 63) ring.release();
        }
        return !ring.isEmpty();
    }

    fn dispatch(self: *Worker, tag: u32, bytes: []u8) void {
        const slot = self.resolve(std.mem.readInt(u64, bytes[0..8], .little)) orelse return;
        if (slot.securing == .waiting) return self.hold(slot, tag, bytes);
        self.apply(slot, tag, bytes, &self.shared.commands);
    }

    /// `source` is where the command came from, with the ones after it still to be read.
    fn apply(self: *Worker, slot: *Slot, tag: u32, bytes: []const u8, source: anytype) void {
        switch (@as(Command, @fromBackingInt(@intCast(tag)))) {
            .send => self.handleSend(slot, bytes, source),
            .disconnect => self.close(slot, .server, self.clock()),
            .accept_login => {
                const key = bedwire.crypto.spki.decode(bytes[8..]) catch return self.fail(slot, .authentication);
                slot.session.installVerifiedClientKey(key) catch return self.fail(slot, .protocol);
                keyVerified(slot);
                if (slot.securing == .due) self.startEncryption(slot);
            },
            .send_unreliable => slot.connection.sendUnreliable(bytes[8..]) catch {
                self.stats.unreliable_dropped += 1;
            },
            .receipt => self.queueReceipt(slot, std.mem.readInt(u64, bytes[8..16], .little)),
        }
    }

    fn handleSend(self: *Worker, slot: *Slot, bytes: []const u8, source: anytype) void {
        var packets: [host_mod.max_packets_per_batch][]const u8 = undefined;
        var count: usize = 0;
        var total: usize = 0;
        _ = self.gather(bytes, &packets, &count, &total);

        // Merge sends already queued for this session into one frame.
        const id = self.sessionId(slot);
        while (true) {
            const mark = source.position();
            const next = source.next() orelse break;
            const merged = next.tag == @backingInt(Command.send) and
                std.mem.readInt(u64, next.bytes[0..8], .little) == id and
                self.gather(next.bytes, &packets, &count, &total);
            if (!merged) {
                source.rewind(mark);
                break;
            }
        }
        self.sendPackets(slot, packets[0..count]) catch {};
    }

    fn gather(self: *const Worker, bytes: []const u8, packets: *[host_mod.max_packets_per_batch][]const u8, count: *usize, total: *usize) bool {
        var added: usize = 0;
        var offset: usize = 8;
        while (offset < bytes.len) : (added += 1) offset += 4 + std.mem.readInt(u32, bytes[offset..][0..4], .little);
        const size = bytes.len - 8;
        const limit = @min(self.config.max_batch_bytes, host_mod.max_frame_bytes - 64);
        if (count.* != 0 and (count.* + added > packets.len or total.* + size > limit)) return false;
        offset = 8;
        while (offset < bytes.len) : (count.* += 1) {
            const len = std.mem.readInt(u32, bytes[offset..][0..4], .little);
            packets[count.*] = bytes[offset + 4 ..][0..len];
            offset += 4 + len;
        }
        total.* += size;
        return true;
    }

    fn sendPackets(self: *Worker, slot: *Slot, packets: []const []const u8) !void {
        var len: usize = 0;
        for (packets) |packet| {
            const header = bedwire.control.Header.read(packet) orelse {
                self.stats.packets_rejected += 1;
                continue;
            };
            const kind = bedwire.PacketKind.fromId(header.packet_id);
            if (!slot.session.state.permits(slot.session.features(), .server, kind)) {
                self.stats.packets_rejected += 1;
                continue;
            }
            self.group[len] = packet;
            len += 1;
            const boundary = kind == .network_settings or kind == .start_game or slot.session.state.singlePacketBatch();
            if (!boundary) continue;

            try self.flushGroup(slot, len);
            len = 0;
            if (kind == .network_settings) {
                slot.session.negotiateFromSettings(.{ .kind = kind, .id = header.packet_id, .bytes = packet }) catch |err| {
                    self.fail(slot, .protocol);
                    return err;
                };
            } else if (kind == .start_game) {
                _ = slot.session.settle();
            }
        }
        if (len != 0) try self.flushGroup(slot, len);
    }

    fn flushGroup(self: *Worker, slot: *Slot, len: usize) !void {
        const frame = slot.session.encode(self.group[0..len]) catch |err| {
            // The login is not accepted yet, so only these packets are refused.
            if (err == error.Unauthenticated) {
                self.stats.packets_rejected += len;
                return;
            }
            self.fail(slot, .protocol);
            return err;
        };
        defer frame.release();
        self.stats.batches_sent += 1;
        slot.connection.send(frame.bytes) catch |err| {
            // A peer that stops reading until its send buffer fills is disconnected rather than buffered without bound.
            if (err == error.Backpressure) self.overload(slot, .send_buffer) else self.fail(slot, .remote);
            return err;
        };
        slot.reliable_sent += frame.bytes.len;
    }
};
