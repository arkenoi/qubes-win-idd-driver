# QWT-NG: give an AppVM its own machine identifiers, so the AppVMs of one template do not present as one device.
#
# WHY. Every AppVM boots its template's C:, so the identifiers Windows and applications read there are the template's in all of
# them (measured 2026-12-22, docs/PLAN-privacy.md 4 item 2). Owner 2026-12-22: "implement best effort on randomizing/
# de-coupling AppVMs ... without losing main functionality, ability to log in if necessary and manage licenses".
#
# WHAT IT DOES, at every boot of an AppVM or a disposable (C: reverts at shutdown, so it is done again each time):
#   MachineGuid             read by applications, licensing libraries, updaters
#   SQMClient MachineId     the "Device ID" of Windows diagnostic data and error reports
#   hardware profile GUID   GetCurrentHwProfile, readable by any program
#   Edge updater uid        the updater's machine id, where Edge is installed
#   Windows Update ids      deleted: the update client makes a new pair when it next needs one
# Each value is derived from the qube's own UUID (dom0 sets it, the guest sees it as the SMBIOS UUID) and a per-value label, so
# a qube keeps its values over reboots - a sign-in or a licence taken in it still finds the same machine. A clone of the qube
# has another UUID and gets others.
#
# WHAT IT LEAVES, and why: the product ID, the activation record and the client machine ID are the Windows licence; the machine
# SID and the DPAPI keys are what the profile and stored passwords are bound to; Defender's ID is behind tamper protection.
# The sign-in service's device identity (IdentityCRL) too: Windows registers a new one by itself in each networked AppVM boot, but
# signs in with the template's first, which links the AppVMs at Microsoft (docs/PLAN-privacy.md 2a). Deleting it here means
# stopping the service while the desktop starts to use it - measured 2026-12-23: once the stop took 44 s and 32 Store licence
# operations failed, once 47 failed with a logon error. The computer name needs a restart:
# changed live, programs already running no longer resolve <name>\<user>, and this runs seconds before the automatic logon.
#
# KEYS FOLLOW THE MACHINE GUID. Crypto key files are named <container hash>_<MachineGuid>, so changing the GUID alone makes every
# existing key "not found", sign-in keys included. Each file gets a hard link under the other name BEFORE the value changes, both
# ways: a program that starts before this task and one that starts after it open the same file.
# The price: a key deleted inside the qube has its other name left in the profile and is linked back at the next boot.
#
# NEVER on a template or a standalone (their identity is their own and licences are bound to it), never on a managed machine
# (domain, Entra or MDM: the directory knows it by these values; privacy and managed accounts are exclusive configurations),
# never where Office with a sign-in licence is installed in the template (Microsoft 365, retail): whether such a licence survives the
# change could not be measured, and a qube signed in to Microsoft is known there by its account anyway. Volume Office is not
# excepted: its installation ID and licence state are the same with and without the change (docs/PLAN-privacy.md 2a);
# never when KeepTemplateIdentity=1 is under the Qubes Tools key (set in the template, for software licensed there per machine).
# Emits: === RESULT === changed=N failed=N
$ErrorActionPreference = 'Continue'
# The log sink, from beside this script (docs/ADR-logging.md); Write-Output is shadowed as in quiet-desktop.ps1.
$qwtLogPs1 = Join-Path $PSScriptRoot 'log.ps1'
try { . $qwtLogPs1 } catch { [Console]::Error.WriteLine("appvm-identity.ps1: cannot load $qwtLogPs1 ($($_.Exception.Message)) - no log sink"); exit 1 }
if (-not (Get-Command Write-QwtLogLine -EA SilentlyContinue)) { [Console]::Error.WriteLine("appvm-identity.ps1: $qwtLogPs1 has no Write-QwtLogLine - no log sink"); exit 1 }
function Write-Output {
    param([Parameter(Position = 0)][string]$InputObject)
    Microsoft.PowerShell.Utility\Write-Output $InputObject
    if (-not $InputObject) { return }
    $lvl = 'I'
    if ($InputObject -like 'FAIL*') { $lvl = 'E' } elseif ($InputObject -like 'WARN*') { $lvl = 'W' }
    $null = Write-QwtLogLine $lvl $InputObject -Module 'appvm-identity.ps1'
}
$script:changed = 0
$script:failed = 0

# Inline mirror of guest/qubesdb-read.ps1's Get-QubesDbValue: this file runs installed and alone.
function Get-QubeClass {
    if (-not ('QwtIdentityQdb' -as [type])) {
        Add-Type @'
using System; using System.Runtime.InteropServices;
public static class QwtIdentityQdb {
    [DllImport("qubesdb-client.dll", CallingConvention=CallingConvention.Cdecl)]
    public static extern IntPtr qdb_open(IntPtr vmname);
    [DllImport("qubesdb-client.dll", CallingConvention=CallingConvention.Cdecl, CharSet=CharSet.Ansi)]
    public static extern IntPtr qdb_read(IntPtr h, string path, out uint value_len);
    [DllImport("qubesdb-client.dll", CallingConvention=CallingConvention.Cdecl)]
    public static extern void qdb_close(IntPtr h);
}
'@
    }
    $h = [QwtIdentityQdb]::qdb_open([IntPtr]::Zero)
    if ($h -eq [IntPtr]::Zero) { return $null }
    try {
        $len = [uint32]0
        $p = [QwtIdentityQdb]::qdb_read($h, '/type', [ref]$len)
        if ($p -eq [IntPtr]::Zero) { return $null }
        return [Runtime.InteropServices.Marshal]::PtrToStringAnsi($p, [int]$len).Trim()
    } finally { [QwtIdentityQdb]::qdb_close($h) }
}

