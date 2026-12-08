const std = @import("std");
const builtin = @import("builtin");

pub const c = @cImport({
    @cInclude("openssl/ssl.h");
    @cInclude("openssl/err.h");
    @cInclude("openssl/x509.h");
    @cInclude("openssl/x509v3.h");
    @cInclude("openssl/pem.h");
    @cInclude("openssl/bio.h");
});

var sigpipe_once = std.once(ignoreSigpipeImpl);

fn ignoreSigpipeImpl() void {
    if (builtin.os.tag != .windows and @hasDecl(std.posix.SIG, "PIPE")) {
        const act: std.posix.Sigaction = .{
            .handler = .{ .handler = std.posix.SIG.IGN },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        std.posix.sigaction(std.posix.SIG.PIPE, &act, null);
    }
}

/// Ensures `SIGPIPE` is ignored on POSIX platforms and configures `SO_NOSIGPIPE`
/// / `TCP_NODELAY` on `fd`.
pub fn configureSocket(fd: std.posix.socket_t) void {
    sigpipe_once.call();
    if (@hasDecl(std.posix.SO, "NOSIGPIPE")) {
        const one: c_int = 1;
        std.posix.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.NOSIGPIPE, std.mem.asBytes(&one)) catch {};
    }
    if (@hasDecl(std.posix.IPPROTO, "TCP") and @hasDecl(std.posix.TCP, "NODELAY")) {
        const one: c_int = 1;
        std.posix.setsockopt(fd, std.posix.IPPROTO.TCP, std.posix.TCP.NODELAY, std.mem.asBytes(&one)) catch {};
    }
}

/// Server-side TLS and mutual-TLS (mTLS) configuration for `RpcServer`.
pub const TlsServerOptions = struct {
    /// PEM-encoded server certificate (or full certificate chain).
    cert_pem: []const u8,
    /// PEM-encoded private key matching `cert_pem`.
    key_pem: []const u8,
    /// Optional PEM-encoded trusted client CA bundle for mutual TLS (mTLS).
    ca_pem: ?[]const u8 = null,
    /// When `true`, requires and verifies client TLS certificates during the handshake.
    require_client_cert: bool = false,
};

/// Client-side TLS and mutual-TLS (mTLS) configuration for `StreamingRpcClient`.
pub const TlsClientOptions = struct {
    /// Optional PEM-encoded trusted CA certificate(s) for verifying the server.
    /// When `null`, OpenSSL's default system trust store is used.
    ca_pem: ?[]const u8 = null,
    /// Optional PEM-encoded client certificate for mutual TLS (mTLS).
    cert_pem: ?[]const u8 = null,
    /// Optional PEM-encoded client private key for mutual TLS (mTLS).
    key_pem: ?[]const u8 = null,
    /// Optional SNI / hostname override for certificate verification.
    server_name: ?[]const u8 = null,
    /// Whether to verify the server's TLS certificate chain and hostname. Defaults to `true`.
    verify_peer: bool = true,
};

const ALPN_SERVER_PROTOS = [_][]const u8{ "h2", "http/1.1" };
const ALPN_CLIENT_WIRE_H2 = "\x02h2";

fn serverAlpnSelectCb(
    _: ?*c.SSL,
    out: [*c][*c]const u8,
    outlen: [*c]u8,
    in_buf: [*c]const u8,
    inlen: c_uint,
    _: ?*anyopaque,
) callconv(.c) c_int {
    for (ALPN_SERVER_PROTOS) |target| {
        var pos: usize = 0;
        while (pos < inlen) {
            const proto_len: usize = in_buf[pos];
            pos += 1;
            if (pos + proto_len > inlen) break;
            const candidate = in_buf[pos .. pos + proto_len];
            if (std.mem.eql(u8, candidate, target)) {
                out.* = candidate.ptr;
                outlen.* = @intCast(proto_len);
                return c.SSL_TLSEXT_ERR_OK;
            }
            pos += proto_len;
        }
    }
    return c.SSL_TLSEXT_ERR_NOACK;
}

