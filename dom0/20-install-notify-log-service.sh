#!/bin/bash
# Run IN DOM0. Installs local.WinNotifyLog: the rows of dom0's notification log (xfce4-notifyd's
# log.sqlite) that ONE testbed qube's notifications wrote - what dom0's daemon received from it,
# when, with what text. No pixels.
#
# SCOPE IS DECIDED IN dom0. Only a qube tagged win-idd-testbed may be named, and only rows whose
# app_id is exactly "Qube: <that qube>" are read. Measured on dom0 2026-12-02 (xfce4-notifyd
# 0.9.6): a notification relayed from a qube is logged with app_id "Qube: <qube>", app_name empty,
# icon_id "appvm-<label>", summary "<qube>: <text>"; dom0's notification proxy takes the qube from
# the qrexec source, so a qube cannot write another qube's. The select itself carries the filter;
# no other qube's row, nor a count of them, leaves dom0.
#
# WHY. The render witnesses find a bubble by its picture. The log says which notification was ours
# and when it arrived. A row is the daemon's RECEIPT, not a painted bubble: during Do Not Disturb
# the daemon logs without showing.
#
# NEEDS LOGGING ON, AT "always". xfce4-notifyd keeps no log unless /notification-log is true, and
# its other level ("not-fully-shown") logs only what Do Not Disturb hid. This installer changes
# neither - the log then holds every qube's notifications on dom0's disk, and that is the owner's
# call. Set it in the notification settings, Log tab: log notifications "always", applications
# "all"; then `xfconf-query -c xfce4-notifyd -lv | grep log` shows the values. The service exits 3
# unless /notification-log is true and /log-level reads "always" (an unset level is refused: its
# default is not read here). timestamp is in microseconds and expire_timeout in milliseconds (the
# same measurement).
#
# OUTPUT (stdout, UTF-8 text):
#   # now_unix_us=<dom0 clock> rows=<n>
#   <timestamp>\t<expire_timeout>\t<summary>\t<body>     newest first, at most 200 rows
# timestamp is the column as the daemon wrote it; tab, CR, LF and backslash in text are escaped
# as \t \r \n \\.
#
# ONLY TESTBED NOTIFICATIONS (owner 2026-12-02: «only testbed-tagged qubes are allowed»). This
# installer also installs $GUARD, which the capture services (07, 19) run before any pixel leaves
# dom0 and again after the grab: exit 0 ("clear <n>", n testbed notifications that can be on screen) = every one came from a
# qube tagged win-idd-testbed; 10 = one from anywhere else (another qube, or dom0 itself) can be;
# 3 = it cannot tell (logging off, not "always", no log, or the tagged qubes unreadable). 19 then
# drops every dom0 bubble and 07 refuses, on 3 too. "Can be on screen" = logged within its own
# expiry plus 10 s, within 2 min when it gave none (-1; dom0's /expire-timeout is not read), within
# 1 h when it never expires (0). The guard's answer never names the qube. A relayed row carries only
# the qube's name, never the sending app's (one notify-send row from win-idd-mgmt, 2026-12-02), so
# the source qube is the only key the log offers.
#
# Usage:   sudo ./20-install-notify-log-service.sh
# Remove:  sudo rm /etc/qubes-rpc/local.WinNotifyLog /etc/qubes/policy.d/30-win-idd-notifylog.policy \
#                  /usr/local/libexec/win-idd-notify-guard
set -uo pipefail

SVC=/etc/qubes-rpc/local.WinNotifyLog
POLICY=/etc/qubes/policy.d/30-win-idd-notifylog.policy
GUARD=/usr/local/libexec/win-idd-notify-guard
CALLER=win-idd-mgmt

[ "$(id -u)" -eq 0 ] || { echo "Run with sudo." >&2; exit 1; }
for tool in python3 xfconf-query; do
    command -v "$tool" >/dev/null || { echo "Missing in dom0: $tool" >&2; exit 1; }
done

# The guard: run as the desktop user with DBUS_SESSION_BUS_ADDRESS set. One line on stdout.
mkdir -p "$(dirname "$GUARD")"
cat > "$GUARD" <<'EOF'
#!/usr/bin/python3
# win-idd-notify-guard - see dom0/20-install-notify-log-service.sh in the repo.
import os, pwd, sqlite3, subprocess, sys, time
xq = lambda p: subprocess.run(["xfconf-query", "-c", "xfce4-notifyd", "-p", p],
                              capture_output=True, text=True).stdout.strip()
