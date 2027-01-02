#!/bin/bash
# try.sh PORT [way=N] -- PROGRAM...: runs a program against the pretend host, which draws on a Weston without a screen. Needs weston and `cargo build --release`.
#   ./try.sh 7000 -- ../show draw 4 pretend 7000 /dev/shm/vg7000
# way=N: this host makes files only for blob flags N. SHOT=3: a picture of the screen after 3 seconds, in /tmp/xdg7000.
here=$(dirname "$(readlink -f "$0")")
P=$1; shift; W=; [[ $1 == way=* ]] && { W=$1; shift; }; shift
D=/dev/shm/vg$P; R=/tmp/xdg$P; mkdir -p "$D" "$R"; chmod 700 "$R"; export XDG_RUNTIME_DIR=$R
weston --backend=headless --renderer=pixman --width=1280 --height=800 --socket="w$P" --idle-time=0 --debug >"$R/weston.log" 2>&1 & A=$!
for _ in $(seq 50); do [ -S "$R/w$P" ] && break; sleep .1; done
"$here/target/release/pretend" "$P" "$D" "$R/w$P" $W >"$R/host.log" 2>&1 & B=$!
sleep .3
[ -z "$SHOT" ] || (sleep "$SHOT"; cd "$R" && WAYLAND_DISPLAY=w$P weston-screenshooter) &
timeout 40 "$@"; r=$?
sleep .2; echo "-- host:"; tail -8 "$R/host.log"; kill $B $A 2>/dev/null; rm -rf "$D"; exit $r