fn loadCertChainIntoCtx(ctx: *c.SSL_CTX, cert_pem: []const u8) !void {
    if (cert_pem.len == 0 or cert_pem.len > std.math.maxInt(c_int)) return error.InvalidTlsCertificate;
    const bio = c.BIO_new_mem_buf(cert_pem.ptr, @intCast(cert_pem.len)) orelse return error.OutOfMemory;
    defer _ = c.BIO_free(bio);

    const leaf = c.PEM_read_bio_X509_AUX(bio, null, null, null) orelse return error.InvalidTlsCertificate;
    defer c.X509_free(leaf);

    if (c.SSL_CTX_use_certificate(ctx, leaf) != 1) {
        return error.InvalidTlsCertificate;
    }

    // Load any intermediate certificates in the PEM bundle.
    while (c.PEM_read_bio_X509(bio, null, null, null)) |extra| {
        // SSL_CTRL_EXTRA_CHAIN_CERT = 14; takes ownership of `extra` on success.
        const rc = c.SSL_CTX_ctrl(ctx, 14, 0, extra);
        if (rc != 1) {
            c.X509_free(extra);
            return error.InvalidTlsCertificate;
        }
    }
    c.ERR_clear_error();
}

fn loadPrivateKeyIntoCtx(ctx: *c.SSL_CTX, key_pem: []const u8) !void {
    if (key_pem.len == 0 or key_pem.len > std.math.maxInt(c_int)) return error.InvalidTlsPrivateKey;
    const bio = c.BIO_new_mem_buf(key_pem.ptr, @intCast(key_pem.len)) orelse return error.OutOfMemory;
    defer _ = c.BIO_free(bio);

    const pkey = c.PEM_read_bio_PrivateKey(bio, null, null, null) orelse return error.InvalidTlsPrivateKey;
    defer c.EVP_PKEY_free(pkey);

    if (c.SSL_CTX_use_PrivateKey(ctx, pkey) != 1) {
        return error.InvalidTlsPrivateKey;
    }
    if (c.SSL_CTX_check_private_key(ctx) != 1) {
        return error.TlsKeyMismatch;
    }
}

fn loadCaPemIntoCtx(ctx: *c.SSL_CTX, ca_pem: []const u8) !void {
    if (ca_pem.len == 0 or ca_pem.len > std.math.maxInt(c_int)) return error.InvalidTlsCaCertificate;
    const bio = c.BIO_new_mem_buf(ca_pem.ptr, @intCast(ca_pem.len)) orelse return error.OutOfMemory;
    defer _ = c.BIO_free(bio);

    const store = c.SSL_CTX_get_cert_store(ctx) orelse return error.InvalidTlsCaCertificate;
    var loaded_any = false;
    while (c.PEM_read_bio_X509(bio, null, null, null)) |ca_cert| {
        defer c.X509_free(ca_cert);
        if (c.X509_STORE_add_cert(store, ca_cert) == 1) {
            loaded_any = true;
        } else {
            c.ERR_clear_error();
            loaded_any = true; // Already present in store
        }
    }
    c.ERR_clear_error();
    if (!loaded_any) return error.InvalidTlsCaCertificate;
}

