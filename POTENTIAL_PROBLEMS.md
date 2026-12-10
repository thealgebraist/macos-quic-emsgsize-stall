# Potential Collateral Problems

Because this defect resides in the shared macOS transport layer (`Network.framework` and `libquic.dylib`) rather than a single application, an outbound stall on an IPv6 HTTP/3 connection can cause broader reliability and operational issues beyond a single failed page load.

## 1. Non-Idempotent Request Retries
When a connection stalls mid-transaction and surfaces `-1005`, the client cannot determine whether an in-flight `POST` (such as a checkout, payment, or state-changing form submission) was already committed by the server. User or client-side retries can lead to duplicate submissions or inconsistent application state.

## 2. Authentication and MFA Disruption
Modern login, SSO, and multi-factor authentication flows rely on short-lived challenges and strict rate limits. Repeated multi-second stalls and retries against authentication endpoints can cause challenges to expire prematurely or trigger automated rate-limiting and account lockouts.

## 3. Cross-Tab Blast Radius via Connection Coalescing
HTTP/3 coalesces requests for multiple tabs and subdomains sharing a certificate and endpoint onto a single QUIC connection. When one connection stalls, unrelated tabs, subresources, and background API calls sharing that connection are affected simultaneously.

## 4. Background Sync Loops and Battery Drain
Any macOS application using `NSURLSession` over HTTP/3 — including cloud file sync, photo libraries, software updates, and messaging clients — can enter repeated upload-stall-retry cycles on affected networks, silently failing background transfers and increasing power consumption.

## 5. Orphaned Server-Side Connection State
Because outbound transmission is blocked after the stall, graceful connection teardown frames cannot reach the peer. Servers retain QUIC connection state, open streams, and associated backend resources until their own idle or blackhole timeouts expire.

## 6. Disruption During Network Roaming
Moving between Wi-Fi, cellular hotspots, VPNs, or residential links with conservative IPv6 MTU settings can restart path MTU discovery on migrated or newly established connections, causing previously healthy sessions to stall unexpectedly after a network transition.

## 7. Impact on Multiplexed Tunnels and Real-Time Streams
HTTP/3 is increasingly used as a transport for multiplexed proxies, tunnels (such as MASQUE-based privacy relays), and interactive streams (such as WebTransport). A transport-level outbound stall on an underlying HTTP/3 tunnel affects all proxied or multiplexed streams riding over it at once.

## 8. Difficult Production Diagnostics
Because the failure depends on a specific combination of IPv6, link MTU configuration, and connection activity — and because client-side telemetry and HAR exports often omit or report zero-status entries for stalled uploads — engineering teams can easily misattribute the symptom to CDN, ISP, or backend outages while standard IPv4 or local CI tests continue to pass.
