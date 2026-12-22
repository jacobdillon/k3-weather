//! k3-weather: full-screen weather (and MBTA departures) for a jailbroken
//! Kindle 3.
//!
//! Fetches a blended forecast from Open-Meteo (plain HTTP) and, optionally,
//! MBTA predictions (HTTPS), draws a 600x800 canvas and pushes it to /dev/fb0
//! with a full e-ink refresh. Between updates it either waits for keys or,
//! with --sleep, suspends the Kindle and wakes on a timer.

const std = @import("std");
const c = std.c;
const cv = @import("canvas.zig");
const net = @import("net.zig");
const mbta = @import("mbta.zig");
const display = @import("display.zig");
const forecast = @import("forecast.zig");
const kindle = @import("kindle.zig");
const sys = @import("sys.zig");
const ui = @import("ui.zig");
const wifi = @import("wifi.zig");

const log = sys.log;
const Weather = forecast.Weather;

// ----------------------------------------------------------------- config

const Config = struct {
    lat: []const u8 = "42.3647",
    lon: []const u8 = "-71.1042",
    name: []const u8 = "Cambridge, MA",
    units: forecast.Units = .metric,
    interval: u32 = 1800,
    fb: [:0]const u8 = "/dev/fb0",
    invert: ?bool = null,
    png: ?[:0]const u8 = null,
    json: ?[:0]const u8 = null,
    /// Fake battery percentage, for previews.
    battery: ?u8 = null,
    /// Turn wifi on only for each fetch (Kindle only).
    wifi_saver: bool = false,
    /// Suspend between updates, woken by the RTC alarm (Kindle only).
    sleep: bool = false,
    /// Append a CSV row per poll (battery level etc.) to this file.
    battery_log: ?[:0]const u8 = null,
    /// MBTA rows for the alternative bottom-half view (M key toggles).
    board: mbta.Board = .{},
    /// Refresh period while the MBTA view is showing.
    mbta_interval: u32 = 300,
    view: ui.View = .days,
    /// Local time window with no MBTA updates (the T isn't running).
    quiet: ?QuietSchedule = null,
};

fn usage() noreturn {
    // Written directly: the text is longer than log()'s line buffer.
    const text =
        \\usage: k3-weather [options]
        \\  --lat N --lon N        location (default Cambridge, MA)
        \\  --name TEXT            label shown in the header
        \\  --units metric|imperial
        \\  --interval SECONDS     refresh period (default 1800)
        \\  --fb PATH              framebuffer device (default /dev/fb0; "none" = headless)
        \\  --invert / --no-invert override framebuffer polarity
        \\  --wifi-saver           turn wifi on only while fetching (Kindle)
        \\  --sleep                suspend between updates, wake on an RTC alarm (Kindle)
        \\  --png FILE             render once to a PNG instead of the screen
        \\  --json FILE            use a saved API response instead of fetching
        \\  --battery PCT          fake the battery level (for previews)
        \\  --battery-log FILE     append a CSV row (time, battery %, fetch result) per poll
        \\  --mbta "STOP ROUTE DIR LABEL"  MBTA row for the M-key view (up to 3), e.g.
        \\                         "place-cntsq Red 1 Red to Alewife @ Central"
        \\  --mbta-interval SECONDS refresh period in the MBTA view (default 300)
        \\  --view days|mbta       which bottom half to start with (default days)
        \\  --quiet-hours HH:MM-HH:MM[,...]  local time windows with no MBTA updates (up to 4)
        \\
    ;
    _ = c.write(2, text, text.len);
    std.process.exit(2);
}