/// Reusable OpenSSL `SSL_CTX` wrapper for `RpcServer`.
pub const TlsServerContext = struct {
    ctx: *c.SSL_CTX,

    pub fn init(opts: TlsServerOptions) !TlsServerContext {
        sigpipe_once.call();
        const method = c.TLS_server_method() orelse return error.TlsInitFailed;
        const ctx = c.SSL_CTX_new(method) orelse return error.TlsInitFailed;
        errdefer c.SSL_CTX_free(ctx);

        // SSL_CTRL_SET_MIN_PROTO_VERSION = 123, TLS1_2_VERSION = 0x0303
        _ = c.SSL_CTX_ctrl(ctx, 123, 0x0303, null);
        // SSL_CTRL_MODE = 33; ENABLE_PARTIAL_WRITE (1) | ACCEPT_MOVING_WRITE_BUFFER (2)
        _ = c.SSL_CTX_ctrl(ctx, 33, 0x1 | 0x2, null);

        try loadCertChainIntoCtx(ctx, opts.cert_pem);
        try loadPrivateKeyIntoCtx(ctx, opts.key_pem);

        if (opts.ca_pem) |ca| {
            try loadCaPemIntoCtx(ctx, ca);
        }

        if (opts.require_client_cert) {
            c.SSL_CTX_set_verify(
                ctx,
                c.SSL_VERIFY_PEER | c.SSL_VERIFY_FAIL_IF_NO_PEER_CERT,
                null,
            );
        } else if (opts.ca_pem != null) {
            c.SSL_CTX_set_verify(ctx, c.SSL_VERIFY_PEER, null);
        } else {
            c.SSL_CTX_set_verify(ctx, c.SSL_VERIFY_NONE, null);
        }

        c.SSL_CTX_set_alpn_select_cb(ctx, serverAlpnSelectCb, null);
        return .{ .ctx = ctx };
    }

    pub fn deinit(self: *TlsServerContext) void {
        c.SSL_CTX_free(self.ctx);
    }

    pub fn acceptStream(self: *const TlsServerContext, allocator: std.mem.Allocator, tcp_stream: std.net.Stream) !*TransportStream {
        configureSocket(tcp_stream.handle);
        const ssl = c.SSL_new(self.ctx) orelse return error.TlsInitFailed;
        errdefer c.SSL_free(ssl);

        if (c.SSL_set_fd(ssl, @intCast(tcp_stream.handle)) != 1) {
            return error.TlsHandshakeFailed;
        }
        if (c.SSL_accept(ssl) != 1) {
            c.ERR_clear_error();
            return error.TlsHandshakeFailed;
        }
        setSocketNonBlocking(tcp_stream.handle);

        const ts = try allocator.create(TransportStream);
        ts.* = .{
            .allocator = allocator,
            .tcp = tcp_stream,
            .ssl = ssl,
        };
        return ts;
    }
};

