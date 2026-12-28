<#
.SYNOPSIS
    Assemble the `qwt-improved-setup` artifact: a self-contained, fully installable
    Qubes Windows Tools package for a CLEAN Windows guest.

.DESCRIPTION
    Unlike packaging/make-package.ps1 (which builds the OVERLAY updater that needs a
    working QWT already present), this assembles everything a fresh guest needs:

        installer.msi       the real QWT 4.2.2 MSI rebuilt from upstream WiX sources with
                            OUR gui-agent, produced by the `qwt-full` workflow
        vc_redist.x64.exe   the Burn bundle's prerequisite package
        certs/              the six ITL component certs + our CI test-signing cert
        idd-driver/         the IddCx driver + devcon.exe (optional payload;
                            install.cmd /idd installs AND ACTIVATES it)
        install.cmd         entry point
        Install-QwtImproved.ps1
        README.txt
        MANIFEST.json       provenance + per-file sha256
        SHA256SUMS.txt      what the installer verifies before touching the machine

    Fails loudly on any missing input. A packaging step that silently drops a payload
    produces an artifact whose install fails on the user's machine instead of in CI.

.PARAMETER MsiArtifact   Directory the `qwt-full-package` artifact was downloaded into.
.PARAMETER IddArtifact   Directory the IddCx driver artifact was downloaded into (optional).
.PARAMETER VcRedist      Path to vc_redist.x64.exe.
.PARAMETER RepoRoot      Repository root (default: current directory).
.PARAMETER OutDir        Staging directory to create (default: qwt-improved-setup).
#>
[CmdletBinding()]
param(
    [string]$PvArtifact,          # xenvif build (PV network fix) + its signer cert
    # xencons build (the PV console) + its signer cert. QWT vendors no xencons at all, which
    # is why XENBUS\VEN_XP0001&DEV_CONS sits at CM code 28 on every guest. Shipping it buys an
    # OUT-OF-BAND diagnostic channel: when a guest wedges we lose qrexec, window capture and
    # the event log simultaneously (measured twice on 2026-08-29), and `xl console` from dom0
    # depends on none of the three. Optional: a package without it installs exactly as before.
    [string]$ConsArtifact,
    [Parameter(Mandatory = $true)][string]$MsiArtifact,
    [string]$IddArtifact,
    # Compiled tools\qwt-bootstrap\qwt-bootstrap.exe, staged at the package root as
    # qubes-tools-<version>.exe - see the STOCK-SHAPE COMPATIBILITY block below.
    [string]$BootstrapExe,
    [string]$QubesdbReadExe,       # tools\qubesdb-read.exe (guest-side reliable qubesdb CLI reader)
    # Directory holding the FORK-BUILT core-agent qrexec binaries (qrexec-wrapper.exe at
    # minimum). The MSI carries the STOCK 4.2.2 binaries - stage-qwt-repo.ps1 substitutes
    # only the gui-agent component - so the drain-race fix in qrexec-wrapper (fork commits
    # ac33bc9 + e5e94b8: do not report the exit code before the i/o pumps have drained) is
    # merged and CI-green yet deployed to NO guest unless it rides this channel. Optional
    # only because the release workflow does not build core-agent yet; absence WARNS loudly.
    [string]$CoreAgentBins,
    [Parameter(Mandatory = $true)][string]$VcRedist,
    # The `kbdlayouts` artifact (.github/workflows/kbdlayouts.yml): the generated keyboard layout DLLs, each built and
    # checked against XKB there, and their layouts.tsv. Staged into kbdlayouts\, where the installer registers them.
    [Parameter(Mandatory = $true)][string]$KbdArtifact,
    [string]$RepoRoot = '.',
    [string]$OutDir = 'qwt-improved-setup'
)

$ErrorActionPreference = 'Stop'

function Need {
    param([string]$Path, [string]$What)
    if (-not (Test-Path -LiteralPath $Path)) { throw "$What not found: $Path" }
    return (Resolve-Path -LiteralPath $Path).Path
}

$RepoRoot    = Need $RepoRoot    'repository root'
$MsiArtifact = Need $MsiArtifact 'qwt-full artifact directory'
$VcRedist    = Need $VcRedist    'vc_redist.x64.exe'
$setupSrc    = Need (Join-Path $RepoRoot 'packaging\setup') 'packaging/setup directory'
$vendorCerts = Need (Join-Path $RepoRoot 'vendor\qwt-4.2.2\certs') 'vendored ITL certs'

# ------------------------------------------------------------------ provenance from qwt-full
# The qwt-full job already recorded which commits produced the MSI. Re-deriving it here
# could disagree with what is actually inside installer.msi; reading it cannot.
$upstreamManifest = Join-Path $MsiArtifact 'MANIFEST.json'
if (-not (Test-Path -LiteralPath $upstreamManifest)) {
    throw "qwt-full artifact has no MANIFEST.json - refusing to ship a package with unknown provenance"
}
$um = Get-Content -LiteralPath $upstreamManifest -Raw | ConvertFrom-Json
foreach ($f in 'repo_sha', 'agent_sha', 'installer_sha', 'stock_msi_sha256') {
    if ($um.PSObject.Properties.Name -notcontains $f) {
        throw "qwt-full MANIFEST.json is missing '$f'"
    }
}

function EnvOr {
    param([string]$Name, [string]$Fallback)
    $v = [Environment]::GetEnvironmentVariable($Name)
    if ($v) { return $v.Trim() }
    return $Fallback
}

$repoSha   = EnvOr 'QWT_REPO_SHA'  $um.repo_sha
$agentSha  = $um.agent_sha
$agentDesc = if ($um.PSObject.Properties.Name -contains 'agent_describe') { $um.agent_describe } else { $agentSha }
# qwt-full records this (its manifest step, 'core_agent_sha'); it is REQUIRED here because
# core-agent binaries ship inside the MSI and nothing else in the package identifies their source.
# Absent = the qwt-full artifact predates that field, which means the two halves of the build
# disagree about what was built - a hard failure, not a field to leave null.
if (-not ($um.PSObject.Properties.Name -contains 'core_agent_sha') -or -not $um.core_agent_sha) {
    throw 'qwt-full MANIFEST.json records no core_agent_sha - cannot say which core-agent produced the shipped qrexec-agent.exe/relocate-dir.exe/advertise-tools.exe'
}
$coreAgentSha = $um.core_agent_sha
# SAME CONTRACT FOR winutils, and for the same reason: windows-utils.dll is OURS since 2026-11-07
# (docs/ADR-upstream.md section 4). The WINDOWS_UTILS_REF pin and the patch list that used to name
# its source are gone, so this field is the only thing in a release that can.
if (-not ($um.PSObject.Properties.Name -contains 'winutils_sha') -or -not $um.winutils_sha) {
    throw 'qwt-full MANIFEST.json records no winutils_sha - cannot say which windows-utils produced the shipped windows-utils.dll'
}
$winutilsSha = $um.winutils_sha
$baseQwt   = '4.2.2'   # upstream QWT release these sources were rebuilt from (compat field)
# SINGLE SOURCE OF TRUTH for the deliverable version: agent/version - the SAME file qwt-full.yml
# reads (line ~311) to stamp the MSI ProductVersion. Reading it here instead of a second hardcoded
# literal is what stops package_version and the MSI's ProductVersion from drifting apart - the very
# split that let a "v4.3.1" release ship a payload still stamped 4.3.0, so it could never upgrade a
# 4.3.0 guest. One file drives both; bump it every release. Windows Installer only compares the
# first THREE fields, so the release counter is the THIRD field: 4.3.0 -> 4.3.1 -> 4.3.2 ...
$ngVersionFile = Join-Path $RepoRoot 'agent/version'
if (-not (Test-Path -LiteralPath $ngVersionFile)) { throw "agent/version not found at $ngVersionFile - cannot determine the deliverable version" }
$ngVersion = (Get-Content -LiteralPath $ngVersionFile -Raw).Trim()
if ($ngVersion -notmatch '^\d+\.\d+\.\d+$') { throw "agent/version must be MAJOR.MINOR.PATCH (3 fields, MSI-comparable); got '$ngVersion'" }
$shortAgent = if ($agentSha -and $agentSha -ne 'unknown') { $agentSha.Substring(0, 12) } else { 'unknown' }
$version    = "$ngVersion+agent.$shortAgent"

