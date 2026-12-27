const builtin = @import("builtin");
const std = @import("std");

pub const c = @import("uws_c");

const authentication_session = @import("authentication/session.zig");
const OriginPolicy = @import("authentication/origin_policy.zig").OriginPolicy;
const Connection = @import("connection/state.zig").Connection;

const Allocator = std.mem.Allocator;
const Session = authentication_session.Session;

// C imports for ZyncBase's uWebSockets bridge.

const SocketUserData = struct {
    server: *WebSocketServer,
    session: ?Session,
    /// Assigned by the open handler; 0 until then.
    conn_id: u64 = 0,
    /// Owning reactor's Connection, cleared by close before its last release.
    conn: ?*Connection = null,
};

/// WebSocket server wrapper using ZyncBase's uWebSockets C bridge.
pub const WebSocketServer = struct {
    app: *c.uws_app_t,
    allocator: Allocator,
    host_z: [:0]u8,
    port: u16,
    ssl: bool,
    ssl_cert_path_z: ?[:0]u8,
    ssl_key_path_z: ?[:0]u8,
    max_payload_length: usize,
    max_backpressure: usize,
    idle_timeout: u16,
    /// Event loop that owns every socket accepted by this wrapper.
    loop_id: u8 = 0,
    handlers: WebSocketHandlers = .{},
    user_data: ?*anyopaque = null,
    listen_socket: ?*c.struct_us_listen_socket_t = null,
    loop: std.atomic.Value(?*c.struct_us_loop_t) = std.atomic.Value(?*c.struct_us_loop_t).init(null),
    close_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    is_closing: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    post_handler: ?*const fn (?*anyopaque) void = null,
    post_handler_ctx: ?*anyopaque = null,
    verify_ticket_cb: ?*const fn (user_data: ?*anyopaque, ticket: []const u8, allocator: Allocator) anyerror!Session = null,
    /// Browser origins allowed to upgrade; null allows any.
    origin_policy: ?*const OriginPolicy = null,
    on_loop_ready: ?*const fn (?*anyopaque, ?*c.struct_us_loop_t) void = null,
    on_loop_ready_ctx: ?*anyopaque = null,
    loop_ready_fired: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    pub const Config = struct {
        port: u16,
        host: []const u8 = "0.0.0.0",
        ssl: bool = false,
        ssl_cert_path: ?[]const u8 = null,
        ssl_key_path: ?[]const u8 = null,
        /// Maximum incoming WebSocket message size in bytes. Connections sending
        /// larger frames are dropped by uWS before the message reaches Zig code.
        max_payload_length: usize = 1024 * 1024,
        /// Maximum bytes uWS will buffer per connection before dropping frames.
        max_backpressure: usize = 16 * 1024 * 1024,
        /// Total seconds allowed without inbound activity, including the uWS Ping/Pong grace period.
        idle_timeout: u16 = 15,
    };

    pub const Error = error{
        FailedToCreateApp,
        ListenFailed,
        InvalidConfig,
        OutOfMemory,
    };

    /// Initialize WebSocket server
    pub fn init(self: *WebSocketServer, allocator: Allocator, config: Config) Error!void {
        if (config.idle_timeout < 2 or config.idle_timeout > 239) return error.InvalidConfig;

        // zwanzig-disable-next-line: sentinel-alloc
        const host_z = allocator.dupeSentinel(u8, config.host, 0) catch return error.OutOfMemory;
        errdefer allocator.free(host_z);

        var ssl_cert_path_z: ?[:0]u8 = null;
        var ssl_key_path_z: ?[:0]u8 = null;
        errdefer if (ssl_cert_path_z) |path| allocator.free(path);
        errdefer if (ssl_key_path_z) |path| allocator.free(path);

        var ssl_options = std.mem.zeroes(c.struct_us_socket_context_options_t);
        if (config.ssl) {
            const cert = config.ssl_cert_path orelse return error.InvalidConfig;
            const key = config.ssl_key_path orelse return error.InvalidConfig;
            ssl_cert_path_z = allocator.dupeSentinel(u8, cert, 0) catch return error.OutOfMemory;
            ssl_key_path_z = allocator.dupeSentinel(u8, key, 0) catch return error.OutOfMemory;
            // zwanzig-disable-next-line: optional-unwrap
            ssl_options.cert_file_name = ssl_cert_path_z.?.ptr;
            // zwanzig-disable-next-line: optional-unwrap
            ssl_options.key_file_name = ssl_key_path_z.?.ptr;
        }

        const app = c.uws_create_app(
            if (config.ssl) 1 else 0,
            ssl_options,
        );

        if (app == null) {
            return error.FailedToCreateApp;
        }

        self.app = app.?;
        self.allocator = allocator;
        self.host_z = host_z;
        self.port = config.port;
        self.ssl = config.ssl;
        self.ssl_cert_path_z = ssl_cert_path_z;
        self.ssl_key_path_z = ssl_key_path_z;
        self.max_payload_length = config.max_payload_length;
        self.max_backpressure = config.max_backpressure;
        self.idle_timeout = config.idle_timeout;
        self.loop_id = 0;
        self.handlers = .{};
        self.user_data = null;
        self.listen_socket = null;
        self.loop = std.atomic.Value(?*c.struct_us_loop_t).init(null);
        self.close_requested = std.atomic.Value(bool).init(false);
        self.is_closing = std.atomic.Value(bool).init(false);
        self.post_handler = null;
        self.post_handler_ctx = null;
        self.verify_ticket_cb = null;
        self.origin_policy = null;
        self.on_loop_ready = null;
        self.on_loop_ready_ctx = null;
        self.loop_ready_fired = std.atomic.Value(bool).init(false);
    }

    /// Clean up resources after run() exits & server thread is joined.
    pub fn deinit(self: *WebSocketServer) void {
        if (self.loop.load(.acquire)) |loop| {
            c.uws_loop_removePostHandler(loop, self);
        }
        c.uws_destroy_app(if (self.ssl) 1 else 0, self.app);
        self.allocator.free(self.host_z);
        if (self.ssl_cert_path_z) |path| self.allocator.free(path);
        if (self.ssl_key_path_z) |path| self.allocator.free(path);
    }

    /// Register WebSocket handlers for a specific pattern
    pub fn registerWebSocketHandlers(self: *WebSocketServer, pattern: []const u8, handlers: WebSocketHandlers, user_data: ?*anyopaque) void {
        self.handlers = handlers;
        self.user_data = user_data;

        var behavior = std.mem.zeroes(c.uws_socket_behavior_t);
        behavior.maxPayloadLength = @intCast(self.max_payload_length);
        behavior.maxBackpressure = @intCast(self.max_backpressure);
        behavior.idleTimeout = self.idle_timeout;
        behavior.sendPingsAutomatically = true;

        const ssl_flag: c_int = if (self.ssl) 1 else 0;
        const id = @intFromPtr(self);

        behavior.upgrade = onUpgradeCallback;
        if (self.ssl) {
            behavior.open = onOpenCallbackSSL;
            behavior.message = onMessageCallbackSSL;
            behavior.close = onCloseCallbackSSL;
        } else {
            behavior.open = onOpenCallbackNoSSL;
            behavior.message = onMessageCallbackNoSSL;
            behavior.close = onCloseCallbackNoSSL;
        }

        c.uws_ws(
            ssl_flag,
            @ptrCast(self.app),
            self, // upgrade_context: passed to uws_res_upgrade, becomes per-socket user data
            pattern.ptr,
            pattern.len,
            id,
            &behavior,
        );
    }

    /// Register an HTTP GET handler
    pub fn get(self: *WebSocketServer, pattern: []const u8, user_data: ?*anyopaque, handler: c.uws_http_handler) void {
        c.uws_app_get(
            if (self.ssl) 1 else 0,
            self.app,
            pattern.ptr,
            pattern.len,
            handler,
            user_data,
        );
    }

    /// Register an HTTP POST handler
    pub fn post(self: *WebSocketServer, pattern: []const u8, user_data: ?*anyopaque, handler: c.uws_http_handler) void {
        c.uws_app_post(
            if (self.ssl) 1 else 0,
            self.app,
            pattern.ptr,
            pattern.len,
            handler,
            user_data,
        );
    }

    /// Register an HTTP OPTIONS handler. It must respond before returning.
    pub fn options(self: *WebSocketServer, pattern: []const u8, user_data: ?*anyopaque, handler: c.uws_http_handler) void {
        c.uws_app_options(
            if (self.ssl) 1 else 0,
            self.app,
            pattern.ptr,
            pattern.len,
            handler,
            user_data,
        );
    }

    /// Start listening on specified port
    pub fn listen(self: *WebSocketServer) !void {
        const listen_socket = c.uws_app_listen(
            if (self.ssl) 1 else 0,
            self.app,
            self.host_z.ptr,
            self.host_z.len,
            self.port,
            listenCallback,
            self,
        );
        if (listen_socket == null) return error.ListenFailed;
    }

    /// The port the OS bound after `listen()`; differs from `port` when it was 0.
    pub fn boundPort(self: *const WebSocketServer) !u16 {
        const listen_socket = self.listen_socket orelse return error.ListenFailed;
        // A listen socket begins with its us_socket_t (usockets internal.h).
        const port = c.us_socket_local_port(if (self.ssl) 1 else 0, @ptrCast(listen_socket));
        if (port <= 0 or port > std.math.maxInt(u16)) return error.ListenFailed;
        return @intCast(port);
    }

    pub fn run(self: *WebSocketServer) void {
        c.uws_app_run(if (self.ssl) 1 else 0, self.app);
    }

    /// Close the server gracefully.
    pub fn close(self: *WebSocketServer) void {
        self.close_requested.store(true, .monotonic);
        if (self.loop.load(.acquire)) |loop| {
            c.us_wakeup_loop(loop);
        }
    }
};