/// Reusable OpenSSL `SSL_CTX` wrapper for `StreamingRpcClient`.
pub const TlsClientContext = struct {
    ctx: *c.SSL_CTX,
    verify_peer: bool,

    pub fn init(opts: TlsClientOptions) !TlsClientContext {
        sigpipe_once.call();
        const method = c.TLS_client_method() orelse return error.TlsInitFailed;
        const ctx = c.SSL_CTX_new(method) orelse return error.TlsInitFailed;
        errdefer c.SSL_CTX_free(ctx);

        // SSL_CTRL_SET_MIN_PROTO_VERSION = 123, TLS1_2_VERSION = 0x0303
        _ = c.SSL_CTX_ctrl(ctx, 123, 0x0303, null);
        // SSL_CTRL_MODE = 33; ENABLE_PARTIAL_WRITE (1) | ACCEPT_MOVING_WRITE_BUFFER (2)
        _ = c.SSL_CTX_ctrl(ctx, 33, 0x1 | 0x2, null);

        if (opts.ca_pem) |ca| {
            try loadCaPemIntoCtx(ctx, ca);
        } else {
            _ = c.SSL_CTX_set_default_verify_paths(ctx);
        }

        if (opts.cert_pem) |cert| {
            try loadCertChainIntoCtx(ctx, cert);
        }
        if (opts.key_pem) |key| {
            try loadPrivateKeyIntoCtx(ctx, key);
        }

        if (opts.verify_peer) {
            c.SSL_CTX_set_verify(ctx, c.SSL_VERIFY_PEER, null);
        } else {
            c.SSL_CTX_set_verify(ctx, c.SSL_VERIFY_NONE, null);
        }

        _ = c.SSL_CTX_set_alpn_protos(ctx, ALPN_CLIENT_WIRE_H2.ptr, @intCast(ALPN_CLIENT_WIRE_H2.len));
        return .{
            .ctx = ctx,
            .verify_peer = opts.verify_peer,
        };
    }

    pub fn deinit(self: *TlsClientContext) void {
        c.SSL_CTX_free(self.ctx);
    }

    pub fn connectStream(
        self: *const TlsClientContext,
        allocator: std.mem.Allocator,
        tcp_stream: std.net.Stream,
        server_name: []const u8,
    ) !*TransportStream {
        configureSocket(tcp_stream.handle);
        const ssl = c.SSL_new(self.ctx) orelse return error.TlsInitFailed;
        errdefer c.SSL_free(ssl);

        if (server_name.len > 0) {
            const host_z = try allocator.dupeZ(u8, server_name);
            defer allocator.free(host_z);

            // Set SNI if server_name is a DNS hostname (not a raw IP literal).
            const is_ip = (std.net.Address.parseIp4(server_name, 0) catch null) != null or
                (std.net.Address.parseIp6(server_name, 0) catch null) != null;
            if (!is_ip) {
                // SSL_CTRL_SET_TLSEXT_HOSTNAME = 55, TLSEXT_NAMETYPE_host_name = 0
                _ = c.SSL_ctrl(ssl, 55, 0, @ptrCast(host_z.ptr));
            }

            if (self.verify_peer) {
                if (c.SSL_get0_param(ssl)) |param| {
                    if (is_ip) {
                        _ = c.X509_VERIFY_PARAM_set1_ip_asc(param, host_z.ptr);
                    } else {
                        _ = c.X509_VERIFY_PARAM_set1_host(param, host_z.ptr, server_name.len);
                    }
                }
            }
        }

        if (c.SSL_set_fd(ssl, @intCast(tcp_stream.handle)) != 1) {
            return error.TlsHandshakeFailed;
        }
        if (c.SSL_connect(ssl) != 1) {
            c.ERR_clear_error();
            return error.TlsHandshakeFailed;
        }
        setSocketNonBlocking(tcp_stream.handle);

        const ts = try allocator.create(TransportStream);
        ts.* = .{
            .allocator = allocator,
            .tcp = tcp_stream,
            .ssl = ssl,
        };
        return ts;
    }
};

fn setSocketNonBlocking(fd: std.posix.socket_t) void {
    const flags = std.posix.fcntl(fd, std.posix.F.GETFL, 0) catch return;
    const o_nonblock: usize = @as(u32, @bitCast(std.posix.O{ .NONBLOCK = true }));
    _ = std.posix.fcntl(fd, std.posix.F.SETFL, flags | o_nonblock) catch {};
}

fn pollTlsSocket(fd: std.posix.socket_t, closed: *const std.atomic.Value(bool), want_write: bool) !void {
    while (!closed.load(.acquire)) {
        var fds = [_]std.posix.pollfd{.{
            .fd = fd,
            .events = if (want_write) std.posix.POLL.OUT else std.posix.POLL.IN,
            .revents = 0,
        }};
        const n = try std.posix.poll(&fds, 50);
        if (n > 0) return;
    }
}

