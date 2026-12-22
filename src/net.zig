//! Tiny blocking HTTP GET over libc sockets, plain or TLS (with keep-alive).
//!
//! Deliberately avoids std.net: the Kindle 3 runs Linux 2.6.26, which
//! rejects SOCK_CLOEXEC in socket(). musl's wrappers fall back gracefully;
//! Zig's raw-syscall path does not. Timeouts use non-blocking I/O + poll()
//! so we never have to pass a time_t-sized struct to the kernel.
//!
//! TLS uses std.crypto.tls.Client on top of our own fd reader/writer, with
//! entropy from /dev/urandom and a CA bundle built from embedded roots (the
//! Kindle's own certificate store is years out of date).

const std = @import("std");
const c = std.c;
const sys = @import("sys.zig");
const tls = std.crypto.tls;
const Certificate = std.crypto.Certificate;
const Io = std.Io;

const timeout_ms = 20_000;

pub const Error = error{ Resolve, Connect, Timeout, Io, Tls, HttpStatus, BadResponse, TooLarge };

/// Fetch `http://host/path` into `buf`; returns the response body.
pub fn get(host: [:0]const u8, path: []const u8, buf: []u8) Error![]u8 {
    const fd = try connectHost(host, "80");
    defer _ = c.close(fd);

    var req_buf: [1024]u8 = undefined;
    const req = try request(&req_buf, host, path, false);
    try writeAll(fd, req);

    var len: usize = 0;
    while (true) {
        if (len == buf.len) return error.TooLarge;
        try waitFd(fd, c.POLL.IN);
        const n = c.read(fd, buf[len..].ptr, buf.len - len);
        if (n < 0) {
            if (errno() == .AGAIN) continue;
            return error.Io;
        }
        if (n == 0) break;
        len += @intCast(n);
    }
    return body(buf[0..len]);
}

// ------------------------------------------------------------------- TLS

/// Root certificates (PEM) trusted for TLS. Set once before the first request.
pub var root_pem: []const u8 = "";

var ca_bundle: Certificate.Bundle = .empty;
var ca_loaded = false;
var ca_lock: Io.RwLock = .init;

// TLS needs buffers big enough for a full record; keep them off the stack.
// Shared, so only one Session can be open at a time.
var tls_read_buf: [tls.Client.min_buffer_len + 8192]u8 = undefined;
var tls_write_buf: [1024]u8 = undefined;
var sock_read_buf: [tls.Client.min_buffer_len]u8 = undefined;
var sock_write_buf: [tls.Client.min_buffer_len]u8 = undefined;