/// The result of a WebSocket send operation.
pub const SendStatus = enum(c_uint) {
    /// The kernel send buffer is full; uWS has internally buffered the frame.
    /// uWS flushes the buffered frame when the socket becomes writable.
    backpressure = 0,
    /// Frame was handed to the kernel successfully.
    success = 1,
    /// The connection is dead or the internal backpressure limit was hit.
    /// The frame was discarded. Callers should close the connection.
    dropped = 2,
};

/// WebSocket connection wrapper
pub const WebSocket = struct {
    ws: ?*c.uws_websocket_t,
    ssl: bool,
    session: ?Session = null,
    /// Process-unique id assigned by ConnectionManager.onOpen; 0 until then.
    conn_id: u64 = 0,
    /// Backing stores for on_open, where a handler may close the socket
    /// synchronously and destroy socket_data before on_open returns.
    conn_id_store: ?*u64 = null,
    /// Direct owning-loop Connection pointer, set after activation.
    conn: ?*Connection = null,
    conn_store: ?*?*Connection = null,
    /// Owning event loop.
    loop_id: u8 = 0,
    /// Test-only send observer (fn pointer + opaque ctx); zero-sized in
    /// production builds, where the invocation compiles out entirely.
    test_send_observer: if (builtin.is_test) ?*const fn (?*anyopaque, []const u8) void else void = if (builtin.is_test) null else {},
    test_send_observer_ctx: if (builtin.is_test) ?*anyopaque else void = if (builtin.is_test) null else {},
    test_send_status: if (builtin.is_test) SendStatus else void = if (builtin.is_test) .success else {},

    /// Send a message and return the delivery status.
    /// Callers must inspect the result: never discard it silently.
    pub fn send(self: *WebSocket, message: []const u8, msg_type: MessageType) SendStatus {
        if (comptime builtin.is_test) {
            if (self.test_send_observer) |observer| {
                observer(self.test_send_observer_ctx, message);
            }
            return self.test_send_status;
        }
        if (self.ws == null) return .dropped;
        const opcode: c_uint = switch (msg_type) {
            .text => c.UWS_OPCODE_TEXT,
            .binary => c.UWS_OPCODE_BINARY,
        };
        return @fromBackingInt(@intCast(c.uws_ws_send(if (self.ssl) 1 else 0, self.ws.?, message.ptr, message.len, opcode)));
    }

    pub fn close(self: *WebSocket) void {
        if (comptime builtin.is_test) {
            return;
        }
        if (self.ws == null) return;
        c.uws_ws_close(if (self.ssl) 1 else 0, self.ws.?);
    }

    pub fn end(self: *WebSocket, code: u16) void {
        if (comptime builtin.is_test) return;
        if (self.ws == null) return;
        c.uws_ws_end(if (self.ssl) 1 else 0, self.ws.?, @intCast(code));
    }

    pub fn takeSession(self: *WebSocket) ?Session {
        const sess = self.session;
        self.session = null;
        return sess;
    }

    /// Process-unique connection id. Never derived from the socket address:
    /// uWS reuses freed socket memory, and queued deliveries are keyed by id.
    pub fn getConnId(self: WebSocket) u64 {
        return self.conn_id;
    }

    pub fn setConnId(self: *WebSocket, id: u64) void {
        self.conn_id = id;
        if (self.conn_id_store) |store| store.* = id;
    }

    pub fn setConnection(self: *WebSocket, conn: ?*Connection) void {
        self.conn = conn;
        if (self.conn_store) |store| store.* = conn;
    }
};

