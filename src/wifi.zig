//! Wifi on the Kindle 3: switching it on and off through wifid (Amazon's
//! wifi service), noticing as soon as the network is usable, and recovering
//! when wifid crashes.
//!
//! Only named fields reach the log: no MAC addresses or device identifiers.

const std = @import("std");
const sys = @import("sys.zig");

/// wifid stopped answering and restarting it didn't help.
pub var service_down = false;

/// When wifi was last switched on (monotonic ms), or null while it is off.
pub var on_since: ?i64 = null;

/// When wifid was last restarted (wall-clock seconds), to space restarts out.
var last_restart: i64 = 0;

/// Switch wifi on, unless it already is.
pub fn on() void {
    if (on_since != null) return;
    set(true);
    on_since = sys.nowMs();
}

pub fn off() void {
    set(false);
    on_since = null;
}

/// wifid sometimes crashes: it then stops answering, wifi stays on, and the
/// kernel refuses to suspend. So restart it, but at most once every 10
/// minutes, and never one that still answers: restarting wifid twice in
/// quick succession once left the Kindle without wifi hardware until it was
/// rebooted.
fn set(enable: bool) void {
    if (setEnable(enable)) {
        service_down = false;
        return;
    }
    if (sys.realtimeSec() - last_restart < 600) {
        service_down = true;
        return;
    }
    restartService();
    service_down = !setEnable(enable);
}

fn setEnable(enable: bool) bool {
    return sys.run("lipc-set-prop com.lab126.wifid enable {d}", .{@intFromBool(enable)});
}

/// wifid's connection state ("CONNECTED", "PENDING", "NA"...), or "" when
/// it doesn't answer.
fn serviceState(buf: []u8) []const u8 {
    const out = sys.output("lipc-get-prop com.lab126.wifid cmState 2>/dev/null && echo .", buf) orelse return "";
    return stateFromOutput(out);
}

/// The trailing "." only appears when lipc-get-prop succeeded.
fn stateFromOutput(out: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, out, " \r\n");
    if (!std.mem.endsWith(u8, trimmed, ".")) return "";
    return std.mem.trim(u8, trimmed[0 .. trimmed.len - 1], " \r\n");
}

test stateFromOutput {
    try std.testing.expectEqualStrings("CONNECTED", stateFromOutput("CONNECTED\n.\n"));
    try std.testing.expectEqualStrings("", stateFromOutput(".\n")); // answered, but empty
    try std.testing.expectEqualStrings("", stateFromOutput("lipc error: no such source\n"));
    try std.testing.expectEqualStrings("", stateFromOutput(""));
}

/// Restart wifid and wait up to a minute for it to answer: after a crash the
/// wifi hardware took about 30 s to come back. The init script runs in the
/// background with its output discarded, so it can't block the app.
fn restartService() void {
    last_restart = sys.realtimeSec();
    sys.log("restarting the wifi service", .{});
    if (!sys.run("[ -x /etc/init.d/wifid ]", .{})) return;
    _ = sys.run("(/etc/init.d/wifid stop; sleep 1; /etc/init.d/wifid start) </dev/null >/dev/null 2>&1 &", .{});
    const start = sys.nowMs();
    sys.pause(3000); // let the script stop the old service first
    while (sys.nowMs() - start < 60_000) : (sys.pause(2000)) {
        var buf: [64]u8 = undefined;
        const state = serviceState(&buf);
        if (state.len == 0) continue;
        sys.log("wifi service answers again after {d} ms ({s})", .{ sys.nowMs() - start, state });
        return;
    }
    sys.log("wifi service did not answer within a minute", .{});
}