function Get-ManagedBy {
    if ((Get-CimInstance Win32_ComputerSystem -ErrorAction Stop).PartOfDomain) { return 'a domain' }
    if (@(Get-ChildItem 'HKLM:\SYSTEM\CurrentControlSet\Control\CloudDomainJoin\JoinInfo' -ErrorAction SilentlyContinue).Count) { return 'Entra' }
    foreach ($e in @(Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\Enrollments' -ErrorAction SilentlyContinue)) {
        if ($e.GetValue('DiscoveryServiceFullURL')) { return 'device management (MDM)' }
    }
    return $null
}

# Office from the template's C: whose licence comes from a signed-in account (Microsoft 365 and retail products; the volume editions
# are named ...Volume). Read from C:, so the answer is the same in every boot of the qube, signed in or not.
function Get-SignedInOffice {
    $ids = [string](Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Office\ClickToRun\Configuration' -Name ProductReleaseIds -ErrorAction SilentlyContinue).ProductReleaseIds
    return (@($ids -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ -and $_ -notlike '*Volume' }) -join ', ')
}

function New-DerivedGuid([string]$Uuid, [string]$Label) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try { $b = $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes("qwt-appvm-identity/1|$Label|$($Uuid.ToLowerInvariant())")) } finally { $sha.Dispose() }
    [byte[]]$g = $b[0..15]
    $g[7] = ($g[7] -band 0x0F) -bor 0x40      # version 4, as the values it replaces
    $g[8] = ($g[8] -band 0x3F) -bor 0x80
    return (New-Object Guid (, $g)).ToString()
}

