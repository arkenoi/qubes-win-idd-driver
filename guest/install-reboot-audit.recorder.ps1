param([int]$EventId = 1074)
$ErrorActionPreference = 'SilentlyContinue'
# The log sink, from beside this script: record-reboot-cause.ps1-<yyyyMMdd>.log in the one log
# directory, the timestamp in each line's prefix (docs/ADR-logging.md).
$qwtLogPs1 = Join-Path $PSScriptRoot 'log.ps1'
try { . $qwtLogPs1 } catch { [Console]::Error.WriteLine("record-reboot-cause.ps1: cannot load $qwtLogPs1 ($($_.Exception.Message)) - no log sink"); exit 1 }
if (-not (Get-Command Write-QwtLogLine -EA SilentlyContinue)) { [Console]::Error.WriteLine("record-reboot-cause.ps1: $qwtLogPs1 has no Write-QwtLogLine - no log sink"); exit 1 }
# Uptime from the tick count, NOT from CIM. Get-CimInstance Win32_OperatingSystem takes seconds and
# talks to a WMI service that is being torn down at exactly the moment this task runs; TickCount64
# is a register read and needs no clock, which also makes it immune to this guest's boot-time clock
# flip (LastBootUpTime is stamped in the pre-correction phase and reads hours out).
# TickCount, not TickCount64: this runs under PowerShell 5.1 on .NET Framework, where TickCount64
# does not exist - with SilentlyContinue it returned nothing and the field read "uptime=0s" on every
# record (measured 2026-10-09, against "uptime=254s" from the old CIM value). The 32-bit counter
# wraps to negative after ~24.8 days, which the add corrects.
$ms = [long][Environment]::TickCount
if ($ms -lt 0) { $ms += 4294967296 }
$up = [math]::Round($ms / 1000)
# THE DURABLE WRITE COMES FIRST. This task is triggered BY the shutdown (User32 1074) and killed BY
# the same shutdown - measured 2026-10-09, rc=0x8007050B - and it used to do two slow reads before
# writing anything, so a reap cost the record AND left a non-zero result for the death reporter to
# deal with. The line that matters is written with what is already known; the event's own text is an
# enrichment appended afterwards, and losing it costs detail rather than the record.
# RUNS AT BOOT NOW, so it reports the shutdown(s) it has not recorded yet rather than "the newest
# one". The watermark is the EventRecordID it last wrote - monotonic, no clock involved, which
# matters on this guest because its clock flips hours during early boot.
# STATE, NOT A LOG, so it lives in C:\ProgramData\Qubes, never in the log directory. A watermark an
# earlier build left in the log directory is MOVED on first use (one rename); if the move fails it is
# read where it is and deleted after the first successful write here - an upgrade never records the
# same shutdown twice.
$wmDir = 'C:\ProgramData\Qubes'
$wmFile = Join-Path $wmDir 'reboot-audit.last'
$wmOld = Join-Path (Get-QwtLogDir) 'reboot-audit.last'
$wmRead = $wmFile
if (-not (Test-Path -LiteralPath $wmFile) -and (Test-Path -LiteralPath $wmOld)) {
    try {
        New-Item -ItemType Directory -Path $wmDir -Force -ErrorAction Stop | Out-Null
        Move-Item -LiteralPath $wmOld -Destination $wmFile -ErrorAction Stop
    } catch { $wmRead = $wmOld }
}
$wm = 0
try { if (Test-Path -LiteralPath $wmRead) { $wm = [long](Get-Content -LiteralPath $wmRead -Raw).Trim() } } catch { $wm = 0 }
$new = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; Id = $EventId } -MaxEvents 20 |
         Where-Object { [long]$_.RecordId -gt $wm } | Sort-Object { [long]$_.RecordId })
if ($new.Count -eq 0) {
    $null = Write-QwtLogLine I "id=$EventId uptime=${up}s :: (boot pass: no new shutdown record)" -Module 'record-reboot-cause.ps1'
} else {
    foreach ($ev in $new) {
        $msg = ($ev.Message -replace '\s*\r?\n\s*', ' ').Trim()
        $null = Write-QwtLogLine I "id=$EventId uptime=${up}s provider=$($ev.ProviderName) :: $msg" -Module 'record-reboot-cause.ps1'
    }
    try {
        New-Item -ItemType Directory -Path $wmDir -Force -ErrorAction Stop | Out-Null
        Set-Content -LiteralPath $wmFile -Value ([string][long]$new[-1].RecordId) -ErrorAction Stop
        if ($wmRead -ne $wmFile) { Remove-Item -LiteralPath $wmOld -Force -ErrorAction SilentlyContinue }
    } catch { }
}