/// Before switching wifi off after a successful fetch, give wifid up to
/// `max_ms` to report CONNECTED. The network is usable a second or so
/// before that, and switching off mid-way seemed to leave wifid unready, or
/// crashed, on later wake-ups. Returns how long it waited, or null (and
/// logs the state) if wifid never got there.
pub fn finishConnecting(max_ms: i64) ?i64 {
    const start = sys.nowMs();
    while (true) : (sys.pause(250)) {
        var buf: [64]u8 = undefined;
        const state = serviceState(&buf);
        const elapsed = sys.nowMs() - start;
        if (std.mem.eql(u8, state, "CONNECTED")) return elapsed;
        if (elapsed >= max_ms) {
            sys.log("switching wifi off while it is {s}", .{if (state.len > 0) state else "not answering"});
            return null;
        }
    }
}

/// Consecutive times the wifi driver didn't let go in time.
var release_timeouts: u32 = 0;

/// The kernel won't suspend while the wifi driver is bound to its device
/// ("Could not suspend device ar6000.0: error -16"), and after wifi is
/// switched off the driver takes a moment to let go: suspending straight
/// away was refused nearly every time. Wait up to `max_ms` for it. Returns
/// how long that took, or null (and logs) if it is still bound.
pub fn awaitDriverRelease(max_ms: i64) ?i64 {
    // Twice in a row means it stays bound here; don't add the wait to
    // every cycle.
    if (release_timeouts >= 2) return null;
    const start = sys.nowMs();
    while (sys.exists("/sys/bus/platform/devices/ar6000.0/driver")) : (sys.sleepMs(100)) {
        if (sys.nowMs() - start >= max_ms) {
            release_timeouts += 1;
            sys.log("wifi driver still bound after {d} ms{s}", .{ max_ms, if (release_timeouts >= 2) "; not waiting for it again" else "" });
            return null;
        }
    }
    release_timeouts = 0;
    return sys.nowMs() - start;
}

/// Switch wifi on and off once, waiting for it to connect in between. The
/// usual reason the kernel refuses to suspend is the wifi driver ("Could not
/// suspend device ar6000"), and a fresh on/off cycle clears it.
pub fn cycle() void {
    sys.log("switching wifi on and off again", .{});
    on();
    var connect = Connecting{ .start = on_since.?, .limit_ms = 10_000 };
    connect.wait();
    if (connect.up_ms >= 0) _ = finishConnecting(3000);
    off();
}

/// Watches the network come up after wifi is switched on.
pub const Connecting = struct {
    start: i64,
    limit_ms: i64,
    /// When the network was first seen up, in ms since `start`, or -1.
    up_ms: i64 = -1,
    next_log_ms: i64 = 12_000,
    state_buf: [128]u8 = undefined,
    state: []const u8 = "",

    /// Wait until there is a route and a DNS server, so that a fetch starts
    /// as soon as it can work, rather than waiting on DNS lookups, which
    /// block for 5 s when there is no network. Gives up after 10 s, or at
    /// the limit, and lets the fetch try anyway.
    pub fn wait(w: *Connecting) void {
        const give_up = @min(sys.nowMs() + 10_000, w.start + w.limit_ms);
        while (sys.nowMs() < give_up) : (sys.pause(200)) {
            if (hasDefaultRoute()) {
                const now = sys.nowMs() - w.start;
                if (w.up_ms < 0) w.up_ms = now;
                // Don't insist on resolv.conf: allow it 1.5 s to appear.
                if (hasNameserver() or now - w.up_ms > 1500) return;
            }
            w.logProgress();
        }
    }

    /// A normal connect takes under 12 s. Past that, log each change in how
    /// far it has got (checked every 3 s), to show where it stalls.
    fn logProgress(w: *Connecting) void {
        const elapsed = sys.nowMs() - w.start;
        if (elapsed < w.next_log_ms) return;
        w.next_log_ms = elapsed + 3000;
        var buf: [128]u8 = undefined;
        const s = progress(&buf);
        if (std.mem.eql(u8, s, w.state)) return;
        sys.log("wifi after {d}s: {s}", .{ @divTrunc(elapsed, 1000), s });
        @memcpy(w.state_buf[0..s.len], s);
        w.state = w.state_buf[0..s.len];
    }
};