# --------------------------------------------------------------------------------- stage
if (Test-Path -LiteralPath $OutDir) { Remove-Item -LiteralPath $OutDir -Recurse -Force }
foreach ($d in 'msi', 'certs', 'idd-driver', 'pv-drivers', 'reference', 'tools') {
    New-Item -ItemType Directory -Force -Path (Join-Path $OutDir $d) | Out-Null
}
# Diagnostic tools shipped as C# source (compile on-guest with the in-box csc - no binary to
# trust, no build step). winenum: top-level HWND dumper for the Win11 companion-window bugs.
Copy-Item (Need (Join-Path $RepoRoot 'tools\winenum.cs') 'winenum diagnostic source') (Join-Path $OutDir 'tools') -Force
# qubesdb-read.exe: the reliable guest-side qubesdb value reader (stock qubesdb-cmd mis-parses
# '/'-prefixed keys). Built by the workflow and passed in via -QubesdbReadExe; staged into tools\.
if ($QubesdbReadExe -and (Test-Path -LiteralPath $QubesdbReadExe)) {
    Copy-Item (Resolve-Path -LiteralPath $QubesdbReadExe).Path (Join-Path $OutDir 'tools\qubesdb-read.exe') -Force
    Write-Host 'staged tools\qubesdb-read.exe'
} else {
    Write-Warning 'qubesdb-read.exe not provided (-QubesdbReadExe) - guest CLI qubesdb reader will be absent'
}