/// An HTTPS connection to one host that carries several requests in a row
/// (HTTP/1.1 keep-alive). Each request after the first saves a TLS
/// handshake, about 0.4 s of radio time on the Kindle. Opened by the first
/// `get`; must not move after that.
pub const Session = struct {
    host: [:0]const u8,
    fd: c.fd_t = -1,
    sock_r: FdReader = undefined,
    sock_w: FdWriter = undefined,
    client: tls.Client = undefined,

    pub fn close(s: *Session) void {
        if (s.fd >= 0) _ = c.close(s.fd);
        s.fd = -1;
    }

    /// Fetch `https://host/path` into `buf`; returns the response body.
    pub fn get(s: *Session, path: []const u8, buf: []u8) Error![]u8 {
        const reused = s.fd >= 0;
        if (!reused) try s.connect();
        return s.exchange(path, buf, true) catch |e| {
            s.close();
            switch (e) {
                // The server may have dropped an idle connection: retry
                // once on a fresh one.
                error.Io, error.Tls => if (reused) {
                    try s.connect();
                    return s.exchange(path, buf, true) catch |again| {
                        s.close();
                        return narrow(again);
                    };
                },
                // No Content-Length, so the body's end can't be found while
                // the connection stays open: ask again without keep-alive.
                error.Unframed => {
                    try s.connect();
                    defer s.close();
                    return s.exchange(path, buf, false) catch |again| narrow(again);
                },
                else => {},
            }
            return narrow(e);
        };
    }

    fn connect(s: *Session) Error!void {
        const now_ns = realtimeNs();
        if (!ca_loaded) {
            loadRoots(@intCast(@divFloor(now_ns, std.time.ns_per_s))) catch |e| return tlsFail(e);
            ca_loaded = true;
        }
        s.fd = try connectHost(s.host, "443");
        errdefer s.close();
        s.sock_r = FdReader.init(s.fd, &sock_read_buf);
        s.sock_w = FdWriter.init(s.fd, &sock_write_buf);

        var entropy: [tls.Client.Options.entropy_len]u8 = undefined;
        readUrandom(&entropy) catch |e| return tlsFail(e);

        s.client = tls.Client.init(&s.sock_r.interface, &s.sock_w.interface, .{
            .host = .{ .explicit = s.host },
            // The lock is only ever taken shared and uncontended, which is a
            // single atomic op that never calls into `io`.
            .ca = .{ .bundle = .{ .gpa = std.heap.c_allocator, .io = Io.failing, .lock = &ca_lock, .bundle = &ca_bundle } },
            .read_buffer = &tls_read_buf,
            .write_buffer = &tls_write_buf,
            .entropy = &entropy,
            .realtime_now = .{ .nanoseconds = now_ns },
            // Only reached without keep-alive (HTTP/1.0 + Connection: close),
            // where EOF ends the body.
            .allow_truncation_attacks = true,
        }) catch |e| return tlsFail(cause(s.sock_r.err, s.sock_w.err, e));
    }

    /// One request and its response. With keep-alive the response must
    /// carry a Content-Length (else error.Unframed); without, the server
    /// closes the connection after the body.
    fn exchange(s: *Session, path: []const u8, buf: []u8, keep_alive: bool) (Error || error{Unframed})![]u8 {
        var req_buf: [1024]u8 = undefined;
        const req = try request(&req_buf, s.host, path, keep_alive);
        s.client.writer.writeAll(req) catch |e| return tlsFail(cause(null, s.sock_w.err, e));
        s.client.writer.flush() catch |e| return tlsFail(cause(null, s.sock_w.err, e));
        s.sock_w.interface.flush() catch |e| return tlsFail(cause(null, s.sock_w.err, e));

        // Read what has arrived rather than asking for a fixed amount, which
        // would wait for bytes a kept-alive connection never sends.
        const r = &s.client.reader;
        var len: usize = 0;
        var total: ?usize = null;
        while (total == null or len < total.?) {
            const limit = total orelse buf.len;
            if (len == limit) return error.TooLarge;
            const avail = r.peekGreedy(1) catch |e| switch (e) {
                error.EndOfStream => if (!keep_alive) break else return error.Io,
                else => return tlsFail(cause(s.sock_r.err, null, e)),
            };
            const n = @min(avail.len, limit - len);
            @memcpy(buf[len..][0..n], avail[0..n]);
            r.toss(n);
            len += n;
            if (keep_alive and total == null) if (std.mem.find(u8, buf[0..len], "\r\n\r\n")) |h| {
                total = h + 4 + (contentLength(buf[0..h]) orelse return error.Unframed);
                if (total.? > buf.len) return error.TooLarge;
            };
        }
        return body(buf[0..len]);
    }

    fn narrow(e: (Error || error{Unframed})) Error {
        return switch (e) {
            error.Unframed => error.BadResponse,
            inline else => |other| other,
        };
    }
};

/// The Content-Length in a response's headers, or null if there is none or
/// the body is chunked.
fn contentLength(headers: []const u8) ?usize {
    var length: ?usize = null;
    var lines = std.mem.splitSequence(u8, headers, "\r\n");
    while (lines.next()) |line| {
        const colon = std.mem.findScalar(u8, line, ':') orelse continue;
        const name = line[0..colon];
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(name, "transfer-encoding")) return null;
        if (std.ascii.eqlIgnoreCase(name, "content-length")) length = std.fmt.parseInt(usize, value, 10) catch return null;
    }
    return length;
}