fn parseArgs(argv: []const [*:0]const u8) Config {
    var cfg = Config{};
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const a = std.mem.span(argv[i]);
        // Flags without a value
        if (eql(a, "--invert")) {
            cfg.invert = true;
        } else if (eql(a, "--no-invert")) {
            cfg.invert = false;
        } else if (eql(a, "--sleep")) {
            cfg.sleep = true;
        } else if (eql(a, "--wifi-saver")) {
            cfg.wifi_saver = true;
        } else {
            // Options with a value
            if (i + 1 >= argv.len) usage();
            i += 1;
            const v = std.mem.span(argv[i]);
            if (eql(a, "--lat")) cfg.lat = v //
            else if (eql(a, "--lon")) cfg.lon = v //
            else if (eql(a, "--name")) cfg.name = v //
            else if (eql(a, "--units")) cfg.units = std.meta.stringToEnum(forecast.Units, v) orelse usage() //
            else if (eql(a, "--interval")) cfg.interval = seconds(v) //
            else if (eql(a, "--fb")) cfg.fb = v //
            else if (eql(a, "--png")) cfg.png = v //
            else if (eql(a, "--json")) cfg.json = v //
            else if (eql(a, "--battery")) cfg.battery = @min(100, std.fmt.parseInt(u8, v, 10) catch usage()) //
            else if (eql(a, "--battery-log")) cfg.battery_log = v //
            else if (eql(a, "--mbta")) cfg.board.add(v) catch usage() //
            else if (eql(a, "--mbta-interval")) cfg.mbta_interval = seconds(v) //
            else if (eql(a, "--view")) cfg.view = std.meta.stringToEnum(ui.View, v) orelse usage() //
            else if (eql(a, "--quiet-hours")) cfg.quiet = QuietSchedule.parse(v) orelse usage() //
            else usage();
        }
    }
    return cfg;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// A period in seconds, at least a minute.
fn seconds(v: []const u8) u32 {
    return @max(60, std.fmt.parseInt(u32, v, 10) catch usage());
}

/// A daily local-time window such as "02:00-04:30"; it may wrap past
/// midnight ("23:00-05:00").
const QuietHours = struct {
    /// Minutes after midnight.
    start: u32,
    end: u32,

    fn parse(s: []const u8) ?QuietHours {
        const dash = std.mem.findScalar(u8, s, '-') orelse return null;
        const start = minutes(s[0..dash]) orelse return null;
        const end = minutes(s[dash + 1 ..]) orelse return null;
        if (start == end) return null;
        return .{ .start = start, .end = end };
    }

    fn minutes(hhmm: []const u8) ?u32 {
        const colon = std.mem.findScalar(u8, hhmm, ':') orelse return null;
        const h = std.fmt.parseInt(u32, hhmm[0..colon], 10) catch return null;
        const m = std.fmt.parseInt(u32, hhmm[colon + 1 ..], 10) catch return null;
        if (h > 23 or m > 59) return null;
        return h * 60 + m;
    }

    /// Whether `sec` (seconds after local midnight) is inside the window.
    fn contains(q: QuietHours, sec: i64) bool {
        const m: u32 = @intCast(@divTrunc(sec, 60));
        return if (q.start < q.end) m >= q.start and m < q.end else m >= q.start or m < q.end;
    }

    /// Seconds from `sec` (after local midnight) until the window next ends.
    fn untilEnd(q: QuietHours, sec: i64) i64 {
        const d = @as(i64, q.end) * 60 - sec;
        return if (d > 0) d else d + 86400;
    }
};

/// Up to four quiet windows, e.g. "02:00-04:30,10:00-16:00".
const QuietSchedule = struct {
    windows: [4]QuietHours = undefined,
    n: usize = 0,

    fn parse(s: []const u8) ?QuietSchedule {
        var q = QuietSchedule{};
        var it = std.mem.tokenizeScalar(u8, s, ',');
        while (it.next()) |part| {
            if (q.n == q.windows.len) return null;
            q.windows[q.n] = QuietHours.parse(std.mem.trim(u8, part, " ")) orelse return null;
            q.n += 1;
        }
        return if (q.n == 0) null else q;
    }

    /// Whether any window covers `sec` (seconds after local midnight).
    fn contains(q: QuietSchedule, sec: i64) bool {
        for (q.windows[0..q.n]) |w| {
            if (w.contains(@mod(sec, 86400))) return true;
        }
        return false;
    }

    /// Seconds from `sec` until no window covers the time, following
    /// windows that touch or overlap (0 if not in quiet hours).
    fn untilEnd(q: QuietSchedule, sec: i64) i64 {
        var t = sec;
        for (0..q.n) |_| { // each step moves past one window
            const w = for (q.windows[0..q.n]) |w| {
                if (w.contains(@mod(t, 86400))) break w;
            } else break;
            t += w.untilEnd(@mod(t, 86400));
        }
        return t - sec;
    }

    /// When quiet hours covering `sec` end, as local "HH:MM".
    fn endHHMM(q: QuietSchedule, sec: i64) [5]u8 {
        const m: u64 = @intCast(@divTrunc(@mod(sec + q.untilEnd(sec), 86400), 60));
        var out: [5]u8 = undefined;
        _ = std.mem.print(&out, "{d:0>2}:{d:0>2}", .{ m / 60, m % 60 }) catch unreachable;
        return out;
    }
};

