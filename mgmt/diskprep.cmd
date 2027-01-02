@echo off
REM ===========================================================================
REM  WinPE disk preparation - partition the LARGEST disk, selected by size.
REM
REM  WRITTEN FROM SCRATCH 2026-10-13. The previous implementations are in git
REM  history; nothing here is carried over from them. Four design rules, each
REM  from a failure measured on this rig today:
REM
REM  1. NEVER EXIT NON-ZERO. This script is called from a windowsPE
REM     RunSynchronousCommand. A RunSynchronousCommand that exits non-zero
REM     aborts the whole pass, and Windows reports it as the opaque modal
REM     "Windows could not apply the Windows PE bootstrap setting specified in
REM     the unattend answer file" - which names nothing, appears minutes in,
REM     and leaves its reason on a ramdisk nobody can reach. That dialog cost
REM     two days. If this script cannot do its job it now FAILS OPEN: it logs
REM     why and exits 0, so Setup continues and stops instead at
REM     "cannot locate the disk and partition specified in <ImageInstall>",
REM     which names the actual problem. A legible failure beats an opaque one.
REM     WHAT CAME OF IT is in X:\diskprep.result, one word: ok, nodisk or
REM     nopartition. The watcher copies it to the stick, where qwt-ng reads it.
REM  2. NO LABELS, NO GOTO. This file has LF-only line endings (the repo's
REM     normal state) and cmd.exe mishandles label lookup in LF-only batch
REM     files, which can abort the script mid-run with a non-zero code - see
REM     rule 1 for what that then looks like.
REM  3. ONLY diskpart. No wmic (absent from the WinPE of Win11 26300), no
REM     findstr, no where, no PowerShell (not all WinPE images carry it).
REM     diskpart is in every WinPE this rig installs.
REM  4. POSITION, NEVER WORDS. diskpart's output is localised ("Disk" /
REM     "Datentraeger", and every status word), so a row is recognised by token
REM     position and by its size column being a number - never by matching a
REM     word.
REM
REM  WHY SIZE AND NOT A FIXED DiskID: a Qubes HVM presents THREE disks - root
REM  (80 GiB), private (20 GiB) and volatile (10 GiB) - and WinPE's enumeration
REM  order is NOT guaranteed to match the installed OS's. On 2026-08-07 a fixed
REM  DiskID had Setup pick a small disk and die on "requires at least 20000 MB
REM  of free space". Note the private volume is 20 GiB, which is itself large
REM  enough to satisfy Setup - so "partition everything and let
REM  InstallToAvailablePartition choose" is NOT safe here, and the largest disk
REM  really does have to be identified.
REM
REM  5. NO WORK BEHIND A SHARED LOG. cmd SKIPS a whole command whose output file
REM     it can't open, also a diskpart that only logs there. The watcher below used to
REM     run from the start and held diskprep.log open while it copied that to
REM     the slow stick: on 2027-01-02 (Qubes 4.4, 4.3.54 candidate) partitioning
REM     was skipped that way, without a trace, and Setup stood at "Select
REM     location to install Windows 11". So diskpart writes files of its own, the
REM     watcher starts when everything here is done, and the partition is read
REM     back, with two more tries if it isn't there.
REM
REM  Everything is logged to X:\diskprep.log (WinPE's X: is a ramdisk).
REM ===========================================================================
setlocal EnableDelayedExpansion

REM --- WATCH mode: Setup's own logs, out of the ramdisk -----------------------
REM Windows Setup in WinPE logs to X: (the new 24H2 Setup to X:\$WINDOWS.~BT\
REM Sources\Panther, the classic one to X:\Windows\Panther) and a failure there
REM ends at the modal "Windows 11 installation has failed", naming nothing,
REM while the reason dies with the ramdisk (2026-12-12, the first tiny11sc
REM install). The normal run below starts this mode DETACHED as its LAST act
REM (rule 5), so it copies those logs and diskprep.log onto the drive this script is on (the answer stick)
REM every 4 seconds for an hour, then stops. Copy failures are ignored: a
REM read-only medium simply gets nothing, and rule 1 still holds.
if /i "%~1"=="WATCH" (
    md "%~d0\setuplogs" >nul 2>&1
    for /l %%i in (1,1,900) do (
        xcopy /y /q /c /i "X:\$WINDOWS.~BT\Sources\Panther\*.log" "%~d0\setuplogs\bt" >nul 2>&1
        xcopy /y /q /c /i "X:\Windows\Panther\*.log" "%~d0\setuplogs\pe" >nul 2>&1
        REM After its media layout step Setup works, and logs, on the TARGET drive (E: on 2026-12-12: the
        REM stick held C:), so every letter's $WINDOWS.~BT is copied too.
        for %%d in (C D E F G H I J K L M N O P Q R S T U V W Y Z) do (
            if exist "%%d:\$WINDOWS.~BT\Sources\Panther\setupact.log" xcopy /y /q /c /i "%%d:\$WINDOWS.~BT\Sources\Panther\*.log" "%~d0\setuplogs\bt-%%d" >nul 2>&1
        )
        copy /y X:\diskprep.log "%~d0\setuplogs\diskprep.log" >nul 2>&1
        copy /y X:\diskprep.result "%~d0\setuplogs\diskprep.result" >nul 2>&1
        ping -n 5 127.0.0.1 >nul 2>&1
    )
    exit /b 0
)

set LOG=X:\diskprep.log
echo === diskprep %DATE% %TIME% === > %LOG%
set WATCHER=start "diskprep-watch" /min cmd /c %~f0 WATCH
if /i "%~1"=="CHECK0" set WATCHER=

REM --- ask diskpart what disks exist -----------------------------------------
echo list disk > X:\dp-list.txt
diskpart /s X:\dp-list.txt > X:\dp-list.out 2>&1
echo --- list disk --- >> %LOG%
type X:\dp-list.out >> %LOG%

REM --- pick the largest ------------------------------------------------------
REM Columns on a disk row are: Disk <n> <status> <size> <unit> [free] [unit].
REM tokens=2,4,5 therefore give the disk number, the size and its unit.
REM The numeric test is `set /a`: an undefined word ("Size", "Status") evaluates
REM to 0 and a punctuation row ("--------") is a syntax error whose output is
REM discarded - both leave SZ at 0 and are skipped. No findstr needed.
set BEST=
set BESTMB=0
for /f "tokens=2,4,5" %%a in (X:\dp-list.out) do (
    set SZ=0
    set /a SZ=%%b+0 2>nul
    set MB=0
    if !SZ! GTR 0 (
        if /i "%%c"=="TB" set /a MB=!SZ!*1048576
        if /i "%%c"=="GB" set /a MB=!SZ!*1024
        if /i "%%c"=="MB" set /a MB=!SZ!
        if !MB! GTR 0 (
            echo candidate: disk %%a is !MB! MB >> %LOG%
            if !MB! GTR !BESTMB! (
                set BESTMB=!MB!
                set BEST=%%a
            )
        )
    )
)

if "%BEST%"=="" (
    echo GIVING UP: no disk row recognised in the listing above. >> %LOG%
    echo Exiting 0 on purpose so Setup reports a legible ImageInstall error. >> %LOG%
    echo nodisk> X:\diskprep.result
    %WATCHER%
    exit /b 0
)
if %BESTMB% LSS 25000 (
    echo GIVING UP: largest disk is %BEST% at %BESTMB% MB, too small for Windows. >> %LOG%
    echo Exiting 0 on purpose so Setup reports a legible ImageInstall error. >> %LOG%
    echo nodisk> X:\diskprep.result
    %WATCHER%
    exit /b 0
)
echo selected disk %BEST% at %BESTMB% MB >> %LOG%

REM --- CHECK0 mode: VERIFY ONLY, partition nothing ----------------------------
REM mgmt/autounattend-win11-static.xml calls this script as `diskprep.cmd CHECK0`. There Setup
REM partitions Disk 0 itself from a static DiskConfiguration, so all this script may do is confirm
REM that Disk 0 really IS the largest disk - the root volume - and then get out of the way. Running
REM the partitioning below in that mode would have two things formatting the same disk.
REM If Disk 0 is NOT the largest, powering WinPE off is the honest stop: Setup would otherwise
REM install to a small disk, and a halted guest is unmissable. It also does not depend on an exit
REM code, which rule 1 forbids us from using.
if /i "%~1"=="CHECK0" (
    if not "%BEST%"=="0" (
        echo CHECK0 FAILED: largest disk is %BEST%, not 0 - a static Disk 0 layout would miss the root volume >> %LOG%
        wpeutil shutdown
        exit /b 0
    )
    echo CHECK0 OK: disk 0 is the largest >> %LOG%
    exit /b 0
)

REM --- partition it ----------------------------------------------------------
REM MBR, one active primary spanning the disk: Qubes HVMs boot BIOS/SeaBIOS.
REM The other disks are deliberately left RAW, so that even if Setup were to
REM fall back to choosing a partition itself, there is only one to choose.
echo select disk %BEST%            > X:\dp-part.txt
echo clean                        >> X:\dp-part.txt
echo convert mbr                  >> X:\dp-part.txt
echo create partition primary     >> X:\dp-part.txt
echo select partition 1           >> X:\dp-part.txt
echo active                       >> X:\dp-part.txt
echo format fs=ntfs quick label="Windows" >> X:\dp-part.txt
echo assign letter=C              >> X:\dp-part.txt
echo exit                         >> X:\dp-part.txt
REM Read back with `list partition`; its rows are: the word Partition, number, type, size, unit, offset, unit,
REM and the type can be more than one word, so the unit is looked for in three places.
echo select disk %BEST%            > X:\dp-check.txt
echo list partition               >> X:\dp-check.txt
set DONE=
for /l %%t in (1,1,3) do if not defined DONE (
    echo --- partitioning disk %BEST%, try %%t --- >> %LOG%
    diskpart /s X:\dp-part.txt > X:\dp-part.out 2>&1
    REM not zero in a good run, too, when the stick holds C:
    echo diskpart returned !ERRORLEVEL! >> %LOG%
    type X:\dp-part.out >> %LOG%
    diskpart /s X:\dp-check.txt > X:\dp-check.out 2>&1
    type X:\dp-check.out >> %LOG%
    for /f "tokens=2,5,6,7" %%a in (X:\dp-check.out) do if "%%a"=="1" (
        for %%u in (MB GB TB) do (
            if /i "%%b"=="%%u" set DONE=1
            if /i "%%c"=="%%u" set DONE=1
            if /i "%%d"=="%%u" set DONE=1
        )
    )
    if not defined DONE ping -n 6 127.0.0.1 >nul 2>&1
)
if defined DONE (echo ok> X:\diskprep.result) else (echo nopartition> X:\diskprep.result)
if defined DONE (echo the partition is there >> %LOG%) else (echo NO PARTITION on disk %BEST% after 3 tries >> %LOG%)
%WATCHER%

REM Rule 1: the return code is recorded above, never propagated.
exit /b 0
