#!/bin/bash
# run.sh APPLOG: clicks and types in app.exe through KWin, and compares what the program got and what the screen shows. app.exe, the agent and the lab run already.
# LAB is the way to call lab, such as "docker exec kw /w/test/lab" or "wsl -d kw lab". Ends with WAYLAND PASS or WAYLAND FAIL.
set -u
LOG=$1 BAD=0 ; : "${LAB:=$(dirname "$0")/lab}"
lab() { $LAB "$@" ; }
ok() { if [ "$1" = 0 ]; then echo "ok   $2"; else echo "BAD  $2   ${3:-}"; BAD=1; fi; }
mark() { N=$(wc -l < "$LOG") ; }
new() { tail -n "+$((N + 1))" "$LOG" | tr -d '\r' ; }               # what the program wrote since mark
got() { for i in $(seq 25); do new | grep -qx "$1" && return 0 ; sleep .1 ; done ; return 1 ; }
geo() { lab windows | tr -d '\r' | grep -F "${1:-Hello}" | head -n 1 | cut -d'|' -f3-6 | tr '|' ' ' ; }
at() { lab x mousemove $((X + $1)) $((Y + $2)) ${3:+click $3} ; }   # in the content of the window
where() { read -r X Y W H <<< "$(geo "${1:-}")" ; }
pops() { lab windows | tr -d '\r' | grep -c '|popup|' ; }
until_pops() { for i in $(seq 15); do [ "$(pops)" = "$1" ] && return 0 ; sleep .1 ; done ; return 1 ; }
is() { local got ; got=$(lab pixel "$1" "$2" | tr -d '\r ') ; [ "$got" = "$3" ] || { SEEN=$got ; return 1 ; } ; }
soon() { for i in $(seq 20); do "$@" && return 0 ; sleep .1 ; done ; return 1 ; }
SEEN=

soon eval '[ -n "$(geo)" ]' || { echo 'BAD  no window of app.exe in dom0' ; lab windows ; echo WAYLAND FAIL ; exit 1 ; }
lab js 'for (const w of workspace.windowList()) if (w.caption.includes("Hello")) workspace.activeWindow = w' ; sleep .5      # other windows of this Windows may be there, too
where ; l=$(lab windows | tr -d '\r' | grep Hello)
grep -q '^\[win11\] Hello from Windows|window|.*|red.colors$' <<< "$l" ; ok $? 'a window with its title, the name and the colour that dom0 gives' "$l"
M=$((H - $(tr -d '\r' < "$LOG" | sed -n 's/^size [0-9]* \([0-9]*\) .*/\1/p' | tail -n 1)))      # the menu bar, above the program's own drawing
[ "$M" -gt 10 ] && [ "$M" -lt 40 ] ; ok $? 'Windows own frame stays out, its menu bar stays in' "$W $H, $M"
soon is $((X + 70)) $((Y + M + 170)) 00A000 ; ok $? 'the picture is in its place' "$SEEN"
soon is $((X + W - 2)) $((Y + H - 2)) 0000C8 ; ok $? 'down to the last corner' "$SEEN"
is $((X + W / 2)) $((Y - 15)) AA0000 || is $((X + 30)) $((Y - 15)) AA0000 ; ok $? 'under a title bar in the label colour' "$SEEN"
a=$(lab pixel $((X + 150)) $((Y + M + 130)) $((X + 200)) $((Y + M + 130)) $((X + 250)) $((Y + M + 130)) $((X + 300)) $((Y + M + 130))) ; sleep 1.3
b=$(lab pixel $((X + 150)) $((Y + M + 130)) $((X + 200)) $((Y + M + 130)) $((X + 250)) $((Y + M + 130)) $((X + 300)) $((Y + M + 130))) ; [ "$a" != "$b" ] ; ok $? 'and it moves' "$a"

mark ; at 300 $((M + 250)) 1 ; got "down 300 250" && got "up 300 250" ; ok $? 'a click arrives where it was made' "$(new | tail -n 3 | tr '\n' ';')"
mark ; lab x click --repeat 2 --delay 60 1 ; got double ; ok $? 'a double click'
mark ; lab x click 4 ; lab x click 5 ; got 'wheel 120' && got 'wheel -120' ; ok $? 'the wheel, one step for a step'
mark ; at 380 $((M + 34)) 1 ; got button ; ok $? 'a button'
mark ; at 76 $((M + 34)) 1 ; sleep .3 ; lab x type 'Hi, Y{}' ; lab x key Return ; got 'char 13' ; t=$(new | sed -n 's/^char //p' | tr '\n' ' ')
[ "$t" = '72 105 44 32 89 123 125 13 ' ] ; ok $? 'typing' "$t"
mark ; lab x keydown x ; sleep 1 ; lab x keyup x ; sleep .3 ; n=$(new | grep -c 'char 120') ; sleep .4 ; [ "$n" -gt 3 ] && [ "$n" -lt 40 ] && [ "$n" = "$(new | grep -c 'char 120')" ] ; ok $? 'a held key repeats, and ends' "$n"
at 380 $((M + 38)) ; soon until_pops 1 ; ok $? 'a tooltip'
at 300 $((M + 250)) ; lab x mousemove_relative 2 2 ; soon until_pops 0 ; ok $? '  which goes again' "$(lab windows)"