test contentLength {
    try std.testing.expectEqual(@as(?usize, 8547), contentLength("HTTP/1.1 200 OK\r\nContent-Length: 8547\r\nConnection: keep-alive"));
    try std.testing.expectEqual(@as(?usize, 12), contentLength("HTTP/1.1 200 OK\r\ncontent-length:12"));
    try std.testing.expectEqual(@as(?usize, null), contentLength("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked"));
    try std.testing.expectEqual(@as(?usize, null), contentLength("HTTP/1.1 200 OK\r\nConnection: close"));
}

/// Prefer the socket-level error (e.g. Timeout) over the generic ReadFailed.
fn cause(r: ?Error, w: ?Error, e: anyerror) anyerror {
    if (r) |x| return x;
    if (w) |x| return x;
    return e;
}

/// Log the underlying TLS error, which the caller only sees as error.Tls.
fn tlsFail(e: anyerror) Error {
    if (e != error.Timeout) sys.log("tls: {s}", .{@errorName(e)});
    return switch (e) {
        error.Timeout => error.Timeout,
        else => error.Tls,
    };
}

fn loadRoots(now_sec: i64) !void {
    const gpa = std.heap.c_allocator;
    const begin = "-----BEGIN CERTIFICATE-----";
    const end = "-----END CERTIFICATE-----";
    var it: usize = 0;
    while (std.mem.findPos(u8, root_pem, it, begin)) |b| {
        const start = b + begin.len;
        const stop = std.mem.findPos(u8, root_pem, start, end) orelse return error.BadPem;
        it = stop + end.len;
        // Strip line breaks, then base64-decode into the bundle's byte store.
        var b64: [4096]u8 = undefined;
        var n: usize = 0;
        for (root_pem[start..stop]) |ch| {
            if (ch == '\n' or ch == '\r' or ch == ' ') continue;
            if (n == b64.len) return error.BadPem;
            b64[n] = ch;
            n += 1;
        }
        const dec = std.base64.standard.Decoder;
        const size = try dec.calcSizeForSlice(b64[0..n]);
        const decoded_start: u32 = @intCast(ca_bundle.bytes.items.len);
        try ca_bundle.bytes.ensureUnusedCapacity(gpa, size);
        try dec.decode(ca_bundle.bytes.unusedCapacitySlice()[0..size], b64[0..n]);
        ca_bundle.bytes.items.len += size;
        try ca_bundle.parseCert(gpa, decoded_start, now_sec);
    }
    if (ca_bundle.map.count() == 0) return error.NoRootCertificates;
}

fn realtimeNs() i96 {
    var ts: c.timespec = undefined;
    _ = c.clock_gettime(c.CLOCK.REALTIME, &ts);
    return @as(i96, ts.sec) * std.time.ns_per_s + ts.nsec;
}

fn readUrandom(out: []u8) !void {
    const fd = c.open("/dev/urandom", .{ .ACCMODE = .RDONLY });
    if (fd < 0) return error.NoEntropy;
    defer _ = c.close(fd);
    var n: usize = 0;
    while (n < out.len) {
        const r = c.read(fd, out[n..].ptr, out.len - n);
        if (r <= 0) return error.NoEntropy;
        n += @intCast(r);
    }
}

/// std.Io.Reader over a non-blocking socket, reading into its own buffer.
const FdReader = struct {
    fd: c.fd_t,
    err: ?Error = null,
    interface: Io.Reader,

    fn init(fd: c.fd_t, buffer: []u8) FdReader {
        return .{ .fd = fd, .interface = .{ .vtable = &.{ .stream = stream }, .buffer = buffer, .seek = 0, .end = 0 } };
    }

    fn stream(r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const self: *FdReader = @alignCast(@fieldParentPtr("interface", r));
        const dest = limit.slice(try w.writableSliceGreedy(1));
        waitFd(self.fd, c.POLL.IN) catch |e| {
            self.err = e;
            return error.ReadFailed;
        };
        const n = c.read(self.fd, dest.ptr, dest.len);
        if (n < 0) {
            if (errno() == .AGAIN) return 0;
            self.err = error.Io;
            return error.ReadFailed;
        }
        if (n == 0) return error.EndOfStream;
        w.advance(@intCast(n));
        return @intCast(n);
    }
};