/// Seconds to wait after `streak` failed updates in a row: 1, 2, 4 ...
/// minutes, up to `cap`.
fn retryDelay(streak: u32, cap: i64) i64 {
    return @min(cap, @as(i64, 60) << @intCast(@min(streak -| 1, 10)));
}

test retryDelay {
    const cap = 1800; // the default forecast interval
    const expected = [_]i64{ 60, 120, 240, 480, 960, 1800, 1800 };
    for (expected, 1..) |want, streak| {
        try std.testing.expectEqual(want, retryDelay(@intCast(streak), cap));
    }
    // A long outage stays at the cap, past the 5-minute MBTA period.
    try std.testing.expectEqual(@as(i64, 1800), retryDelay(400, cap));
}

test QuietSchedule {
    const h = 3600;
    const q = QuietSchedule.parse("02:00-04:30, 10:00-16:00").?;
    try std.testing.expectEqual(@as(usize, 2), q.n);
    try std.testing.expect(q.contains(3 * h));
    try std.testing.expect(q.contains(12 * h));
    try std.testing.expect(!q.contains(8 * h));
    try std.testing.expect(!q.contains(16 * h));
    try std.testing.expectEqual(@as(i64, 4 * h), q.untilEnd(12 * h));
    try std.testing.expectEqualStrings("16:00", &q.endHHMM(12 * h));
    try std.testing.expectEqualStrings("04:30", &q.endHHMM(3 * h));
    try std.testing.expectEqual(@as(i64, 0), q.untilEnd(8 * h));

    // Back-to-back windows count as one stretch, across midnight too.
    const chained = QuietSchedule.parse("23:00-02:00,02:00-04:30").?;
    try std.testing.expectEqual(@as(i64, 5 * h + 30 * 60), chained.untilEnd(23 * h));
    try std.testing.expectEqualStrings("04:30", &chained.endHHMM(23 * h + 30 * 60));

    try std.testing.expect(QuietSchedule.parse("") == null);
    try std.testing.expect(QuietSchedule.parse("02:00-04:30,nope") == null);
}

test QuietHours {
    const q = QuietHours.parse("02:00-04:30").?;
    try std.testing.expect(!q.contains(1 * 3600 + 59 * 60));
    try std.testing.expect(q.contains(2 * 3600));
    try std.testing.expect(q.contains(4 * 3600 + 29 * 60 + 59));
    try std.testing.expect(!q.contains(4 * 3600 + 30 * 60));
    try std.testing.expectEqual(@as(i64, 30 * 60), q.untilEnd(4 * 3600));

    const night = QuietHours.parse("23:00-05:00").?; // wraps past midnight
    try std.testing.expect(night.contains(23 * 3600 + 30 * 60));
    try std.testing.expect(night.contains(3 * 3600));
    try std.testing.expect(!night.contains(12 * 3600));
    try std.testing.expectEqual(@as(i64, 6 * 3600), night.untilEnd(23 * 3600));

    try std.testing.expect(QuietHours.parse("2am-4am") == null);
    try std.testing.expect(QuietHours.parse("02:00-02:00") == null);
    try std.testing.expect(QuietHours.parse("25:00-04:00") == null);
}

// ------------------------------------------------------------------ input

