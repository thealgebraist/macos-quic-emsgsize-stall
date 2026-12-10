# Investigation: macOS IPv6 HTTP/3 (QUIC) `EMSGSIZE` Connection Stall

## 1. Original Problem and Symptoms

On macOS 27.2.1 (Build 26B131, Safari 27.2), interactive web flows over HTTP/3 repeatedly stalled for ~6–14 seconds and failed with `NSURLErrorDomain` `-1005` (`NSURLErrorNetworkConnectionLost`):

- **E-commerce cart navigation (Amazon / Akamai edge):** Adding an item, navigating Back, and adding again caused Safari to pause for several seconds, display an error page, and leave the cart unchanged.
  - Unified networking logs and packet captures showed repeated local `sendmsg(..., 1252 bytes) [40: Message too long]` errors followed by ~6.5 seconds of complete outbound UDP silence while inbound packets continued, ending with a peer `CONNECTION_CLOSE` (`NO_ERROR`, reason `85:Network blackhole detected`).
  - **Key control:** Forcing HTTP/2 in Safari eliminated the failure in every trial.
- **Authentication / MFA flows (OpenAI):** Authentication POSTs stalled for 12–14 seconds with no HTTP response status.
  - Matched QUIC connections logged hundreds of rejected 1,252-byte `sendmsg` calls and terminated locally with `CONNECTION_CLOSE` (`NO_ERROR`, reason `keepalive limit reached`).

Both sites shared the exact same local transport signature:
- IPv6 QUIC connection reporting Path MTU `1280` / minimum MSS `1232` (`1280 - 40 IPv6 - 8 UDP = 1232`).
- Repeated local `sendmsg` failures for **1,252-byte** UDP payloads (`1252 + 40 + 8 = 1300`) with Darwin `EMSGSIZE` (errno `40: Message too long`).
- Total outbound UDP silence for 6.5+ seconds until either local keepalive exhaustion or peer blackhole detection closed the connection.

## 2. What Was Tried

1. **HAR and packet capture correlation:** Established that the stall was strictly outbound (inbound packets kept arriving) and not caused by QUIC flow-control exhaustion (`DATA_BLOCKED` / `STREAM_DATA_BLOCKED` were absent; handshakes completed in ~57 ms median).
2. **Controlled Linux HTTPS/HTTP/3 lab (Debian + Caddy + `BodyServer.py`):**
   - Verified HTTP/2 and HTTP/3 with `curl`, Safari, `WKWebView`, and `URLSession`.
   - Built a native Objective-C++ `NSURLSession` client verifying every uploaded body by server-side byte length and SHA-256 digest.
   - Reproduced the `-1005` failure outside Safari: 3/3 large (13,396-byte) uploads failed on IPv6 HTTP/3 with rejected 1,252-byte writes and `keepalive limit reached` closures.
3. **Midpoint size search and discovering the address-family confound:**
   - Initial midpoint runs at 8,746 B and 11,071 B passed 100%, while 12,233 B failed 1/3 times.
   - Reviewing the logs revealed a confound: the passing midpoint runs had resolved to **IPv4**, while the failing runs used **IPv6**.
4. **Controlled 4-way discriminating matrix (`LabRunner.mm`):**
   - Separating IPv4-only and IPv6-only endpoints, HTTP/3 vs HTTP/2, and concurrent vs sequential uploads produced a clean isolation:

| Test Case | Family | Protocol | Pattern | Body Size | Result |
| :--- | :--- | :--- | :--- | :--- | :--- |
| IPv4 H3 concurrent | IPv4 | `h3` | Concurrent (3 rounds) | 13,396 B | **18/18 passed** |
| IPv6 H2 concurrent | IPv6 | `h2` | Concurrent (3 rounds) | 13,396 B | **18/18 passed** (`negotiated=h2`) |
| IPv6 H3 concurrent | IPv6 | `h3` | Concurrent (3 rounds) | 13,396 B | **Failed** (3/3 large uploads `-1005`, ~7 s) |
| IPv6 H3 sequential | IPv6 | `h3` | Sequential (3 rounds) | 13,396 B | **9/9 passed** |
| IPv6 H3 sequential | IPv6 | `h3` | Sequential (3 rounds) | 24,000 B | **Failed** (3/3 large uploads `-1005`, 6.5–6.9 s) |

This proved the bug is **IPv6 + HTTP/3 specific** and **does not require concurrency** — a single sequential 24,000-byte upload reproduces it deterministically (3/3).

## 3. What Eventually Worked (Exact Root Cause)