# --- scripts + doc ---------------------------------------------------------------------
# Setup-Gui.ps1 is the setup window install.cmd opens for an interactive install (a front end over the installer).
# The five task-definition XMLs are read by Install-QwtImproved.ps1 from its own directory (GitHub issue 5).
foreach ($f in 'install.cmd', 'Install-QwtImproved.ps1', 'Install-QwtImproved.death-reporter.xml',
               'Install-QwtImproved.death-catchup.xml', 'Install-QwtImproved.quiet-desktop-guard.xml',
               'Install-QwtImproved.appvm-identity.xml',
               'Install-QwtImproved.net-reapply.xml', 'Setup-Gui.ps1', 'README.txt') {
    Copy-Item (Join-Path $setupSrc $f) $OutDir -Force
}
# App HW-accel pre-tweak, run by stage 2 unless /noapptweaks. Single source of truth is
# guest/ (the same script the dev harness uses); staged here so Test-Payload covers it.
Copy-Item (Need (Join-Path $RepoRoot 'guest\disable-hw-accel.ps1') 'app hw-accel pre-tweak script') $OutDir -Force
# Consumer-nag silencer: OneDrive's "set up OneDrive" reminder pops over the seamless desktop
# and on an offline qube can never succeed at anything. Same switch as the hw-accel tweak.
Copy-Item (Need (Join-Path $RepoRoot 'guest\quiet-desktop.ps1') 'consumer-nag silencer') $OutDir -Force
# An AppVM's own machine identifiers, set at its every boot (docs/PLAN-privacy.md 4 item 2).
Copy-Item (Need (Join-Path $RepoRoot 'guest\appvm-identity.ps1') 'AppVM identity script') $OutDir -Force
# The guest must never take the input desktop away from dom0: a Windows lock screen is a
# secure-desktop surface the agent (correctly) refuses to map, so an idle lock makes the qube
# look frozen - and dom0's own screen lock is what actually protects the machine. This script
# existed since 6a447cd but was only ever run on test rigs; shipping it makes the shipped
# guests behave the way the project has always claimed they do.
Copy-Item (Need (Join-Path $RepoRoot 'guest\disable-session-lock.ps1') 'session-lock preventer') $OutDir -Force
# Autologon arming. Without it a guest whose account has a password comes back at the sign-in
# screen: no qrexec session for dom0 to use, and in seamless mode nothing displayed at all.
# Validates the credentials before writing anything and stores the password as an LSA secret.
Copy-Item (Need (Join-Path $RepoRoot 'guest\set-autologon.ps1') 'autologon arming script') $OutDir -Force
# ETW-proxy account provisioning (DESIGN-p3-classifier-impl.md sec 10.14, capability-grant
# split): creates the least-privilege qubes-etwproxy account (ZERO group memberships - no
# Performance Log Users; explicit SeBatchLogonRight; batch logon only; NO credential at rest,
# the SYSTEM agent sets a fresh in-memory password per launch) that the agent uses to launch
# `etwproxy.exe` (the GUI-DLL-free console proxy). Invoked by Install-QwtImproved.ps1 stage 2; ALWAYS exits 0
# (a managed image that refuses it degrades to the listener/DB rung, never fails the
# install). Staged here because a provisioning step that is not on the medium runs on NO
# guest - the exact 4.3.18 de-slice-broker inert-clean-install gap, in script form; the
# ours-wins guard (packaging/ours-wins.psd1) fails CI if this line and that entry disagree.
Copy-Item (Need (Join-Path $RepoRoot 'guest\provision-etwproxy-account.ps1') 'ETW proxy account provisioning') $OutDir -Force
# bind-dirs (docs/BIND-DIRS.md): README for Q:\config\qubes-bind-dirs.d (not a .conf, so never
# parsed) and the status instrument (reads the result record, verifies each junction).
Copy-Item (Need (Join-Path $RepoRoot 'guest\bind-dirs-README.txt') 'bind-dirs config README') $OutDir -Force
Copy-Item (Need (Join-Path $RepoRoot 'guest\bind-dirs-status.ps1') 'bind-dirs status') $OutDir -Force
# Reboot audit: on an AppVM the System log dies with every restart, taking Event 1074 (who asked
# for it) with it - so an unattended reboot cannot be told apart from a dom0-requested one after
# the fact. Event-triggered tasks copy those records onto the private volume as they are written.
Copy-Item (Need (Join-Path $RepoRoot 'guest\install-reboot-audit.ps1') 'reboot-cause audit installer') $OutDir -Force
Copy-Item (Need (Join-Path $RepoRoot 'guest\install-reboot-audit.recorder.ps1') 'reboot-cause audit recorder body') $OutDir -Force
# Clock sync: the installer registers a SYSTEM task that pulls the time from dom0 at every boot, and
# installs the puller itself into the Qubes Tools tree first - the setup payload is gone by the time
# the task fires. Both files are staged at the payload root; the MSI is not involved, which is why
# the puller does NOT live in core-agent/src/qubes-rpc-services: that sweep is mirrored into the
# built MSI as well, and a file with no wxs component fails the ours-wins guard there (measured,
# run 37743438873).
# qrexec rpc handler scripts + service definitions. The MSI is assembled from the STOCK QWT
# image plus our gui-agent binaries (stage-qwt-repo.ps1) - core-agent contributes only a
# signing cert - so NOTHING edited under core-agent/src/qubes-rpc-services/ ever reaches the
# guest through the MSI. This used to be a hardcoded 2-file list (get-appmenus.ps1,
# start-app.ps1), duplicated in Install-QwtImproved.ps1: editing any THIRD file in that
# directory shipped nothing, with CI green and the stock copy silently winning on the guest
# (the 2026-08-25 incident). So: SWEEP the directory instead of naming files. Whatever the
# submodule holds is what the payload carries, and the installer sweeps the payload dirs in
# turn - a new or changed handler ships by existing, with no list anywhere to forget.
# Payload layout mirrors the guest install: rpc\qubes-rpc-services\ (handler scripts, .ps1/.bat)
# and rpc\qubes-rpc\ (the qubes.* service definitions - shipping these fixes the fork-added
# qubes.GetAppmenus alias too, which the installer used to fake by copying the guest's own
# stock file, leaving OUR copy of it decorative).
$rpcSvcOut = Join-Path $OutDir 'rpc\qubes-rpc-services'
$rpcDefOut = Join-Path $OutDir 'rpc\qubes-rpc'
New-Item -ItemType Directory -Force -Path $rpcSvcOut, $rpcDefOut | Out-Null
$rpcSrcDir = Need (Join-Path $RepoRoot 'core-agent\src\qubes-rpc-services') 'core-agent rpc-services sources (is the submodule checked out?)'
$rpcScripts = @(); $rpcDefs = @()
foreach ($f in @(Get-ChildItem -LiteralPath $rpcSrcDir -File)) {
    # VMExec.ps1 exists TWICE in this repo. guest\VMExec.ps1 is the MAINTAINED copy (exit-code
    # propagation, UTF-8 decode, vmupdate-shim routing, audit log); the core-agent copy is the
    # stock 4.2.2 text kept for upstream diffing. Sweeping the submodule copy would either be
    # overwritten later by the updater-agent deploy (order-dependent) or - under /noupdates -
    # REGRESS the guest to the stock handler. One source of truth: skip it here and stage the
    # guest\ copy below, so the maintained VMExec ships through this channel unconditionally.
    if ($f.Name -ieq 'VMExec.ps1') { continue }
    if ($f.Name -like 'qubes.*') { Copy-Item $f.FullName $rpcDefOut -Force; $rpcDefs += $f.Name }
    else                         { Copy-Item $f.FullName $rpcSvcOut -Force; $rpcScripts += $f.Name }
}
Copy-Item (Need (Join-Path $RepoRoot 'guest\VMExec.ps1') 'maintained VMExec.ps1 (guest copy is the single source of truth)') $rpcSvcOut -Force
$rpcScripts += 'VMExec.ps1'
# qubes.ResizeDisk (grow Q:/C: after dom0 extends a volume; the boot guard runs the same handler) lives in
# guest\, not in the core-agent sweep: that sweep is mirrored into the MSI, where a file with no wxs component
# fails the ours-wins guard. The overlay channel is how it reaches a guest; ours-wins lists both files.
Copy-Item (Need (Join-Path $RepoRoot 'guest\resize-disk.ps1') 'qubes.ResizeDisk handler') $rpcSvcOut -Force
Copy-Item (Need (Join-Path $RepoRoot 'guest\qubes.ResizeDisk') 'qubes.ResizeDisk service definition') $rpcDefOut -Force
$rpcScripts += 'resize-disk.ps1'; $rpcDefs += 'qubes.ResizeDisk'
# qubes.SetMonitorLayout (dom0's monitor layout, stored for the gui agent - owner 2026-12-18 "honor dom0
# display configuration"): a NEW service, so it takes the same guest\ + overlay channel as qubes.ResizeDisk.
Copy-Item (Need (Join-Path $RepoRoot 'guest\set-monitor-layout.ps1') 'qubes.SetMonitorLayout handler') $rpcSvcOut -Force
Copy-Item (Need (Join-Path $RepoRoot 'guest\qubes.SetMonitorLayout') 'qubes.SetMonitorLayout service definition') $rpcDefOut -Force
$rpcScripts += 'set-monitor-layout.ps1'; $rpcDefs += 'qubes.SetMonitorLayout'
# Tripwires: "the sweep swept nothing" must fail HERE, not silently ship a stock guest. The
# two actively maintained scripts must be in the take, and the counts must be plausible.
# (>= 13 definitions, not 14: qubes.GetAppMenus / qubes.GetAppmenus differ only by letter case
# and materialize as ONE file on a case-insensitive checkout, e.g. a Windows CI runner.)
foreach ($must in 'get-appmenus.ps1', 'start-app.ps1') {
    if ($rpcScripts -notcontains $must) { throw "rpc sweep did not pick up $must - core-agent submodule stale, or the file was renamed?" }
}
if ($rpcDefs.Count -lt 13) { throw "rpc sweep found only $($rpcDefs.Count) qubes.* service definitions (expected >= 13) - core-agent submodule stale?" }
Write-Host ("rpc payload: {0} handler scripts, {1} service definitions" -f $rpcScripts.Count, $rpcDefs.Count)

