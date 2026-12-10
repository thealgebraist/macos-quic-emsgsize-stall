# macOS IPv6 HTTP/3 (QUIC) `EMSGSIZE` Head-of-Line Stall Reproducer

Minimal reproduction tools and root-cause analysis for a client-side bug in macOS `Network.framework` (`nw_socket`) and `libquic.dylib` (`quic_pmtud` / `quic_conn_handle_error_inner`) on macOS 27.2.1 (26B131).

## Summary

On an IPv6 network where Neighbor Discovery advertises `linkmtu=1280` on a 1500-MTU interface (valid per RFC 4861 / RFC 8200), `libquic` DPLPMTUD probes MTU 1300 (a 1,252-byte UDP payload) on a socket with `IPV6_DONTFRAG=1`. The macOS kernel rejects `sendmsg(fd, 1252 bytes)` with `EMSGSIZE` (`errno 40: Message too long`).

`nw_socket_service_writes` does **not** dequeue or discard the rejected 1,252-byte datagram on `EMSGSIZE`. The oversized probe stays permanently stuck at the head of the socket's write queue, blocking all subsequent outbound QUIC packets (application data, PTO retransmissions, keep-alive PINGs, and `CONNECTION_CLOSE`) until the connection dies ~6.5–7.5 s later with `NSURLErrorDomain` `-1005` (`NSURLErrorNetworkConnectionLost`).

See [INVESTIGATION.md](INVESTIGATION.md) for the full narrative of the symptoms, experiments, disassembly, and suggested fix, and [APPLE_BUG_REPORT.md](APPLE_BUG_REPORT.md) for the Apple Feedback Assistant report.

## Prerequisites

- macOS with Xcode Command Line Tools (`swiftc`, `clang++`)
- An IPv6 interface where `ndp -i <iface>` reports `linkmtu=1280` (while `ifconfig <iface>` reports `mtu 1500`)
- An authorized IPv6 HTTP/3 POST endpoint (or run `BodyServer.py` behind Caddy with HTTP/3 enabled)

## Build

```sh
make
```

This compiles both native macOS reproducers:
- `minimal_urlsession_repro` (31-line Swift `URLSession` reproducer)
- `LabRunner` (Objective-C++23 `NSURLSession` matrix runner with SHA-256 body verification)

## Run

### Minimal 31-Line Repro
```sh
./minimal_urlsession_repro https://your-ipv6-h3-endpoint.example/body
```

Expected output when reproducing the bug:
```text
bytes=1454 status=200 proto=HTTP/3.0 elapsed_ms=187 error=none
bytes=24000 status=0 proto=- elapsed_ms=6857 error=NSURLErrorDomain/-1005
bytes=1470 status=200 proto=HTTP/3.0 elapsed_ms=295 error=none
```

### Controlled Matrix Runner (`LabRunner`)
```sh
# IPv6 HTTP/3 sequential 24 KB (reproduces 3/3 failures)
./LabRunner https://your-ipv6-h3-endpoint.example/body --h3 --seq --size 24000 --rounds 3

# IPv6 HTTP/2 control (passes 100%)
./LabRunner https://your-ipv6-h3-endpoint.example/body --h2 --size 13396 --rounds 3

# IPv4 HTTP/3 control (passes 100%)
./LabRunner https://your-ipv4-h3-endpoint.example/body --h3 --size 13396 --rounds 3
```

### Optional Self-Hosted Verifier (`BodyServer.py`)
Run `python3 BodyServer.py` on a Linux host behind an HTTPS/HTTP/3 reverse proxy (such as Caddy):
```caddyfile
handle /body {
    request_body {
        max_size 65536
    }
    header X-Lab-Protocol "{http.request.proto}"
    reverse_proxy 127.0.0.1:18743
}
```

## Inspecting macOS Unified Logs
Immediately after a failing run, inspect the `com.apple.network` logs:
```sh
/usr/bin/log show --info --last 1m \
  --predicate 'process == "minimal_urlsession_repro" AND (eventMessage CONTAINS "pmtud" OR eventMessage CONTAINS "Message too long" OR eventMessage CONTAINS "keepalive")' \
  --style compact
```
