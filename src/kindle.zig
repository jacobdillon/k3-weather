//! Kindle 3 system integration: battery, wifi and RTC suspend.

const std = @import("std");
const c = std.c;
const sys = @import("sys.zig");

// ---------------------------------------------------------------- battery

pub const Battery = struct { pct: u8, charging: bool };

const capacity_files = [_][:0]const u8{
    "/sys/devices/system/luigi_battery/luigi_battery0/battery_capacity", // K3: "85%"
    "/sys/devices/system/yoshi_battery/yoshi_battery0/battery_capacity",
    "/sys/class/power_supply/battery/capacity",
};
const charging_files = [_][:0]const u8{
    "/sys/devices/platform/fsl-usb2-udc/charging", // K3: "1" / "0"
    "/sys/class/power_supply/battery/status", // "Charging" / "Discharging"
};

pub fn readBattery() ?Battery {
    var buf: [32]u8 = undefined;
    const pct = for (capacity_files) |f| {
        const s = sys.readFile(f, &buf) catch continue;
        break leadingInt(s) orelse continue;
    } else batteryFromPowerd() orelse return null;
    const charging = for (charging_files) |f| {
        const s = sys.readFile(f, &buf) catch continue;
        break std.mem.startsWith(u8, s, "1") or std.mem.startsWith(u8, s, "Charging");
    } else false;
    return .{ .pct = @min(pct, 100), .charging = charging };
}

/// Fallback: powerd's status dump contains "Battery Level: 42%".
fn batteryFromPowerd() ?u8 {
    var buf: [1024]u8 = undefined;
    const s = sys.output("lipc-get-prop com.lab126.powerd status 2>/dev/null", &buf) orelse return null;
    const key = "Battery Level:";
    const i = std.mem.find(u8, s, key) orelse return null;
    return leadingInt(std.mem.trimStart(u8, s[i + key.len ..], " "));
}

fn leadingInt(s: []const u8) ?u8 {
    var n: usize = 0;
    while (n < s.len and std.ascii.isDigit(s[n])) n += 1;
    return std.fmt.parseInt(u8, s[0..n], 10) catch null;
}

const battery_log_header = "time_utc,epoch,battery_pct,charging,fetch,wifi_ms\n";

/// Append one CSV row to `path`: when, battery level, and how the poll went.
pub fn logBattery(path: [:0]const u8, bat: ?Battery, fetch_result: []const u8, wifi_ms: i64) void {
    const now: u64 = @intCast(sys.realtimeSec());
    const es: std.time.epoch.EpochSeconds = .{ .secs = now };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();

    var buf: [160]u8 = undefined;
    const pct: i32 = if (bat) |b| b.pct else -1;
    const charging = bat != null and bat.?.charging;
    const row = std.mem.print(&buf, "{d}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z,{d},{d},{d},{s},{d}\n", .{
        yd.year, md.month.numeric(), md.day_index + 1, // date
        ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute(), // time
        now,                  pct,                     @intFromBool(charging),
        fetch_result,         wifi_ms,
    }) catch return;

    var fd = openAppend(path) orelse return;
    // Keep one previous file once this one passes the limit, like weather.log.
    if (c.lseek(fd, 0, c.SEEK.END) > battery_log_max) {
        _ = c.close(fd);
        var ob: [512]u8 = undefined;
        const old = std.mem.printSentinel(&ob, "{s}.old", .{path}, 0) catch return;
        _ = c.rename(path, old);
        fd = openAppend(path) orelse return;
    }
    defer _ = c.close(fd);
    if (c.lseek(fd, 0, c.SEEK.END) == 0) _ = c.write(fd, battery_log_header, battery_log_header.len);
    _ = c.write(fd, row.ptr, row.len);
}

/// About a month of 5-minute rows (~60 bytes each), so the current file plus
/// battery.csv.old cover the last one to two months.
const battery_log_max = 512 * 1024;

fn openAppend(path: [:0]const u8) ?c.fd_t {
    const fd = c.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true }, @as(c.mode_t, 0o644));
    return if (fd < 0) null else fd;
}

// ------------------------------------------------------------------- wifi

/// wifid, Amazon's wifi service, stopped answering and restarting it didn't
/// help.
pub var wifi_service_down = false;

/// When wifid was last restarted (wall-clock seconds), to space restarts out.
var last_restart: i64 = 0;