# Every key file of $From gets a link named for $To and the reverse. Two different files under both names (one written since the
# last run): the newer one wins, as the last writer would have. This runs as SYSTEM over directories their users can write, so it
# acts only on files of the key-file name shape, only within the directory they are in, and does not descend into a junction.
function Sync-KeyFileNames([string]$From, [string]$To) {
    $linked = 0
    $roots = @("$env:ProgramData\Microsoft\Crypto", "$env:SystemRoot\System32\config\systemprofile\AppData\Roaming\Microsoft\Crypto",
               "$env:SystemRoot\ServiceProfiles\LocalService\AppData\Roaming\Microsoft\Crypto",
               "$env:SystemRoot\ServiceProfiles\NetworkService\AppData\Roaming\Microsoft\Crypto")
    $roots += @(Get-ChildItem -LiteralPath 'C:\Users' -Directory -Force -ErrorAction SilentlyContinue |
                Where-Object { -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) } |
                ForEach-Object { Join-Path $_.FullName 'AppData\Roaming\Microsoft\Crypto' })
    $dirs = New-Object Collections.Stack
    foreach ($r in $roots) { if (Test-Path -LiteralPath $r) { $dirs.Push((Get-Item -LiteralPath $r -Force)) } }
    while ($dirs.Count) {
        $d = $dirs.Pop()
        if ($d.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
        $stems = @{}
        foreach ($i in @(Get-ChildItem -LiteralPath $d.FullName -Force -ErrorAction SilentlyContinue)) {
            if ($i.PSIsContainer) { $dirs.Push($i); continue }
            if ($i.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
            if ($i.Name -match '^([0-9a-fA-F]{32})_([0-9a-fA-F-]{36})$' -and $Matches[2] -in $From, $To) { $stems[$Matches[1]] += @($i) }
        }
        foreach ($s in $stems.Keys) {
            $have = @($stems[$s] | Sort-Object LastWriteTimeUtc -Descending)
            if ($have.Count -eq 2) {
                if ($have[0].LastWriteTimeUtc -eq $have[1].LastWriteTimeUtc -and $have[0].Length -eq $have[1].Length) { continue }
                Remove-Item -LiteralPath $have[1].FullName -Force -ErrorAction Stop
            }
            $other = if ($have[0].Name.EndsWith("_$From", [StringComparison]::OrdinalIgnoreCase)) { $To } else { $From }
            New-Item -ItemType HardLink -Path (Join-Path $d.FullName "${s}_$other") -Target $have[0].FullName -ErrorAction Stop | Out-Null
            $linked++
        }
    }
    return $linked
}

function Set-IdValue([string]$Path, [string]$Name, [string]$Guid, [string]$What) {
    try {
        $cur = [string](Get-ItemProperty -LiteralPath $Path -Name $Name -ErrorAction SilentlyContinue).$Name
        if (-not $cur) { Write-Output "ok     ${What}: not on this Windows"; return }
        # the shape it had: braces and case differ between these values
        $new = $Guid
        if ($cur.StartsWith('{')) { $new = "{$new}" }
        if ($cur -ceq $cur.ToUpperInvariant()) { $new = $new.ToUpperInvariant() }
        if ($cur -eq $new) { Write-Output "ok     ${What}: this qube's own (already set)"; return }
        Set-ItemProperty -LiteralPath $Path -Name $Name -Value $new -ErrorAction Stop
        if ([string](Get-ItemProperty -LiteralPath $Path -Name $Name -ErrorAction Stop).$Name -ne $new) { throw 'reads back another value' }
        $script:changed++
        Write-Output "SET    ${What}: this qube's own"
    } catch {
        $script:failed++
        Write-Output "FAIL   ${What}: $($_.Exception.Message)"
    }
}

function Set-QubeIdentity {
    # The QubesDB daemon reports running before it answers, and this task can start before either (measured 2026-12-30: five boots in a
    # row on a Windows 11 qube). Ask again until it answers, for as long as the qrexec agent does (QDB_WAIT_TIMEOUT_MS). A
    # stopwatch, because the clock is set during boot.
    $waited = [Diagnostics.Stopwatch]::StartNew(); $again = 0
    while (-not ($class = Get-QubeClass) -and $waited.Elapsed.TotalSeconds -lt 360) { $again++; Start-Sleep -Milliseconds 250 }
    if (-not $class) { throw 'the qube class is unreadable from QubesDB - nothing was changed, this qube shows its template''s identifiers' }
    if ($again) { Write-Output "note   QubesDB did not answer at first, asked again: $again" }
    if ($class -notin 'AppVM', 'DispVM') { Write-Output "ok     a $class keeps its own identifiers"; return }
    if ((Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Invisible Things Lab\Qubes Tools' -Name KeepTemplateIdentity -EA SilentlyContinue).KeepTemplateIdentity -eq 1) {
        Write-Output 'ok     identifiers left as the template''s (KeepTemplateIdentity recorded)'; return
    }
    $by = Get-ManagedBy
    if ($by) { Write-Output "ok     managed by ${by}: identifiers left as they are"; return }
    $office = Get-SignedInOffice
    if ($office) { Write-Output "ok     Office with a sign-in licence is installed (${office}): identifiers left as the template's"; return }
    $uuid = [string](Get-CimInstance Win32_ComputerSystemProduct -ErrorAction Stop).UUID
    if ($uuid -notmatch '^[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}$' -or $uuid -match '^[0-]+$' -or $uuid -match '^[Ff-]+$') {
        throw "no usable qube UUID in SMBIOS - nothing was changed, this qube shows its template's identifiers"
    }

    $cry = 'HKLM:\SOFTWARE\Microsoft\Cryptography'
    $old = [string](Get-ItemProperty -LiteralPath $cry -Name MachineGuid -ErrorAction Stop).MachineGuid
    $mg = New-DerivedGuid $uuid 'MachineGuid'
    $linksOk = $true
    if ($old -ne $mg) {
        try { Write-Output "ok     crypto key files: $(Sync-KeyFileNames $old $mg) linked under the other machine GUID" }
        catch {
            $linksOk = $false; $script:failed++
            Write-Output "FAIL   crypto key files: $($_.Exception.Message) - MachineGuid is left as the template's, or keys would not be found"
        }
    }
    if ($linksOk) { Set-IdValue $cry 'MachineGuid' $mg 'MachineGuid' }
    Set-IdValue 'HKLM:\SOFTWARE\Microsoft\SQMClient' 'MachineId' (New-DerivedGuid $uuid 'SQMClient') 'diagnostic data device ID'
    Set-IdValue 'HKLM:\SYSTEM\CurrentControlSet\Control\IDConfigDB\Hardware Profiles\0001' 'HwProfileGuid' (New-DerivedGuid $uuid 'HwProfileGuid') 'hardware profile GUID'
    Set-IdValue 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\EdgeUpdate' 'uid' (New-DerivedGuid $uuid 'EdgeUpdate') 'Edge updater ID'

    # Microsoft's procedure for cloned images: delete both and the update client writes a new pair. A pair it already made in
    # this boot is this qube's own; it is made once more, at no cost.
    $wu = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate'
    try {
        $had = @('SusClientId', 'SusClientIdValidation' | Where-Object { $null -ne (Get-ItemProperty -LiteralPath $wu -Name $_ -ErrorAction SilentlyContinue).$_ })
        if ($had.Count) {
            Remove-ItemProperty -LiteralPath $wu -Name $had -Force -ErrorAction Stop
            $script:changed++
            Write-Output 'SET    Windows Update client ID: removed, the update client makes a new one'
        } else { Write-Output 'ok     Windows Update client ID: none' }
    } catch {
        $script:failed++
        Write-Output "FAIL   Windows Update client ID: $($_.Exception.Message)"
    }
}

try { Set-QubeIdentity } catch { $script:failed++; Write-Output "FAIL   $($_.Exception.Message)" }
Write-Output "=== RESULT === changed=$script:changed failed=$script:failed"
if ($script:failed -gt 0) { exit 1 }
