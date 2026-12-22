# k3-weather

A full-screen weather and transit display for a jailbroken Kindle 3 (Keyboard), written in Zig.

<p align="center">
  <img src="docs/forecast.png" width="300" alt="Forecast view: today, plus the next two days">
  <img src="docs/mbta.png" width="300" alt="MBTA view: today, plus Red Line departures at Central">
</p>

- **Today:** current temperature, feels-like, high/low, conditions, rain chance and amount, wind, humidity, sunrise and sunset.
- **Bottom half, switchable with the M key:**
  - the next two days (icon, high/low, conditions, rain chance), or
  - live MBTA departures: the next 3 for up to 3 stops.
- **Blended forecast:** one request fetches three forecast models (NOAA GFS/HRRR, ECMWF and DWD ICON) from [Open-Meteo](https://open-meteo.com), and the app combines them.
  - Numbers are the average of the models that returned data.
  - Weather conditions go to a plurality vote; on a three-way tie, GFS wins.
  - Open-Meteo has no server-side cross-model average; its default `best_match` picks a single model per location.
- **Refreshes** every 30 minutes, or every 5 minutes while the MBTA view is showing, except during configurable overnight quiet hours. Each refresh is a full e-ink refresh, which clears ghosting.
- **Battery:** a battery indicator under the header turns bold with "charge me" at 30% or below. `battery.csv` logs the level at every refresh.
- **Power saving:** by default the Kindle is suspended between refreshes and woken by its RTC alarm, and wifi is only on while fetching.
- **No API keys.** Open-Meteo is fetched over plain HTTP, so the Kindle's outdated TLS stack doesn't matter. MBTA is fetched over HTTPS with Zig's own TLS client.
- **A single static ARM binary** (musl, hard-float, ARM1136). The Kindle needs nothing beyond a jailbreak and KUAL.

## Build

Requires a Zig master build (0.18-dev). With Nix, `nix develop` gives you a shell with one, pinned in `flake.lock` (via [zig-overlay](https://github.com/mitchellh/zig-overlay)). ziglang.org deletes old nightly builds after a while, so if the pinned one has gone, `nix flake update zig` moves to the latest.

```sh
zig build --release=small   # Kindle build: a ready-to-copy KUAL extension in zig-out/extensions/weather/
zig build test              # unit tests
test/sim.sh                 # sleep, wifi recovery and keys, on the Kindle build under qemu-arm (about 2 minutes)
```

Preview on your desktop, with no Kindle needed:

```sh
zig build preview -- --png out.png --lat 40.71 --lon -74.01 --name "New York" --units imperial
```

Add `--battery 72` to fake a battery level, `--json FILE` to render a saved Open-Meteo response, and `--view mbta --mbta "STOP ROUTE DIR LABEL"` to preview the MBTA view. `--help` lists every option.

## Install

1. Install [KUAL](https://www.mobileread.com/forums/showthread.php?t=203326) on the Kindle. It needs the jailbreak and the developer-key Kindlet patch.
2. Plug the Kindle in over USB, and copy `zig-out/extensions/weather` to `extensions/weather` on the Kindle drive.
3. Edit `extensions/weather/weather.conf` on the Kindle (see [Configuration](#configuration)).
4. Eject, open KUAL, and choose **Weather → Start weather display**.

**To update an existing install,** copy only `zig-out/extensions/weather/bin/`. Copying the whole folder replaces your `weather.conf`.

Without KUAL, over SSH or usbnet, run:

```sh
sh /mnt/us/extensions/weather/bin/weather.sh start   # or: stop
```

## Using it

| Key | Action |
| --- | --- |
| Home or Back | exit and return to the normal Kindle UI. Press a key once more if the old screen doesn't repaint. |
| M | switch the bottom half between the next two days and MBTA departures, straight away, with the data already fetched (only when MBTA rows are configured) |
| Any other key | refresh now |

In sleep mode (the default), keys only work while the Kindle is awake. Slide the power switch to wake it. The status line then says "Awake: …", the app refreshes, and you have a minute after that to press a key before it sleeps again. Home and M work during the refresh too: Home exits at once, even while wifi is still connecting.

While the display runs, the launcher:

- stops the screensaver from triggering (`preventScreenSaver`), so powerd never suspends the Kindle on its own
- pauses the stock UI process (`killall -STOP cvm`), so it doesn't draw over the display

Both are undone when the app exits, and wifi is switched back on.

If a fetch fails, the last good data stays on screen, with `OFFLINE (reason)` in the status line. The app then backs off: it retries after 1 minute, then 2, 4, 8 and so on, up to `INTERVAL` (30 minutes), even in the MBTA view. That stops a dead network from keeping the wifi radio busy every cycle. Any key, or sliding the power switch, retries straight away.

## Configuration

Everything lives in `extensions/weather/weather.conf`:

| Setting | Default | Meaning |
| --- | --- | --- |
| `LAT`, `LON`, `NAME` | Cambridge, MA | location, and the label shown in the header |
| `UNITS` | `imperial` | `metric` or `imperial` |
| `INTERVAL` | `1800` | seconds between refreshes in the forecast view |
| `WIFI_SAVER` | `1` | switch wifi on only while fetching |
| `SLEEP` | `1` | suspend the Kindle between refreshes; `0` keeps it awake (see [Sleep mode](#sleep-mode)) |
| `MBTA1`…`MBTA3` | two Red Line rows | MBTA rows; see [MBTA departures](#mbta-departures) |
| `MBTA_INTERVAL` | `300` | seconds between refreshes in the MBTA view |
| `VIEW` | `mbta` | bottom half at start: `mbta` or `days` |
| `QUIET_HOURS` | `02:00-04:30,10:00-16:00` | local time windows with no MBTA updates, comma-separated, up to 4 (see [MBTA departures](#mbta-departures)); empty = off |
| `EXTRA_ARGS` | | extra command-line options, e.g. `--no-invert` |

With `WIFI_SAVER=1`, the app turns wifi on before each fetch with `lipc-set-prop com.lab126.wifid enable 1`. It retries while the network comes up, then switches wifi off again. Rather than waiting on DNS lookups, which block for 5 s when there is no network, it checks for a default route and a DNS server five times a second and fetches as soon as both are there. It waits up to 60 seconds, or 2 minutes after a failed update, since connections during a flaky spell can take most of a minute. A connection that takes longer than 12 s is logged step by step in `wifi after …s:` lines.

## Sleep mode

By default (`SLEEP=1`), the app suspends the Kindle between refreshes and wakes it with the RTC alarm, the way [kindle-dash](https://github.com/pascalw/kindle-dash) does on the Kindle 4:

1. It writes the number of seconds until the next refresh to `/sys/devices/platform/mxc_rtc.0/wakeup_enable`, which belongs to Amazon's RTC driver.
2. It waits for the wifi driver to let go, since the kernel refuses to suspend until it has (up to a second or two after wifi is switched off). Then it writes `mem` to `/sys/power/state`. That write returns when the RTC alarm, or the power switch, wakes the Kindle.

The next refresh is due one period after the previous one *started*, so the 10–15 s spent waking, reconnecting and fetching doesn't add to every cycle. In testing, the RTC woke the Kindle within 1–2 s of the requested time.

The forecast stays on screen while the Kindle is suspended, because e-ink keeps its image without power. powerd stays out of it: the stock UI remains paused and `preventScreenSaver` remains 1, so the Kindle never shows its own screensaver. After every wake, the log records the kernel's wake source. If the kernel refuses to suspend, see [below](#when-the-kindle-wont-sleep).

Measured on one Kindle 3 with the wifi saver on and 5-minute MBTA refreshes:

| Mode | Drain | Per charge |
| --- | --- | --- |
| Awake | about 4.2%/h | about 1 day |
| Sleep mode, no quiet hours | about 0.6%/h | about 5–6 days |
| Sleep mode with the default quiet hours | about 0.4%/h | about 8 days |

Most of the sleep-mode drain is the wake-ups themselves: the wifi reconnect, and drawing the screen. Drawing used to be the costly part on cloudy days. The overcast icon took 12 s of software floating point, and overcast hours drained 0.93%/h against 0.52%/h for clear ones. In December 2026, drawing only the edges of shapes carefully brought that to under 3 s and 0.61%/h, and the app now also uses the hardware floating-point unit. A flaky network costs far more than a good one, because each failed attempt keeps the radio on for up to 2 minutes.

### When the Kindle won't sleep

Awake, the Kindle empties its battery in about a day, so the app works through these steps when the kernel refuses to suspend:

1. It tries three times, 2 s apart. That clears most refusals.
2. It logs what the kernel said (`kernel:` lines), and tries again after 15 s.
3. It switches wifi on and off once more. The usual refusal is the wifi driver's (`Could not suspend device ar6000`), and a fresh on/off cycle clears it.
4. After four rounds, the status line says `Not sleeping, draining battery: restart Kindle`, and the app keeps trying every minute, with another wifi cycle every 10 tries.

Separately, wifid, Amazon's wifi service, sometimes crashes. It then stops answering, which leaves wifi on and blocks suspend. When that happens the app restarts wifid and waits up to a minute for it, which brought the network back within about 30 s. It restarts wifid at most once every 10 minutes, and never while it still answers: restarting a working wifid twice in a row once left the Kindle without wifi hardware until it was rebooted.

To restart the Kindle, hold the power switch for about 20 seconds. Then start Weather from KUAL again.

**Why not powerd?** The usual Kindle approach is to set powerd's `rtcWakeup` property during its brief `readyToSuspend` state. On the Kindle 3, that didn't work:

- With the stock UI paused, powerd accepted the request but never programmed the alarm.
- With the stock UI resumed for the sleep, powerd never became ready at all.

## MBTA departures

Each row in `weather.conf` is `STOP ROUTE DIRECTION LABEL`:

```sh
MBTA1="place-cntsq Red 1 Red to Alewife @ Central"
MBTA2="place-cntsq Red 0 Red to Ashmont/Braintree @ Central"
```

- **Stop IDs** come from `https://api-v3.mbta.com/stops?filter[route]=<route>`. Subway stations use their `place-…` ID.
- **Direction** is `0` or `1`. On the Red Line, `0` is Ashmont/Braintree and `1` is Alewife. On buses, `0` is outbound and `1` is inbound.
- **To turn the MBTA view off,** remove all the rows. The M key and its hint then disappear.

Departures are shown as clock times, which stay correct even when the screen is a few minutes old. "updated …" at the top right of the section says when they were fetched.

**Quiet hours** pause departures when you don't need them. The default, `QUIET_HOURS="02:00-04:30,10:00-16:00"`, covers the hours the T isn't running plus the middle of the day:

- During a window, the app fetches no departures, and the MBTA view refreshes on the forecast's 30-minute `INTERVAL` instead of every 5 minutes. That saves battery.
- Each row reads "Quiet hours: back at 4:00 PM" instead of showing stale times.
- The app wakes just after the window ends, so live departures are back on time.
- List up to 4 windows, comma-separated. Windows that cross midnight (e.g. `23:00-05:00`) work, and back-to-back windows count as one stretch.

Some technical details:

- **HTTPS.** MBTA's API is HTTPS-only. The app runs Zig's TLS client (`std.crypto.tls`) on its own libc socket code. It verifies certificates against Amazon's root certificates plus the Starfield root that cross-signs them, all embedded in `assets/mbta-roots.pem`; the Kindle's own certificate store is years out of date. If MBTA changes certificate authority, update that file.
- **No API key.** Without a key, MBTA allows 20 requests a minute. The app makes one request per stop and route per refresh, so the two Red Line rows at Central share one request. It also looks up each stop once. A refresh's requests all share one HTTPS connection, which saves a TLS handshake (about 0.4 s on the Kindle) for each request after the first.
- **Unknown stop IDs.** The predictions endpoint silently ignores an unknown stop and returns departures from other stops on the route. So the app looks up each stop once, and a typo shows up as `Unavailable (UnknownStop)` instead of wrong times.

## Troubleshooting

The log is `extensions/weather/weather.log`.

- **What's in it:** every line has a timestamp, and each start adds a `=== … start (SLEEP=… …)` marker. The log carries on across runs. If it has passed 200 KB when the app starts, it moves to `weather.log.1`, and up to five older logs are kept. `battery.csv` rotates to `battery.csv.old` at 512 KB, which is about a month of 5-minute rows. Each update gets one line: what was shown, then how long each part took (`network` is wifi on until the network was usable, then the forecast, the MBTA requests, switching wifi off, and drawing). Failures, key presses (with key codes) and sleep/wake events are logged too.
- **The screen looks like a photo negative:** set `EXTRA_ARGS="--no-invert"`. The Kindle 3's 4-bit framebuffer stores white as 0, and the app assumes that by default.
- **The image is drawn but the screen never changes:** the app tries the `FBIO_EINK_UPDATE_DISPLAY` ioctl first, then `/proc/eink_fb/update_display`. Check the log for errors.
- **Home doesn't exit:** look up the key code in the log, and add it to the `.quit` case in `Inputs.pressed` in `src/main.zig`.
- **`No data yet (Resolve)` or `OFFLINE (Resolve)`:** the Kindle couldn't reach the network. If it never worked, connect once from the normal Kindle UI before starting. Otherwise check the `network:` lines logged with each failure: `ip=none` means wifi or DHCP failed, and an address with a working `gateway ping` means your wifi is fine but the internet is down. For slow or failed connections, the `wifi after …s:` lines show where joining stalled: `not associated` means the Kindle couldn't join the access point, and `associated` without `has ip` means DHCP failed.
- **The battery suddenly drops from about 20% to about 6%:** this is the battery gauge correcting itself, which is typical of an aged battery. It happened on every charge of the Kindle this was tested on, and the Kindle shut down at 4% between 2 and 5 hours later. Treat about 20% as empty, which is why "charge me" appears at 30%.

## Development

```
src/main.zig     config/args, key input, the App: update + the awake/asleep run loops
src/forecast.zig weather model, Open-Meteo fetch, multi-model blend
src/mbta.zig     MBTA rows, predictions fetch/parse, the Board shown on screen
src/ui.zig       screen layout: renders a plain Screen value, no I/O
src/kindle.zig   Kindle integration: battery, RTC suspend/wake, battery CSV
src/wifi.zig     wifi on/off through wifid, network readiness, wifid crash recovery
src/sys.zig      libc helpers: logging, clocks, files, shell commands
src/canvas.zig   600x800 grayscale canvas, anti-aliased shapes, TrueType text
src/icons.zig    procedural weather icons + WMO code descriptions
src/net.zig      minimal HTTP client on libc sockets: plain, and TLS (std.crypto.tls) with keep-alive
src/display.zig  einkfb framebuffer output (4/8 bpp) and a PNG writer for previews
src/ttf.c        shim over vendor/stb_truetype.h
assets/          DejaVu Sans fonts and MBTA root certificates (embedded in the binary)
kindle/          KUAL extension: menu, launcher script, config
test/sim.sh      the Kindle build under qemu-arm, with a fake wifid, kernel and keypad: recovery, keys, suspend timing
```

The Kindle 3 runs Linux 2.6.26, which shapes a few choices:

- **No `std.net`.** The kernel rejects `SOCK_CLOEXEC` in `socket()`. musl's libc wrappers retry without it, but Zig's raw-syscall networking doesn't.
- **Busybox 1.7.2.** The shell scripts avoid newer shell and busybox features such as `grep -E`, `head -1` and `command -v`.
- **Checking a new Zig release:** run the ARM binary under `qemu-arm -cpu arm1136 -strace`, and make sure it doesn't use system calls newer than that kernel.

The screenshots in `docs/` come from `zig build preview` with `--png docs/forecast.png --view days` and `--png docs/mbta.png --view mbta`, plus `--units imperial --battery 72 --sleep` and the two `--mbta` rows from `weather.conf`.

## License

The code is MIT-licensed; see [`LICENSE`](LICENSE). The bundled fonts, `stb_truetype.h` and root certificates keep their own terms, listed below.

## Credits and third-party notices

- **Weather data:** [Weather data by Open-Meteo.com](https://open-meteo.com/), licensed under [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/). The app uses the free API, which is for non-commercial use; see [Open-Meteo's terms](https://open-meteo.com/en/terms). The forecast shown is a blend of the NOAA GFS/HRRR, ECMWF IFS and DWD ICON models, all served by Open-Meteo.
- **Transit data:** departure predictions come from the [MBTA V3 API](https://www.mbta.com/developers/v3-api), used under the [MassDOT Developers License Agreement](https://www.mass.gov/files/documents/2017/10/27/develop_license_agree_0.pdf). This project is not affiliated with, endorsed by, or supported by the MBTA or MassDOT.
- **Fonts:** DejaVu Sans and DejaVu Sans Bold (`assets/DejaVuSans*.ttf`) are embedded in the binary. They are derived from Bitstream Vera, © Bitstream, Inc.; DejaVu's own changes are public domain. Their full license is in [`assets/DejaVu-LICENSE`](assets/DejaVu-LICENSE).
- **Font rendering:** [`stb_truetype.h`](vendor/stb_truetype.h) by Sean Barrett, under MIT or public domain at your choice. Its license text is at the end of the file.
- **Root certificates:** `assets/mbta-roots.pem` contains Amazon's and Starfield's publicly distributed root CA certificates, taken from the standard CA bundle.

Kindle is a trademark of Amazon.com, Inc. This project is not affiliated with Amazon.