const KEY_ESC = 1;
const KEY_M = 50;
const KEY_HOME = 102;
const KEY_BACK = 158;
const EV_KEY = 1;

/// struct input_event: a `struct timeval` followed by type/code/value.
const InputEvent = extern struct { tv: [2]c_long, type: u16, code: u16, value: i32 };

const Inputs = struct {
    const max = 8;
    fds: [max]c.pollfd = undefined,
    n: usize = 0,

    const Action = enum { timeout, refresh, toggle, quit };

    fn open() Inputs {
        var in = Inputs{};
        for (0..max) |i| {
            var pb: [32]u8 = undefined;
            const path = std.mem.printSentinel(&pb, "/dev/input/event{d}", .{i}, 0) catch unreachable;
            const fd = c.open(path, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true });
            if (fd < 0) continue;
            in.fds[in.n] = .{ .fd = fd, .events = c.POLL.IN, .revents = 0 };
            in.n += 1;
        }
        return in;
    }

    /// The next queued key press on `fd`, if any (other events are skipped).
    fn nextKey(fd: c.fd_t) ?u16 {
        var ev: InputEvent = undefined;
        while (c.read(fd, @ptrCast(&ev), @sizeOf(InputEvent)) == @sizeOf(InputEvent)) {
            if (ev.type == EV_KEY and ev.value == 1) return ev.code;
        }
        return null;
    }

    /// Throw away queued key presses, logging why.
    fn drain(in: *Inputs, why: []const u8) void {
        for (in.fds[0..in.n]) |pfd| {
            while (nextKey(pfd.fd)) |code| log("ignoring key code {d} {s}", .{ code, why });
        }
    }

    /// The keys pressed since the last look, without waiting, as one action
    /// (.timeout if none): Home/Back quit, M toggles the view, anything else
    /// refreshes.
    fn pressed(in: *Inputs) Action {
        var action: Action = .timeout;
        for (in.fds[0..in.n]) |pfd| {
            while (nextKey(pfd.fd)) |code| {
                log("key code {d}", .{code});
                action = switch (code) {
                    KEY_HOME, KEY_BACK, KEY_ESC => .quit,
                    KEY_M => if (action == .quit) .quit else .toggle,
                    else => if (action == .timeout) .refresh else action,
                };
            }
        }
        return action;
    }

    /// Wait up to `ms` for a key press.
    fn wait(in: *Inputs, ms: i64) Action {
        const deadline = sys.nowMs() + ms;
        while (true) {
            const action = in.pressed();
            if (action != .timeout) return action;
            const left = deadline - sys.nowMs();
            if (left <= 0 or c.poll(&in.fds, @intCast(in.n), @intCast(left)) <= 0) return .timeout;
        }
    }
};

// -------------------------------------------------------------------- app

var screen: cv.Canvas = .{};
var net_buf: [64 * 1024]u8 = undefined;

/// How long each part of an update took (ms), for its log line.
const Times = struct {
    /// Wifi on until the network was usable (-1: not seen, or no wifi saver).
    network: i64 = -1,
    forecast: i64 = 0,
    mbta: i64 = 0,
    /// Waiting for wifid to finish connecting, then switching wifi off.
    wifi_off: i64 = 0,
    draw: i64 = 0,
    show: i64 = 0,
};

/// Milliseconds as seconds with one decimal, for log lines.
fn secs(ms: i64) f64 {
    return @as(f64, @floatFromInt(ms)) / 1000;
}