# Fork-built qrexec binaries -> payload bin\, placed over `Qubes Tools\bin` by stage 2 with
# *.qwt-stock backups. See the -CoreAgentBins comment in the param block: without this the
# qrexec-wrapper drain-race fix exists only in a raw CI artifact and runs on no guest.
if ($CoreAgentBins -and (Test-Path -LiteralPath $CoreAgentBins)) {
    New-Item -ItemType Directory -Force -Path (Join-Path $OutDir 'bin') | Out-Null
    if (-not (Test-Path -LiteralPath (Join-Path $CoreAgentBins 'qrexec-wrapper.exe'))) {
        throw '-CoreAgentBins given but qrexec-wrapper.exe is not in it - that binary carries the drain-race fix and is the reason this channel exists'
    }
    # bind-dirs.exe (docs/BIND-DIRS.md): the BootExecute image for persistent directories. Not in
    # the MSI's wxs, so this channel is the ONLY way it reaches a guest - REQUIRED, like the
    # user-session helpers below: a package without it registers nothing and the feature is
    # silently absent on every install.
    if (-not (Test-Path -LiteralPath (Join-Path $CoreAgentBins 'bind-dirs.exe'))) {
        throw '-CoreAgentBins given but bind-dirs.exe is not in it - persistent directories (bind-dirs) would ship NOWHERE'
    }
    # ONLY the wrapper. qrexec-agent.exe and qrexec-client-vm.exe build from sources that are
    # unmodified against the 4.2.2 base, so shipping our copies would be a functionally identical
    # swap of - in qrexec-agent's case - the service dom0 talks to, where a bad swap costs the
    # guest's manageability outright. No benefit, real risk: leave them stock until their source
    # actually diverges (the guard's CompiledSources check fails the build the moment it does).
    $binStaged = @()
    # get-image-rgba.exe JOINED THIS LIST on 2026-10-14, by the rule stated above: it stayed stock
    # while its source matched the 4.2.2 base, and the CompiledSources guard failed the build the
    # moment the source diverged - "COMPILED FIX SHIPS NOWHERE ... no DirBinaries mapping covers
    # it". The divergence is the AppMap two-hive lookup: dom0 resolves ICONS through this helper,
    # which read HKEY_CURRENT_USER only, so on a template-based qube the icons stay missing even
    # once the launch path works (APPMAPWRONGHIVE). Shipping ours is what makes that fix real.
    # The risk calculus the paragraph above applies to qrexec-agent does NOT apply here: this is a
    # leaf helper dom0 invokes to render an icon, not the service dom0 manages the guest through.
    foreach ($b in 'qrexec-wrapper.exe', 'bind-dirs.exe', 'get-image-rgba.exe') {
        $p = Join-Path $CoreAgentBins $b
        if (Test-Path -LiteralPath $p) {
            Copy-Item -LiteralPath $p (Join-Path $OutDir 'bin') -Force
            $binStaged += $b
        }
    }
    Write-Host "core-agent binaries: $($binStaged -join ', ')"
} else {
    # Loud on purpose: this is the exact silence that let the stock wrapper keep shipping
    # while the fix sat merged and green.
    Write-Warning 'no core-agent binaries supplied (-CoreAgentBins): the guest keeps the STOCK qrexec-wrapper.exe - the drain-race fix (lost bytes on service exit) ships NOWHERE'
}

# USER-SESSION HELPERS into bin\ (wgcbroker.exe, notifhost.exe). These are NOT in the MSI - they
# are standalone tools the agent launches via Task Scheduler - so they MUST ride in the setup
# tree's bin\, from where Install-QwtImproved's bin-overlay installs them next to gui-agent.exe.
# THROW if absent, do not warn: shipping the de-slice broker with no wgcbroker.exe on the guest
# is exactly the 2026-09-04 packaging gap (broker task armed, binary missing, silent DDA-slice
# fallback). The agent now hard-fails loudly (QGADESLICEDOWN) when this happens, but the package
# must not create the condition in the first place.
$helperSrc = Join-Path $MsiArtifact 'helper-bins'
if (-not (Test-Path -LiteralPath $helperSrc)) {
    throw "helper-bins missing from the qwt-full artifact ($helperSrc) - wgcbroker.exe/notifhost.exe/etwproxy.exe would ship NOWHERE (de-slice broker + notification bridge + ETW signal proxy dead on the guest)"
}
New-Item -ItemType Directory -Force -Path (Join-Path $OutDir 'bin') | Out-Null
$helperRole = @{
    'wgcbroker.exe' = 'de-slice broker'
    'notifhost.exe' = 'notification bridge'
    'etwproxy.exe'  = 'ETW signal proxy (GUI-DLL-free console split - the agent launches it by this shipped path; absent = the toast ETW tier is stillborn on every install)'
}
$helpersStaged = @()
foreach ($h in 'wgcbroker.exe', 'notifhost.exe', 'etwproxy.exe') {
    $p = Join-Path $helperSrc $h
    if (-not (Test-Path -LiteralPath $p)) {
        throw "$h missing from helper-bins - the $($helperRole[$h]) would ship NOWHERE"
    }
    Copy-Item -LiteralPath $p (Join-Path $OutDir 'bin') -Force
    $helpersStaged += $h
}
Write-Host "user-session helpers staged into bin\: $($helpersStaged -join ', ')"
# IDD-only activator, run by `install.cmd /iddonly` to add/activate the IddCx driver on a guest
# that already has QWT (no MSI, no version/PV gate). Uses idd-driver/ staged below.
Copy-Item (Need (Join-Path $RepoRoot 'guest\activate-idd.ps1') 'IDD-only activator') $OutDir -Force
# The reverse, run by `install.cmd /iddoff`: back to the emulated VGA. This is the RECOVERY path
# for a guest whose display broke after activation, so it must be on the medium even though a
# normal install never calls it - a user who needs it cannot download a newer package from a
# qube with no display.
Copy-Item (Need (Join-Path $RepoRoot 'guest\deactivate-idd.ps1') 'IDD deactivator/recovery') $OutDir -Force
# Re-arms the inbox ATA/AHCI drivers as boot-start before the MSI swaps the PV disk driver.
# The upgrade moves the boot disk off the PV path for one boot; without a boot-start inbox
# driver that boot is 0x7B (forum 42717 post 27).
Copy-Item (Need (Join-Path $RepoRoot 'guest\rearm-inbox-disk-controllers.ps1') 'inbox storage re-arm') $OutDir -Force
# --- STOCK-SHAPE COMPATIBILITY -----------------------------------------------------------
# Everything that installs Qubes Windows Tools automatically looks for the shape the vendor
# has always shipped: ONE installer at the root of the ISO matching `qubes-tools-*.exe`, run
# with /passive. qvm-create-windows-qube's tools/auto-qwt/install-qwt.bat is exactly that
# glob. Against our installer TREE it matches nothing, raises no error, and the qube finishes
# provisioning with no tools installed at all (forum 42717 post 27).
# So ship a file with that name whose only job is to start install.cmd. Patching anybody
# else's checkout then stops being necessary for the common case.
if ($BootstrapExe -and (Test-Path -LiteralPath $BootstrapExe)) {
    Copy-Item (Resolve-Path -LiteralPath $BootstrapExe).Path (Join-Path $OutDir "qubes-tools-$ngVersion.exe") -Force
    Write-Host "stock-shape entry point: qubes-tools-$ngVersion.exe"
} else {
    # Not fatal - the package installs fine by hand without it - but it silently removes the
    # compatibility this block exists for, so say so at build time rather than in a bug report.
    Write-Warning 'no qwt-bootstrap.exe supplied: this package will NOT be found by qvm-create-windows-qube (its glob wants qubes-tools-*.exe at the root)'
}