pub const MessageType = enum(c_int) {
    text = 1,
    binary = 2,
};

pub const WebSocketHandlers = struct {
    on_open: ?*const fn (*WebSocket, ?*anyopaque) void = null,
    on_message: ?*const fn (*WebSocket, []const u8, MessageType, ?*anyopaque) void = null,
    on_close: ?*const fn (*WebSocket, i32, []const u8, ?*anyopaque) void = null,
};

fn listenCallback(listen_socket: ?*c.struct_us_listen_socket_t, user_data: ?*anyopaque) callconv(.c) void {
    if (user_data) |ud| {
        if (listen_socket == null) return;
        const server: *WebSocketServer = @ptrCast(@alignCast(ud));
        server.listen_socket = listen_socket;
        const loop = c.uws_get_loop();
        server.loop.store(loop, .release);
        c.uws_loop_addPostHandler(loop, server, postHandler);
    }
}

fn postHandler(ctx: ?*anyopaque, loop_ptr: ?*anyopaque) callconv(.c) void {
    if (ctx == null) return;
    const server: *WebSocketServer = @ptrCast(@alignCast(ctx.?));

    // Fire the one-shot "on loop ready" hook on the first iteration where
    // the loop pointer is available.
    if (!server.loop_ready_fired.swap(true, .acq_rel)) {
        if (server.loop.load(.acquire)) |loop| {
            if (server.on_loop_ready) |cb| cb(server.on_loop_ready_ctx, loop);
        }
    }

    if (server.post_handler) |handler| {
        handler(server.post_handler_ctx);
    }

    // Ensure we only perform shutdown once
    if (server.close_requested.load(.monotonic) and !server.is_closing.swap(true, .acquire)) {
        if (server.listen_socket) |ls| {
            c.us_listen_socket_close(if (server.ssl) 1 else 0, ls);
            server.listen_socket = null;
        }
        c.uws_app_close(if (server.ssl) 1 else 0, server.app);

        // Wake up the loop to ensure it runs one more iteration to finalize resource state
        // and exit when num_polls hits zero.
        if (loop_ptr) |loop| {
            c.us_wakeup_loop(@ptrCast(loop));
        }
        // NOTE: do NOT call uws_loop_removePostHandler here. This code runs
        // inside uWS's postCb, which iterates the post-handler map and calls
        // this handler synchronously. Erasing the entry from within the
        // iteration leaves postCb's iterator dangling on freed map memory,
        // and the next loop iteration crashes inside libc++ __tree traversal
        // (segfault): or silently corrupts the map. The event loop exits
        // immediately after uws_app_close (num_polls reaches zero) and the
        // post-handler map is destroyed together with the loop at thread
        // exit, so removal is unnecessary.
    }
}