mark ; at 250 $((M + 180)) 3 ; until_pops 1 ; ok $? 'a menu' ; sleep .3
p=$(lab windows | tr -d '\r' | grep '|popup|' | head -n 1 | cut -d'|' -f3-4) ; [ "$p" = "$((X + 250))|$((Y + M + 180))" ] ; ok $? '  exactly where the mouse was' "$p"
at 275 $((M + 180 + 45)) ; lab x mousemove_relative 3 1 ; soon until_pops 2 ; ok $? '  and its inner menu'
at 275 $((M + 180 + 28)) ; sleep .2 ; lab x click 1 ; got 'menu 12' || got 'menu 11' ; ok $? '  choose from it' "$(new | grep menu)" ; until_pops 0 ; ok $? '  and both are gone' "$(lab windows)"
mark ; at 250 $((M + 180)) 3 ; until_pops 1 ; sleep .3 ; at 420 $((M + 300)) 1 ; got 'menu 0' ; ok $? 'a click beside a menu takes it away' ; until_pops 0
mark ; at 250 $((M + 180)) 3 ; until_pops 1 ; sleep .3 ; lab js 'workspace.activeWindow = null' ; got 'menu 0' ; ok $? '  also when the user goes to another window of dom0' ; until_pops 0
mark ; at 100 $((M + 76)) 1 ; until_pops 1 ; ok $? 'a drop-down list' ; sleep .4 ; read -r PX PY PW PH <<< "$(geo '|popup|')" ; lab x mousemove $((PX + 30)) $((PY + PH / 2)) click 1 ; got 'chosen 1' ; ok $? '  and a choice from it' "$(new | tail -n 2)"
until_pops 0

mark ; lab js 'for (const w of workspace.windowList()) if (w.caption.includes("Hello")) w.frameGeometry = {x: 60, y: 50, width: 800, height: 600}' ; sleep .6 ; where
got "size $W $((H - M)) 0" ; ok $? 'a new size from dom0 reaches the program' "$W $H: $(new | grep size | tail -n 1)"
soon is $((X + W - 2)) $((Y + H - 2)) 0000C8 && is $((X + W - 30)) $((Y + H - 30)) F0F0F0 ; ok $? '  and its picture fills the frame' "$SEEN"
mark ; lab x mousemove $((X + W + 1)) $((Y + H)) mousedown 1 ; for i in 1 2 3 4 5 6 7 8; do lab x mousemove $((X + W + i * 15)) $((Y + H + i * 8)) ; done ; lab x mouseup 1 ; sleep .7 ; w=$W ; where
[ "$W" -gt $((w + 90)) ] && got "size $W $((H - M)) 0" ; ok $? 'pulled larger at its edge with the mouse' "$w to $W: $(new | grep size | tail -n 1)"
lab x mousemove $((X + 360)) $((Y + M + 230)) mousedown 1 ; for i in 1 2 3 4 5 6 7 8 9 10; do lab x mousemove $((X + 360 + i * 20)) $((Y + M + 230 + i * 10)) ; done ; sleep .3 ; lab x mouseup 1 ; sleep .4 ; x=$X y=$Y w=$W ; where
[ $((X - x)) -ge 190 ] && [ $((X - x)) -le 210 ] && [ $((Y - y)) -ge 90 ] && [ $((Y - y)) -le 110 ] && [ "$W" = "$w" ] ; ok $? 'dragged by a title bar that the program draws itself' "by $((X - x)),$((Y - y)) instead of 200,100, $w to $W"
mark ; lab js 'for (const w of workspace.windowList()) if (w.caption.includes("Hello")) w.setMaximize(true, true)' ; got 'size 1[34][0-9]* [0-9]* 2' ; r=$? ; sleep .5 ; where ; [ $r = 0 ] && [ "$W" -ge 1390 ] && soon is $((X + W - 2)) $((Y + H - 2)) 0000C8 ; ok $? 'maximized' "$W $H: $(new | grep size | tail -n 1) $SEEN"
mark ; at 900 $((M + 500)) 1 ; got "down 900 500" ; ok $? '  a click there' "$(new | tail -n 2 | tr '\n' ';')"
mark ; lab js 'for (const w of workspace.windowList()) if (w.caption.includes("Hello")) w.setMaximize(false, false)' ; sleep .8 ; where ; got "size $W $((H - M)) 0" && [ "$W" -lt 1300 ] && soon is $((X + W - 2)) $((Y + H - 2)) 0000C8 ; ok $? '  and back' "$W $H: $(new | grep size | tail -n 1) $SEEN"
lab js 'for (const w of workspace.windowList()) if (w.caption.includes("Hello")) w.minimized = true' ; sleep .5 ; lab js 'for (const w of workspace.windowList()) if (w.caption.includes("Hello")) { w.minimized = false; workspace.activeWindow = w; }' ; sleep .3 ; where
soon is $((X + W - 2)) $((Y + H - 2)) 0000C8 ; ok $? 'minimized and back' "$SEEN"

mark ; at 20 8 1 ; until_pops 1 ; ok $? 'the menu bar' ; sleep .3 ; read -r PX PY PW PH <<< "$(geo '|popup|')" ; lab x mousemove $((PX + 25)) $((PY + PH / 4 + 1)) click 1 ; soon eval '[ -n "$(geo question)" ]' ; ok $? 'a dialog, a window of its own'
t=$(lab js 'for (const w of workspace.windowList()) if (w.caption.includes("question")) print(w.transientFor ? w.transientFor.caption : "nobody")' | tr -d '\r') ; [ "$t" = '[win11] Hello from Windows' ] ; ok $? '  which belongs to the first' "$t"
sleep .4 ; lab x key Return ; got 'dialog 1' ; ok $? '  and has the keyboard' "$(new | tail -n 2)"
sleep .4 ; where ; mark ; lab js 'for (const w of workspace.windowList()) if (w.caption.includes("Hello")) w.closeWindow()' ; got close ; ok $? 'closed from dom0: the program is asked' ; got ended ; soon eval '[ -z "$(geo)" ]' ; ok $? '  and the window is gone' "$(lab windows)"
[ $BAD = 0 ] && echo WAYLAND PASS || { echo WAYLAND FAIL ; exit 1 ; }
