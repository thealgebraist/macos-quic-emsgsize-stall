# Bug Report: IPv6 HTTP/3 (QUIC) Permanent Head-of-Line Connection Stall After Local `EMSGSIZE` on MTU 1300 Probe

**Public Reproducer & Full Investigation Repository:** https://github.com/thealgebraist/macos-quic-emsgsize-stall

## Environment
- **OS:** macOS 27.2.1 (Build 26B131, Apple Silicon)
- **Affected Components:** `Network.framework` (`nw_socket`), `libquic.dylib` (`quic_pmtud`, `quic_conn_handle_error_inner`), `CFNetwork` / `NSURLSession`, Safari 27.2
- **Recorded Image UUIDs:**
  - `Network`: `CBBC8712-32E8-3581-B565-D4B11037C680`
  - `QUIC`: `287C45AB-3630-3C54-99AA-D3C2E9D56311`
- **Network Condition:** IPv6 interface (`en0`) with interface MTU `1500`, default IPv6 route MTU `1500`, and Neighbor Discovery `linkmtu=1280` (`ndp -i en0`), which is valid per RFC 4861 / RFC 8200.

## Summary
On an IPv6 network where Neighbor Discovery advertises `linkmtu=1280` on a 1500-MTU interface, `libquic` DPLPMTUD probes MTU 1300 (1,252-byte UDP payload) on a socket with `IPV6_DONTFRAG=1`. The macOS kernel rejects `sendmsg(fd, 1252 bytes)` with `EMSGSIZE` (errno 40: `Message too long`).

`Network.framework`'s `nw_socket_service_writes` does **not** dequeue or discard the rejected 1,252-byte datagram on `EMSGSIZE`, and `libquic`'s `quic_conn_handle_error_inner` does not clear the write or notify PMTUD. The 1,252-byte datagram remains permanently stuck at the head of the socket write queue, blocking all subsequent outbound QUIC traffic (application data, PTO retransmissions, keep-alive PINGs, and `CONNECTION_CLOSE`) until the connection dies ~6.5–7.5 seconds later with `NSURLErrorDomain` `-1005` (`NSURLErrorNetworkConnectionLost`).

This breaks real-world HTTPS/HTTP/3 sites in Safari (observed on Amazon checkout/cart POSTs and OpenAI authentication/MFA POSTs) and reproduces deterministically in a 31-line native `URLSession` Swift program against an independent Debian/Caddy HTTP/3 server.

## Expected Behavior
1. `quic_pmtud` should respect the IPv6 `linkmtu` (1280), or
2. Per RFC 8899 (DPLPMTUD), when `sendmsg()` returns `EMSGSIZE` for an MTU probe datagram, `nw_socket` / `libquic` should discard the oversized probe datagram, cap PMTU at the last acknowledged size (1280), and continue transmitting normal QUIC packets without stalling the connection.

## Actual Behavior
1. `quic_pmtud_restart` initializes with `max PMTU: 1500, header size: 48, current PMTU 1248`.
2. The 1280-byte probe (1,232-byte UDP payload) succeeds and is acknowledged (`quic_pmtud_probe_acked`).
3. `quic_pmtud_update_probe_size` increases the probe size to `1300` (1,252-byte UDP payload).
4. `nw_socket_service_writes_block_invoke` calls `sendmsg(fd, 1252 bytes)`, which fails with `[40: Message too long]` (`EMSGSIZE`).
5. Every subsequent outbound packet (PTO retransmissions and keep-alive PINGs) wakes `nw_socket_service_writes`, which retries the same stuck 1,252-byte datagram and fails with `EMSGSIZE` again.
6. Zero outbound UDP packets leave the host until the connection is closed locally (`keepalive limit reached`) or by the peer (`85:Network blackhole detected`), surfacing as `NSURLErrorDomain/-1005`.

## Evidence

### 1. Unified Log Excerpt (`com.apple.network`)
```text
20:16:40.235 quic_pmtud_restart: PMTUD enabled, max PMTU: 1500, header size: 48, current PMTU 1248
20:16:40.235 quic_pmtud_update_probe_size: increase probe size to 1280
20:16:40.314 quic_pmtud_probe_sent: probe for MTU 1280 sent
20:16:40.398 quic_pmtud_probe_acked: probe for MTU 1280 acknowledged
20:16:40.398 quic_pmtud_update_probe_size: increase probe size to 1300
20:16:40.399 nw_socket_service_writes_block_invoke sendmsg(fd 5, 1252 bytes) [40: Message too long]
20:16:40.399 quic_conn_handle_error_inner: received error: Message too long (state quic_conn_state_connected)
20:16:40.399 quic_pmtud_probe_sent: probe for MTU 1300 sent
... (repeated sendmsg(1252) [40: Message too long] on every PTO) ...
20:16:44.767 quic_conn_keepalive_handler: sending keep-alive frame (application), already have 0 outstanding
20:16:44.767 nw_socket_service_writes_block_invoke sendmsg(fd 5, 1252 bytes) [40: Message too long]
20:16:45.776 quic_conn_keepalive_handler: sending keep-alive frame (application), already have 1 outstanding
20:16:45.776 nw_socket_service_writes_block_invoke sendmsg(fd 5, 1252 bytes) [40: Message too long]
20:16:46.785 quic_conn_keepalive_handler: keep-alive timer fired, exceeding 2 outstanding keep-alives
20:16:46.785 quic_frame_write_CONNECTION_CLOSE: sending CONNECTION_CLOSE, code NO_ERROR, reason keepalive limit reached
```

### 2. Disassembly (`Network.framework`)
In `invocation function for block in nw_socket_service_writes(nw_socket*)`:
- After `sendmsg()` returns `< 0`, the error dispatcher (`<+1476>`–`<+1500>`) only branches specially for `EPIPE` (`0x20`), `EAGAIN` (`0x23`), and `ENOBUFS` (`0x37`).
- All other errors — including `EMSGSIZE` (`0x28` = 40) — branch to `<+3232>`, log `sendmsg(fd %d, %u bytes) %{darwin.errno}d`, set bit `0x4` at `[nw_socket + 0x13f]`, call `nw_socket_internal_error(nw_socket*, int)` (`<+3428>`), and branch to the epilogue (`<+5596>`) without dequeuing the rejected datagram.

### 3. Controlled Matrix (Same Client, Same Debian/Caddy Server)
| Family | Protocol | Pattern | Body Size | Result |
| :--- | :--- | :--- | :--- | :--- |
| IPv4 | `h3` | Concurrent (3 rounds) | 13,396 B | 18/18 passed |
| IPv6 | `h2` | Concurrent (3 rounds) | 13,396 B | 18/18 passed |
| IPv6 | `h3` | Concurrent (3 rounds) | 13,396 B | Failed (3/3 large POSTs `-1005`, ~7 s) |
| IPv6 | `h3` | Sequential (3 rounds) | 24,000 B | Failed (3/3 large POSTs `-1005`, 6.5–6.9 s) |

## Minimal Reproducer (Swift)
Available with `Makefile` and `LabRunner.mm` at https://github.com/thealgebraist/macos-quic-emsgsize-stall.

Observed output on macOS 27.2.1 with `ndp -i en0` `linkmtu=1280`:
```text
bytes=1454 status=200 proto=HTTP/3.0 elapsed_ms=187 error=none
bytes=24000 status=0 proto=- elapsed_ms=6857 error=NSURLErrorDomain/-1005
bytes=1470 status=200 proto=HTTP/3.0 elapsed_ms=295 error=none
```