// Specialized callbacks to avoid SSL probing hacks

fn getSocketUserData(ws: ?*c.uws_websocket_t, is_ssl: bool) ?*SocketUserData {
    if (ws == null) return null;
    const ptr = c.uws_ws_get_user_data(if (is_ssl) 1 else 0, ws) orelse return null;
    return @ptrCast(@alignCast(ptr));
}

fn onOpen(ws: ?*c.uws_websocket_t, is_ssl: bool) void {
    if (ws == null) return;
    const socket_data = getSocketUserData(ws, is_ssl) orelse return;
    const server = socket_data.server;
    const session = socket_data.session;
    socket_data.session = null;
    var zig_ws = WebSocket{
        .ws = ws.?,
        .ssl = server.ssl,
        .loop_id = server.loop_id,
        .session = session,
        .conn_id_store = &socket_data.conn_id,
        .conn_store = &socket_data.conn,
    };
    defer if (zig_ws.session) |*sess| sess.deinit(server.allocator);
    if (server.handlers.on_open) |handler| handler(&zig_ws, server.user_data);
}

fn onMessage(ws: ?*c.uws_websocket_t, message: [*c]const u8, length: usize, opcode: c.uws_opcode_t, is_ssl: bool) void {
    if (ws == null or message == null) return;
    const socket_data = getSocketUserData(ws, is_ssl) orelse return;
    const server = socket_data.server;
    var zig_ws = WebSocket{
        .ws = ws.?,
        .ssl = server.ssl,
        .loop_id = server.loop_id,
        .session = socket_data.session,
        .conn_id = socket_data.conn_id,
        .conn = socket_data.conn,
    };
    const msg_type: MessageType = if (opcode == c.UWS_OPCODE_TEXT) .text else .binary;
    if (server.handlers.on_message) |handler| handler(&zig_ws, message[0..length], msg_type, server.user_data);
}