const App = struct {
    cfg: Config,
    fb: display.Framebuffer,
    inputs: Inputs,
    board: mbta.Board,
    view: ui.View,
    /// The last forecast fetched successfully.
    weather: ?Weather = null,
    /// The status line the last update drew, for redrawing after M.
    status: ui.Status = .ok,
    /// The user is around (just started, or woke the Kindle with the power
    /// switch), so keys count, even in the middle of an update.
    listening: bool = false,
    /// How long the last fetch waited for wifi, or -1 (saver off / failed).
    wifi_ms: i64 = -1,
    /// How long each part of the current update took.
    times: Times = .{},
    /// Consecutive failed updates, for backing off while offline.
    fail_streak: u32 = 0,
    /// Consecutive refused suspends (--sleep).
    sleep_fails: u32 = 0,
    /// Local time zone (seconds from UTC), from the latest forecast.
    utc_offset: ?i64 = null,

    fn hasMbta(app: *const App) bool {
        return app.board.n > 0;
    }

    fn showingMbta(app: *const App) bool {
        return app.view == .mbta and app.hasMbta();
    }

    /// Seconds after local midnight, once a forecast has told us the zone.
    fn localSecondOfDay(app: *const App) ?i64 {
        const off = app.utc_offset orelse return null;
        return @mod(sys.realtimeSec() + off, 86400);
    }

    /// Take the time zone from a freshly parsed forecast, before deciding
    /// whether MBTA is live (quiet hours) in the same update.
    fn noteZone(app: *App, w: anyerror!Weather) void {
        const off = ((w catch return).utc_offset) orelse return;
        app.utc_offset = off;
        sys.utc_offset = off; // log timestamps in local time
    }

    fn inQuietHours(app: *const App) bool {
        const q = app.cfg.quiet orelse return false;
        return q.contains(app.localSecondOfDay() orelse return false);
    }

    /// Showing MBTA departures and fetching them (not in quiet hours).
    fn mbtaLive(app: *const App) bool {
        return app.showingMbta() and !app.inQuietHours();
    }

    /// Seconds between updates: the MBTA interval while departures are
    /// live, otherwise the forecast interval.
    fn period(app: *const App) i64 {
        return if (app.mbtaLive()) app.cfg.mbta_interval else app.cfg.interval;
    }

    /// When the next update is due, for an update that began at `started`
    /// (wall-clock seconds). Counting from the start keeps the time spent
    /// waking and fetching from stretching every cycle.
    fn nextDue(app: *const App, started: i64, ok: bool) i64 {
        // After failures, back off so a dead network doesn't keep the radio
        // busy every cycle. The cap is the forecast interval, not the current
        // period: in the MBTA view that is only 5 minutes, which is where
        // nearly every retry would otherwise land.
        const delay = if (ok) app.period() else retryDelay(app.fail_streak, @max(app.period(), app.cfg.interval));
        var due = started + delay;
        // In quiet hours with the MBTA view up, wake just after they end
        // (a few seconds' margin, since wake-ups can be a second early) so
        // live departures come back on time.
        if (app.showingMbta() and app.inQuietHours()) {
            const end = sys.realtimeSec() + app.cfg.quiet.?.untilEnd(app.localSecondOfDay().?) + 5;
            due = @min(due, end);
        }
        if (!ok) log("update failed {d} time(s) in a row; next try in {d}s", .{ app.fail_streak, due - started });
        return due;
    }

    fn battery(app: *const App) ?kindle.Battery {
        if (app.cfg.battery) |p| return .{ .pct = p, .charging = false };
        return kindle.readBattery();
    }

    /// Fetch the forecast, plus MBTA if that view is showing, within one
    /// wifi session.
    fn fetch(app: *App) !Weather {
        app.wifi_ms = -1;
        if (app.cfg.json) |path| {
            const w = try forecast.parse(try sys.readFile(path, &net_buf));
            app.noteZone(w);
            if (app.mbtaLive()) app.refreshMbta(); // MBTA stays live
            return w;
        }
        if (app.cfg.wifi_saver) wifi.on();
        const result = app.fetchOnline();
        if (app.cfg.wifi_saver) {
            const t = sys.nowMs();
            if (result) |_| _ = wifi.finishConnecting(3000) else |_| {}
            wifi.off();
            app.times.wifi_off = sys.nowMs() - t;
        }
        return result;
    }

    /// The forecast, plus MBTA if live, with the network on.
    fn fetchOnline(app: *App) !Weather {
        const result = app.fetchForecast();
        app.noteZone(result);
        // `result` has been parsed out of net_buf, so the buffer is free again.
        if (result) |_| {
            if (app.mbtaLive()) app.refreshMbta();
        } else |e| switch (e) {
            error.Resolve, error.Connect, error.Timeout => {
                // Snapshot now, before wifi is switched off.
                wifi.logNetwork();
                // Without a network, MBTA would only fail too, after more radio time.
                if (app.mbtaLive()) log("no network; skipping MBTA", .{});
            },
            else => if (app.mbtaLive()) app.refreshMbta(),
        }
        return result;
    }

    fn refreshMbta(app: *App) void {
        app.board.refresh(&net_buf);
        app.times.mbta = app.board.last_ms;
    }

    /// With the wifi saver, retry while the network comes up after switching
    /// wifi on (or resuming): for up to a minute, or two after a failed
    /// update, since connects during flaky spells have taken nearly a minute.
    fn fetchForecast(app: *App) !Weather {
        const cfg = &app.cfg;
        // Wifi may have been switched on as the Kindle woke, before this.
        const start = wifi.on_since orelse sys.nowMs();
        var connect = wifi.Connecting{ .start = start, .limit_ms = if (app.fail_streak > 0) 120_000 else 60_000 };
        while (true) {
            if (cfg.wifi_saver) connect.wait();
            const t = sys.nowMs();
            if (forecast.fetch(cfg.lat, cfg.lon, cfg.units, &net_buf)) |w| {
                app.times.forecast = sys.nowMs() - t;
                if (cfg.wifi_saver) {
                    app.wifi_ms = sys.nowMs() - start;
                    app.times.network = connect.up_ms;
                }
                return w;
            } else |err| switch (err) {
                error.Resolve, error.Connect, error.Timeout => if (!cfg.wifi_saver or sys.nowMs() - start > connect.limit_ms) return err,
                else => return err,
            }
            sys.pause(500);
        }
    }

    fn draw(app: *App, w: *const Weather, status: ui.Status) void {
        ui.render(&screen, .{
            .name = app.cfg.name,
            .units = app.cfg.units,
            .weather = w,
            .status = status,
            .battery = app.battery(),
            .board = if (app.hasMbta()) &app.board else null,
            .view = app.view,
            .sleep = app.cfg.sleep,
            .mbta_paused_until = if (app.showingMbta() and app.inQuietHours()) app.cfg.quiet.?.endHHMM(app.localSecondOfDay().?) else null,
        });
    }

    /// Fetch, render and display once. Returns whether the fetch succeeded.
    fn update(app: *App) bool {
        app.times = .{};
        defer {
            const t = sys.nowMs();
            app.fb.show(&screen);
            app.times.show = sys.nowMs() - t;
        }
        var result = app.fetch();
        if (result) |*w| {
            w.stampNow();
            app.weather = w.*;
            app.fail_streak = 0;
            app.status = app.warning() orelse .ok;
            const t = sys.nowMs();
            app.draw(w, app.status);
            app.times.draw = sys.nowMs() - t;
            app.logUpdate(w);
            app.logBattery("ok");
            return true;
        } else |err| {
            app.fail_streak += 1;
            log("fetch failed: {s}", .{@errorName(err)});
            app.logBattery(@errorName(err));
            app.status = app.warning() orelse .{ .failed = @errorName(err) };
            if (app.weather) |*w| app.draw(w, app.status) else {
                var mb: [96]u8 = undefined;
                ui.renderMessage(&screen, app.cfg.name, std.mem.print(&mb, "No data yet ({s}), retrying…", .{@errorName(err)}) catch "No data");
            }
            return false;
        }
    }

    /// One line per update: what was shown, and where the time went.
    fn logUpdate(app: *App, w: *const Weather) void {
        var buf: [320]u8 = undefined;
        var line: std.Io.Writer = .fixed(&buf);
        const t = app.times;
        const pct: i32 = if (app.battery()) |b| b.pct else -1;
        line.print("updated: {d:.1}° code {d}, battery {d}%;", .{ w.temp, w.code, pct }) catch {};
        if (app.cfg.wifi_saver) {
            if (t.network >= 0) line.print(" network {d:.1} s,", .{secs(t.network)}) catch {} else line.print(" network not seen,", .{}) catch {};
        }
        line.print(" forecast {d:.1} s,", .{secs(t.forecast)}) catch {};
        if (app.mbtaLive()) {
            var sb: [16]u8 = undefined;
            line.print(" MBTA {s} in {d:.1} s ({d} requests),", .{ app.board.summary(&sb), secs(t.mbta), app.board.last_requests }) catch {};
        }
        if (app.cfg.wifi_saver) line.print(" wifi off {d:.1} s,", .{secs(t.wifi_off)}) catch {};
        line.print(" draw {d:.1} s", .{secs(t.draw)}) catch {};
        log("{s}", .{line.buffered()});
    }

    fn logBattery(app: *App, result: []const u8) void {
        if (app.cfg.battery_log) |path| kindle.logBattery(path, app.battery(), result, app.wifi_ms);
    }

    /// After this many refused suspends in a row, ask for help on screen.
    const sleep_fails_warn = 4;

    /// A problem only restarting the Kindle fixes, for the status line: left
    /// alone, either one empties the battery or stops the updates.
    fn warning(app: *const App) ?ui.Status {
        if (app.sleep_fails >= sleep_fails_warn) return .{ .note = "Not sleeping, draining battery: restart Kindle" };
        if (wifi.service_down) return .{ .note = "Wifi service stopped: restart Kindle" };
        return null;
    }

    /// Redraw the last forecast with `note` in the status line: instant
    /// feedback before a fetch that can take tens of seconds.
    fn showNote(app: *App, note: []const u8) void {
        const w = app.weather orelse return;
        app.draw(&w, .{ .note = note });
        app.fb.show(&screen);
    }

    /// Without --sleep: update, then wait for the period or a key.
    fn runAwake(app: *App) void {
        app.listening = true;
        while (true) {
            const started = sys.realtimeSec();
            const due = app.nextDue(started, app.update());
            while (true) switch (app.inputs.wait((due - sys.realtimeSec()) * 1000)) {
                .quit => return,
                .toggle => app.switchView(app.status),
                .refresh, .timeout => break,
            };
        }
    }

    /// With --sleep: update, give the user a minute when they are around
    /// (at start, or after the power switch woke us), then suspend the
    /// Kindle until the next update is due.
    fn runAsleep(app: *App) void {
        var due: i64 = 0; // wall-clock time the next update is due
        // Just started, so the user is around. (Without input devices, e.g.
        // testing under qemu, there are no keys to wait for.)
        app.listening = app.inputs.n > 0;

        while (true) {
            if (sys.realtimeSec() >= due - 30) { // close enough: update now rather than sleep again
                const started = sys.realtimeSec();
                due = app.nextDue(started, app.update());
            }

            if (app.listening) {
                log("awake: Home exits, M switches view, other keys refresh; sleeping in 60 s", .{});
                switch (app.inputs.wait(60_000)) {
                    .quit => return,
                    .toggle => app.switchView(app.status),
                    .refresh => due = 0,
                    .timeout => app.listening = false,
                }
                if (app.listening) continue;
            }

            const asked = @max(60, due - sys.realtimeSec());
            // Wifi was switched off a moment ago, and the kernel refuses to
            // suspend until its driver has let go.
            const waited: i64 = if (app.cfg.wifi_saver) wifi.awaitDriverRelease(3000) orelse 0 else 0;
            if (waited > 0)
                log("suspending for {d}s (wifi driver let go after {d} ms)", .{ asked, waited })
            else
                log("suspending for {d}s", .{asked});
            const start = sys.realtimeSec();
            kindle.suspendFor(asked) catch {
                // Staying awake costs about 4% of battery an hour, so keep
                // trying rather than wait for the next update.
                const retry = @min(asked, app.suspendFailed());
                log("suspend failed {d} time(s) in a row; next try in {d}s", .{ app.sleep_fails, retry });
                switch (app.inputs.wait(retry * 1000)) {
                    .quit => return,
                    .toggle => app.switchView(app.status),
                    .refresh => due = 0,
                    .timeout => {},
                }
                continue;
            };
            app.sleep_fails = 0;
            const slept = sys.realtimeSec() - start;
            // An update is due: switch wifi on first, so it connects while
            // the wake-up is looked into and logged.
            if (app.cfg.wifi_saver and app.cfg.json == null and sys.realtimeSec() >= due - 30) wifi.on();
            var wb: [512]u8 = undefined;
            const wake = kindle.wakeSource(&wb);
            if (wake.byPowerSwitch()) {
                log("woken by the power switch after {d}s (asked {d}s)", .{ slept, asked });
                app.wokenBySwitch();
                due = 0;
            } else log("woke after {d}s (asked {d}s, {s})", .{ slept, asked, wake.source });
        }
    }

    /// M: switch the bottom half straight away, redrawing what is already
    /// known with `status`. (Fetching first took 10 s or more.)
    fn switchView(app: *App, status: ui.Status) void {
        if (!app.hasMbta()) return;
        app.view = app.view.other();
        const w = app.weather orelse return;
        app.draw(&w, status);
        app.fb.show(&screen);
    }

    /// The kernel refused to suspend. Escalate: log its reason, try again,
    /// then switch wifi on and off once more, then ask for help on screen.
    /// Returns the seconds to wait before trying again.
    fn suspendFailed(app: *App) i64 {
        app.sleep_fails += 1;
        if (app.sleep_fails == 1) kindle.logSuspendFailure();
        if (app.cfg.wifi_saver and (app.sleep_fails == 2 or app.sleep_fails % 10 == 0)) wifi.cycle();
        if (app.sleep_fails == sleep_fails_warn) app.showNote(app.warning().?.note);
        return if (app.sleep_fails < sleep_fails_warn) 15 else 60;
    }

    /// The power switch woke us: drop keys pressed while asleep and show that
    /// we are listening (keys pressed from here on count, even mid-refresh).
    fn wokenBySwitch(app: *App) void {
        app.inputs.drain("pressed while asleep");
        app.listening = true;
        app.showNote(if (!app.hasMbta())
            "Awake: Home to exit"
        else if (app.view == .mbta)
            "Awake: M for forecast, Home to exit"
        else
            "Awake: M for MBTA, Home to exit");
    }
};