/// How far a connection has got, as one line: wifid's state, whether the
/// radio is associated with an access point, and whether wlan0 has an
/// address.
fn progress(buf: []u8) []const u8 {
    const out = sys.output(
        \\s=$(lipc-get-prop com.lab126.wifid cmState 2>/dev/null)
        \\case "$(iwconfig wlan0 2>/dev/null)" in
        \\*Not-Associated*) s="$s, not associated" ;;
        \\*"Access Point"*) s="$s, associated" ;;
        \\esac
        \\ifconfig wlan0 2>/dev/null | grep -q 'inet addr' && s="$s, has ip"
        \\echo "${s:-unknown}"
    , buf) orelse return "unknown";
    return std.mem.trim(u8, out, " \r\n");
}

/// After a network failure, with wifi still on: how far the connection got.
/// No address means wifi or DHCP failed; a reachable gateway with failing
/// DNS means the wifi is fine but the internet is down.
pub fn logNetwork() void {
    var buf: [512]u8 = undefined;
    const out = sys.output(
        \\ip=$(ifconfig wlan0 2>/dev/null | grep 'inet addr' | tr -s ' ' | cut -d' ' -f3)
        \\gw=$(route -n 2>/dev/null | grep '^0\.0\.0\.0' | tr -s ' ' | cut -d' ' -f2)
        \\echo "wifid=$(lipc-get-prop com.lab126.wifid cmState 2>/dev/null) signal=$(lipc-get-prop com.lab126.wifid signalStrength 2>/dev/null)"
        \\echo "ip=${ip:-none} gateway=${gw:-none} link=$(grep wlan0 /proc/net/wireless 2>/dev/null | tr -s ' ')"
        \\[ -n "$gw" ] && echo "gateway ping: $(ping -c 1 "$gw" 2>&1 | grep -e received -e alive | head -n 1)"
    , &buf) orelse return;
    var lines = std.mem.tokenizeScalar(u8, out, '\n');
    while (lines.next()) |line| sys.log("network: {s}", .{line});
}

// ------------------------------------------------------------- readiness

/// Whether there is a default route yet: cheap enough to poll.
fn hasDefaultRoute() bool {
    var buf: [2048]u8 = undefined;
    return defaultRouteIn(sys.readFile("/proc/net/route", &buf) catch return false);
}

/// `table` is /proc/net/route: "Iface Destination Gateway ...", with
/// addresses in hex. The default route's destination is 0.0.0.0.
fn defaultRouteIn(table: []const u8) bool {
    var lines = std.mem.tokenizeScalar(u8, table, '\n');
    while (lines.next()) |line| {
        var cols = std.mem.tokenizeAny(u8, line, "\t ");
        _ = cols.next() orelse continue;
        if (std.mem.eql(u8, cols.next() orelse continue, "00000000")) return true;
    }
    return false;
}

test defaultRouteIn {
    const header = "Iface\tDestination\tGateway \tFlags\tRefCnt\tUse\tMetric\tMask\t\tMTU\tWindow\tIRTT\n";
    const subnet = "wlan0\t0001A8C0\t00000000\t0001\t0\t0\t0\t00FFFFFF\t0\t0\t0\n";
    const default = "wlan0\t00000000\t0101A8C0\t0003\t0\t0\t0\t00000000\t0\t0\t0\n";
    try std.testing.expect(!defaultRouteIn(""));
    try std.testing.expect(!defaultRouteIn(header));
    try std.testing.expect(!defaultRouteIn(header ++ subnet));
    try std.testing.expect(defaultRouteIn(header ++ subnet ++ default));
}

/// Whether DHCP has set a DNS server yet.
fn hasNameserver() bool {
    var buf: [1024]u8 = undefined;
    const conf = sys.readFile("/etc/resolv.conf", &buf) catch return false;
    return std.mem.find(u8, conf, "nameserver") != null;
}