fn onClose(ws: ?*c.uws_websocket_t, code: c_int, message: [*c]const u8, length: usize, is_ssl: bool) void {
    if (ws == null) return;
    const socket_data = getSocketUserData(ws, is_ssl) orelse return;
    const server = socket_data.server;
    const session = socket_data.session;
    socket_data.session = null;
    var zig_ws = WebSocket{
        .ws = ws.?,
        .ssl = server.ssl,
        .loop_id = server.loop_id,
        .session = session,
        .conn_id = socket_data.conn_id,
        .conn = socket_data.conn,
    };
    defer if (zig_ws.session) |*sess| sess.deinit(server.allocator);
    const msg_slice = if (message != null) message[0..length] else "";
    if (server.handlers.on_close) |handler| handler(&zig_ws, code, msg_slice, server.user_data);
    server.allocator.destroy(socket_data);
}

// C callback entry points

fn onOpenCallbackNoSSL(ws: ?*c.uws_websocket_t) callconv(.c) void {
    onOpen(ws, false);
}
fn onOpenCallbackSSL(ws: ?*c.uws_websocket_t) callconv(.c) void {
    onOpen(ws, true);
}

fn onMessageCallbackNoSSL(ws: ?*c.uws_websocket_t, msg: [*c]const u8, len: usize, op: c.uws_opcode_t) callconv(.c) void {
    onMessage(ws, msg, len, op, false);
}
fn onMessageCallbackSSL(ws: ?*c.uws_websocket_t, msg: [*c]const u8, len: usize, op: c.uws_opcode_t) callconv(.c) void {
    onMessage(ws, msg, len, op, true);
}

fn onCloseCallbackNoSSL(ws: ?*c.uws_websocket_t, code: c_int, msg: [*c]const u8, len: usize) callconv(.c) void {
    onClose(ws, code, msg, len, false);
}
fn onCloseCallbackSSL(ws: ?*c.uws_websocket_t, code: c_int, msg: [*c]const u8, len: usize) callconv(.c) void {
    onClose(ws, code, msg, len, true);
}

/// A request header value; null when absent. `name` must be lowercase.
pub fn requestHeader(req: ?*c.uws_req_t, name: []const u8) ?[]const u8 {
    // SAFETY: written by uws_req_get_header before its length is used
    var ptr: [*c]const u8 = undefined;
    const len = c.uws_req_get_header(@ptrCast(req), name.ptr, name.len, &ptr);
    return if (len == 0) null else ptr[0..len];
}

/// The request's Origin header; null when absent.
pub fn originHeader(req: ?*c.uws_req_t) ?[]const u8 {
    return requestHeader(req, "origin");
}

