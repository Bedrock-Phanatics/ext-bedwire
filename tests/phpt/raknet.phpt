--TEST--
Real RakNet clients log in with encryption, exchange packets and disconnect through Bedwire\Server
--EXTENSIONS--
bedwire
--SKIPIF--
<?php
if (!is_executable(__DIR__ . '/../../zig-out/bin/bedwire-bench-client' . (PHP_OS_FAMILY === 'Windows' ? '.exe' : ''))) die("skip load client not built");
?>
--FILE--
<?php
use Bedwire\Server;

require __DIR__ . '/server.inc';
const TEXT = 9;

// The server takes a port number, so find one that is free
$probe = stream_socket_server("udp://127.0.0.1:0", $code, $message, STREAM_SERVER_BIND);
$port = (int) substr(strrchr(stream_socket_get_name($probe, false), ":"), 1);
fclose($probe);

// Text is the only gameplay packet the load client sends, so everything else is refused natively.
$server = new Server("127.0.0.1", 0, ["raknet_port" => $port, "max_sessions" => 8, "serverbound_packets" => [TEXT]] + OPTIONS);
$server->setStatus("phpt", "world", 8);
$client = proc_open([__DIR__ . '/../../zig-out/bin/bedwire-bench-client' . (PHP_OS_FAMILY === 'Windows' ? '.exe' : ''), "raknet:$port", "3", "50", "1", "64"], [1 => ["pipe", "w"]], $pipes);

// The key every RakNet load client logs in with, which the encryption handshake proves it holds.
$der = base64_decode("MHYwEAYHKoZIzj0CAQYFK4EEACIDYgAE+La5H+Uiuce1DaNZIT+LN2MOekQMvOOXEvi1xKQ8MrwKz5SXVdXafnwbAGAkTNlKJ4u5E1z318hi274Dav12/GkFbnLPr8gfgbK4UUGzJShqjZ2k7s54Q1jBitMo6D5/");
$connects = [];
$disconnects = [];
$steps = [];
$echoed = 0;
$receipts = [];
$deadline = microtime(true) + 30;
while ((count($disconnects) < 3 || count($connects) < 3) && microtime(true) < $deadline) {
    $events = $server->poll(1024, 10);
    for ($i = 0, $n = count($events); $i < $n; $i += 3) {
        [$kind, $session, $data] = [$events[$i], $events[$i + 1], $events[$i + 2]];
        if ($kind === Server::EVENT_CONNECT) {
            $connects[$session] = $data;
        } elseif ($kind === Server::EVENT_RECEIPT) {
            $receipts[$session] = $data;
        } elseif ($kind === Server::EVENT_DISCONNECT) {
            $disconnects[$session] = $data;
        } elseif ($kind === Server::EVENT_PACKET) {
            if (packetId($data) === TEXT) {
                $server->send($session, $data);
                $echoed++;
                continue;
            }
            $step = $steps[$session] = ($steps[$session] ?? -1) + 1;
            match ($step) {
                // NetworkSettings: threshold, zlib, then throttling off.
                0 => $server->send($session, packet(143, pack("vvCCg", 256, 0, 0, 0, 0.0))),
                // PlayStatus success, then an empty 1.26.60 pack offer and stack.
                1 => $server->acceptLogin($session, $der) && $server->sendBatch($session, [
                    packet(2, pack("N", 0)),
                    packet(6, str_repeat("\0", 22)),
                    packet(7, str_repeat("\0", 9)),
                ]),
                // StartGame only needs the player's unique and runtime IDs here, then PlayStatus spawn.
                2 => $server->sendBatch($session, [packet(11, "\x02\x01"), packet(2, pack("N", 3))]) && $server->sendReceipt($session, 7),
                default => null,
            };
        }
    }
}
$summary = json_decode(trim(stream_get_contents($pipes[1])), true);
proc_close($client);

var_dump(count($connects), count($disconnects));
foreach ($connects as $session => [$address, $networkId, $identity, $verified, $transport]) {
    var_dump($transport === Server::TRANSPORT_RAKNET, preg_match('/^[0-9a-f.:\[\]]+:\d+$/i', $address) === 1, preg_match("/^[0-9]+$/", $networkId) === 1, $identity);
    break;
}
var_dump(array_unique(array_values($disconnects)) === [Server::REASON_REMOTE]);
var_dump(count($receipts), array_unique(array_values($receipts)) === [7]);
var_dump($summary["sent"] > 0, $summary["received"] === $summary["sent"], $echoed === $summary["sent"]);
$stats = $server->getStatistics();
var_dump($stats["sessions"], $stats["packets_received"] >= $echoed + 12, $stats["protocol_disconnects"]);
$server->stop(100);
?>
--EXPECT--
int(3)
int(3)
bool(true)
bool(true)
bool(true)
NULL
bool(true)
int(3)
bool(true)
bool(true)
bool(true)
bool(true)
int(0)
bool(true)
int(0)