### Step A: Why the kernel rejects 1,252-byte IPv6 UDP datagrams
Although `ifconfig en0` and `route -n get -inet6` both reported MTU `1500`, `ndp -i en0` reported:
```text
linkmtu=1280, curhlim=64, basereachable=30s0ms, reachable=32s, retrans=1s0ms
```
An IPv6 Router Advertisement advertising `linkmtu=1280` is completely valid per RFC 4861 / RFC 8200. Direct socket testing on the host confirmed that when `IPV6_DONTFRAG=1` is set on an IPv6 UDP socket (standard for QUIC DPLPMTUD):
- `sendto(1232 bytes)` → succeeds (`1232 + 48 = 1280`)
- `sendto(1233 bytes)` → fails with `errno 40: Message too long` (`EMSGSIZE`)
- `sendto(1252 bytes)` → fails with `errno 40: Message too long` (`EMSGSIZE`)

This happens regardless of `IPV6_USE_MIN_MTU` (`unset`, `0`, or `1`).

### Step B: `libquic` PMTUD triggers the 1,252-byte write
Unified logs (`com.apple.network`) from a failing sequential 24,000-byte run show the exact timeline:
```text
quic_pmtud_restart: PMTUD enabled, max PMTU: 1500, header size: 48, current PMTU 1248
quic_pmtud_update_probe_size: increase probe size to 1280
quic_pmtud_probe_sent: probe for MTU 1280 sent          (1,232-byte payload -> succeeds)
quic_pmtud_probe_acked: probe for MTU 1280 acknowledged
quic_pmtud_update_probe_size: increase probe size to 1300
nw_socket_service_writes_block_invoke: sendmsg(fd 5, 1252 bytes) [40: Message too long]
quic_conn_handle_error_inner: received error: Message too long (state quic_conn_state_connected)
```

### Step C: Permanent Head-of-Line Blocking in `nw_socket_service_writes`
Even when `libquic` subsequently tries to send tiny keep-alive PING frames:
```text
quic_conn_keepalive_handler: sending keep-alive frame (application), already have 0 outstanding
nw_socket_service_writes_block_invoke: sendmsg(fd 5, 1252 bytes) [40: Message too long]
quic_conn_keepalive_handler: sending keep-alive frame (application), already have 1 outstanding
nw_socket_service_writes_block_invoke: sendmsg(fd 5, 1252 bytes) [40: Message too long]
quic_conn_keepalive_handler: keep-alive timer fired, exceeding 2 outstanding keep-alives
quic_frame_write_CONNECTION_CLOSE: sending CONNECTION_CLOSE, code NO_ERROR, reason keepalive limit reached
```

ARM64 disassembly of `Network.framework`'s `invocation function for block in nw_socket_service_writes(nw_socket*)` confirms why:
- After `sendmsg()` returns `< 0`, the error dispatcher (`<+1476>`–`<+1500>`) only handles `EPIPE` (`0x20`), `EAGAIN` (`0x23`), and `ENOBUFS` (`0x37`) specially.
- All other errors — including `EMSGSIZE` (`0x28` = 40) — jump to `<+3232>`, log `sendmsg(fd %d, %u bytes) %{darwin.errno}d`, set bit `0x4` at `[nw_socket + 0x13f]`, call `nw_socket_internal_error(nw_socket*, int)` (`<+3428>`), and branch directly to the epilogue (`<+5596>`) **without dequeuing or dropping the rejected datagram**.
- `libquic.dylib`'s `quic_conn_handle_error_inner` receives `EMSGSIZE` in `quic_conn_state_connected` and neither clears the stuck datagram nor informs PMTUD that the 1,300-byte probe failed locally.

## 4. Client vs. Server Attribution

This is **100% a client-side bug in Apple's macOS networking stack (`Network.framework` + `libquic.dylib`)**:
- `sendmsg(1252)` fails locally in the macOS kernel before any packet leaves the host.
- It reproduces identically against independent HTTP/3 servers (Amazon/Akamai, OpenAI, and Debian/Caddy).

## 5. Suggested Fix

1. **`Network.framework` (`nw_socket_service_writes`):** On `EMSGSIZE` for a datagram (`SOCK_DGRAM`) socket, dequeue and drop the rejected datagram (and report the per-datagram error upward) rather than leaving it permanently at the head of the write queue.
2. **`libquic.dylib` (`quic_pmtud` / `quic_conn_handle_error_inner`):**
   - Respect IPv6 `linkmtu` when initializing `max PMTU` in `quic_pmtud_restart`.
   - Per RFC 8899 (DPLPMTUD), treat a local `EMSGSIZE` on an MTU probe as a probe failure, cap the search space at the last acknowledged MTU (1,280), and continue normal transmission.
