//! Everything below the PHP boundary. Nothing here touches Zend, so it is tested without PHP.
const std = @import("std");

const host = @import("host.zig");

pub const Host = host.Host;
pub const Config = host.Config;
pub const Event = host.Event;
pub const Reason = host.Reason;
pub const Transport = host.Transport;
pub const Delivered = host.Delivered;
pub const SendError = host.SendError;
pub const Statistics = host.Statistics;
pub const max_packets_per_batch = host.max_packets_per_batch;
pub const max_status_text = host.max_status_text;
pub const max_ice_servers = host.max_ice_servers;
pub const advertise = @import("nethernet").advertise;
pub const max_trusted_keys = host.max_trusted_keys;
pub const max_minecraft_version = host.max_minecraft_version;
pub const PacketIds = @import("bedwire").Directions.IdSet;
pub const stat_names = host.stat_names;
pub const Ring = @import("ring.zig").Ring;
pub const signal = @import("signal.zig");
pub const nbt = @import("nbt.zig");

test {
    std.testing.refAllDecls(@This());
    _ = @import("ring.zig");
    _ = @import("signal.zig");
    _ = @import("nbt.zig");
    _ = @import("worker.zig");
    _ = @import("raknet.zig");
}