# Windows Update agent, deployed by `install.cmd /updatesonly`: the deploy script places the
# relay, places the agent, and registers the scheduled scan that reports update availability to
# dom0. The scripts are staged from guest/ (single source of truth).
# vmupdate-shim.ps1 + VMExec.ps1 + qubes-posix-cat.exe are what make dom0's STOCK qubes-vm-update
# (and therefore the Qubes Update GUI) able to drive this guest: dom0 injects a Python agent and
# runs it, which Windows cannot do, so we answer the same command shapes and run our updater.
foreach ($u in 'install-updater-agent.ps1', 'qubes-windows-update.ps1', 'wu-update.ps1',
               'vmupdate-shim.ps1', 'VMExec.ps1', 'ensure-autologon.ps1',
               # the five task-definition XMLs install-updater-agent.ps1 reads from its own directory (issue 5)
               'install-updater-agent.scan-task.xml', 'install-updater-agent.hint-task.xml',
               'install-updater-agent.run-task.xml', 'install-updater-agent.autologon-guard-task.xml',
               'install-updater-agent.relay-task.xml') {
    Copy-Item (Need (Join-Path $RepoRoot "guest\$u") "updater agent payload ($u)") $OutDir -Force
}
# THE GUEST'S C# TOOLS SHIP BUILT AND SIGNED (qwt-full's updater-bins), at the root beside the two scripts that place
# them: install-updater-agent.ps1 (the relay, cat) and pvnic-selfprime.ps1 (the PV NIC applier). The guest compiled
# them with its in-box csc until 2026-12-07, unsigned and so uncacheable (findings/issues.md UNSIGNEDNOCACHEWIN10).
$updaterBins = Join-Path $MsiArtifact 'updater-bins'
foreach ($u in 'qubes-updates-relay.exe', 'qubes-posix-cat.exe', 'qwtng-netsetup.exe') {
    Copy-Item (Need (Join-Path $updaterBins $u) "signed guest tool from the qwt-full artifact ($u)") $OutDir -Force
}

# The Start Menu app-menu entry (docs/ADR-windows.md 7.4): stage 2 runs this to write the opener and the
# all-users 'Start Menu.lnk' that qubes.GetAppMenus reports to dom0.
Copy-Item (Need (Join-Path $RepoRoot 'guest\install-start-shortcut.ps1') 'Start Menu app-menu entry') $OutDir -Force
Copy-Item (Need (Join-Path $RepoRoot 'guest\install-start-shortcut.open-start-menu.vbs') 'Start Menu opener VBScript') $OutDir -Force

# Netvm-free PV NIC priming: the installer (Install-QwtImproved.ps1) seeds this on TEMPLATES only
# (default ON), reading the qube class LIVE from qubesdb. So pvnic-selfprime.ps1 must be on the
# medium. qubesdb-read.ps1 is the canonical reliable-read helper (a guest diagnostic; the
# installer and updater carry inline mirrors of it). health-check.ps1 is the guest self-check.
# reboot-dialog-watch.ps1 and qwt-state.ps1 added 2026-08-29. Both are ACCEPTANCE INSTRUMENTS and
# an instrument that does not reach the guest measures nothing:
#   * reboot-dialog-watch.ps1 is the only thing that watches for a premature reboot prompt. Until
#     now "no dialog appeared" was unfalsifiable - nothing ever looked - which is how a suppressor
#     race got asserted and then retracted (f530d2c). It must be ON THE MEDIUM because it has to be
#     running BEFORE and ACROSS the install, including on a guest that a push cannot reach mid-run.
#   * qwt-state.ps1 reads the precondition through the same signals the installer branches on. It
#     ships so the state can be read without a working push path, e.g. after a failed install.
foreach ($g in 'pvnic-selfprime.ps1', 'qubesdb-read.ps1', 'health-check.ps1',
               'reboot-dialog-watch.ps1', 'qwt-state.ps1',
               'qwt-notify-error.ps1',     # secondary error route helper (docs/DESIGN-error-notify.md);
                                           # dot-sourced by activate-idd.ps1 / deactivate-idd.ps1 from $PSScriptRoot
               'wininet-machine-proxy.ps1', # a template's machine WinINet proxy: dot-sourced by install-updater-agent.ps1
                                           # (step 9b) from here, and copied beside qubes-windows-update.ps1 in bin
               'purge-rollback.ps1',       # the end of every dom0-started update pass (ADR-updater 20): copied beside
                                           # qubes-windows-update.ps1 in bin by install-updater-agent.ps1
               'repair-aliases.ps1',       # app execution aliases MoveUsers made directories: run at the finish step
               'qwt-report-death.ps1') {   # the ONE death reporter (docs/ADR-supervision.md 3): the installer
                                           # copies it and qwt-notify-error.ps1 into bin and registers the
                                           # event-triggered QwtDeathReporter task on it (Register-QwtDeathReporter)
    Copy-Item (Need (Join-Path $RepoRoot "guest\$g") "guest payload ($g)") $OutDir -Force
}
# THE POWERSHELL LOG SINK at the payload root as well (docs/ADR-logging.md, Decision 2026-11-01): the
# scripts that write into the one log directory dot-source it from beside themselves, so it must sit
# beside the ones that run from here (activate-idd, deactivate-idd, ensure-autologon, quiet-desktop),
# and the installers copy it from here next to every script they place in bin or the rpc directory -
# a script without it exits 1. The same file the rpc sweep above stages into rpc\qubes-rpc-services.
Copy-Item (Need (Join-Path $rpcSrcDir 'log.ps1') 'PowerShell log sink (core-agent log.ps1)') $OutDir -Force

# --- the generated keyboard layouts (Install-QwtImproved.ps1 step 'kbdlayouts') ----------
# Every DLL layouts.tsv lists must be there: the gui-agent's map names each KLID, and a missing one would leave that
# dom0 layout unswitched on the guest with nothing failing at build time.
$kbdOut = New-Item -ItemType Directory -Force (Join-Path $OutDir 'kbdlayouts')
$kbdTsv = Need (Join-Path $KbdArtifact 'layouts.tsv') 'generated keyboard layouts list (kbdlayouts artifact layouts.tsv)'
Copy-Item $kbdTsv $kbdOut -Force
$kbdFiles = @(Get-Content -LiteralPath $kbdTsv -Encoding UTF8 | Where-Object { $_ -and -not $_.StartsWith('#') } | ForEach-Object { ($_ -split "`t")[4] })
if (-not $kbdFiles.Count) { throw "the kbdlayouts artifact lists no layouts ($kbdTsv)" }
foreach ($f in $kbdFiles) { Copy-Item (Need (Join-Path $KbdArtifact $f) "generated keyboard layout $f") $kbdOut -Force }
Write-Host "staged $($kbdFiles.Count) generated keyboard layouts"