/// Switch wifi on or off through wifid. wifid sometimes crashes: it then
/// stops answering, wifi stays on, and the kernel refuses to suspend. So
/// restart it, but at most once every 10 minutes, and never one that still
/// answers: restarting wifid twice in quick succession once left the Kindle
/// without wifi hardware until it was rebooted.
pub fn setWifi(on: bool) void {
    if (enableWifi(on)) {
        wifi_service_down = false;
        return;
    }
    if (sys.realtimeSec() - last_restart < 600) {
        wifi_service_down = true;
        return;
    }
    restartWifiService();
    wifi_service_down = !enableWifi(on);
}

fn enableWifi(on: bool) bool {
    return sys.run("lipc-set-prop com.lab126.wifid enable {d}", .{@intFromBool(on)});
}

/// wifid's connection state ("CONNECTED", "PENDING", "NA"...), or "" when
/// it doesn't answer.
fn wifiServiceState(buf: []u8) []const u8 {
    const out = sys.output("lipc-get-prop com.lab126.wifid cmState 2>/dev/null && echo .", buf) orelse return "";
    const trimmed = std.mem.trim(u8, out, " \r\n");
    // The trailing "." only appears when lipc-get-prop succeeded.
    if (!std.mem.endsWith(u8, trimmed, ".")) return "";
    return std.mem.trim(u8, trimmed[0 .. trimmed.len - 1], " \r\n");
}

/// Restart wifid and wait up to a minute for it to answer: after a crash the
/// wifi hardware took about 30 s to come back. The init script runs in the
/// background with its output discarded, so it can't block the app.
fn restartWifiService() void {
    last_restart = sys.realtimeSec();
    sys.log("restarting the wifi service", .{});
    if (!sys.run("[ -x /etc/init.d/wifid ]", .{})) return;
    _ = sys.run("(/etc/init.d/wifid stop; sleep 1; /etc/init.d/wifid start) </dev/null >/dev/null 2>&1 &", .{});
    const start = sys.nowMs();
    sys.sleepMs(3000); // let the script stop the old service first
    while (sys.nowMs() - start < 60_000) : (sys.sleepMs(2000)) {
        var buf: [64]u8 = undefined;
        const state = wifiServiceState(&buf);
        if (state.len == 0) continue;
        sys.log("wifi service answers again after {d} ms ({s})", .{ sys.nowMs() - start, state });
        return;
    }
    sys.log("wifi service did not answer within a minute", .{});
}

/// Before switching wifi off after a successful fetch, give wifid up to
/// `max_ms` to report CONNECTED. The network is usable a second or so
/// before that, and switching off mid-way seems to leave wifid unready, or
/// crashed, on later wake-ups. Logs only when it had to wait.
pub fn letWifiFinish(max_ms: i64) void {
    const start = sys.nowMs();
    var waited = false;
    while (true) : (sys.sleepMs(250)) {
        var buf: [64]u8 = undefined;
        const state = wifiServiceState(&buf);
        const elapsed = sys.nowMs() - start;
        if (std.mem.eql(u8, state, "CONNECTED")) {
            if (waited) sys.log("waited {d} ms for wifi to finish connecting", .{elapsed});
            return;
        }
        if (elapsed >= max_ms) {
            sys.log("switching wifi off while it is {s}", .{if (state.len > 0) state else "not answering"});
            return;
        }
        waited = true;
    }
}

/// After a network failure, with wifi still on: how far the connection got.
/// No address means wifi or DHCP failed; a reachable gateway with failing
/// DNS means the wifi is fine but the internet is down. Only named fields
/// are logged, so no MAC addresses or device identifiers reach the log.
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

