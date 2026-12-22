#!/usr/bin/env bash
# Recovery tests for sleep and wifi, run against the real Kindle binary.
#
# Each scenario runs the ARM build under qemu-arm in a user namespace, with a
# fake wifid (lipc-set-prop, lipc-get-prop and /etc/init.d/wifid) and a
# kernel that refuses to suspend (/sys/power/state is /dev/full). Nothing on
# the host is changed. Needs qemu-arm (in `nix develop`) and unprivileged
# user namespaces.
#
#   zig build --release=small && test/sim.sh
#
# The scenarios run in parallel and take about two minutes.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
bin=$(realpath "${1:-$here/../zig-out/extensions/weather/bin/k3-weather}")
command -v qemu-arm >/dev/null || { echo "sim.sh: needs qemu-arm (try nix develop)" >&2; exit 2; }
[ -x "$bin" ] || { echo "sim.sh: no Kindle build at $bin (zig build --release=small)" >&2; exit 2; }

work=$(mktemp -d)
# SIM_KEEP=1 keeps the logs (printed at the end) for a look.
if [ -n "${SIM_KEEP:-}" ]; then trap 'echo "logs kept in $work"' EXIT; else trap 'rm -rf "$work"' EXIT; fi

# ---------------------------------------------------------------- fakes
# Each scenario has its own state directory ($SIM) holding flags:
#   dead     wifid doesn't answer
#   broken   restarting wifid doesn't bring it back
#   fixable  switching wifi off lets the kernel suspend again
mkdir -p "$work/bin"
cat >"$work/bin/lipc-set-prop" <<'EOF'
#!/bin/sh
if [ -e "$SIM/dead" ]; then echo "lipcErrNoSuchSource" >&2; exit 1; fi
echo "[fake] wifi enable $3" >&2
# Suspending now "works": opening a FIFO for writing blocks, like a long sleep.
if [ "$3" = 0 ] && [ -e "$SIM/fixable" ]; then ln -sfn "$SIM/sleep" /sys/power/state; fi
exit 0
EOF
cat >"$work/bin/lipc-get-prop" <<'EOF'
#!/bin/sh
if [ -e "$SIM/dead" ]; then echo "lipcErrNoSuchSource"; exit 1; fi
echo CONNECTED
EOF
cat >"$work/bin/dmesg" <<'EOF'
#!/bin/sh
echo "PM: Some devices failed to suspend"
echo "Could not suspend device ar6000.0: error -16"
EOF
cat >"$work/wifid" <<'EOF'
#!/bin/sh
echo "$1" >>"$SIM/init.log"
if [ "$1" = start ] && [ ! -e "$SIM/broken" ]; then sleep 5; rm -f "$SIM/dead"; fi
exit 0
EOF
chmod +x "$work/bin/"* "$work/wifid"

# A minimal forecast, so no network is needed.
cat >"$work/forecast.json" <<'EOF'
{"utc_offset_seconds":-18000,
 "current":{"time":"2026-12-21T14:45","is_day":1},
 "minutely_15":{"time":["2026-12-21T14:45"],"temperature_2m":[39.0],"weather_code":[3]},
 "daily":{"time":["2026-12-21","2026-12-22","2026-12-23"],"weather_code":[3,61,0],
  "temperature_2m_max":[47,50,41],"temperature_2m_min":[31,38,29],
  "sunrise":["2026-12-21T07:10","2026-12-22T07:10","2026-12-23T07:11"],
  "sunset":["2026-12-21T16:14","2026-12-22T16:15","2026-12-23T16:15"]}}
EOF

# Runs inside the namespace: fake sysfs, no input devices, fake init script.
cat >"$work/inner.sh" <<'EOF'
set -e
mount -t tmpfs t /sys/power
mount -t tmpfs t /sys/devices/platform
mkdir -p /sys/devices/platform/mxc_rtc.0
touch /sys/devices/platform/mxc_rtc.0/wakeup_enable
ln -s /dev/full /sys/power/state
mkfifo "$SIM/sleep"
mount -t tmpfs t /dev/input # hide the host's keyboards
mkdir -p "$SIM/etc/init.d"
cp -L /etc/passwd /etc/group /etc/resolv.conf "$SIM/etc/" 2>/dev/null || true
cp "$WORK/wifid" "$SIM/etc/init.d/wifid"
mount --bind "$SIM/etc" /etc
export PATH="$WORK/bin:$PATH"
exec timeout "$LIMIT" qemu-arm "$BIN" --fb none --json "$WORK/forecast.json" \
    --battery 50 --units imperial --wifi-saver --sleep --interval 1800
EOF

run() { # name limit flags...
    local name=$1 limit=$2
    shift 2
    local sim="$work/$name"
    mkdir -p "$sim"
    for f in "$@"; do touch "$sim/$f"; done
    SIM=$sim WORK=$work BIN=$bin LIMIT=$limit unshare -rm sh "$work/inner.sh" >"$sim/log" 2>&1 || true
}

run driver 60 fixable &
run crashed 80 dead fixable &
run broken 140 dead broken &
wait

# ---------------------------------------------------------------- checks
failed=0
check() { # name description condition...
    local name=$1 what=$2
    shift 2
    if "$@"; then echo "  ok    $name: $what"; else echo "  FAIL  $name: $what"; failed=1; fi
}
has() { grep -q -- "$2" "$work/$1/log"; }
count() { grep -c -- "$2" "$work/$1/log" || true; }

check driver "switches wifi on and off" has driver "switching wifi on and off again"
check driver "doesn't restart a working wifid" [ "$(count driver "restarting the wifi service")" = 0 ]
check driver "then suspends" [ "$(count driver "suspend failed")" = 2 ]

check crashed "restarts wifid once" [ "$(count crashed "restarting the wifi service")" = 1 ]
check crashed "wifid answers again" has crashed "wifi service answers again"
check crashed "then suspends" [ "$(count crashed "suspend failed")" = 2 ]

check broken "restarts wifid only once" [ "$(count broken "restarting the wifi service")" = 1 ]
check broken "gives up on wifid" has broken "did not answer within a minute"
check broken "keeps trying to suspend, once a minute" has broken "suspend failed 4 time(s) in a row; next try in 60s"

if [ "$failed" != 0 ]; then
    for name in driver crashed broken; do
        echo "--- $name"
        cat "$work/$name/log"
    done
    exit 1
fi
