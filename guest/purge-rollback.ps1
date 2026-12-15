# purge-rollback.ps1 - runs IN THE WINDOWS QUBE as SYSTEM. Removes what Windows keeps to go back, with Microsoft's own
# tools only. On Qubes that is dead weight: dom0 keeps the qube's earlier root revisions, and qvm-volume revert is the
# way back. ONE implementation, two callers (docs/ADR-updater.md 20): qubes-windows-update.ps1 runs it from beside
# itself at the end of every install pass dom0 started (the QWT payload ships it; install-updater-agent.ps1 places it),
# and dom0's `qwt-ng purge-rollback` pushes the RPM's copy of this same file.
#   1. DISM /Online /Remove-OSUninstall                    the "go back to the previous version" rollback (1168, not
#                                                          found, when none is registered: measured on a retail golden)
#   2. Disk Cleanup, cleanmgr /sagerun, with the handlers Previous Installations, Temporary Setup Files, Setup Log Files,
#      Windows Upgrade Log Files and Update Cleanup - Windows.old, $Windows.~BT, $Windows.~WS
#   3. DISM /Online /Cleanup-Image /StartComponentCleanup /ResetBase   every superseded component; installed updates
#      can no longer be uninstalled inside Windows afterwards (Microsoft: future ones still can)
#   4. defrag C: /L                                        retrim, so the freed blocks can be returned to the volume
#   purge-rollback.ps1            start it in a SYSTEM task (refused while a servicing restart is pending)
#   purge-rollback.ps1 -Status    one RESULT line: RUNNING, DONE or FAILED, with each step's exit code
# MEASURED 2026-12-15 on a clone of the retail 26300 QWT golden: Disk Cleanup removed C:\Windows.old as SYSTEM in the
# task, every step rc 0 (step 1 1168), 2 min 20 s in all; on a second clone -Status answered RUNNING on the live task,
# and a shutdown mid-run made the next -Status FAILED interrupted, the one after REFUSE no result. NOT MEASURED: a large Windows.old after a real feature
# update, ResetBase on a template with months of updates, and whether step 4 returns blocks through the PV disk.
param([switch]$Status)
$ErrorActionPreference = 'Stop'
$work = 'C:\ProgramData\QubesPurgeRollback'
$exitFile = Join-Path $work 'result.txt'
$stepFile = Join-Path $work 'step.txt'
$log = Join-Path $work 'purge.log'
$task = 'QubesPurgeRollback'
$left = @('C:\Windows.old', 'C:\$Windows.~BT', 'C:\$Windows.~WS')
$handlers = @('Previous Installations', 'Temporary Setup Files', 'Setup Log Files', 'Windows Upgrade Log Files', 'Update Cleanup')
$caches = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\VolumeCaches'
$flag = 'StateFlags0042'
$inv = [Globalization.CultureInfo]::InvariantCulture

if ($Status) {
  $t = Get-ScheduledTask -TaskName $task -EA SilentlyContinue
  $s = if (Test-Path -LiteralPath $stepFile) { "$(Get-Content -LiteralPath $stepFile -Raw)".Trim() } else { 'starting' }
  if ($t -and $t.State -eq 'Running') { "RESULT RUNNING step=$s"; exit 0 }
  # the batch deletes its task after writing the result: a task that exists and is not running was cut off (a shutdown
  # or a restart mid-run). It is removed, so the next start is not refused.
  if ($t -and -not (Test-Path -LiteralPath $exitFile)) {
    Unregister-ScheduledTask -TaskName $task -Confirm:$false -EA SilentlyContinue
    "RESULT FAILED interrupted step=$s (task state $($t.State)) - start the purge again"; exit 1
  }
  if (-not (Test-Path -LiteralPath $exitFile)) { 'RESULT REFUSE no result - the purge was not started here'; exit 2 }
  $r = @{}
  foreach ($l in Get-Content -LiteralPath $exitFile) { if ($l -match '^([a-z_]+)=\s*(-?\d+)\s*$') { $r[$Matches[1]] = [int64]$Matches[2] } }
  foreach ($n in $handlers) { Remove-ItemProperty -LiteralPath (Join-Path $caches $n) -Name $flag -EA SilentlyContinue }
  $free = [IO.DriveInfo]::new('C').AvailableFreeSpace
  $freed = [math]::Round(($free - $r['free_before']) / 1MB)
  $still = @($left | Where-Object { Test-Path -LiteralPath $_ })
  $what = "freed_mb=$freed free_mb=$([math]::Round($free / 1MB)) uninstall_rc=$($r['uninstall_rc']) cleanmgr_rc=$($r['cleanmgr_rc']) resetbase_rc=$($r['resetbase_rc']) retrim_rc=$($r['retrim_rc']) left=$(if ($still) { $still -join ',' } else { 'none' })"
  if ($r['resetbase_rc'] -eq 0 -and -not $still) { "RESULT DONE $what"; exit 0 }
  "RESULT FAILED $what"
  if (Test-Path -LiteralPath $log) { Get-Content -LiteralPath $log -Tail 15 | ForEach-Object { "LOG $_" } }
  exit 1
}

