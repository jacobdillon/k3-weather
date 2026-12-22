#!/usr/bin/env bash
# Tests for sleep, wifi recovery and keys, run against the real Kindle binary.
#
# Each scenario runs the ARM build under qemu-arm in a user namespace with no
# network, a fake wifid (lipc-set-prop, lipc-get-prop and /etc/init.d/wifid),
# a fake kernel (by default it refuses to suspend: /sys/power/state is
# /dev/full) and, where keys are pressed, a fake keypad. Nothing on the host
# is changed. Needs qemu-arm (in `nix develop`) and unprivileged user
# namespaces.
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

# Runs inside the namespace (no network): fake sysfs, fake init script, and
# no input devices unless the scenario presses keys. More flags:
#   sleeps   the kernel suspends (writing /sys/power/state blocks)
#   instant  the kernel suspends and wakes straight away
#   bound    the wifi driver is still bound at first, and lets go at 2.5 s
#   stuck    the wifi driver stays bound
#   online   fetch the forecast (and fail: there is no network) rather
#            than read forecast.json
#   mbta     with an MBTA row, so that M has something to switch to
#   keys     file of "seconds code" lines: wait, then press that key
cat >"$work/inner.sh" <<'EOF'
set -e
mount -t tmpfs t /sys/power
mount -t tmpfs t /sys/devices/platform
mkdir -p /sys/devices/platform/mxc_rtc.0
touch /sys/devices/platform/mxc_rtc.0/wakeup_enable
mkfifo "$SIM/sleep"
if [ -e "$SIM/sleeps" ]; then
    ln -s "$SIM/sleep" /sys/power/state
elif [ -e "$SIM/instant" ]; then
    touch /sys/power/state
else
    ln -s /dev/full /sys/power/state
fi
mount -t tmpfs t /sys/bus/platform/devices
if [ -e "$SIM/bound" ] || [ -e "$SIM/stuck" ]; then
    mkdir -p /sys/bus/platform/devices/ar6000.0/driver
fi
if [ -e "$SIM/bound" ]; then
    (sleep 2.5; rmdir /sys/bus/platform/devices/ar6000.0/driver) &
fi
mount -t tmpfs t /dev/input # hide the host's keyboards
if [ -e "$SIM/keys" ]; then
    mkfifo /dev/input/event0
    # Each press is a struct input_event (32-bit ARM): no timestamp, EV_KEY,
    # the code, value 1. The writer stays open so the reader never sees EOF.
    (exec 3<>/dev/input/event0
     while read -r delay code; do
         sleep "$delay"
         printf "\0\0\0\0\0\0\0\0\001\0\\$(printf %03o "$code")\0\001\0\0\0" >&3
     done <"$SIM/keys"
     sleep "$LIMIT") &
fi
mkdir -p "$SIM/etc/init.d"
cp -L /etc/passwd /etc/group "$SIM/etc/" 2>/dev/null || true
# Fail lookups at once (there is no network) rather than after DNS timeouts.
echo "127.0.0.1 localhost api.open-meteo.com api-v3.mbta.com" >"$SIM/etc/hosts"
cp "$WORK/wifid" "$SIM/etc/init.d/wifid"
mount --bind "$SIM/etc" /etc
export PATH="$WORK/bin:$PATH"
set -- --fb none --battery 50 --units imperial --wifi-saver --sleep --interval 1800
[ -e "$SIM/online" ] || set -- "$@" --json "$WORK/forecast.json"
[ -e "$SIM/mbta" ] && set -- "$@" --mbta "place-cntsq Red 1 Red to Alewife @ Central"
start=$(date +%s)
timeout "$LIMIT" qemu-arm "$BIN" "$@" || true
echo "sim: exited after $(($(date +%s) - start))s"
kill $(jobs -p) 2>/dev/null || true
EOF

run() { # name limit flags...
    local name=$1 limit=$2
    shift 2
    local sim="$work/$name"
    mkdir -p "$sim"
    for f in "$@"; do touch "$sim/$f"; done
    [ -n "${KEYS:-}" ] && printf '%s\n' "$KEYS" >"$sim/keys"
    SIM=$sim WORK=$work BIN=$bin LIMIT=$limit unshare -rmn sh "$work/inner.sh" >"$sim/log" 2>&1 || true
}

run driver 60 fixable &
run crashed 80 dead fixable &
run broken 140 dead broken &
run release 20 sleeps bound &
run stuck 15 instant stuck &
# M at 4 s, Home at 8 s, in the minute of keys after the first update.
KEYS=$'4 50\n4 102' run keys 40 sleeps mbta &
# Home at 4 s, while waiting for a network that never comes.
KEYS='4 102' run offline 40 sleeps online &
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

# The driver let go about 2 s after the app wanted to suspend.
let_go=$(sed -n 's/.*wifi driver let go after \([0-9]*\) ms.*/\1/p' "$work/release/log")
check release "waits for the wifi driver to let go" [ "${let_go:-0}" -ge 500 -a "${let_go:-0}" -le 3000 ]
check release "then suspends at the first try" [ "$(count release "failed")" = 0 ]

check stuck "gives the driver 3 s, twice" [ "$(count stuck "still bound after 3000 ms")" = 2 ]
check stuck "then stops waiting" [ "$(count stuck "not waiting for it again")" = 1 -a "$(count stuck "suspending for")" -gt 3 ]

check keys "M switches view without fetching again" [ "$(count keys "updated:")" = 1 -a "$(count keys "awake:")" = 2 ]
check keys "Home exits" has keys "key code 102"
check keys "...at once" [ "$(sed -n 's/^sim: exited after \([0-9]*\)s/\1/p' "$work/keys/log")" -le 12 ]

check offline "Home exits while waiting for wifi" has offline "exiting mid-update"
check offline "...at once" [ "$(sed -n 's/^sim: exited after \([0-9]*\)s/\1/p' "$work/offline/log")" -le 8 ]

if [ "$failed" != 0 ]; then
    for name in driver crashed broken release stuck keys offline; do
        echo "--- $name"
        cat "$work/$name/log"
    done
    exit 1
fi