logging, level = xq("/notification-log"), xq("/log-level")
if logging != "true" or level != "always":
    print("cannot tell: /notification-log=%s /log-level=%s" % (logging or "unset", level or "unset")); sys.exit(3)
tagged = subprocess.run(["qvm-ls", "--raw-data", "--tags", "win-idd-testbed", "--fields", "NAME"],
                        capture_output=True, text=True)
if tagged.returncode != 0:
    print("cannot tell: the win-idd-testbed qubes could not be listed"); sys.exit(3)
allowed = {"Qube: " + n for n in tagged.stdout.split()}
db = os.path.join(pwd.getpwuid(os.getuid()).pw_dir, ".cache/xfce4/notifyd/log.sqlite")
if not os.access(db, os.R_OK):
    print("cannot tell: no %s" % db); sys.exit(3)
con = sqlite3.connect("file:%s?mode=ro" % db, uri=True, timeout=5)
now = time.time()
ours = 0                                                   # testbed notifications that may be on screen
for ts, exp, app_id in con.execute("SELECT timestamp, expire_timeout, app_id FROM notifications "
                                   "ORDER BY timestamp DESC LIMIT 500"):
    age = now - ts / 1e6                                   # timestamp in us, expire_timeout in ms
    if age > 3600: break
    shown = exp == 0 or age < ((exp / 1000 + 10) if exp and exp > 0 else 120)
    if shown and app_id not in allowed:
        print("a notification from outside the testbed may be on screen (%d s ago)" % age); sys.exit(10)
    ours += shown
print("clear %d" % ours); sys.exit(0)
EOF
chmod 755 "$GUARD" && echo "Installed $GUARD" || { echo "FAILED to install $GUARD" >&2; exit 1; }

cat > "$SVC" <<'EOF'
#!/bin/bash
# local.WinNotifyLog+<vm> - see dom0/20-install-notify-log-service.sh in the repo.
set -uo pipefail
VM="${QREXEC_SERVICE_ARGUMENT:-${1:-}}"; VM="${VM##*+}"
[ -n "$VM" ] || { echo "no target: call as local.WinNotifyLog+<vm>" >&2; exit 1; }
qvm-tags "$VM" list 2>/dev/null | grep -qx win-idd-testbed || {
    echo "refused: '$VM' lacks the win-idd-testbed tag" >&2; exit 1; }

DOMUSER=$(getent passwd 1000 | cut -d: -f1)
# A command as the desktop user. Not through sudo: there every command is a login session of its own, for which
# dom0's power manager asks polkitd several questions, and polkitd 125 keeps memory for each.
as_user() {
    if [ "$(id -u)" = "$(id -u "$DOMUSER")" ]; then "$@"
    else runuser -u "$DOMUSER" -- env HOME="$(getent passwd "$DOMUSER" | cut -d: -f6)" USER="$DOMUSER" LOGNAME="$DOMUSER" "$@"; fi
}
HOMEDIR=$(getent passwd 1000 | cut -d: -f6)
DB="$HOMEDIR/.cache/xfce4/notifyd/log.sqlite"

# xfconf answers on the session bus, from the session's own environment.
BUS=""
for p in $(pgrep -u "$DOMUSER" -x xfce4-session); do
    BUS=$(tr '\0' '\n' < "/proc/$p/environ" 2>/dev/null | sed -n 's/^DBUS_SESSION_BUS_ADDRESS=//p' | head -1)
    [ -n "$BUS" ] && break
done
[ -n "$BUS" ] || BUS="unix:path=/run/user/$(id -u "$DOMUSER")/bus"
LOGGING=$(as_user env DBUS_SESSION_BUS_ADDRESS="$BUS" \
          xfconf-query -c xfce4-notifyd -p /notification-log 2>/dev/null)
LEVEL=$(as_user env DBUS_SESSION_BUS_ADDRESS="$BUS" \
          xfconf-query -c xfce4-notifyd -p /log-level 2>/dev/null)
