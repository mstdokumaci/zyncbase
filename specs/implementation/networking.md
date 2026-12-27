# Networking

**Drivers**: [ADR-007](../architecture/adrs.md#adr-007-uwebsockets-as-the-network-layer), [ADR-008](../architecture/adrs.md#adr-008-wire-encoding), [Auth Exchange](./auth-exchange.md), [Wire Protocol](./wire-protocol.md), [Security](./security.md)

ZyncBase uses vendored uWebSockets/usockets through a narrow Zig wrapper. The network layer owns transport lifecycle, WebSocket callback bridging, TLS linkage, connection registration, and delivery of binary MessagePack frames to `MessageHandler`. The build links LibreSSL on supported platforms. The build links system OpenSSL on FreeBSD and other Unix targets.

## Source Files

| File | Responsibility |
|------|----------------|
| `src/server.zig` | Server composition, start/stop lifecycle, and subsystem wiring. |
| `src/uwebsockets_wrapper.zig` | Zig-facing wrapper types for app, socket, handlers, send status, and message type. |
| `src/uws_bridge.cpp` | C/C++ bridge that binds uWebSockets callbacks to Zig-callable functions. |
| `src/uws_wrapper.h` | C ABI declarations shared by Zig and the C++ bridge. |
| `src/uws_timer.zig` | uWS loop timer wrapper used for token sweeping, JWKS refresh, and graceful-shutdown timers. |
| `src/connection/manager.zig` | Connection registry and targeted send helper. |
| `src/connection/state.zig` | Per-connection WebSocket handle, session state, and send/close behavior. |
| `src/message_handler.zig` | Message callback consumer and request router. |
| `src/observability/http_handlers.zig` | Unauthenticated `GET /health` and bearer-token-gated `GET /stats` (JSON) and `GET /metrics` (Prometheus text) handlers. |
| `src/observability/metrics.zig` | In-process counters read by the diagnostics endpoints. |
| `build.zig` | uWebSockets/usockets/TLS/C++ link configuration. The TLS library is LibreSSL on supported platforms and system OpenSSL on FreeBSD and other Unix targets. |
| `vendor/uwebsockets`, `vendor/usockets` | Pinned upstream networking dependencies. |

## Important Types

| Type | Dependencies | Responsibility |
|------|--------------|----------------|
| `WebSocketServer` | uWebSockets app pointer, config | Owns listen/run/deinit lifecycle for the network app. |
| `WebSocketHandlers` | Open/message/close callback function pointers | Defines callback surface passed into the C++ bridge. |
| `WebSocket` | uWebSockets socket pointer | Sends binary payloads and closes the transport. |
| `MessageType` | uWebSockets frame type | Distinguishes binary WebSocket frames from unsupported frame kinds. |
| `SocketUserData` | `Connection` id/state pointer | Binds transport callbacks to ZyncBase connection state. |
| `ConnectionManager` | allocator, registry | Registers, looks up, and removes live connections. |
| `MessageHandler` | `Connection`, `wire`, services | Consumes binary payloads after the network layer accepts the frame. |

## Transport Contract

- WebSocket is the only client transport for database operations.
- Production payloads are binary MessagePack, not JSON.
- Only binary WebSocket frames are accepted. Non-binary frames close the connection with WebSocket close code `1003` and no in-band error frame or `ServerDisconnect`.
- Compression is disabled; MessagePack size/depth limits are enforced before domain routing.
- TLS is provided through usockets when configured. The build links LibreSSL on supported platforms. The build links system OpenSSL on FreeBSD and other Unix targets.
- The network layer does not authorize store/presence operations; it authenticates/initializes the connection and delegates authorization to `MessageHandler` and `authorization/*`.
- A binary frame carries one or more complete MessagePack messages, byte-concatenated back-to-back. Messages are never split across frames. `Connection.send` submits the provided bytes directly to uWS; the SDK decodes frames with `decodeMulti`.

### TLS Transport

TLS is provided through usockets when configured. The build links LibreSSL on supported platforms. The build links system OpenSSL on FreeBSD and other Unix targets. Config shape is owned by [Server configuration](../../docs/reference/configuration.md#server): when `server.tls` is set, the same listener serves WSS and HTTPS ticket exchange; when omitted, it serves plaintext WS/HTTP. Certificate loading failures stop startup rather than falling back to plaintext. Restart the server after replacing certificates.

## Connection Lifecycle

1. `server.zig` registers HTTP `POST /auth/ticket`; successful requests create a short-lived connection ticket. See [Auth Exchange](./auth-exchange.md).
2. WebSocket upgrade is accepted only for the configured endpoint, origin policy, and valid `ticket` query parameter.
3. The bridge allocates/registers a `Connection` and attaches socket user data.
4. The server sends the `SchemaSync` bootstrap push.
5. Binary frames are delivered to `MessageHandler.handleMessage`.
6. Close/error callbacks detach subscriptions, clear scoped session state, and remove connection-owned presence.

## HTTP Observability

`src/server.zig` registers three plain HTTP `GET` routes on the same listener as WebSocket traffic:

| Route | Response |
|-------|----------|
| `/health` | `200` with `{"status":"ok"}` while the owning reactor is responsive and the storage writer is alive; `503` with `{"status":"unhealthy"}` once the write engine has degraded (terminal, restart the process). |
| `/stats` | Requires `Authorization: Bearer <security.statsToken>`: `401` when missing or wrong, `404` when no token is configured. `200` with JSON counters and `Cache-Control: no-store`: `uptime_seconds`, `connections`, `messages`, `errors` (including `write_rejections_total`, `read_rejections_total`, `subscription_rejections_total`), `queues` (`write_pending`, `read_pending`), `subscriptions` (`active`), `sends` (`drains_total`, `groups_total`, `frames_total`, `frame_bytes_total`), `storage`. Gauges are lock-free snapshots. |
| `/metrics` | Same bearer requirement. `200` with Prometheus text exposition (`text/plain; version=0.0.4`) of the same values under Prometheus names: `zyncbase_` prefix, `_total` counters, `_seconds` durations, `_bytes` sizes. Send counters are `zyncbase_send_drains_total`, `zyncbase_drain_groups_total`, `zyncbase_ws_frames_sent_total`, and `zyncbase_ws_frame_bytes_total`. |

The two diagnostics routes are gated by `security.statsToken`; `/health` stays public for liveness probes. The routes expose only aggregate server diagnostics (counters and storage gauges). They never expose user data or schema. `messages_sent_total` counts each message inside a concatenated frame, not frames. A deployment that does not set `security.statsToken` gets `404` on both diagnostics routes.

## Backpressure And Sends

- Encoded responses are owned by the request arena or dispatcher buffer until handed to `Connection.send`; uWS copies accepted payloads synchronously.
- `Connection.send` sends directly through uWS. `.success` and `.backpressure` are accepted outcomes; `.dropped` closes the connection through the centralized close path.
- uWS preserves frame order and applies the configured 16 MiB byte-based buffer per connection; there is no additional Zig frame-count outbox.
- Cross-connection fanout goes through `ConnectionManager`/dispatchers instead of storing raw sockets in domain services.
- Large or repeated outbound failures should be treated as transport instability, not domain errors.

## Security Boundaries

- Origin validation and frame type checks happen before domain routing.
- Parser limit violations are tracked by `ConnectionViolationTracker`.
- Repeated malformed/security-sensitive messages close the connection.
- Namespace authorization, store authorization, and presence authorization are server-side only and fail closed.
- Public error codes are owned by [Error Taxonomy](./error-taxonomy.md).

## uWebSockets C ABI Interface

The C++ bridge library `src/uws_bridge.cpp` implements the C functions defined in `src/uws_wrapper.h`, which are imported by Zig:

```c
// App lifecycle
uws_app_t* uws_create_app(int ssl, struct us_socket_context_options_t options);
void       uws_destroy_app(int ssl, uws_app_t* app);
void       uws_app_run(int ssl, uws_app_t* app);
void       uws_app_close(int ssl, uws_app_t* app);
struct us_listen_socket_t* uws_app_listen(
    int ssl,
    uws_app_t* app,
    const char* host,
    size_t host_length,
    int port,
    uws_listen_handler handler,
    void* user_data
);

// WebSocket route registration
void uws_ws(int ssl, uws_app_t* app, void* upgrade_context,
            const char* pattern, size_t pattern_len,
            size_t id, const uws_socket_behavior_t* behavior);

// WebSocket operations
uws_sendstatus_t uws_ws_send(int ssl, uws_websocket_t* ws,
                             const char* msg, size_t len, uws_opcode_t opcode);
void uws_ws_close(int ssl, uws_websocket_t* ws);
void uws_ws_end(int ssl, uws_websocket_t* ws, int code);
void* uws_ws_get_user_data(int ssl, uws_websocket_t* ws);

// Request and upgrade helpers
size_t uws_req_get_header(uws_req_t* req, const char* lower_case_header,
                          size_t lower_case_header_length, const char** dest);
size_t uws_req_get_query(uws_req_t* req, const char* key,
                         size_t key_length, const char** dest);
void uws_res_upgrade(int ssl, uws_res_t* res, void* data,
                     const char* sec_web_socket_key, size_t sec_web_socket_key_length,
                     const char* sec_web_socket_protocol, size_t sec_web_socket_protocol_length,
                     const char* sec_web_socket_extensions, size_t sec_web_socket_extensions_length,
                     uws_socket_context_t* context);

// Loop helpers
struct us_loop_t* uws_get_loop(void);
void uws_loop_addPostHandler(void* loop, void* ctx, void (*cb)(void* ctx, void* loop));
void uws_loop_removePostHandler(void* loop, void* key);
```

### Socket Behavior Configuration

The uWebSockets socket behaviour is configured at server initialization using the following parameters:

```zig
behavior.compression            = c.UWS_COMPRESS_DISABLED;
behavior.maxPayloadLength       = config.security.max_message_size;
behavior.idleTimeout            = config.server.idle_timeout_seconds;
behavior.maxBackpressure        = 16 * 1024 * 1024;
behavior.sendPingsAutomatically = true;
```

uWebSockets treats `idleTimeout` as one total inbound-idle budget: it sends a native Ping after the derived idle period and force-closes the peer if no inbound frame, including Pong, arrives within the remaining grace. At 2 seconds that is 1 second before Ping and 1 second of Pong grace. ZyncBase adds no server-side idle timer, and a reaper close carries no ZyncBase close frame or code.

µSockets sweeps socket timeouts once per second at the end of the loop iteration, after that iteration's inbound frames have been dispatched. A timeout reset by a frame consumed in the same iteration (for example, a Pong) is deferred one tick at the cost of one extra second of slack, so the sweep never reaps a socket that just refreshed it. Expiry is aligned to sweep ticks, so a 2-second timeout closes an unresponsive connection roughly 1–2 seconds after its last inbound frame. Each sweep scans every socket, so sweep cost scales with connection count.

The C bridge adds `uws_ws_end`, wrapping the vendored `WebSocket::end(code)`, and the Zig `WebSocket` wrapper exposes it. On the owning reactor, classified closes best-effort send `ServerDisconnect` and then call `end(code)` so the close frame carries the mapped code. Keep `uws_ws_close` for raw, unclassified transport closes.

## Pinned Upgrade Rules

When updating the vendored uWebSockets or µSockets source files from upstream:
- Upstream files must be copied into `vendor/uwebsockets/` and `vendor/usockets/`.
- Build scripts and include paths inside `build.zig` must be adjusted.
- `src/uws_bridge.cpp` and `src/uws_wrapper.h` must be updated to align with any upstream API changes.
- Port-binding failure must propagate back to the host process as `error.ListenFailed`.

Local changes that must be re-applied after that copy:
- `usockets/libusockets.h`, `loop.c`, `socket.c`, `uwebsockets/App.h`, `WebSocketContextData.h`: 1 s timeout granularity, not upstream's 4 s, so a 2 s idle budget is expressible. `App.h` bounds `idleTimeout` with `>=`, not `>`, because `>` permits a full-wheel timeout that comes due on the sweep that armed it.
- `usockets/eventing/epoll_kqueue.c` — async registers once with `EV_ADD | EV_CLEAR` and wakes with a bare `NOTE_TRIGGER`; FreeBSD drops upstream's oneshot pattern.
- `usockets/loop.c`, `socket.c`, `internal/internal.h`, `internal/loop_data.h`: `sweep_pending` runs the 1 s sweep from `us_internal_loop_post`, after I/O dispatch; `timeout_iteration` defers a timeout armed in that same iteration. Both halves are required.

## Performance Contract

### Transport Limits

| Property | Value | Notes |
|----------|-------|-------|
| Max message size | 1 MB | Passed to uWS `maxPayloadLength` (connections sending larger frames are dropped). |
| Max backpressure | 16 MB | Maximum bytes uWS will buffer per connection before dropping. |
| Idle timeout | 15 sec default; configurable 2–239 sec | Total inbound-idle budget, including native Ping and Pong grace. |
| Max connections | 100,000 | Hard cap on concurrent WebSocket connections. |

### Rate Limiting

| Property | Value | Notes |
|----------|-------|-------|
| Max messages per second | 100 | Per-connection token bucket rate. |
| Burst capacity | 200 | Token bucket burst (2× rate). |
| Violation threshold | 10 | Security violations before connection is forcibly closed. |

### Connection State

| Property | Value | Notes |
|----------|-------|-------|
| Subscription ID storage | No pre-allocation | `Connection.initPool` sets `subscription_ids = .empty`. The list grows on demand. |

### MessagePack Parse Limits

| Property | Value | Notes |
|----------|-------|-------|
| Max nesting depth | 32 | Maximum MessagePack nesting. |
| Max array length | 100,000 | Maximum array elements. |
| Max map size | 100,000 | Maximum map entries. |
| Max string length | 1 MB | Maximum string bytes. |
| Max binary length | 1 MB | Maximum binary data bytes. |
| Max extension length | 1 MB | Maximum extension data bytes. |

### Server Lifecycle

| Property | Value | Notes |
|----------|-------|-------|
| Shutdown drain timeout | 3,000 ms | Maximum time to wait for connections to drain during graceful shutdown. |
| Token sweep interval | 15,000 ms | How often expired JWT tokens are swept across connections. |

## Related Specifications

- [Wire Protocol](./wire-protocol.md)
- [Message Handler](./message-handler.md)
- [Security](./security.md)