fn onUpgradeCallback(upgrade_context: ?*anyopaque, res: ?*c.uws_res_t, req: ?*c.uws_req_t, context: ?*c.uws_socket_context_t, _: usize) callconv(.c) void {
    if (upgrade_context == null) return;
    const server: *WebSocketServer = @ptrCast(@alignCast(upgrade_context.?));
    const ssl: c_int = if (server.ssl) 1 else 0;

    // SAFETY: These pointers are initialized by the calls to uws_req_get_header below
    var key: [*c]const u8 = undefined;
    const key_len = c.uws_req_get_header(@ptrCast(req), "sec-websocket-key", "sec-websocket-key".len, &key);
    // SAFETY: proto is initialized by the c.uws_req_get_header call below
    var proto: [*c]const u8 = undefined;
    const proto_len = c.uws_req_get_header(@ptrCast(req), "sec-websocket-protocol", "sec-websocket-protocol".len, &proto);
    // SAFETY: ext is initialized by the c.uws_req_get_header call below
    var ext: [*c]const u8 = undefined;
    const ext_len = c.uws_req_get_header(@ptrCast(req), "sec-websocket-extensions", "sec-websocket-extensions".len, &ext);

    var session: ?Session = null;

    // SAFETY: ticket_ptr is written by uws_req_get_query before ticket_len is checked
    var ticket_ptr: [*c]const u8 = undefined;
    const ticket_len = c.uws_req_get_query(@ptrCast(req), "ticket", "ticket".len, &ticket_ptr);
    // Checked before the ticket, so a forbidden origin cannot burn a single-use ticket.
    if (server.origin_policy) |policy| {
        if (!policy.allows(originHeader(req))) {
            std.log.debug("Rejecting connection: origin not allowed", .{});
            c.uws_res_write_status(ssl, res, "403 Forbidden", "403 Forbidden".len);
            c.uws_res_write_header(ssl, res, "Content-Type", "Content-Type".len, "application/json", "application/json".len);
            const body = "{\"code\":\"PERMISSION_DENIED\",\"message\":\"Origin not allowed\"}";
            c.uws_res_end(ssl, res, body.ptr, body.len, 0);
            return;
        }
    }

    if (ticket_len == 0) {
        std.log.debug("Rejecting connection: missing ticket", .{});
        c.uws_res_write_status(ssl, res, "401 Unauthorized", "401 Unauthorized".len);
        c.uws_res_write_header(ssl, res, "Content-Type", "Content-Type".len, "application/json", "application/json".len);
        const body = "{\"code\":\"AUTH_FAILED\",\"message\":\"Ticket required\"}";
        c.uws_res_end(ssl, res, body.ptr, body.len, 0);
        return;
    }
    const ticket = ticket_ptr[0..ticket_len];

    if (server.verify_ticket_cb) |verify_cb| {
        session = verify_cb(server.user_data, ticket, server.allocator) catch |err| {
            std.log.debug("Ticket verification failed: {}", .{err});
            c.uws_res_write_status(ssl, res, "401 Unauthorized", "401 Unauthorized".len);
            c.uws_res_write_header(ssl, res, "Content-Type", "Content-Type".len, "application/json", "application/json".len);
            const body = "{\"code\":\"AUTH_FAILED\",\"message\":\"Identity verification failed\"}";
            c.uws_res_end(ssl, res, body.ptr, body.len, 0);
            return;
        };
    } else {
        std.log.warn("Ticket verification callback is missing, rejecting connection", .{});
        c.uws_res_write_status(ssl, res, "401 Unauthorized", "401 Unauthorized".len);
        c.uws_res_write_header(ssl, res, "Content-Type", "Content-Type".len, "application/json", "application/json".len);
        const body = "{\"code\":\"AUTH_FAILED\",\"message\":\"Identity verification failed\"}";
        c.uws_res_end(ssl, res, body.ptr, body.len, 0);
        return;
    }

    const socket_data = server.allocator.create(SocketUserData) catch |err| {
        std.log.err("Failed to allocate WebSocket user data: {}", .{err});
        if (session) |*sess| sess.deinit(server.allocator);
        c.uws_res_write_status(ssl, res, "500 Internal Server Error", "500 Internal Server Error".len);
        c.uws_res_end(ssl, res, "Internal Server Error", "Internal Server Error".len, 0);
        return;
    };

    socket_data.* = .{
        .server = server,
        .session = session,
    };

    _ = c.uws_res_upgrade(ssl, res, socket_data, key, key_len, proto, proto_len, ext, ext_len, context);
}