/// Unified TCP or TLS byte stream supporting peeked prefix bytes, non-blocking
/// readiness polling (`SSL_pending` + `std.posix.poll`), and thread-safe writes.
pub const TransportStream = struct {
    allocator: std.mem.Allocator,
    tcp: std.net.Stream,
    ssl: ?*c.SSL = null,
    io_mutex: std.Thread.Mutex = .{},
    write_mutex: std.Thread.Mutex = .{},
    closed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    prefix_buf: [16]u8 = undefined,
    prefix_pos: usize = 0,
    prefix_len: usize = 0,

    /// Wraps a cleartext TCP socket into a heap-allocated `TransportStream`
    /// with optional pre-read `prefix` bytes (e.g. from peeking `"PRI "`).
    pub fn initPlain(allocator: std.mem.Allocator, tcp_stream: std.net.Stream, prefix: []const u8) !*TransportStream {
        configureSocket(tcp_stream.handle);
        const ts = try allocator.create(TransportStream);
        ts.* = .{
            .allocator = allocator,
            .tcp = tcp_stream,
            .ssl = null,
        };
        if (prefix.len > 0) {
            std.debug.assert(prefix.len <= ts.prefix_buf.len);
            @memcpy(ts.prefix_buf[0..prefix.len], prefix);
            ts.prefix_len = prefix.len;
        }
        return ts;
    }

    /// Returns the negotiated ALPN protocol string (e.g. `"h2"` or `"http/1.1"`),
    /// or `null` for cleartext or when no ALPN was negotiated.
    pub fn negotiatedAlpn(self: *const TransportStream) ?[]const u8 {
        const ssl = self.ssl orelse return null;
        var data: [*c]const u8 = null;
        var len: c_uint = 0;
        c.SSL_get0_alpn_selected(ssl, &data, &len);
        if (data == null or len == 0) return null;
        return data[0..len];
    }

    /// Returns the verified TLS peer certificate subject line (e.g. `"/CN=client-1"`),
    /// allocated with `allocator`, or `null` if no peer certificate was presented.
    pub fn peerCertificateSubject(self: *const TransportStream, allocator: std.mem.Allocator) !?[]u8 {
        const ssl = self.ssl orelse return null;
        const cert = c.SSL_get1_peer_certificate(ssl) orelse return null;
        defer c.X509_free(cert);

        const subj = c.X509_get_subject_name(cert) orelse return null;
        var buf: [512]u8 = undefined;
        const ptr = c.X509_NAME_oneline(subj, &buf, buf.len) orelse return null;
        const c_str = std.mem.span(ptr);
        return try allocator.dupe(u8, c_str);
    }

    /// Waits up to `timeout_ms` for readable bytes (checking any pre-read prefix
    /// or OpenSSL `SSL_pending` buffer before polling the underlying socket fd).
    /// Returns `true` if readable (or EOF), `false` on timeout.
    pub fn waitReadable(self: *TransportStream, timeout_ms: i32) !bool {
        if (self.closed.load(.acquire)) return true;
        if (self.prefix_pos < self.prefix_len) return true;
        if (self.ssl) |ssl| {
            self.io_mutex.lock();
            const pending = c.SSL_pending(ssl);
            self.io_mutex.unlock();
            if (pending > 0) return true;
        }
        var fds = [_]std.posix.pollfd{.{
            .fd = self.tcp.handle,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        const n = try std.posix.poll(&fds, timeout_ms);
        return n > 0;
    }

    /// Reads up to `buf.len` bytes. Returns `0` on clean EOF.
    pub fn read(self: *TransportStream, buf: []u8) !usize {
        if (buf.len == 0) return 0;
        if (self.prefix_pos < self.prefix_len) {
            const avail = self.prefix_len - self.prefix_pos;
            const to_copy = @min(avail, buf.len);
            @memcpy(buf[0..to_copy], self.prefix_buf[self.prefix_pos .. self.prefix_pos + to_copy]);
            self.prefix_pos += to_copy;
            return to_copy;
        }
        if (self.closed.load(.acquire)) return 0;

        if (self.ssl) |ssl| {
            const clamp_len: c_int = @intCast(@min(buf.len, @as(usize, std.math.maxInt(c_int))));
            while (true) {
                if (self.closed.load(.acquire)) return 0;

                self.io_mutex.lock();
                if (self.closed.load(.acquire)) {
                    self.io_mutex.unlock();
                    return 0;
                }
                const rc = c.SSL_read(ssl, buf.ptr, clamp_len);
                if (rc > 0) {
                    self.io_mutex.unlock();
                    return @intCast(rc);
                }
                const err_code = c.SSL_get_error(ssl, rc);
                c.ERR_clear_error();
                self.io_mutex.unlock();

                if (err_code == c.SSL_ERROR_ZERO_RETURN) return 0;
                if (err_code == c.SSL_ERROR_WANT_READ) {
                    try pollTlsSocket(self.tcp.handle, &self.closed, false);
                    continue;
                }
                if (err_code == c.SSL_ERROR_WANT_WRITE) {
                    try pollTlsSocket(self.tcp.handle, &self.closed, true);
                    continue;
                }
                return error.ConnectionResetByPeer;
            }
        } else {
            return self.tcp.read(buf);
        }
    }

    /// Reads exactly `buf.len` bytes, or returns `error.EndOfStream` if EOF is reached early.
    pub fn readExact(self: *TransportStream, buf: []u8) !void {
        var pos: usize = 0;
        while (pos < buf.len) {
            const n = try self.read(buf[pos..]);
            if (n == 0) return error.EndOfStream;
            pos += n;
        }
    }

    /// Thread-safely writes all bytes in `data` to the underlying socket or TLS session.
    pub fn writeAll(self: *TransportStream, data: []const u8) !void {
        self.write_mutex.lock();
        defer self.write_mutex.unlock();
        try self.writeAllUnlocked(data);
    }

    /// Atomically writes two slices back-to-back under `write_mutex` (e.g. 9-byte HTTP/2
    /// frame header + payload) without an intermediate concatenation allocation.
    pub fn writeTwo(self: *TransportStream, first: []const u8, second: []const u8) !void {
        self.write_mutex.lock();
        defer self.write_mutex.unlock();
        try self.writeAllUnlocked(first);
        if (second.len > 0) {
            try self.writeAllUnlocked(second);
        }
    }

    pub fn writeAllUnlocked(self: *TransportStream, data: []const u8) !void {
        if (data.len == 0) return;
        if (self.closed.load(.acquire)) return error.ConnectionClosed;

        if (self.ssl) |ssl| {
            var offset: usize = 0;
            while (offset < data.len) {
                if (self.closed.load(.acquire)) return error.ConnectionClosed;

                self.io_mutex.lock();
                if (self.closed.load(.acquire)) {
                    self.io_mutex.unlock();
                    return error.ConnectionClosed;
                }
                const chunk_len: c_int = @intCast(@min(data.len - offset, 65536));
                const rc = c.SSL_write(ssl, data[offset..].ptr, chunk_len);
                if (rc > 0) {
                    self.io_mutex.unlock();
                    offset += @intCast(rc);
                    continue;
                }
                const err_code = c.SSL_get_error(ssl, rc);
                c.ERR_clear_error();
                self.io_mutex.unlock();

                if (err_code == c.SSL_ERROR_WANT_WRITE) {
                    try pollTlsSocket(self.tcp.handle, &self.closed, true);
                    continue;
                }
                if (err_code == c.SSL_ERROR_WANT_READ) {
                    try pollTlsSocket(self.tcp.handle, &self.closed, false);
                    continue;
                }
                return error.BrokenPipe;
            }
        } else {
            try self.tcp.writeAll(data);
        }
    }

    /// Interrupts any blocked reader/writer on the socket without destroying memory yet.
    pub fn shutdownSocket(self: *TransportStream) void {
        if (!self.closed.swap(true, .acq_rel)) {
            std.posix.shutdown(self.tcp.handle, .both) catch {};
        }
    }

    /// Closes the TLS session and TCP socket and frees `self`.
    pub fn closeAndDestroy(self: *TransportStream) void {
        _ = self.closed.swap(true, .acq_rel);
        std.posix.shutdown(self.tcp.handle, .both) catch {};
        self.io_mutex.lock();
        if (self.ssl) |ssl| {
            c.SSL_free(ssl);
            self.ssl = null;
        }
        self.io_mutex.unlock();
        self.tcp.close();
        self.allocator.destroy(self);
    }
};