# --- the MSI ---------------------------------------------------------------------------
$msiSrc = Join-Path $MsiArtifact 'installer.msi'
if (-not (Test-Path -LiteralPath $msiSrc)) { throw "installer.msi missing from the qwt-full artifact ($MsiArtifact)" }
Copy-Item $msiSrc (Join-Path $OutDir 'msi') -Force
$msiHash = (Get-FileHash -LiteralPath (Join-Path $OutDir 'msi\installer.msi') -Algorithm SHA256).Hash.ToLowerInvariant()
# The MSI we ship must be the MSI the qwt-full manifest describes, or the provenance we
# print is provenance for a different file.
if ($um.files -and ($um.files.PSObject.Properties.Name -contains 'installer.msi')) {
    $claimed = ([string]$um.files.'installer.msi').ToLowerInvariant()
    if ($claimed -ne $msiHash) {
        throw "installer.msi sha256 $msiHash does not match the qwt-full manifest ($claimed)"
    }
    Write-Host "installer.msi sha256 $msiHash matches the qwt-full manifest"
} else {
    throw "qwt-full MANIFEST.json does not record installer.msi's sha256 - cannot corroborate the payload"
}

# --- VC++ runtime ----------------------------------------------------------------------
Copy-Item $VcRedist (Join-Path $OutDir 'msi\vc_redist.x64.exe') -Force

# --- certificates ----------------------------------------------------------------------
$itl = @(Get-ChildItem -LiteralPath $vendorCerts -Filter 'SigningCert*.cer')
if ($itl.Count -ne 6) { throw "expected 6 vendored ITL certs, found $($itl.Count)" }
$itl | ForEach-Object { Copy-Item $_.FullName (Join-Path $OutDir 'certs') -Force }

# Our throwaway CI signing cert: without it in Root/TrustedPublisher the guest will not
# load our test-signed gui-agent.exe. qwt-full exports it next to the binaries.
$ourCert = Join-Path $MsiArtifact 'sign.crt'
if (-not (Test-Path -LiteralPath $ourCert)) {
    throw "sign.crt missing from the qwt-full artifact - the guest could not trust our test-signed binaries"
}
Copy-Item $ourCert (Join-Path $OutDir 'certs\qwt-improved-testsign.cer') -Force

# --- reference binaries (never installed by the script; the MSI carries them) -----------
$refHashes = [ordered]@{}
foreach ($f in 'gui-agent.exe', 'gui-watchdog.exe') {
    $src = Join-Path $MsiArtifact $f
    if (-not (Test-Path -LiteralPath $src)) { throw "$f missing from the qwt-full artifact" }
    Copy-Item $src (Join-Path $OutDir 'reference') -Force
    $h = (Get-FileHash -LiteralPath $src -Algorithm SHA256).Hash.ToLowerInvariant()
    # qwt-full recorded the hash of the binary it staged INTO the MSI. If the loose copy
    # beside it disagrees, the reference hash we publish - and that the guest installer
    # checks the installed agent against - would be for a different binary than the MSI
    # actually carries. That must fail here.
    $key = "agent-bins/$f"
    if ($um.files.PSObject.Properties.Name -contains $key) {
        $claimedBin = ([string]$um.files.$key).ToLowerInvariant()
        if ($claimedBin -ne $h) {
            throw "$f sha256 $h disagrees with the qwt-full manifest ($claimedBin)"
        }
    } else {
        throw "qwt-full MANIFEST.json does not record $key - cannot corroborate the agent binary"
    }
    $refHashes[$f] = $h
}
Set-Content -LiteralPath (Join-Path $OutDir 'reference\README.txt') -Encoding ASCII -Value @(
    'These are the exact gui-agent.exe / gui-watchdog.exe bytes embedded in ..\msi\installer.msi.',
    'The installer NEVER copies them anywhere - they are here so you can compare hashes offline,',
    'or hand-swap a binary while debugging. Installing QWT is what puts them on the system.'
)