if [ "${LOGGING:-false}" != true ] || [ "${LEVEL:-unset}" != always ]; then
    echo "notification log not usable in dom0 (/notification-log=${LOGGING:-unset}, /log-level=${LEVEL:-unset}; needs true and always)" >&2
    exit 3
fi
[ -r "$DB" ] || { echo "notification log is on but $DB is missing" >&2; exit 2; }

# Read as the daemon's own user: the database is that user's, and nothing here may leave a file in
# its directory the daemon cannot write.
as_user python3 - "$DB" "Qube: $VM" <<'PY'
import sqlite3, sys, time
db, app = sys.argv[1:3]
con = sqlite3.connect("file:%s?mode=ro" % db, uri=True, timeout=5)
rows = con.execute(
    "SELECT timestamp, expire_timeout, summary, body FROM notifications "
    "WHERE app_id = ? ORDER BY timestamp DESC LIMIT 200", (app,)).fetchall()
esc = lambda s: ("" if s is None else str(s)).replace("\\", "\\\\").replace("\t", "\\t").replace("\r", "\\r").replace("\n", "\\n")
out = ["# now_unix_us=%d rows=%d" % (time.time_ns() // 1000, len(rows))]
out += ["\t".join(esc(v) for v in r) for r in rows]
sys.stdout.write("\n".join(out) + "\n")
PY
EOF
chmod 755 "$SVC"

cat > "$POLICY" <<EOF
local.WinNotifyLog * $CALLER dom0 allow
local.WinNotifyLog * @anyvm  dom0 deny
EOF
chmod 0644 "$POLICY"
echo "Installed $SVC"
echo "Installed $POLICY (caller: $CALLER)"

# ---- ONE CHECK ON THIS dom0: a row under a testbed qube's app_id comes back, another does not ----
T=$(qvm-ls --raw-data --tags win-idd-testbed --fields NAME 2>/dev/null | head -1)
[ -n "$T" ] || { echo "check SKIPPED: no qube carries the win-idd-testbed tag"; exit 0; }
DOMUSER=$(getent passwd 1000 | cut -d: -f1)
BUS=""
for p in $(pgrep -u "$DOMUSER" -x xfce4-session); do
    BUS=$(tr '\0' '\n' < "/proc/$p/environ" 2>/dev/null | sed -n 's/^DBUS_SESSION_BUS_ADDRESS=//p' | head -1)
    [ -n "$BUS" ] && break
done
[ -n "$BUS" ] || BUS="unix:path=/run/user/$(id -u "$DOMUSER")/bus"
if [ "$(sudo -u "$DOMUSER" env DBUS_SESSION_BUS_ADDRESS="$BUS" xfconf-query -c xfce4-notifyd -p /notification-log 2>/dev/null)" != true ] ||
   [ "$(sudo -u "$DOMUSER" env DBUS_SESSION_BUS_ADDRESS="$BUS" xfconf-query -c xfce4-notifyd -p /log-level 2>/dev/null)" != always ]; then
    echo "check SKIPPED: logging is not on at \"always\" (see the header)"
    exit 0
fi
MARK="win-idd notifylog check $(date +%s)"
for app in "Qube: $T" "Qube: not-$T"; do
    sudo -u "$DOMUSER" env DISPLAY="${DISPLAY:-:0}" DBUS_SESSION_BUS_ADDRESS="$BUS" \
        notify-send -a "$app" -t 4000 "$MARK" "$app" \
        || { echo "check SKIPPED: notify-send failed"; exit 0; }
done
sleep 1
OUT=$(QREXEC_SERVICE_ARGUMENT="local.WinNotifyLog+$T" "$SVC" 2>&1); rc=$?
echo "service rc=$rc against $T; first lines:"
printf '%s\n' "$OUT" | head -3 | sed 's/^/  /'
if ! printf '%s\n' "$OUT" | grep -qF "Qube: $T"; then
    echo "check FAILED: $T's row did not come back - tell the agent, and paste the lines above"
elif printf '%s\n' "$OUT" | grep -qF "Qube: not-$T"; then
    echo "check FAILED: another app_id's row came back - the filter leaks; do not use the service"
else
    echo "check PASSED: $T's row came back and the other one did not"
fi
