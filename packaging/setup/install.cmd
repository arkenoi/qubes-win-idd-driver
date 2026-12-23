@echo off
REM ===========================================================================
REM  Qubes Windows Tools (improved GUI agent) - installer entry point.
REM  Run this ELEVATED on a clean Windows guest. It self-elevates if you
REM  double-click it.
REM
REM  Usage:
REM     install.cmd              two stages, you restart the qube between them. Opens the SETUP WINDOW
REM                              (Setup-Gui.ps1): the options, then each step explained with its progress.
REM                              With switches (other than /auto) the window opens straight on the progress.
REM     install.cmd /console     the same install in this console window, without the setup window
REM     install.cmd /nodefender  switch Microsoft Defender's real-time protection off, verified by effect.
REM                              Refused (before anything changes) while Tamper Protection is on - Windows
REM                              ignores the change then. Nothing to do where Defender is not running (tiny11sc).
REM     Every install switches DiagTrack (telemetry) off, blocks the Start menu's and Search's network,
REM     and switches the touch keyboard, handwriting and voice typing off.
REM     install.cmd /telemetry   keep DiagTrack, the uploaders and the usage-reporting tasks as Windows has them.
REM     install.cmd /startmenuweb  leave Start and Search their network and their web (Bing) results.
REM     install.cmd /disablestartmenu  switch the Start menu off and publish no Start entry to dom0.
REM     install.cmd /inputpanel  keep the touch keyboard, handwriting and voice typing.
REM     These four are recorded and hold for later installs that do not repeat them.
REM     install.cmd /defaultprivacy  forget the recorded ones: only the switches of this run apply.
REM     install.cmd /auto        unattended: at each stage transition the guest POWERS OFF (not
REM                              reboots) and the caller starts the qube again to continue. On
REM                              Qubes a guest-initiated restart destroys the domain anyway
REM                              (on_reboot=destroy), so this is the reliable form of that - the
REM                              next start is always a fresh domain with the PV bus bound. The
REM                              provisioning caller (qvm-create-windows-qube, or the test harness)
REM                              starts the qube; a bare guest just goes Halted after each stage.
REM     (the Qubes IddCx display driver is installed AND ACTIVATED BY DEFAULT -
REM      it becomes the display, the emulated VGA adapter is disabled.
REM      /idd is accepted but redundant; /noidd opts out.)
REM     install.cmd /reboot      take the guest down when the install finishes as well (with
REM                              /auto this is a POWER-OFF, so the caller starts the qube once
REM                              more to reach the finished state). The install costs ONE guest
REM                              power-off on its own; the PV drivers take over from the emulated
REM                              disk/NIC at the qube's next start either way. Use this if you
REM                              want the PV-bound end state immediately rather than one boot later.
REM     install.cmd /noidd       do NOT activate the IddCx driver: leave the guest on the
REM                              emulated Basic Display Adapter. The driver files still ship,
REM                              nothing touches the driver store, the VGA adapter is left
REM                              enabled. Use this if the IDD misbehaves on your hardware -
REM                              you lose arbitrary/dom0-following resolutions, everything
REM                              else works. See the IddCx section of README.txt.
REM     install.cmd /iddonly     add/activate the IddCx driver on a guest that ALREADY has
REM                              QWT installed, WITHOUT re-running the MSI - no version gate,
REM                              no PV-disk 0x7B gate. Use this to add IDD to an install that
REM                              predates IDD-by-default. Reboots when done.
REM     install.cmd /iddoff      the reverse of /iddonly, and the RECOVERY path: re-enable the
REM                              emulated VGA adapter and remove the IDD device on a guest that
REM                              already has it, without touching QWT. Reboots when done.
REM     install.cmd /updatesonly deploy the Windows Update agent on a guest that ALREADY has
REM                              QWT: compiles the relay, places the agent, and registers the
REM                              scheduled scan that reports update availability to dom0. No MSI.
REM                              (A NORMAL install already does this - /updatesonly is for
REM                               retrofitting a guest installed before it was default.)
REM     install.cmd /noupdates   skip the Windows Update agent. Updates are dom0-owned in this
REM                              model - without the agent the qube reports no updates and the
REM                              Qubes Update GUI cannot update it. See README.txt.
REM     install.cmd /nonet       omit the PV network drivers (see README.txt)
REM     install.cmd /nodisk      omit the PV disk drivers (diagnostic only)
REM     install.cmd /autologon:PW  arm Windows autologon with this password, unattended. Without
REM                              any switch the installer PROMPTS for it (and falls back to an
REM                              empty password, correct for an account that has none). This is
REM                              not optional polish: a guest that does not log itself in has no
REM                              qrexec session for dom0 to use, and in seamless mode its window
REM                              stays completely empty because the Windows sign-in screen is
REM                              never displayed. See README.txt.
REM     install.cmd /noautologon do NOT touch autologon. Only sensible if you have arranged it
REM                              yourself, or you accept logging in through the windowed desktop.
REM     install.cmd /noapptweaks skip the app HW-accel pre-tweak (registry
REM                              policies making Office/browsers/Slack render
REM                              in software - see README.txt)
REM     install.cmd /acceptpvdiskupgrade
REM                              ACCEPTED BUT IGNORED since 4.3.2. It used to force the
REM                              removal of an installed QWT when the boot disk is on the
REM                              PV disk path. That leaves the guest with NO boot disk -
REM                              the PV drivers unplug the emulated one - and it bugchecks
REM                              0x7B with no recovery available from inside the guest.
REM                              Install a version-bumped package instead: it upgrades in
REM                              place and never removes the PV disk driver.
REM  Flags combine:  install.cmd /auto /nonet
REM
REM  Read README.txt first - in particular the NETWORKING and TEST-SIGNING
REM  sections. Everything is logged to C:\qwt-improved-install.log.
REM ===========================================================================
setlocal EnableDelayedExpansion

