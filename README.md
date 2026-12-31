# ext-bedwire

The native networking layer for Quark. It is a PHP extension built with [phpz](https://github.com/happystraw/phpz), and it provides two things:

- **Network:** a dedicated network thread runs the NetherNet transport ([nethernet-zig](https://github.com/Bedrock-Phanatics/nethernet-zig)). That covers HTTP signaling, LAN discovery and WebRTC data channels, and the thread also verifies logins. Sessions are handled by [Bedwire](https://github.com/Bedrock-Phanatics/bedwire): batching, compression, stage checks and rate limits.
- **NBT:** PocketMine's NBT tag trees are read and written by [nbt-zig](https://github.com/Bedrock-Phanatics/nbt-zig), one native call per document.

Gameplay, players, events, plugins and packet encoding and decoding stay in PHP: events carry each game packet as bytes, and PHP sends already encoded packets. Natively the extension only reads the version-independent handshake packets it needs (network settings, login, play status, resource pack responses and the like). With `raknet_port` set, the server also takes RakNet connections ([raknet-zig](https://github.com/Bedrock-Phanatics/raknet-zig)), and PHP handles those sessions the same way.

## Requirements

- Zig 0.17.0.
- PHP 8.4 or later, ZTS or NTS. Tested on Linux x86_64 and on Windows x64 (built with phpz's MSVC cross build).
- The patched libdatachannel from nethernet-zig:
  - Build it with `tools/setup-native.sh` (Linux) or `tools/setup-native.ps1` (Windows).
  - Pass its install prefix with `-Dnative-prefix=...`, or set `NETHERNET_NATIVE_PREFIX`.
  - The extension links it as a shared library, so `libdatachannel.so` or `libdatachannel.dll` must be on the loader path at runtime.

Release builds use the versions pinned in `build.zig.zon`. To test the native RTC transport, place matching `nethernet-zig` and `rtc-zig` checkouts alongside ext-bedwire. Pass `-Dlocal-nethernet=true` to each build or test command. This mode skips libdatachannel setup and needs no native prefix or shared transport library.

```sh
zig build test -Dlocal-nethernet=true
zig build phpt -Dlocal-nethernet=true -Dphp-include-dir="$(php-config --include-dir)"
```

## Build

```sh
zig build -Doptimize=ReleaseFast -Dnative-prefix="$PREFIX" -Dphp-include-dir="$(php-config --include-dir)"
# zig-out/modules/bedwire.so
```

| Step | What it does |
| --- | --- |
| `zig build test` | Zig unit, integration and stress tests over real NetherNet connections (no PHP needed) |
| `zig build phpt -Dphp=...` | PHPT tests against the built extension, including real NetherNet sessions |
| `zig build bench [-- session nbt ring transport raknet]` | Native benchmarks |
| `zig build bench-php -Dphp=...` | PHP-side benchmarks. Set `POCKETMINE_VENDOR` to compare against pocketmine/nbt |

Other build options:

- `-Dlibdeflate=false` swaps libdeflate (the default) for std's deflate.
- `-Dlibc-file=...` is for cross builds.
- For Windows: `bash ../phpz/scripts/build.sh --target x86_64-windows-msvc --php-version 8.4.14 --zts -- -Dnative-prefix=...` produces `php_bedwire.dll`.

Regenerate `bedwire_arginfo.h` with `php gen_stub.php bedwire.stub.php` after editing the stub.

### Updating Minecraft versions

A new Minecraft release needs no native rebuild. Pass its numbers through the `protocol_version` and `minecraft_version` options, update the packet codec in PHP, and adjust `serverbound_packets` if the IDs clients may send changed. Only a change to the handshake contract (the packet header, the fixed IDs of the handshake packets, or the fields Bedwire reads from them) needs a new Bedwire and extension build.

## Architecture

```
PHP thread                           network thread (one per Server)
Bedwire\Server ── command ring ──▶  NetherNet endpoint and LAN listeners
               ◀─── event ring ───   RakNet listener (its own thread, optional)
                                     Bedwire sessions: framing, compression, stage checks,
                                     rate limits, login verification
Bedwire\Nbt runs on the calling PHP thread with no network involved.
```

**Queues and memory**
- Both rings are bounded single-producer, single-consumer byte queues.
- A command is copied out of Zend memory before the call returns. An event is copied into a PHP string when it is drained.
- The worker never touches Zend.

**Waking and scheduling**
- The worker waits on a single futex wakeup. Every connection, the listeners and PHP's command submissions signal it.
- There is no polling while idle: 50 connected players cost 0.00% of a core.
- Connections are pumped round robin, 64 messages per turn, so one flooding client cannot starve the others.

**Backpressure**
- When the event ring is low on space, the worker stops reading connections.
- NetherNet then pauses SCTP reads, so slow PHP ticks throttle the senders instead of dropping packets or growing memory.
- Space for every live session's disconnect event is always held back.
- A client that stops reading until its send buffer (`send_buffer_bytes`) fills is disconnected with `REASON_OVERLOAD`.
- Bulk senders, such as resource pack downloads, pace themselves with `sendReceipt()`: a receipt is answered once the reliable send buffer holds no more than what was sent after it, so keeping a bounded amount unanswered never fills the buffer. Waiting receipts are checked every 2 ms, and at most 16 per session are kept, after which the newest absorbs the next.
- Overload disconnects are also counted by cause: `overload_send_buffer`, `overload_packet_rate`, `overload_byte_rate` and `overload_event_queue`.

**RakNet**
- With `raknet_port`, a second thread runs the RakNet listener, so acknowledgements never wait for the network thread. It is not started otherwise.
- RakNet sessions share the slots, limits, queues, events and receipts of NetherNet ones. `EVENT_CONNECT` tells them apart.
- The network thread runs Bedrock's encryption handshake as soon as the login is verified or `acceptLogin()` is called. PHP never sees those two packets. Whatever PHP sends meanwhile is held back and follows in order.
- The handshake proves that the client holds the key in its login, which is what signaling proves over NetherNet. A session that fails it closes with `REASON_PROTOCOL`, and one that never answers with `REASON_TIMEOUT`.
- Until then anyone could be replaying a login they captured. Natively verified logins are only reported once proven. After `acceptLogin()`, the next `EVENT_PACKET` from the session is the proof, so wait for it before kicking another session of the same player or announcing them.
- Once `receive_queue_bytes` are waiting, the listener stops acknowledging new data, so the sender slows down and nothing is lost.
- There is no unreliable channel: `sendUnreliable()` to a RakNet session is dropped and counted in `unreliable_dropped`.
- The server answers RakNet pings, on the LAN too, with what `setStatus()` set.

**Sessions**
- Session IDs are `generation << 16 | slot`, so a stale ID never reaches a reused slot.
- Bedwire drives the stage machine from the traffic itself. Packets the server's current stage forbids are dropped and counted.
- With `serverbound_packets`, an in-game client packet whose ID is not listed is a protocol violation and closes the session with `REASON_PROTOCOL`. Without it, any ID other than the handshake ones is accepted once the client is in game.
- Vanilla framing is used. NetherNet has no `0xfe` batch header and no Bedrock encryption on top of DTLS, RakNet has both.

**Authentication**
- With `authentication` on (the default), nethernet verifies each client's identity token at signaling against Microsoft's keys. Self-signed identities whose key is listed in `trusted_identity_keys` (your proxies) are accepted too. With `trusted_identities_only`, only those are, so a server behind proxies never negotiates with anyone else.
- The worker then verifies Microsoft-signed Login tokens natively and reports a verified `EVENT_LOGIN` before the Login packet itself. Over RakNet both follow the encryption handshake.
- Any other login (offline, proxy-signed, or one the native check rejects) still reaches PHP. PHP verifies it and calls `acceptLogin()`, and the session cannot leave the login stage before one of the two happens.

## Usage

```php
use Bedwire\Server;

$server = new Server("0.0.0.0", 19132, [
    "protocol_version" => 2225,                // required, announced in the server status and LAN advertisement
    "minecraft_version" => "1.26.60",          // required
    "serverbound_packets" => $serverboundIds,  // optional list of packet IDs clients may send in game
    "max_sessions" => 500,
    "identity_file" => "server-identity.der", // keeps the server identity across restarts
    "lan_port" => 7551,                       // answer LAN discovery like a vanilla world
]);
$server->setStatus("My Server", "world", 500);

while ($running) {
    $events = $server->poll(4096, $msUntilNextTick);  // flat [kind, session, data, ...]
    for ($i = 0, $n = count($events); $i < $n; $i += 3) {
        [$kind, $session, $data] = [$events[$i], $events[$i + 1], $events[$i + 2]];
        match ($kind) {
            Server::EVENT_CONNECT => onConnect($session, ...$data),     // [ip:port, network ID, SHA-256 of the DER identity key or null, Microsoft-verified, Server::TRANSPORT_*]
            Server::EVENT_LOGIN => onLogin($session, ...$data),         // [display name, UUID, XUID, client key DER], already verified
            Server::EVENT_PACKET => onPacket($session, $data),          // one encoded game packet
            Server::EVENT_DISCONNECT => onDisconnect($session, $data),  // Server::REASON_*
            Server::EVENT_UNRELIABLE => onUnreliable($session, $data),  // a raw unreliable message, with "unreliable_events"
            Server::EVENT_RECEIPT => onReceipt($session, $data),        // the highest receipt ID whose sends left the send buffer
        };
    }
}

function onPacket(int $session, string $bytes): void {
    // The packet starts with its varint header; decode it with your PHP packet codec.
}

$server->send($session, $encoded);
// Several already encoded packets as one batch.
$server->sendBatch($session, [$encodedA, $encodedB]);
// Or a batch body as Bedrock frames it (varint length + packet, repeated), compressed on the network thread.
$server->sendRawBatch($session, $batchBody, $offset = 0);
// A receipt behind everything sent so far. EVENT_RECEIPT answers it, and every lower ID, once that data left the send buffer.
$server->sendReceipt($session, ++$receiptId);
// Unreliable channel: one message, sent as it is.
$server->sendUnreliable($session, $payload);

$server->stop(2000);
```

### Results and errors

- `send*`, `disconnect` and `acceptLogin` return `false` for an unknown or closed session.
- When a bounded queue is full they throw `Bedwire\BackpressureException`.
- Invalid arguments throw `ValueError` or `TypeError`, including a missing or invalid `protocol_version` or `minecraft_version`.
- A start failure throws `Bedwire\Exception`.
- A `Server` belongs to the thread that created it. Several servers may exist at once.

### Options

| Option | Default | |
| --- | --- | --- |
| `protocol_version` | required | Protocol number, 1 to 2147483647, shown in the server status and LAN advertisement |
| `minecraft_version` | required | Game version string, 1 to 32 bytes of UTF-8, shown in the same places |
| `serverbound_packets` | any | List of packet IDs (0 to 1023) clients may send in game besides the handshake packets |
| `max_sessions` | 1024 | Concurrent sessions, up to 65535 |
| `authentication` | true | Verify identities at signaling and logins natively. Off means PHP calls `acceptLogin()` |
| `identity_file` | none | PKCS#8 server identity, created if missing |
| `lan_port` | 0 | UDP port for LAN discovery (7551 for vanilla). 0 disables it |
| `packet_rate` | 2000 | Packets per second per session (0 disables). Exceeding it disconnects with `REASON_OVERLOAD` |
| `byte_rate` | 1 MiB | Compressed bytes per second per session, with room for one 4 MiB frame (0 disables). Exceeding it disconnects with `REASON_OVERLOAD` |
| `login_timeout_ms` | 10000 | Time to finish logging in before `REASON_TIMEOUT` |
| `max_negotiations`, `http_workers` | 64, 32 | Concurrent joins in negotiation, and HTTP signaling workers. A request must arrive within 2 s |
| `max_negotiations_per_address`, `max_connections_per_address` | 4, 8 | Per client IP (or IPv6 /64) caps on joins in negotiation and open HTTP connections. 0 is unlimited, loopback is exempt |
| `max_batch_bytes` | 4 MiB | Largest decompressed batch in either direction |
| `command_queue_bytes`, `event_queue_bytes` | 16 MiB | Ring sizes. The event ring must hold at least two batches |
| `receive_queue_bytes` | 1 MiB | Per-connection receive buffering before SCTP reads pause, at least 256 KiB |
| `send_buffer_bytes` | 16 MiB | Per-connection unsent data before the peer is disconnected |
| `port_range_begin`, `port_range_end` | any | UDP ports for WebRTC |
| `udp_mux` | false | Share one UDP socket across connections. Not verified against vanilla clients |
| `ice_servers` | none | STUN/TURN servers, e.g. `stun:stun.l.google.com:19302`, for servers behind NAT |
| `advertise_addresses` | none | Public IP literals offered as ICE candidates on the WebRTC socket's own port, for a server behind a 1:1 NAT, port forward or container. Forward the same external UDP ports as `port_range_begin`..`port_range_end` |
| `bind_address` | any | Local address WebRTC binds its UDP sockets to |
| `trusted_identity_keys` | none | DER public keys whose self-signed identities pass authenticated signaling (proxies) |
| `trusted_identities_only` | `false` | Refuse every other identity at signaling, before any WebRTC negotiation; requires `trusted_identity_keys` |
| `unreliable_events` | false | Deliver unreliable-channel messages as `EVENT_UNRELIABLE` instead of dropping them |
| `raknet_port` | 0 | UDP port for RakNet, on the server's address (19132 for vanilla). 0 disables it. The network ID of a RakNet session is the client's GUID, and it has no identity key. Can't be combined with `trusted_identities_only` |
| `raknet_encryption` | true | Bedrock encryption for RakNet sessions. Turn it off only for a server that nobody but its own proxies can reach: without it, a login doesn't prove who sent it. Requires `authentication` to be off |
| `raknet_handshake_rate` | 20 | RakNet connections, and separately pings, answered per second for one IP, or /64 for IPv6. 0 leaves only the listener-wide limit of 20,000 a second. `max_connections_per_address` and the other signaling limits don't apply to RakNet. Raise it for a server whose players all arrive through one proxy |
| `stats_interval_ms` | 1000 | Timer for statistics, login timeouts and the LAN advertisement |

`getStatistics()` returns sessions, traffic, packets, rejections, disconnects by cause, refused connections, receive pauses, event stalls and queue usage.

### NBT

`Bedwire\Nbt` reads and writes [pocketmine/nbt](https://github.com/pmmp/NBT) `TreeRoot` and `Tag` objects directly.

- **Formats:** `JAVA`, `BEDROCK` and `NETWORK`.
- **Calls:** `read`, `readAt` (also returns the end offset), `readHeadless`, `readHeadlessAt` (also returns the end offset), `readMultiple`, `write`, `writeHeadless`, `writeMultiple`, `transcode` (one encoding to another without building PHP objects), and `length` (validates and measures a document without building anything).
- **PocketMine semantics:**
  - Strings are raw bytes up to 32767 long.
  - For duplicate names, the first value wins.
  - `maxDepth` counts compounds and lists the way PocketMine does, except that one more empty compound is accepted at the limit. 0 means the 512-level maximum.
  - Fixed-width int arrays read back unsigned, matching PocketMine's `unpack` behaviour.
- **Stricter than PocketMine:** negative lengths, unknown element types in empty lists and overlong varints are refused, where PocketMine reads them as empty or truncated values. Minecraft never writes them.
- **Errors:** errors throw `Bedwire\NbtException`, and cyclic tag graphs are refused.

## Measurements

All numbers below were taken on WSL2 Ubuntu with a 12-thread host, ReleaseFast, PHP 8.4 NTS release build. Run them yourself with `zig build bench` and `zig build bench-php`.

### Native

Session batch, 17.5 KiB: 20 moves, 5 chat lines and 1 chunk.

| Backend | On the wire | Encode | Encode + decode |
| --- | --- | --- | --- |
| libdeflate level 1 (default) | 2884 B | 27 µs | 37 µs |
| pure Zig deflate | 3027 B | 23 µs | 49 µs |
| snappy | 3872 B | 11 µs | 16 µs |

libdeflate level 3 makes the same batch 2720 B and takes 57 µs to encode it.

NBT, a 2.6 KB chest block entity:

| Operation | Time |
| --- | --- |
| Validate (`length`) | 0.6 µs |
| Parse | 7.7 µs |
| Write | 4.1 µs |

The command/event ring moves 41 M records/s across threads.

### From PHP

NBT, using the same pocketmine/nbt objects with byte-identical output:

| Operation | pocketmine/nbt in PHP | `Bedwire\Nbt` | Speed-up |
| --- | --- | --- | --- |
| Write | 74 µs | 7.3 µs | 10× |
| Read | 208 µs | 15 µs | 13.7× |

### RakNet next to NetherNet (loopback)

The same echo with both ends in one process, on a 4-core 2.30 GHz Xeon running Linux, so not comparable with the table below.

| Sessions | Transport | Round trip p50 / p99 | Worker + RakNet thread CPU | Memory per session, both ends |
| --- | --- | --- | --- | --- |
| 50 | NetherNet | 0.99 / 2.58 ms | 1.4% | 333 KiB |
| 50 | RakNet, encrypted | 1.42 / 1.82 ms | 0.6% + 1.0% | 57 KiB |
| 200 | NetherNet | 0.94 / 3.87 ms | 6.4% | 229 KiB |
| 200 | RakNet, encrypted | 1.40 / 1.68 ms | 1.8% + 3.2% | 78 KiB |

### End to end over NetherNet (loopback)

These runs echo one 64-byte packet per session at 20 Hz.

| Sessions | Echo round trip p50 / p99 | Worker CPU |
| --- | --- | --- |
| Native echo, 50 | 0.98 / 1.7 ms | 2.4% |
| Native echo, 200 | 1.3 / 2.6 ms | 9.6% |
| PHP echo server, 200 (load client in another process) | 2.2 / 4.1 ms | n/a |
| 50 logged in, idle | n/a | 0.00% |

In the PHP echo run, all 20,000 packets came back and there were no queue stalls.

These loopback measurements put both ends in one process, so the RSS figures from `zig build bench`, about 400 KiB per session pair, include the client side. No vanilla-client or WAN latency is claimed.

## Testing

- **Zig:** 65 tests over real WebRTC and RakNet connections, the WebRTC ones also run on Windows. They cover:
  - login, batching, compression and large-frame reassembly;
  - stale IDs, malformed and out-of-stage input, rate limits and backpressure;
  - login timeouts, graceful disconnects and shutdown;
  - LAN discovery and joins, overlapping servers, and connection churn;
  - the RakNet encryption handshake, wrong keys, replayed logins, held back sends, and both transports side by side.
- **PHPT:** 9 tests, run on PHP 8.4 NTS and ZTS (release, debug, and ASan/UBSan/LeakSanitizer builds) and on Windows ZTS. They cover:
  - NBT trees, arguments and lifecycle;
  - real NetherNet and RakNet sessions through `Bedwire\Server`.

## Known limitations

- RakNet has been tested on Linux with raknet-zig's own client, not with a vanilla one or on Windows. Only RakNet version 11, which current Minecraft versions use, is accepted.
- Native login verification uses the same Microsoft keys nethernet fetches at signaling. It is covered by Bedwire's own OIDC tests, but has not been exercised against a vanilla client here.
- On Windows, Zig 0.17 lets a second server bind the same signaling port. Linux refuses it.
- libdatachannel is a shared library, so it has to ship next to the extension.
