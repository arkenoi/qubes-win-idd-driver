<#
 * The Qubes OS Project, http://www.qubes-os.org
 *
 * Copyright (c) Invisible Things Lab
 *
 * This program is free software; you can redistribute it and/or
 * modify it under the terms of the GNU General Public License
 * as published by the Free Software Foundation; either version 2
 * of the License, or (at your option) any later version.
 *
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with this program; if not, write to the Free Software
 * Foundation, Inc., 51 Franklin Street, Fifth Floor, Boston, MA  02110-1301, USA.
 *
 #>

# qubes.SetMonitorLayout: dom0 hands us its monitor layout on stdin, one line per monitor -
# "W H X Y [W_MM H_MM]" - exactly what Linux guests get (qubes-gui-agent-linux
# qubes-set-monitor-layout; dom0's qvm-start-daemon get_monitor_layout rounds the millimetres to
# a 96/150/200/300 DPI bucket for privacy). Owner 2026-12-18: "honor dom0 display configuration".
#
# This handler only STORES the layout and signals the GUI agent; the agent applies it (one IDD
# monitor per line, placed at X,Y) - it is the sole writer of the driver's 'Monitors' and 'Modes'
# lists (docs/ADR-display.md section 4). Stored, not only signalled, because dom0 sends the layout
# when the GUI connects, which can be before the agent's event exists: the agent reads the stored
# value at Init. dom0 only sends it when the qube's 'no-monitor-layout' feature is false; upstream
# qubes/ext/windows.py sets it True on Windows qubes unless it is already set.
. "$PSScriptRoot\log.ps1"

$MaxMonitors = 8          # the driver's MaxMonitorsSupported (QUBES_IDD_MAX_MONITORS)
$raw = $null
try { $raw = [Console]::In.ReadToEnd() } catch { }
if ([string]::IsNullOrWhiteSpace($raw)) {
    LogError "MONLAYOUT no layout on stdin - the stored layout is UNCHANGED"
    exit 1
}

# All or nothing: dom0 describes ONE layout, and a layout with a monitor missing is a different
# layout. Any line that does not parse, is out of range, or is past the driver's cap refuses the
# whole input, and the stored layout stays as it was.
$lines = @()
foreach ($l in ($raw -split "`r?`n")) {
    $t = $l.Trim()
    if ($t -eq '') { continue }
    $n = @()
    foreach ($x in ($t -split '\s+')) { $v = 0; if ([int]::TryParse($x, [ref]$v)) { $n += $v } else { $n = $null; break } }
    if ($null -eq $n -or ($n.Count -ne 4 -and $n.Count -ne 6)) {
        LogError "MONLAYOUT line is not 'W H X Y [W_MM H_MM]': '$t' - the stored layout is UNCHANGED"
        exit 1
    }
    $w, $h, $x0, $y0 = $n[0], $n[1], $n[2], $n[3]
    $wmm = 0; $hmm = 0
    if ($n.Count -eq 6) { $wmm = $n[4]; $hmm = $n[5] }
    if ($w -lt 1 -or $w -gt 16384 -or $h -lt 1 -or $h -gt 16384 -or [Math]::Abs($x0) -gt 32768 -or [Math]::Abs($y0) -gt 32768 -or
        $wmm -lt 0 -or $wmm -gt 4095 -or $hmm -lt 0 -or $hmm -gt 4095) {
        LogError "MONLAYOUT line out of range: '$t' - the stored layout is UNCHANGED"
        exit 1
    }
    $lines += "$w $h $x0 $y0 $wmm $hmm"
}
if ($lines.Count -gt $MaxMonitors) {
    LogError "MONLAYOUT $($lines.Count) monitors, the driver takes at most $MaxMonitors - the stored layout is UNCHANGED"
    exit 1
}
if ($lines.Count -eq 0) {
    LogError "MONLAYOUT no line in the input - the stored layout is UNCHANGED"
    exit 1
}

# Create the key only when it is missing: New-Item -Force on an EXISTING key recreates it empty, which deleted the
# driver's Modes and the agent's Monitors on every call - measured 2026-12-18 on win11-mx (the agent's read of
# Monitors returned ERROR_FILE_NOT_FOUND after each layout event, and it reloaded the driver for an unchanged list).
if (-not (Test-Path -LiteralPath 'HKLM:\SOFTWARE\QubesIDD')) {
    New-Item -Path 'HKLM:\SOFTWARE\QubesIDD' -ErrorAction SilentlyContinue | Out-Null
}
New-ItemProperty -Path 'HKLM:\SOFTWARE\QubesIDD' -Name 'Layout' -PropertyType MultiString -Value $lines -Force | Out-Null
LogInfo "MONLAYOUT stored $($lines.Count) monitor(s): $($lines -join '; ')"

# The agent creates this event (same convention as qubes.SetGuiMode's QUBES_GUI_AGENT_FULLSCREEN_*);
# absent means no agent is running yet, and it reads the stored layout at Init.
try {
    $ev = [System.Threading.EventWaitHandle]::OpenExisting('QUBES_GUI_AGENT_MONITOR_LAYOUT')
    [void]$ev.Set(); $ev.Dispose()
    LogInfo "MONLAYOUT agent signalled"
} catch {
    LogInfo "MONLAYOUT no agent event yet - the agent reads the stored layout at Init"
}
exit 0