/// std.Io.Writer over a non-blocking socket.
const FdWriter = struct {
    fd: c.fd_t,
    err: ?Error = null,
    interface: Io.Writer,

    fn init(fd: c.fd_t, buffer: []u8) FdWriter {
        return .{ .fd = fd, .interface = .{ .vtable = &.{ .drain = drain }, .buffer = buffer, .end = 0 } };
    }

    fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const self: *FdWriter = @alignCast(@fieldParentPtr("interface", w));
        self.put(w.buffered()) catch return error.WriteFailed;
        w.end = 0;
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |d| {
            self.put(d) catch return error.WriteFailed;
            n += d.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| {
            self.put(last) catch return error.WriteFailed;
            n += last.len;
        }
        return n;
    }

    fn put(self: *FdWriter, bytes: []const u8) Error!void {
        writeAll(self.fd, bytes) catch |e| {
            self.err = e;
            return e;
        };
    }
};

// ---------------------------------------------------------------- shared

fn request(buf: []u8, host: []const u8, path: []const u8, keep_alive: bool) Error![]const u8 {
    return std.mem.print(buf, "GET {s} HTTP/{s}\r\nHost: {s}\r\nUser-Agent: k3-weather/1.0\r\nAccept: application/json\r\nConnection: {s}\r\n\r\n", .{
        path,
        if (keep_alive) "1.1" else "1.0",
        host,
        if (keep_alive) "keep-alive" else "close",
    }) catch error.TooLarge;
}

/// Check for "HTTP/1.x 200" and return what follows the headers.
fn body(resp: []u8) Error![]u8 {
    const hdr_end = std.mem.find(u8, resp, "\r\n\r\n") orelse return error.BadResponse;
    if (resp.len < 12 or !std.mem.eql(u8, resp[9..12], "200")) return error.HttpStatus;
    return resp[hdr_end + 4 ..];
}

fn connectHost(host: [:0]const u8, port: [:0]const u8) Error!c.fd_t {
    var hints = std.mem.zeroes(c.addrinfo);
    hints.family = c.AF.INET;
    hints.socktype = c.SOCK.STREAM;
    var res: ?*c.addrinfo = null;
    if (@backingInt(c.getaddrinfo(host, port, &hints, &res)) != 0 or res == null) return error.Resolve;
    defer c.freeaddrinfo(res.?);

    var ai: ?*c.addrinfo = res;
    while (ai) |a| : (ai = a.next) {
        if (connectTimeout(a)) |fd| return fd;
    }
    return error.Connect;
}

fn writeAll(fd: c.fd_t, data: []const u8) Error!void {
    var sent: usize = 0;
    while (sent < data.len) {
        try waitFd(fd, c.POLL.OUT);
        const n = c.write(fd, data[sent..].ptr, data.len - sent);
        if (n < 0) {
            if (errno() == .AGAIN) continue;
            return error.Io;
        }
        sent += @intCast(n);
    }
}

fn errno() c.E {
    return @fromBackingInt(@intCast(c._errno().*));
}

fn connectTimeout(a: *c.addrinfo) ?c.fd_t {
    const fd = c.socket(@intCast(a.family), @intCast(a.socktype), @intCast(a.protocol));
    if (fd < 0) return null;
    const fl = c.fcntl(fd, c.F.GETFL);
    _ = c.fcntl(fd, c.F.SETFL, fl | @as(c_int, @bitCast(c.O{ .NONBLOCK = true })));
    if (c.connect(fd, a.addr.?, a.addrlen) == 0) return fd;
    if (errno() == .INPROGRESS) ok: {
        waitFd(fd, c.POLL.OUT) catch break :ok;
        var err: c_int = 0;
        var elen: c.socklen_t = @sizeOf(c_int);
        if (c.getsockopt(fd, c.SOL.SOCKET, c.SO.ERROR, &err, &elen) == 0 and err == 0) return fd;
    }
    _ = c.close(fd);
    return null;
}

fn waitFd(fd: c.fd_t, events: i16) Error!void {
    var pfd = [_]c.pollfd{.{ .fd = fd, .events = events, .revents = 0 }};
    while (true) {
        const r = c.poll(&pfd, 1, timeout_ms);
        if (r > 0) return;
        if (r == 0) return error.Timeout;
        if (errno() != .INTR) return error.Io;
    }
}