# --- IddCx driver (optional) ------------------------------------------------------------
$iddIncluded = $false
$iddFiles = @()
if ($IddArtifact -and (Test-Path -LiteralPath $IddArtifact)) {
    $IddArtifact = (Resolve-Path -LiteralPath $IddArtifact).Path
    # Driver-package members plus devcon.exe, which the /idd activation path uses to
    # create the root-enumerated device (devcon install root\iddsampledriver). Console
    # probes from the build job are not part of an installable payload and must not end
    # up in the directory pnputil is pointed at.
    $wanted = @(Get-ChildItem -LiteralPath $IddArtifact -File |
                Where-Object { (@('.inf', '.cat', '.dll') -contains $_.Extension.ToLowerInvariant()) -or
                               ($_.Name -ieq 'devcon.exe') })
    $inf = @($wanted | Where-Object { $_.Extension.ToLowerInvariant() -eq '.inf' })
    if ($inf.Count -ne 1) { throw "expected exactly 1 .inf in the driver artifact, found $($inf.Count)" }
    if (-not @($wanted | Where-Object { $_.Name -ieq 'devcon.exe' })) {
        throw 'devcon.exe missing from the driver artifact - install.cmd /idd ACTIVATES the driver with it and would fail on the guest'
    }
    $wanted | ForEach-Object { Copy-Item $_.FullName (Join-Path $OutDir 'idd-driver') -Force }
    $iddFiles = @($wanted | ForEach-Object { $_.Name })
    $iddIncluded = $true
    Write-Host "idd-driver: $($iddFiles -join ', ')"
} else {

    Write-Warning 'no IddCx driver artifact supplied; idd-driver/ will carry a placeholder and /idd will refuse'
    Set-Content -LiteralPath (Join-Path $OutDir 'idd-driver\NOT-INCLUDED.txt') -Encoding ASCII `
        -Value 'The IddCx driver was not built for this package. install.cmd /idd will fail loudly.'
}

# --- PV network fix (xenvif) ---------------------------------------------------------
# SHIPPED BY DEFAULT. QWT 4.2.2's xenvif tops out at VIF REV_09000004 while its own
# xennet requires REV_09000005, so the NET child never binds and the guest runs on the
# emulated Realtek. Built from xenbits master (rev 5, via 4608bc1 "Use UNPLUG v3").
if ($PvArtifact -and (Test-Path $PvArtifact)) {
    $pvWanted = @(Get-ChildItem $PvArtifact -Recurse -Include xenvif.sys,xenvif.inf,xenvif.cat,xenvif-signer.cer)
    foreach ($f in 'xenvif.sys','xenvif.inf','xenvif.cat','xenvif-signer.cer') {
        if (-not ($pvWanted.Name -contains $f)) {
            throw "PV artifact is missing $f - the installer would leave PV networking on the emulated NIC"
        }
    }
    $pvWanted | ForEach-Object { Copy-Item $_.FullName (Join-Path $OutDir 'pv-drivers') -Force }
    Write-Host "pv-drivers: $($pvWanted.Name -join ', ')"
} else {
    Write-Warning 'no PV artifact supplied; pv-drivers/ empty and PV networking will stay on the emulated NIC'
}

# --- PV console (xencons) ------------------------------------------------------------
# DIAGNOSTIC, not a feature. Nothing in QWT binds to xencons; it is here so a wedged guest
# still has one channel out. The wedge signature measured twice on 2026-08-29 is "guest
# Running and burning CPU, qrexec dead, zero windows, nothing in the event log" - every
# instrument we own runs through something that is already dead by then. A PV console is
# read from dom0 with `xl console` and needs none of them.
#
# HONEST LIMIT: if the guest is deadlocked at high IRQL (the Xen HVM IPI/TLB-shootdown class
# proven from two NMI dumps) the console may be silent too. This is the instrument for the
# observed "alive but unreachable" class, not a guaranteed window into every hang.
#
# NOT fatal when absent, unlike xenvif: a missing xenvif means the guest silently runs on the
# emulated NIC, which is a functional regression. A missing xencons costs a diagnostic only.
if ($ConsArtifact -and (Test-Path $ConsArtifact)) {
    $consNames = 'xencons.sys','xencons.inf','xencons.cat','xencons-signer.cer',
                 'xencons_monitor.exe','xencons_tty.exe','qubes-console-tty.exe'
    $consWanted = @(Get-ChildItem $ConsArtifact -Recurse -Include $consNames)
    # The INF's [monitor_copyfiles]/[tty_copyfiles] sections reference the two exes, so a
    # package carrying the .sys without them installs a driver whose userspace half is
    # missing. Demand the whole set or ship none of it - a half-staged console is worse than
    # no console, because it looks present and reports nothing.
    foreach ($f in $consNames) {
        if (-not ($consWanted.Name -contains $f)) {
            throw "xencons artifact is missing $f - refusing to stage a half-complete PV console"
        }
    }
    $consWanted | ForEach-Object { Copy-Item $_.FullName (Join-Path $OutDir 'pv-drivers') -Force }
    Write-Host "pv-drivers (console): $($consWanted.Name -join ', ')"
} else {
    Write-Warning 'no xencons artifact supplied; DEV_CONS stays at CM code 28 and a wedged guest keeps no out-of-band channel'
}

# ------------------------------------------------ MSI feature list: GENERATED, never typed
# Install-QwtImproved.ps1 owns $script:MsiFeatureTable (feature -> opt-out switch) and builds
# ADDLOCAL from it; install.cmd owns the switch names a user actually types. Both are read here
# from the SAME files this package ships, so the manifest can only describe what the shipped code
# does. It used to be free text and drifted: for weeks it claimed PvDriversDisk and MoveUsers were
# never installed and the IDD was opt-in while the installer shipped all three by default - so a
# 0x7B / profile-on-root triage read the opposite of what had been done to the guest from the
# package's own hash-verified record. Every mismatch below THROWS: a manifest this build cannot
# derive from the source is not shipped.
function Get-InstallerFeatureTable {
    param([Parameter(Mandatory)][string]$InstallerPath)
    $tokens = $null; $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($InstallerPath, [ref]$tokens, [ref]$parseErrors)
    if ($parseErrors -and $parseErrors.Count) { throw "cannot parse ${InstallerPath}: $($parseErrors[0].Message)" }
    $assign = $ast.Find({ param($n)
        $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and
        $n.Left.Extent.Text -eq '$script:MsiFeatureTable' }, $true)
    if (-not $assign) { throw 'Install-QwtImproved.ps1 no longer assigns $script:MsiFeatureTable - MANIFEST.json installs.msi_features is generated from it' }
    # SafeGetValue evaluates constant literals only (array of hashtables of strings here) and
    # throws on anything executable, which is the point: the table is data, read as data.
    # Right is a PipelineAst under Windows PowerShell 5.1 and a bare CommandExpressionAst under
    # PowerShell 7 - the CI runner has used both. Accept either, refuse anything else.
    $rhs = $assign.Right
    $expr = $null
    if ($rhs -is [System.Management.Automation.Language.PipelineAst]) { $expr = $rhs.GetPureExpression() }
    elseif ($rhs -is [System.Management.Automation.Language.CommandExpressionAst]) { $expr = $rhs.Expression }
    if (-not $expr) { throw '$script:MsiFeatureTable must be assigned a plain literal (no pipeline)' }
    $rows = @($expr.SafeGetValue())
    if ($rows.Count -lt 3) { throw "`$script:MsiFeatureTable has only $($rows.Count) rows - implausible (the three always-on features alone are 3)" }
    # The opt-out switches must be real parameters of the installer, or stage 2's lookup of them
    # (-ErrorAction Stop) fails every install of this package.
    $params = @($ast.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
    $out = @()
    foreach ($r in $rows) {
        if (-not ($r -is [hashtable]) -or -not $r.ContainsKey('Feature') -or -not $r.ContainsKey('OptOut')) {
            throw "`$script:MsiFeatureTable row is not @{ Feature=..; OptOut=.. }: $($r | ConvertTo-Json -Compress)"
        }
        $feature = [string]$r.Feature; $optOut = [string]$r.OptOut
        if (-not $feature) { throw '$script:MsiFeatureTable row with an empty Feature' }
        if ($optOut -and ($params -notcontains $optOut)) {
            throw "`$script:MsiFeatureTable names opt-out switch '$optOut' for $feature, but Install-QwtImproved.ps1 has no such parameter"
        }
        $out += [pscustomobject]@{ Feature = $feature; OptOut = $optOut }
    }
    return $out
}

function Get-InstallCmdSwitchMap {
    # install.cmd parse-loop lines of the shape:  if /i "%~1"=="/nonet"  ( set "PSARGS=!PSARGS! -NoPvNetwork" ...
    # -> @{ NoPvNetwork = '/nonet' }. The shape is the contract; if the loop is rewritten this parse
    # finds too few entries and the build fails here rather than shipping a wrong manifest.
    param([Parameter(Mandatory)][string]$CmdPath)
    $text = Get-Content -LiteralPath $CmdPath -Raw
    $map = @{}
    foreach ($m in [regex]::Matches($text, '(?im)^if /i "%~1"=="(/[a-z]+)"\s*\(\s*set "PSARGS=!PSARGS! -(\w+)"')) {
        $map[$m.Groups[2].Value] = $m.Groups[1].Value
    }
    if ($map.Count -lt 5) { throw "install.cmd switch map parsed only $($map.Count) entries - its parse loop changed shape; update Get-InstallCmdSwitchMap in make-setup.ps1" }
    return $map
}

$featureRows = Get-InstallerFeatureTable -InstallerPath (Join-Path $setupSrc 'Install-QwtImproved.ps1')
$switchFor   = Get-InstallCmdSwitchMap  -CmdPath      (Join-Path $setupSrc 'install.cmd')
$msiFeatures = @()
foreach ($row in $featureRows) {
    if (-not $row.OptOut) { $msiFeatures += $row.Feature; continue }
    if ($switchFor.ContainsKey($row.OptOut)) {
        $msiFeatures += "$($row.Feature) (unless $($switchFor[$row.OptOut]))"
    } else {
        $msiFeatures += "$($row.Feature) (unless -$($row.OptOut) is passed to Install-QwtImproved.ps1; install.cmd has no switch for it)"
    }
}
Write-Host ("msi_features (from the installer's feature table): " + ($msiFeatures -join ', '))

# ------------------------------------------------------------------------------ manifest
$outFull = (Resolve-Path -LiteralPath $OutDir).Path

function RelPath { param([string]$Full) return ($Full.Substring($outFull.Length + 1) -replace '\\', '/') }

$files = [ordered]@{}
Get-ChildItem -LiteralPath $outFull -Recurse -File | Sort-Object FullName | ForEach-Object {
    $files[(RelPath $_.FullName)] = [ordered]@{
        size    = $_.Length
        sha256  = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
        version = $_.VersionInfo.FileVersion
    }
}

# MISSING DATA FAILS, AT BUILD TIME. Emitting a null build_rev would produce a package the verifier
# can only accept in --legacy mode - i.e. one whose version gates are unprovable - and it would look
# like a normal package while doing it. In CI the revision is mandatory; locally it is not, because a
# local make-setup run is not a release.
if ($env:GITHUB_ACTIONS -eq 'true' -and [string]::IsNullOrWhiteSpace($env:QWTNG_BUILD_REV)) {
    throw ('QWTNG_BUILD_REV is unset in CI: the package would declare no build_rev and every ' +
           'per-component version gate would be unprovable. Export it from the release-package ' +
           'run number in this job (see packaging/version-stamp/README.md).')
}

$manifest = [ordered]@{
    package         = 'qwt-improved-setup'
    package_kind    = 'full-installer'
    package_version = $version
    description     = 'QWT-NG 4.3 full install for a clean Windows guest: the upstream QWT 4.2.2 WiX MSI rebuilt from source with our gui-agent, plus certs, VC++ runtime and a two-stage install script. Not an overlay.'
    targets_qwt_version = $baseQwt
    # WHAT EVERY OURS BINARY IN THIS PACKAGE WAS STAMPED WITH (packaging/version-stamp).
    # package_version alone cannot identify a package: it is <release>+agent.<agentsha>, so two
    # builds from different driver-repo commits read IDENTICALLY when the agent sha did not move -
    # which is exactly how a stale 4.3.21 asset directory nearly shipped on 2026-09-09. The pair
    # below is what tools/verify-release-package.sh asserts each shipped PE's FILEVERSION against;
    # without them it can only run in --legacy mode, where the version gates are unprovable by
    # construction. build_rev must equal ci.run_number - the verifier fails
    # BUILD_REV_RUN_NUMBER_MISMATCH otherwise, which is what catches a package stamped 0 because
    # QWTNG_BUILD_REV was not plumbed into some job.
    release_version = $version.Split('+')[0]
    build_rev       = $env:QWTNG_BUILD_REV
    built_utc       = (Get-Date).ToUniversalTime().ToString('o')
    source = [ordered]@{
        driver_repo_commit         = $repoSha
        agent_commit               = $agentSha
        # WHICH core-agent PRODUCED THE SHIPPED core-agent BINARIES. qwt-full has always recorded
        # this in its own manifest and make-setup never propagated it, so the package could not say
        # which core-agent built the qrexec-agent.exe inside it - and that is where 4.3.21's qrexec
        # P1 fix lives. agent_commit is a DIFFERENT submodule and cannot answer for it.
        core_agent_commit          = $coreAgentSha
        winutils_commit            = $winutilsSha
        agent_describe             = $agentDesc
        agent_upstream             = 'https://github.com/QubesOS/qubes-gui-agent-windows'
        installer_upstream_commit  = $um.installer_sha
        installer_upstream         = 'https://github.com/QubesOS/qubes-installer-qubes-os-windows-tools'
        stock_msi_sha256           = $um.stock_msi_sha256
    }
    ci = [ordered]@{
        workflow    = $env:GITHUB_WORKFLOW
        run_id      = $env:GITHUB_RUN_ID
        run_number  = $env:GITHUB_RUN_NUMBER
        run_attempt = $env:GITHUB_RUN_ATTEMPT
        repository  = $env:GITHUB_REPOSITORY
        ref         = $env:GITHUB_REF
        sha         = $env:GITHUB_SHA
    }
    # msi_features is GENERATED from Install-QwtImproved.ps1's $script:MsiFeatureTable and
    # install.cmd's switch table (see Get-InstallerFeatureTable above) - the very lists the code
    # installs from - after the hand-typed version drifted for weeks. `also` and `never_installs`
    # remain prose describing the installer's other default blocks (the default-on IDD block, the
    # autologon arming, the updater deploy); change those defaults -> change these lines.
    installs = [ordered]@{
        msi_features   = $msiFeatures
        also           = @('6 self-signed "Qubes Windows Tools" certs (upstream QWT signs with these; they are trusted only because they are installed here) + our test cert, into Root and TrustedPublisher',
                           'VC++ 2015-2022 x64 runtime',
                           'bcdedit /set testsigning on',
                           'gui-agent registry defaults: SeamlessMode=1, DisableCursor=1, LogDir',
                           'OUR qubes-rpc handler scripts + service definitions over the stock MSI copies (payload rpc\, stock kept as *.qwt-stock); fork qrexec binaries from payload bin\ when built',
                           'idd-driver/ (unless /noidd): the IddCx driver is installed AND ACTIVATED by default - the IDD becomes the display and the emulated VGA adapter is disabled; non-fatal, a failed activation leaves the guest on the Basic Display Adapter',
                           'autologon (unless /noautologon): set-autologon.ps1 validates the credentials and stores the password as an LSA secret',
                           'Windows Update agent (unless /noupdates): reports availability via qubes.NotifyUpdates, answers dom0 qubes-vm-update so the Qubes Update GUI can drive the qube, and sets NoAutoUpdate=1 - dom0 owns installs')
    }
    never_installs = @('reference/',
                       'any WDDM/video driver other than our IddCx driver (QWT 4.2.2 itself has none)',
                       'the dom0-side resize service')
    idd_driver_included = $iddIncluded
    idd_driver_files    = $iddFiles
    reference_binaries  = $refHashes
    files               = $files
}
$manifest | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $OutDir 'MANIFEST.json') -Encoding UTF8

# --------------------------------------------------------------------------- SHA256SUMS
# Covers MANIFEST.json too, and is what Install-QwtImproved.ps1 verifies against.
$sums = Get-ChildItem -LiteralPath $outFull -Recurse -File |
    Where-Object { $_.Name -ne 'SHA256SUMS.txt' } |
    Sort-Object FullName |
    ForEach-Object { '{0}  {1}' -f (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash.ToLowerInvariant(), (RelPath $_.FullName) }
$sums | Set-Content -LiteralPath (Join-Path $OutDir 'SHA256SUMS.txt') -Encoding ASCII

Write-Host "Staged $version in $outFull"
Get-ChildItem -LiteralPath $outFull -Recurse -File | ForEach-Object { RelPath $_.FullName } | Sort-Object