/// The app, for `keysMidUpdate`.
var running: ?*App = null;

/// sys.on_pause: while the user is around, act on keys pressed in the
/// middle of an update (mostly while wifi connects) instead of after it,
/// which made Home wait for up to a minute when wifi was slow.
fn keysMidUpdate() void {
    const app = running orelse return;
    if (!app.listening) return;
    switch (app.inputs.pressed()) {
        .quit => {
            // Nothing to undo: weather.sh switches wifi back on and resumes
            // the stock UI once we exit.
            log("exiting mid-update", .{});
            std.process.exit(0);
        },
        .toggle => app.switchView(.{ .note = "Updating…" }),
        .refresh, .timeout => {}, // already updating
    }
}

pub fn main(init: std.process.Init.Minimal) !void {
    const cfg = parseArgs(init.args.vector);
    try cv.initFonts();
    net.root_pem = @embedFile("mbta-roots.pem");

    var app = App{
        .cfg = cfg,
        .fb = undefined,
        .inputs = .{},
        .board = cfg.board,
        .view = cfg.view,
    };

    if (cfg.png) |png| {
        var w = try app.fetch();
        w.stampNow();
        app.draw(&w, .ok);
        try display.writePng(png, &screen);
        return;
    }

    app.fb = try display.Framebuffer.open(cfg.fb, cfg.invert);
    log("framebuffer {d}x{d} {d}bpp stride {d} invert={}", .{ app.fb.xres, app.fb.yres, app.fb.bpp, app.fb.stride, app.fb.invert });
    app.inputs = Inputs.open();
    running = &app;
    sys.on_pause = keysMidUpdate;
    kindle.logCpuFeatures();

    ui.renderMessage(&screen, cfg.name, "Fetching weather…");
    app.fb.show(&screen);

    if (cfg.sleep) app.runAsleep() else app.runAwake();
}

test {
    _ = ui;
    _ = mbta;
    _ = display;
    _ = forecast;
    _ = net;
    _ = wifi;
}