$t = Get-ScheduledTask -TaskName $task -EA SilentlyContinue
if ($t -and $t.State -eq 'Running') { 'RESULT REFUSE a purge is already running'; exit 2 }
if ($t) { Unregister-ScheduledTask -TaskName $task -Confirm:$false }   # left by a run that was cut off
$cleanmgr = Join-Path $env:windir 'System32\cleanmgr.exe'
if (-not (Test-Path -LiteralPath $cleanmgr)) { "RESULT REFUSE no Disk Cleanup at $cleanmgr - Windows.old could not be removed"; exit 2 }
# A restart Windows still owes finishes servicing: cleaning the store before it would race the pending operations.
foreach ($k in 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending',
               'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') {
  if (Test-Path -LiteralPath $k) { "RESULT REFUSE a restart is pending ($(Split-Path $k -Leaf)) - restart the qube, then purge"; exit 3 }
}
New-Item -ItemType Directory -Path $work -Force | Out-Null
Remove-Item -LiteralPath $exitFile, "$exitFile.tmp", $stepFile, $log -Force -EA SilentlyContinue
# Disk Cleanup runs the handlers whose StateFlags<N> value is 2, for /sagerun:<N>; a handler this build lacks is skipped.
$set = @()
foreach ($n in $handlers) {
  $p = Join-Path $caches $n
  if (Test-Path -LiteralPath $p) { New-ItemProperty -LiteralPath $p -Name $flag -Value 2 -PropertyType DWord -Force | Out-Null; $set += $n }
}
if (-not $set) { 'RESULT REFUSE none of the Disk Cleanup handlers exists on this build - Windows.old could not be removed'; exit 2 }
"STATUS handlers=$($set -join ',')"
$before = [IO.DriveInfo]::new('C').AvailableFreeSpace
$present = @($left | Where-Object { Test-Path -LiteralPath $_ })
"STATUS before free_mb=$([math]::Round($before / 1MB)) present=$(if ($present) { $present -join ',' } else { 'none' })"
# The batch writes each step's exit code; the result file appears only after the last step, and the task deletes itself.
$run = Join-Path $work 'run.cmd'
@(
  '@echo off',
  ">`"$exitFile.tmp`" echo free_before=$before",
  ">`"$stepFile`" echo remove-osuninstall",
  "dism.exe /Online /Remove-OSUninstall >>`"$log`" 2>&1",
  ">>`"$exitFile.tmp`" echo uninstall_rc=%errorlevel%",
  ">`"$stepFile`" echo disk-cleanup",
  "start `"`" /wait `"$cleanmgr`" /sagerun:42",
  ">>`"$exitFile.tmp`" echo cleanmgr_rc=%errorlevel%",
  # Windows Setup leaves an EMPTY C:\Windows.old on a qube qwt-ng created, and Disk Cleanup does not remove an empty one
  # (measured 2026-12-15, win11r-upg1: created at Setup time, 0 files). rd without /s removes only an empty folder.
  (($left | ForEach-Object { "rd `"$_`" 2>nul" }) -join ' & '),
  ">`"$stepFile`" echo component-cleanup",
  "dism.exe /Online /Cleanup-Image /StartComponentCleanup /ResetBase >>`"$log`" 2>&1",
  ">>`"$exitFile.tmp`" echo resetbase_rc=%errorlevel%",
  ">`"$stepFile`" echo retrim",
  "defrag.exe C: /L >>`"$log`" 2>&1",
  ">>`"$exitFile.tmp`" echo retrim_rc=%errorlevel%",
  "move /y `"$exitFile.tmp`" `"$exitFile`" >nul",
  "schtasks.exe /Delete /TN $task /F"
) | Set-Content -LiteralPath $run -Encoding ascii
# the SYSTEM account by its SID (S-1-5-18): an account NAME is translated on some language editions
$pr = New-ScheduledTaskPrincipal -UserId 'S-1-5-18' -LogonType ServiceAccount -RunLevel Highest
$st = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
Register-ScheduledTask -TaskName $task -Action (New-ScheduledTaskAction -Execute $env:ComSpec -Argument "/c `"$run`"") -Principal $pr -Settings $st -Force | Out-Null
Start-ScheduledTask -TaskName $task
Start-Sleep -Seconds 3
$t = Get-ScheduledTask -TaskName $task -EA SilentlyContinue
if (-not $t -and -not (Test-Path -LiteralPath $exitFile)) { 'RESULT FAILED the task is gone and wrote no result'; exit 5 }
"RESULT STARTED at $([DateTime]::UtcNow.ToString('o', $inv))"