/// How far a wifi connection has got, as one line: wifid's state, whether
/// the radio is associated with an access point, and whether wlan0 has an
/// address. Like logNetwork, it reports no addresses or identifiers.
pub fn wifiState(buf: []u8) []const u8 {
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

// ---------------------------------------------------------------- suspend
//
// Sleep between updates by suspending the kernel directly, the way
// kindle-dash does on the Kindle 4: arm Amazon's RTC driver with
// mxc_rtc.0/wakeup_enable (seconds from now), then write "mem" to
// /sys/power/state, which returns once the Kindle wakes.
//
// powerd stays out of it: the launcher keeps preventScreenSaver=1 and the
// stock UI paused, so there is no screensaver (and no flash). Going through
// powerd instead (rtcWakeup in its readyToSuspend window) proved unreliable
// on the K3: with the stock UI paused the alarm was accepted but never
// programmed, and with it resumed powerd never became ready at all.

const wakeup_enable = "/sys/devices/platform/mxc_rtc.0/wakeup_enable";

/// Suspend for about `seconds`. Returns once the Kindle wakes (timer or
/// power switch), or an error if the kernel refused to suspend.
pub fn suspendFor(seconds: i64) !void {
    var buf: [24]u8 = undefined;
    try writeSysfs(wakeup_enable, try std.mem.print(&buf, "{d}", .{seconds}));
    sys.log("suspending for {d}s", .{seconds});
    // The kernel sometimes answers BUSY (a driver not ready to suspend yet);
    // that clears within seconds, so retry rather than stay awake a cycle.
    var tries: u32 = 1;
    while (true) : (tries += 1) {
        writeSysfs("/sys/power/state", "mem") catch |e| {
            if (e != error.Busy or tries == 3) return e;
            sys.sleepMs(2000);
            continue;
        };
        if (tries > 1) sys.log("suspended on attempt {d}", .{tries});
        return;
    }
}

/// After a refused suspend: what the kernel said about it, such as which
/// driver or process held it up. MAC addresses are masked.
pub fn logSuspendFailure() void {
    var buf: [1024]u8 = undefined;
    const out = sys.output(
        \\dmesg | grep -i -e suspend -e freez -e 'PM:' | tail -n 8 |
        \\sed 's/[0-9A-Fa-f][0-9A-Fa-f]\(:[0-9A-Fa-f][0-9A-Fa-f]\)\{5\}/(mac)/g'
    , &buf) orelse return;
    var lines = std.mem.tokenizeScalar(u8, out, '\n');
    while (lines.next()) |line| sys.log("kernel: {s}", .{line});
}

fn writeSysfs(path: [:0]const u8, data: []const u8) !void {
    const fd = c.open(path, .{ .ACCMODE = .WRONLY });
    if (fd < 0) return errnoError(path);
    defer _ = c.close(fd);
    if (c.write(fd, data.ptr, data.len) < 0) return errnoError(path);
}

fn errnoError(path: []const u8) error{ Busy, SysfsWrite } {
    const e: c.E = @fromBackingInt(@intCast(c._errno().*));
    sys.log("writing {s} failed: {s}", .{ path, @tagName(e) });
    return if (e == .BUSY) error.Busy else error.SysfsWrite;
}

pub const WakeSource = enum { power_button, unknown, other };

/// After a resume: log what woke the Kindle (from the kernel log, e.g.
/// "Power Button") and which alarm the PMIC clock holds.
pub fn logWakeInfo() WakeSource {
    var buf: [512]u8 = undefined;
    const line = sys.output("dmesg | grep 'wakeup:source=' | tail -n 1", &buf) orelse "";
    const key = "source=";
    const source = if (std.mem.find(u8, line, key)) |i|
        std.mem.trimEnd(u8, std.mem.sliceTo(line[i + key.len ..], '\n'), ": \r")
    else
        "unknown";
    var rbuf: [512]u8 = undefined;
    const rtc = sys.output("grep -e rtc_time -e alrm_time -e alrm_date /proc/driver/rtc", &rbuf) orelse "";
    var flat: [160]u8 = undefined;
    var n: usize = 0;
    for (rtc) |ch| {
        if (n == flat.len) break;
        flat[n] = if (ch == '\n' or ch == '\t') ' ' else ch;
        n += 1;
    }
    sys.log("woken by: {s}; {s}", .{ source, std.mem.trim(u8, flat[0..n], " ") });
    if (std.mem.eql(u8, source, "unknown")) return .unknown;
    if (std.mem.find(u8, source, "Power") != null) return .power_button;
    return .other;
}

/// Log the CPU's feature flags. "vfp" among them means a build that uses
/// hardware floating point would run here. (Only this line: /proc/cpuinfo
/// also holds the serial number.)
pub fn logCpuFeatures() void {
    var buf: [2048]u8 = undefined;
    const info = sys.readFile("/proc/cpuinfo", &buf) catch return;
    var lines = std.mem.tokenizeScalar(u8, info, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "Features")) return sys.log("cpu {s}", .{line});
    }
}