set "HERE=%~dp0"
REM %~dp0 ends with a backslash, and PowerShell's argument parser reads the resulting
REM  -Root "C:\path\"  as an ESCAPED QUOTE: the script receives  C:\path"  and dies with
REM "Illegal characters in path". That is why /iddonly failed in the field with a raw
REM PowerShell error (forum 42717 post 35: the guest log shows -Root as  C:\qwtc" ).
REM HEREQ is the same directory WITHOUT the trailing backslash - use it for every value
REM passed INTO a script; -File "%HERE%name.ps1" is unaffected because a name follows.
set "HEREQ=%HERE:~0,-1%"
REM --- Gate 0, docs/RELEASE-TESTING-PROTOCOL.md: SAY WHO WE ARE, first line, always ------
REM Forum 42717 post 64 showed `-FilePath 'C:\iddoff'`. That IS a shipped-4.3.2 defect (see the
REM SELF capture below) - my first reading, that he must be running a stale copy, was wrong and is
REM retracted. It took an experiment to settle, because this script never printed its own identity:
REM a report we cannot attribute costs a round trip with the reporter every time, and last time it
REM cost him a wrong verdict of user error. The medium path is printed for the same reason.
set "QWTVER=unknown"
if exist "%HERE%MANIFEST.json" (
  for /f "usebackq delims=" %%v in (`powershell -NoProfile -ExecutionPolicy Bypass -Command ^
    "try{$m=Get-Content -Raw -LiteralPath '%HEREQ%\MANIFEST.json'|ConvertFrom-Json;'{0} agent {1}' -f $m.package_version,$m.source.agent_commit.Substring(0,12)}catch{'MANIFEST unreadable'}"`) do set "QWTVER=%%v"
)
echo QWT-NG installer: %QWTVER%
echo Running from:     %HEREQ%
if "%QWTVER%"=="unknown" (
  echo.
  echo WARNING: no MANIFEST.json beside this script. This directory is not a complete
  echo          install medium - it may be a partial or STALE copy from an older release,
  echo          in which case the switches below may not behave as this version documents.
  echo          Extract the release archive to an EMPTY directory, or run from the ISO.
  echo.
)

REM Capture the ORIGINAL argument line before parsing consumes it: the UAC relaunch
REM below has to hand the same flags to the elevated copy of this script.
set "RAWARGS=%*"
REM ...and the script's OWN path, for the same reason and a sharper one. Bare `shift` in the parse
REM loop below starts at argument ZERO, so it overwrites %0 with %1: after `/iddoff` is consumed,
REM %0 IS "/iddoff", and %~f0 hands it to the Win32 path normaliser, where a leading separator
REM means "root of the current drive" -> C:\iddoff. That is forum 42717 post 64 verbatim, and post
REM 35's D:\idd from the ISO. Reproduced on a guest: with a switch, %~f0 = C:\iddoff; with none it
REM is correct - which is why double-click installs never showed it, and why RAWARGS looked right
REM while FilePath was destroyed. Read %SELF%, never %~f0, after this point.
set "SELF=%~f0"
set "PSARGS="
set "AUTO="
set "IDDONLY="
set "CONSOLE="
set "GUIRAN="
REM No switches at all = a person started this (double-click, or the bootstrap exe without /passive): the setup
REM window shows its options page first. Read before the parse loop consumes the arguments.
set "NOARGS="
if "%~1"=="" set "NOARGS=1"

:parse
if "%~1"=="" goto parsed
if /i "%~1"=="/auto"   ( set "PSARGS=!PSARGS! -Auto"            & set "AUTO=1" & shift & goto parse )
if /i "%~1"=="/idd"    ( set "PSARGS=!PSARGS! -InstallIddDriver" & shift & goto parse )
if /i "%~1"=="/noidd"  ( set "PSARGS=!PSARGS! -NoIddDriver"      & shift & goto parse )
if /i "%~1"=="/reboot" ( set "PSARGS=!PSARGS! -RebootAtEnd"     & shift & goto parse )
if /i "%~1"=="/nonet"  ( set "PSARGS=!PSARGS! -NoPvNetwork"      & shift & goto parse )
if /i "%~1"=="/nodisk" ( set "PSARGS=!PSARGS! -NoPvDisk"         & shift & goto parse )
if /i "%~1"=="/acceptpvdiskupgrade" ( set "PSARGS=!PSARGS! -AcceptPvDiskUpgrade" & shift & goto parse )
if /i "%~1"=="/noapptweaks" ( set "PSARGS=!PSARGS! -NoAppTweaks" & shift & goto parse )
if /i "%~1"=="/noupdates" ( set "PSARGS=!PSARGS! -NoUpdaterAgent" & shift & goto parse )
if /i "%~1"=="/nodefender" ( set "PSARGS=!PSARGS! -DisableDefender" & shift & goto parse )
if /i "%~1"=="/telemetry" ( set "PSARGS=!PSARGS! -KeepTelemetry" & shift & goto parse )
if /i "%~1"=="/startmenuweb" ( set "PSARGS=!PSARGS! -StartMenuWeb" & shift & goto parse )
if /i "%~1"=="/disablestartmenu" ( set "PSARGS=!PSARGS! -DisableStartMenu" & shift & goto parse )
if /i "%~1"=="/inputpanel" ( set "PSARGS=!PSARGS! -KeepInputPanel" & shift & goto parse )
if /i "%~1"=="/defaultprivacy" ( set "PSARGS=!PSARGS! -ClearPrivacyChoices" & shift & goto parse )
if /i "%~1"=="/console" ( set "CONSOLE=1" & shift & goto parse )
if /i "%~1"=="/iddonly" ( set "IDDONLY=1" & shift & goto parse )
if /i "%~1"=="/iddoff" ( set "IDDOFF=1" & shift & goto parse )
if /i "%~1"=="/updatesonly" ( set "UPDATESONLY=1" & shift & goto parse )
if /i "%~1"=="/noautologon" ( set "PSARGS=!PSARGS! -NoAutologon" & shift & goto parse )
REM  /autologon:<password> arms autologon unattended. Without it the installer prompts (or tries
REM  an empty password, which is right for an account that has none). A guest that cannot log
REM  itself in is unreachable over qrexec AND invisible in seamless mode.
set "ARG=%~1"
if /i "!ARG:~0,11!"=="/autologon:" (
  REM  substring compare, not echo|findstr: a password containing & | > must not break parsing
  set "ALPW=!ARG:*:=!"
  REM  THE PASSWORD NEVER RIDES ON powershell.exe's COMMAND LINE. It used to be an argv token
  REM  (-AutologonPassword "pw") of a process that lives for the whole stage - readable by any local
  REM  process through Win32_Process.CommandLine and written into process-creation audit records,
  REM  which is what set-autologon.ps1 stores it as an LSA secret to avoid. It goes through the
  REM  environment instead: QWT_AUTOLOGON_PW, inherited by the child, read once at its start and
  REM  scrubbed before it spawns anything. That also removes the quoting problem an argv token had:
  REM  a password containing a quote is carried intact here, so the old refusal of quoted passwords
  REM  is gone. (This caller's OWN command line still shows what was typed - that is the caller's,
  REM  e.g. the harness's, choice and cannot be hidden from here.)
  REM  An EMPTY password cannot be an environment variable (cmd cannot hold an empty one), and it is
  REM  not a secret: it is passed as a literal empty argument, exactly as before.
  if defined ALPW (
    set "QWT_AUTOLOGON_PW=!ALPW!"
    set "PSARGS=!PSARGS! -AutologonPasswordFromEnv"
  ) else (
    set "PSARGS=!PSARGS! -AutologonPassword """
  )
  shift & goto parse
)
if /i "%~1"=="/autologon" ( shift & goto parse )
echo Unknown option: %~1
echo Valid options: /auto /console /idd /noidd /reboot /iddonly /iddoff /updatesonly /noupdates /nodefender /telemetry /startmenuweb /disablestartmenu /inputpanel /defaultprivacy /nonet /nodisk /acceptpvdiskupgrade /noapptweaks /autologon[:pw] /noautologon
exit /b 87
:parsed

REM --- elevation check; relaunch through UAC if needed -----------------------
REM TEST HOOK (docs/RELEASE-TESTING-PROTOCOL.md Gate 2, mandatory non-elevated row). Every rig sets
REM EnableLUA=0 so that `net session` below always succeeds and this whole block is UNREACHABLE on
REM our hardware - which is exactly how the %~f0 defect shipped in three releases and was reported
REM twice from the field. With QWT_ELEVATE_DRYRUN=1 the probe is skipped and the relaunch is PRINTED
REM instead of run, so the row can be asserted on a UAC-off guest. Inert unless that variable is set.
if defined QWT_ELEVATE_DRYRUN goto notelevated
REM fltmc, not `net session`: `net session` needs the Server service (LanmanServer). On an image with
REM it disabled it fails (errorlevel 2) in an ELEVATED console too, so the script relaunched itself
REM through RunAs, the child failed the same probe and relaunched again - with UAC off an unbounded
REM chain of cmd windows each -Wait'ing on the next, and no exit code ever reaching the caller.
REM fltmc needs only admin rights (Filter Manager is a boot-start driver) and works as SYSTEM too.
fltmc >nul 2>&1
if not errorlevel 1 goto elevated
REM Recursion guard: at most ONE relaunch. If the elevated child STILL fails the probe, do not hop
REM again - fall through and let Install-QwtImproved.ps1's Assert-Elevated fail cleanly (exit 1,
REM named cause) instead of looping. QWT_ELEVATE_CHILD is set for the child below.
if defined QWT_ELEVATE_CHILD (
  echo WARNING: already relaunched once and the elevation probe still fails - not relaunching
  echo          again; the installer will refuse on its own if it is really not elevated.
  goto elevated
)
:notelevated
REM A password cannot follow us through a UAC relaunch without going back onto a command line:
REM AppInfo builds the elevated child's environment from the user's profile, not from ours, so
REM QWT_AUTOLOGON_PW would not arrive - and the only other carrier is RAWARGS, re-quoted into the
REM elevated child's argv (visible) and inside a single-quoted PowerShell string (a quote in the
REM password breaks it). Neither is acceptable, so this combination is refused with the fix named.
REM Unattended callers (qrexec as SYSTEM, the qubes-tools-*.exe bootstrap) are already elevated
REM and never reach this label; it is the interactive non-admin console case only.
if defined ALPW (
  echo ERROR: /autologon:PASSWORD was given but this console is not elevated, and the password
  echo        is not carried through a UAC elevation ^(it would have to go onto the elevated
  echo        copy's command line^). Start install.cmd from an elevated ^("Run as administrator"^)
  echo        prompt, or omit /autologon:... and type the password at the installer's prompt.
  if not defined AUTO pause
  exit /b 87
)
echo Not elevated - requesting administrator rights...
REM -Wait -PassThru and propagate the child's code: this used to `exit /b 0` unconditionally, so a
REM failed elevation - and any failure of the elevated run - was reported to the caller as SUCCESS.
REM tools/qwt-bootstrap waits on this and returns its code, so qubes-tools-<ver>.exe /passive run
REM non-elevated printed an error and still exited 0.
if defined QWT_ELEVATE_DRYRUN (
  echo ELEVATE-FILEPATH=[%SELF%]
  echo ELEVATE-ARGS=[%RAWARGS%]
  exit /b 0
)
REM Mark the child so it cannot relaunch a third copy (see the guard above the :notelevated label).
set "QWT_ELEVATE_CHILD=1"
if defined RAWARGS (
  powershell -NoProfile -ExecutionPolicy Bypass -Command "$p = Start-Process -FilePath '%SELF%' -ArgumentList '%RAWARGS%' -Verb RunAs -Wait -PassThru; exit $p.ExitCode"
) else (
  powershell -NoProfile -ExecutionPolicy Bypass -Command "$p = Start-Process -FilePath '%SELF%' -Verb RunAs -Wait -PassThru; exit $p.ExitCode"
)
exit /b %errorlevel%

:elevated
REM The password-bearing variables of THIS shell are dropped before any powershell.exe below is
REM started: a child inherits cmd's whole environment, so leaving ALPW/ARG/RAWARGS set would hand
REM the password to the installer under three more names than the one it scrubs
REM (QWT_AUTOLOGON_PW), and on to every process the installer starts. RAWARGS has done its only
REM job (the relaunch decision above) by this point.
set "ALPW="
set "ARG="
set "RAWARGS="
REM Every branch below runs a script that must be PRESENT on this medium. A missing one used
REM to surface as a raw PowerShell "file not found" / InvalidOperationException with no hint
REM about which file or why (field report, forum 42717 post 35) - so each is checked here and
REM named. An OLD medium genuinely does not carry activate-idd.ps1; say so.
if defined IDDONLY (
  REM Add/activate the IddCx driver on a guest that ALREADY has QWT - no MSI, no version gate,
  REM no PV-disk 0x7B gate. For an existing install that predates IDD-by-default (GWeck's case).
  call :needfile "%HERE%activate-idd.ps1" /iddonly || exit /b 66
  powershell -NoProfile -ExecutionPolicy Bypass -File "%HERE%activate-idd.ps1" -Root "%HEREQ%"
) else if defined IDDOFF (
  REM Recovery: put the guest back on the emulated VGA and remove the IDD device. Runs on a
  REM guest whose display is already unusable, so it must not depend on the IDD working.
  call :needfile "%HERE%deactivate-idd.ps1" /iddoff || exit /b 66
  powershell -NoProfile -ExecutionPolicy Bypass -File "%HERE%deactivate-idd.ps1" -Root "%HEREQ%"
) else if defined UPDATESONLY (
  REM Deploy the Windows Update agent on a guest that ALREADY has QWT: compile the relay, place
  REM the agent, register the scheduled scan that reports update availability to dom0. No MSI.
  call :needfile "%HERE%install-updater-agent.ps1" /updatesonly || exit /b 66
  powershell -NoProfile -ExecutionPolicy Bypass -File "%HERE%install-updater-agent.ps1" -SetupRoot "%HEREQ%" -BinDir "C:\Program Files\Qubes Tools\bin"
) else (
  call :needfile "%HERE%Install-QwtImproved.ps1" "the installer" || exit /b 66
  call :fullinstall
)
set RC=%errorlevel%
echo.
if %RC%==259 echo The setup window was closed; setup continues in the background - see C:\qwt-improved-install.log
if %RC%==1223 echo Setup was cancelled before it started. Nothing was changed.
if %RC%==0  echo Done. Restart the qube if the script asked you to.
if %RC%==10 echo Stage complete - RESTART THE QUBE NOW (a guest restart under Qubes halts it;
if %RC%==10 echo start it again from the Qube Manager), then run install.cmd again.
REM NEQ, not GTR 10: every Fail/catch in Install-QwtImproved.ps1 exits 1, which the old `GTR 10`
REM never matched - a failed install ended in a blank line and `pause` with no verdict at all.
if %RC% NEQ 0 if %RC% NEQ 10 if %RC% NEQ 259 if %RC% NEQ 1223 echo FAILED with %RC% - see C:\qwt-improved-install.log
REM Keep the window open so a double-click user can read the outcome. With /auto the
REM machine is rebooting on a timer, so pausing there would be actively unhelpful. The setup window has
REM its own finish page, and this console is hidden behind it, so there is nothing to pause for either.
if not defined AUTO if not defined GUIRAN pause
exit /b %RC%

REM --- the full install: the setup window, or this console -----------------------------------------
REM The window (Setup-Gui.ps1) is a front end: it runs Install-QwtImproved.ps1 itself, hidden, with the switches
REM parsed above (QWT_ENGINE_ARGS - an environment variable, because PSARGS may carry a quoted empty password
REM argument that a command line would mangle) and returns the installer's own exit code. Never for /auto: an
REM unattended caller gets exactly the console run it always got, with a read-only progress window beside it (:fullauto). Exit 200 = the window could not open in
REM this session (no desktop, Windows Forms unavailable) and NOTHING was started - the console run follows.
:fullinstall
if defined AUTO goto fullauto
if defined CONSOLE goto fullconsole
if not exist "%HERE%Setup-Gui.ps1" goto fullconsole
set "QWT_ENGINE_ARGS=%PSARGS%"
set "GUIARG="
if defined NOARGS set "GUIARG=-Choose"
echo Opening the setup window...
powershell -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "%HERE%Setup-Gui.ps1" -Root "%HEREQ%" %GUIARG%
set "GRC=%errorlevel%"
set "QWT_ENGINE_ARGS="
if "%GRC%"=="200" (
  echo The setup window could not open in this session - running setup in this console instead.
  goto fullconsole
)
set "GUIRAN=1"
exit /b %GRC%
REM /auto still SHOWS THE PROGRESS (owner 2026-12-14: «it should still show the progress, even if there are no
REM controls»): Setup-Gui.ps1 -Watch, started beside the console run and not waited on, only reads the install log -
REM it starts nothing, has no button, and closing it changes nothing. conhost --headless: no console window flashes.
REM With no desktop (session 0) it exits 200 at once. Later stages run as SYSTEM at boot; their window comes from the
REM sign-in (Set-BootResume's Run value). Start-Process, NOT cmd's start: start hands the viewer this script's
REM standard handles, and a viewer left open would then hold the pipe of a qrexec caller waiting for our exit code.
REM Start-Process goes through ShellExecute and the viewer inherits none; this short powershell exits at once.
:fullauto
if exist "%HERE%Setup-Gui.ps1" powershell -NoProfile -ExecutionPolicy Bypass -Command "Start-Process -FilePath '%SystemRoot%\System32\conhost.exe' -ArgumentList '--headless powershell.exe -NoProfile -ExecutionPolicy Bypass -File \"%HEREQ%\Setup-Gui.ps1\" -Root \"%HEREQ%\" -Watch'" >nul 2>&1
:fullconsole
powershell -NoProfile -ExecutionPolicy Bypass -File "%HERE%Install-QwtImproved.ps1"%PSARGS%
exit /b %errorlevel%

REM --- helpers ---------------------------------------------------------------
REM :needfile <path> <what-needs-it>  -> 0 if present, 1 (after an explanation) if not.
:needfile
if exist "%~1" exit /b 0
echo.
echo ERROR: %~nx1 is not on this medium, so %~2 cannot run.
echo   looked in: %HERE%
echo   This usually means the download predates the option you asked for. Get a newer
echo   release, or run install.cmd with no options for a normal install.
echo.
if not defined AUTO pause
exit /b 1
