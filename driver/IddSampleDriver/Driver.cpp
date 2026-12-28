/*++

Copyright (c) Microsoft Corporation

Abstract:

    This module contains a sample implementation of an indirect display driver. See the included README.md file and the
    various TODO blocks throughout this file and all accompanying files for information on building a production driver.

    MSDN documentation on indirect displays can be found at https://msdn.microsoft.com/en-us/library/windows/hardware/mt761968(v=vs.85).aspx.

Environment:

    User Mode, UMDF

--*/

#include "Driver.h"
#include "Driver.tmh"

using namespace std;
using namespace Microsoft::IndirectDisp;
using namespace Microsoft::WRL;

#pragma region SampleMonitors

// Qubes M1: IDD_SAMPLE_EDID_MONITOR_COUNT (0 = all EDID-less) is gone — every
// monitor now always carries the stable Qubes EDID (s_QubesMonitorEdid below), so
// monitor modes route through EvtIddCxParseMonitorDescription instead of
// EvtIddCxMonitorGetDefaultDescriptionModes. Both callbacks return the SAME list
// (BuildQubesMonitorModes) so the mode set does not depend on which path fires.

// Base modes for the Qubes monitor. The first mode is set as preferred
static const struct IndirectSampleMonitor::SampleMonitorMode s_SampleDefaultModes[] =
{
    { 1920, 1080, 60 },
    { 1600,  900, 60 },
    { 1024,  768, 75 },
};

// ==============================
// Qubes M1: STABLE EDID identity (second attempt; first was t2/d4v2-stable-edid).
// An EDID-less monitor gets a fresh display identity on every replug (guest reached
// \\.\DISPLAY29 after ~20 replugs) — the "runaway registry entries / random resolutions"
// failure mode (docs/RESEARCH-hypervisor-resize.md §6). A constant vendor/product/serial
// keeps ONE Enum\DISPLAY instance and ONE GraphicsDrivers\Configuration path across
// replugs. Identity in this block:
//   vendor "QBS" — PNP 3x5-bit letters (A=1): Q=17=0b10001, B=2=0b00010, S=19=0b10011,
//     packed big-endian into bytes 8-9 with bit 15 = 0:
//     (17<<10)|(2<<5)|19 = 0x4453 -> byte[8]=0x44, byte[9]=0x53;
//   product 0x0001 (little-endian bytes 10-11), serial 0x00000001 (LE bytes 12-15);
//   EDID 1.4 (bytes 18-19 = 01 04), digital 8bpc input (byte 20 = 0xA5);
//   PHYSICAL IMAGE SIZE UNDEFINED (bytes 21-22 = 0, DTD image-size bytes 66-68 = 0):
//     a declared size (was 60x34 cm) makes Windows compute PPI per applied mode and
//     silently switch its RECOMMENDED display scale — measured 2026-08-07: entering
//     seamless at host 5120x1440 flipped the guest to 150 % (LOGPIXELSX=144) with no
//     user override anywhere, changing apparent DPI between runs. Undefined size means
//     Windows assumes 96 DPI at every resolution; per-monitor user overrides still
//     work and persist (stable identity keeps PerMonitorSettings valid).
//   preferred detailed timing 1920x1080@60 (canonical 148.5 MHz CEA timing, bytes 54-71);
//   range limits V 50-75 Hz / H 30-90 kHz; name "QubesIDD"; serial string "QBS0001";
//   no extension blocks (byte 126 = 0).
// CHECKSUM ARITHMETIC (byte 127): sum of bytes 0..126 = 6536; 6536 mod 256 = 136;
// checksum = 256 - 136 = 120 = 0x78, so the sum of ALL 128 bytes = 6656 = 26*256 == 0
// mod 256. (Generator asserted sum(edid) % 256 == 0 over the final block.)
// ==============================
static const BYTE s_QubesMonitorEdid[IndirectSampleMonitor::szEdidBlock] =
{
    0x00,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0x00,0x44,0x53,0x01,0x00,0x01,0x00,0x00,0x00,0x00,0x1E,0x01,
    0x04,0xA5,0x00,0x00,0x78,0x2A,0x6C,0xE5,0xA5,0x55,0x50,0xA0,0x23,0x0B,0x50,0x54,0x21,0x08,0x00,
    0x01,0x01,0x01,0x01,0x01,0x01,0x01,0x01,0x01,0x01,0x01,0x01,0x01,0x01,0x01,0x01,0x02,0x3A,0x80,
    0x18,0x71,0x38,0x2D,0x40,0x58,0x2C,0x45,0x00,0x00,0x00,0x00,0x00,0x00,0x1E,0x00,0x00,0x00,0xFD,
    0x00,0x32,0x4B,0x1E,0x5A,0x10,0x01,0x0A,0x20,0x20,0x20,0x20,0x20,0x20,0x00,0x00,0x00,0xFC,0x00,
    0x51,0x75,0x62,0x65,0x73,0x49,0x44,0x44,0x0A,0x20,0x20,0x20,0x20,0x00,0x00,0x00,0xFF,0x00,0x51,
    0x42,0x53,0x30,0x30,0x30,0x31,0x0A,0x20,0x20,0x20,0x20,0x20,0x00,0x78
};

// ==============================
// Qubes D4 (PLAN-trackb-t2-modes.md §4 D4): extra modes declared at monitor arrival from
// a registry list the session side can rewrite. All registry modes are reported at 60 Hz
// and appended, deduplicated, to BOTH the monitor default-description mode list and the
// target mode list. Missing key/value or zero valid entries -> identical to the D0 build.
// ==============================
static constexpr WCHAR QUBES_IDD_MODES_KEY[] = L"SOFTWARE\\QubesIDD";
static constexpr WCHAR QUBES_IDD_MODES_VALUE[] = L"Modes";
static constexpr size_t QUBES_IDD_MAX_REG_MODES = 32; // cap on extra modes read from the registry
static constexpr DWORD QUBES_IDD_MODE_VSYNC = 60;   // default; see QubesReadModeVSync
static constexpr WCHAR QUBES_IDD_VSYNC_VALUE[] = L"ModeVSync";
static constexpr DWORD QUBES_IDD_MIN_VSYNC = 24;
static constexpr DWORD QUBES_IDD_MAX_VSYNC = 240;
static constexpr DWORD QUBES_IDD_MIN_WIDTH = 640;
static constexpr DWORD QUBES_IDD_MAX_WIDTH = 16384;
static constexpr DWORD QUBES_IDD_MIN_HEIGHT = 480;
static constexpr DWORD QUBES_IDD_MAX_HEIGHT = 6144;

// Qubes (owner 2026-12-18, «honor dom0 display configuration»): REG_MULTI_SZ 'Monitors' in the same key,
// one entry per dom0 monitor in dom0's order, each that monitor's physical size 'WIDTH_MMxHEIGHT_MM' as
// qubes.SetMonitorLayout delivered it ('0x0' = undefined). The agent is its sole writer, as for 'Modes'.
// Absent, empty or all malformed -> ONE monitor of undefined size: exactly the driver before this value.
static constexpr WCHAR QUBES_IDD_MONITORS_VALUE[] = L"Monitors";
static constexpr DWORD QUBES_IDD_MAX_EDID_MM = 4095; // the detailed timing's image size field is 12 bits

struct QubesRegistryMode
{
    DWORD Width;
    DWORD Height;
};

// Reads REG_MULTI_SZ 'Modes' from HKLM\SOFTWARE\QubesIDD (64-bit view). Each entry is
// 'WIDTHxHEIGHT', e.g. '2566x1022'. Malformed entries are skipped; dimensions are
// clamped into [640,16384] x [480,6144]; at most QUBES_IDD_MAX_REG_MODES entries.
//
// RELOAD MECHANISM (v1, deliberate): there is no timer and no IOCTL. This is read on the
// mode-list callbacks that run as part of monitor arrival, so after the session side
// rewrites the value it restarts the device (devcon restart / disable+enable), which
// re-runs arrival and re-reads this list.
// Qubes: the refresh rate every reported mode carries, from HKLM\SOFTWARE\QubesIDD\ModeVSync
// (DWORD, clamped to [24,240], default 60). This is the rate DWM presents at, and measurement
// on 2026-08-16 showed it is the ONLY thing capping guest frame rate: at 60 Hz the agent's whole
// per-frame cost was 114 us against a 16.9 ms frame - 0.7% of the budget, with AcquireNextFrame
// blocking for the other 99%. Read on the same monitor-arrival callbacks as the mode list, so it
// takes effect on the same device restart.
static DWORD QubesReadModeVSync()
{
    DWORD Value = 0;
    DWORD cbData = sizeof(Value);
    LSTATUS Err = RegGetValueW(HKEY_LOCAL_MACHINE, QUBES_IDD_MODES_KEY, QUBES_IDD_VSYNC_VALUE,
        RRF_RT_REG_DWORD | RRF_SUBKEY_WOW6464KEY, nullptr, &Value, &cbData);
    if (Err != ERROR_SUCCESS || Value == 0)
    {
        return QUBES_IDD_MODE_VSYNC; // no key/value -> unchanged 60 Hz behaviour
    }

    return min(max(Value, QUBES_IDD_MIN_VSYNC), QUBES_IDD_MAX_VSYNC);
}

// Reads a REG_MULTI_SZ of 'AxB' entries from HKLM\SOFTWARE\QubesIDD (64-bit view), in order, unclamped.
// Malformed entries are skipped; at most MaxEntries well-formed ones are returned. Shared by the 'Modes'
// list (pixels) and the 'Monitors' list (millimetres); each caller clamps for its own meaning.
static vector<QubesRegistryMode> QubesReadRegistryPairs(const WCHAR* ValueName, size_t MaxEntries)
{
    vector<QubesRegistryMode> Pairs;

    DWORD cbData = 0;
    LSTATUS Err = RegGetValueW(HKEY_LOCAL_MACHINE, QUBES_IDD_MODES_KEY, ValueName,
        RRF_RT_REG_MULTI_SZ | RRF_SUBKEY_WOW6464KEY, nullptr, nullptr, &cbData);
    if (Err != ERROR_SUCCESS || cbData < sizeof(WCHAR))
    {
        return Pairs; // no key/value
    }

    vector<WCHAR> Data(cbData / sizeof(WCHAR) + 2, L'\0');
    Err = RegGetValueW(HKEY_LOCAL_MACHINE, QUBES_IDD_MODES_KEY, ValueName,
        RRF_RT_REG_MULTI_SZ | RRF_SUBKEY_WOW6464KEY, nullptr, Data.data(), &cbData);
    if (Err != ERROR_SUCCESS)
    {
        return Pairs;
    }

    // Walk the MULTI_SZ: entries are NUL-separated, list ends at an empty string.
    for (const WCHAR* pEntry = Data.data(); *pEntry != L'\0'; pEntry += wcslen(pEntry) + 1)
    {
        if (Pairs.size() >= MaxEntries)
        {
            break;
        }

        WCHAR* pEnd = nullptr;
        unsigned long First = wcstoul(pEntry, &pEnd, 10);
        if (pEnd == pEntry || *pEnd != L'x')
        {
            continue; // malformed: no leading number or no 'x' separator
        }

        const WCHAR* pSecond = pEnd + 1;
        unsigned long Second = wcstoul(pSecond, &pEnd, 10);
        if (pEnd == pSecond || *pEnd != L'\0')
        {
            continue; // malformed: no second number or trailing garbage
        }

        Pairs.push_back({ (DWORD) First, (DWORD) Second });
    }

    return Pairs;
}

static vector<QubesRegistryMode> QubesReadRegistryModes()
{
    vector<QubesRegistryMode> Modes;

    // no key/value -> no extra modes, behave exactly like D0. The cap counts KEPT modes (after the
    // dedup below), as it always has, so the pair reader is not capped.
    for (const auto& Pair : QubesReadRegistryPairs(QUBES_IDD_MODES_VALUE, SIZE_MAX))
    {
        if (Modes.size() >= QUBES_IDD_MAX_REG_MODES)
        {
            break;
        }

        QubesRegistryMode Mode;
        Mode.Width  = min(max(Pair.Width,  QUBES_IDD_MIN_WIDTH),  QUBES_IDD_MAX_WIDTH);
        Mode.Height = min(max(Pair.Height, QUBES_IDD_MIN_HEIGHT), QUBES_IDD_MAX_HEIGHT);

        // Dedup within the registry list itself (post-clamp).
        bool bDuplicate = false;
        for (const auto& Existing : Modes)
        {
            if (Existing.Width == Mode.Width && Existing.Height == Mode.Height)
            {
                bDuplicate = true;
                break;
            }
        }
        if (!bDuplicate)
        {
            Modes.push_back(Mode);
        }
    }

    return Modes;
}

// The dom0 monitors, in dom0's order: always at least one (absent list = one monitor of undefined size).
// A size is clamped to what the EDID can carry; a monitor with either side 0 gets an undefined size.
static vector<QubesMonitorSpec> QubesReadRegistryMonitors()
{
    vector<QubesMonitorSpec> Monitors;
    for (const auto& Pair : QubesReadRegistryPairs(QUBES_IDD_MONITORS_VALUE, QUBES_IDD_MAX_MONITORS))
    {
        QubesMonitorSpec Spec = { min(Pair.Width, QUBES_IDD_MAX_EDID_MM), min(Pair.Height, QUBES_IDD_MAX_EDID_MM) };
        if (Spec.WidthMm == 0 || Spec.HeightMm == 0)
        {
            Spec = { 0, 0 };
        }
        Monitors.push_back(Spec);
    }
    if (Monitors.empty())
    {
        Monitors.push_back({ 0, 0 });
    }
    return Monitors;
}

// The EDID of the monitor on ConnectorIndex: the stable Qubes EDID with serial ConnectorIndex+1 (number and
// string) and, when Spec defines it, the physical size (cm in the base block, mm in the detailed timing).
// Connector 0 with an undefined size is byte-for-byte s_QubesMonitorEdid, so the identity every existing
// install has (Enum\DISPLAY instance, GraphicsDrivers\Configuration, PerMonitorSettings) is kept.
static void QubesBuildMonitorEdid(UINT ConnectorIndex, const QubesMonitorSpec& Spec,
    BYTE (&Edid)[IndirectSampleMonitor::szEdidBlock])
{
    memcpy(Edid, s_QubesMonitorEdid, sizeof(Edid));

    const DWORD Serial = ConnectorIndex + 1;
    Edid[12] = (BYTE) (Serial & 0xFF);          // serial number, little-endian, bytes 12-15
    Edid[13] = (BYTE) ((Serial >> 8) & 0xFF);
    Edid[14] = 0;
    Edid[15] = 0;
    // Serial string descriptor (tag 0xFF at byte 108): text "QBS0001" at bytes 113-119; the digits are 116-119.
    Edid[116] = (BYTE) ('0' + (Serial / 1000) % 10);
    Edid[117] = (BYTE) ('0' + (Serial / 100) % 10);
    Edid[118] = (BYTE) ('0' + (Serial / 10) % 10);
    Edid[119] = (BYTE) ('0' + Serial % 10);

    if (Spec.WidthMm != 0 && Spec.HeightMm != 0)
    {
        Edid[21] = (BYTE) min(max((Spec.WidthMm + 5) / 10, 1UL), 255UL);  // horizontal size, cm
        Edid[22] = (BYTE) min(max((Spec.HeightMm + 5) / 10, 1UL), 255UL); // vertical size, cm
        Edid[66] = (BYTE) (Spec.WidthMm & 0xFF);                          // detailed timing image size, mm
        Edid[67] = (BYTE) (Spec.HeightMm & 0xFF);
        Edid[68] = (BYTE) ((((Spec.WidthMm >> 8) & 0xF) << 4) | ((Spec.HeightMm >> 8) & 0xF));
    }

    BYTE Sum = 0;
    for (size_t i = 0; i < IndirectSampleMonitor::szEdidBlock - 1; i++)
    {
        Sum = (BYTE) (Sum + Edid[i]);
    }
    Edid[IndirectSampleMonitor::szEdidBlock - 1] = (BYTE) (0x100 - Sum);
}

#pragma endregion

#pragma region helpers

static inline void FillSignalInfo(DISPLAYCONFIG_VIDEO_SIGNAL_INFO& Mode, DWORD Width, DWORD Height, DWORD VSync, bool bMonitorMode)
{
    Mode.totalSize.cx = Mode.activeSize.cx = Width;
    Mode.totalSize.cy = Mode.activeSize.cy = Height;

    // See https://docs.microsoft.com/en-us/windows/win32/api/wingdi/ns-wingdi-displayconfig_video_signal_info
    Mode.AdditionalSignalInfo.vSyncFreqDivider = bMonitorMode ? 0 : 1;
    Mode.AdditionalSignalInfo.videoStandard = 255;

    Mode.vSyncFreq.Numerator = VSync;
    Mode.vSyncFreq.Denominator = 1;
    Mode.hSyncFreq.Numerator = VSync * Height;
    Mode.hSyncFreq.Denominator = 1;

    Mode.scanLineOrdering = DISPLAYCONFIG_SCANLINE_ORDERING_PROGRESSIVE;

    Mode.pixelRate = ((UINT64) VSync) * ((UINT64) Width) * ((UINT64) Height);
}

static IDDCX_MONITOR_MODE CreateIddCxMonitorMode(DWORD Width, DWORD Height, DWORD VSync, IDDCX_MONITOR_MODE_ORIGIN Origin = IDDCX_MONITOR_MODE_ORIGIN_DRIVER)
{
    IDDCX_MONITOR_MODE Mode = {};

    Mode.Size = sizeof(Mode);
    Mode.Origin = Origin;
    FillSignalInfo(Mode.MonitorVideoSignalInfo, Width, Height, VSync, true);

    return Mode;
}

static IDDCX_TARGET_MODE CreateIddCxTargetMode(DWORD Width, DWORD Height, DWORD VSync)
{
    IDDCX_TARGET_MODE Mode = {};

    Mode.Size = sizeof(Mode);
    FillSignalInfo(Mode.TargetVideoSignalInfo.targetVideoSignalInfo, Width, Height, VSync, false);

    return Mode;
}

// Qubes M1: the ONE monitor-mode list — base modes (s_SampleDefaultModes) plus the
// registry-declared modes at 60 Hz, deduplicated against the base. Used by BOTH
// EvtIddCxParseMonitorDescription (fires because the monitor carries the Qubes EDID;
// Origin = MONITORDESCRIPTOR) and EvtIddCxMonitorGetDefaultDescriptionModes (would fire
// only for a DataSize == 0 monitor; Origin = DRIVER), so mode behavior is identical to
// the proven EDID-less D4 path no matter which callback the OS chooses.
// ==============================
// Qubes DIAG: registry breadcrumbs into the device hardware key (Device Parameters).
// The 2026-08-27 investigation burned three inferred mechanisms because this driver
// emitted NOTHING observable; every decision point below now records its inputs and
// outputs where `reg query HKLM\SYSTEM\CCS\Enum\ROOT\DISPLAY\0000\Device Parameters`
// can read them. Values are latest-wins; DiagSeq counts total writes.
// ==============================
static WDFDEVICE g_QubesDiagDevice = nullptr;
static volatile LONG g_QubesDiagSeq = 0;

// THE DRIVER'S LOG: the framework's ONE directory, the framework's line. This runs inside WUDFHost.exe,
// a Windows process we are a guest in, so the library may not STAY there - measured 2026-12-18 on
// build 4.3.52.1894 (cef8b7df, which logged through LogInit/_LogFormat and kept windows-utils.dll
// loaded): win10-reinstall's MSI logged "RESTART MANAGER: Failed to shut down all applications in the
// service's session. Error: 351", Restart Manager event 10010 named WUDFHost.exe, and the DLL was left
// for the next reboot to replace; and every _LogFormat call runs ErrRegisterUEF, which replaces the
// WHOLE host's top-level exception filter with ours (winutils/src/error.c). So the driver is a writer
// that does not log through LogInit, which log.h documents LogGetDirectory for and core-agent's
// log.ps1 already is: it asks windows-utils.dll for the directory ONCE, frees the library at once,
// and appends `[yyyyMMdd.HHmmss.fff-PID:TID-L] QubesDiag: ...` lines (log.c's PREFIX_FORMAT, UTF-8,
// LF, BOM from whoever creates the file, one WriteFile per line) to <dir>\qubes-idd-<yyyyMMdd>.log,
// the date taken once as LogInit does. The directory note, when a step fell through, goes first as
// log.c's QWTLOGDIRFALLBACK line. No library, no directory: the line is dropped - no second sink.
typedef DWORD (*QubesLogGetDirectoryFn)(const WCHAR* logName, WCHAR* dir, DWORD cchDir, WCHAR* note, DWORD cchNote);
static INIT_ONCE g_QubesDiagLogOnce = INIT_ONCE_STATIC_INIT;
static WCHAR g_QubesDiagLogPath[1024];          // empty: there is no log
static WCHAR g_QubesDiagLogNote[1024];          // log.h LOG_DIR_NOTE_MAX
static volatile LONG g_QubesDiagNoteDone = 0;

static BOOL CALLBACK QubesDiagLogInitOnce(PINIT_ONCE, PVOID, PVOID*)
{
    g_QubesDiagLogPath[0] = L'\0';
    g_QubesDiagLogNote[0] = L'\0';
    HMODULE lib = LoadLibraryExW(L"windows-utils.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32);
    if (lib == nullptr)
        return TRUE;
    QubesLogGetDirectoryFn getDir = (QubesLogGetDirectoryFn)(void*)GetProcAddress(lib, "LogGetDirectory");
    WCHAR dir[ARRAYSIZE(g_QubesDiagLogPath)];
    DWORD rc = getDir ? getDir(L"qubes-idd", dir, ARRAYSIZE(dir), g_QubesDiagLogNote, ARRAYSIZE(g_QubesDiagLogNote))
                      : ERROR_PROC_NOT_FOUND;
    FreeLibrary(lib);                           // never kept loaded - see above
    if (rc != ERROR_SUCCESS)
        return TRUE;
    SYSTEMTIME st;
    GetLocalTime(&st);
    if (_snwprintf_s(g_QubesDiagLogPath, ARRAYSIZE(g_QubesDiagLogPath), _TRUNCATE, L"%s\\qubes-idd-%04u%02u%02u.log",
            dir, st.wYear, st.wMonth, st.wDay) < 0)
        g_QubesDiagLogPath[0] = L'\0';          // a truncated path names some other file
    return TRUE;
}

static void QubesDiagWriteLine(WCHAR level, PCWSTR text)
{
    if (g_QubesDiagLogPath[0] == L'\0')
        return;
    SYSTEMTIME st;
    GetLocalTime(&st);
    WCHAR line[700];
    int n = _snwprintf_s(line, ARRAYSIZE(line), _TRUNCATE, L"[%04u%02u%02u.%02u%02u%02u.%03u-%lu:%lu-%c] QubesDiag: %s",
        st.wYear, st.wMonth, st.wDay, st.wHour, st.wMinute, st.wSecond, st.wMilliseconds,
        GetCurrentProcessId(), GetCurrentThreadId(), level, text);
    if (n < 0)
        n = (int)wcsnlen_s(line, ARRAYSIZE(line));  // truncated: still one whole line
    char utf8[2200];
    int cb = WideCharToMultiByte(CP_UTF8, 0, line, n, utf8, (int)sizeof(utf8) - 1, nullptr, nullptr);
    if (cb <= 0)
        return;
    utf8[cb++] = '\n';
    HANDLE f = CreateFileW(g_QubesDiagLogPath, FILE_APPEND_DATA, FILE_SHARE_READ | FILE_SHARE_WRITE, nullptr,
        OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (f == INVALID_HANDLE_VALUE)
        return;
    DWORD written = 0;
    if (GetLastError() != ERROR_ALREADY_EXISTS)  // we created it: the BOM is ours to write
        WriteFile(f, "\xEF\xBB\xBF", 3, &written, nullptr);
    WriteFile(f, utf8, (DWORD)cb, &written, nullptr);
    CloseHandle(f);
}

static void QubesDiag(PCWSTR Name, PCWSTR Format, ...)
{
    if (g_QubesDiagDevice == nullptr)
        return;

    WCHAR buf[512];
    va_list ap;
    va_start(ap, Format);
    _vsnwprintf_s(buf, ARRAYSIZE(buf), _TRUNCATE, Format, ap);
    va_end(ap);

    // Registry channels failed silently twice (device key, then driver key - the UMDF host
    // account gets neither with KEY_SET_VALUE on this OS). The lines go to the ONE log directory,
    // asked of windows-utils.dll (QubesDiagLogInitOnce above). They replaced a hand-written append
    // to C:\ProgramData\QubesIDD-diag.log (owner 2026-11-28 «we never log to system volume»;
    // 2026-12-18 «every component should write logs using standard framework»).
    LONG seq = InterlockedIncrement(&g_QubesDiagSeq);
    InitOnceExecuteOnce(&g_QubesDiagLogOnce, QubesDiagLogInitOnce, nullptr, nullptr);
    if (g_QubesDiagLogNote[0] != L'\0' && InterlockedExchange(&g_QubesDiagNoteDone, 1) == 0)
    {
        WCHAR note[ARRAYSIZE(g_QubesDiagLogNote) + 32];
        _snwprintf_s(note, ARRAYSIZE(note), _TRUNCATE, L"QWTLOGDIRFALLBACK %s", g_QubesDiagLogNote);
        QubesDiagWriteLine(L'W', note);
    }
    WCHAR text[600];
    _snwprintf_s(text, ARRAYSIZE(text), _TRUNCATE, L"%ld %s %s", seq, Name, buf);
    QubesDiagWriteLine(L'I', text);
}

static std::vector<IDDCX_MONITOR_MODE> BuildQubesMonitorModes(IDDCX_MONITOR_MODE_ORIGIN Origin)
{
    std::vector<IDDCX_MONITOR_MODE> MonitorModes;

    const DWORD VSync = QubesReadModeVSync();

    for (DWORD ModeIndex = 0; ModeIndex < ARRAYSIZE(s_SampleDefaultModes); ModeIndex++)
    {
        MonitorModes.push_back(CreateIddCxMonitorMode(
            s_SampleDefaultModes[ModeIndex].Width,
            s_SampleDefaultModes[ModeIndex].Height,
            VSync,
            Origin
        ));
    }

    for (const auto& RegMode : QubesReadRegistryModes())
    {
        bool bDuplicate = false;
        for (DWORD ModeIndex = 0; ModeIndex < ARRAYSIZE(s_SampleDefaultModes); ModeIndex++)
        {
            // Base and registry modes now carry the SAME rate (VSync above), so the rate can
            // no longer distinguish them and dedup is on dimensions alone. The old rate test
            // compared the base mode's own VSync against the fixed 60 the registry modes used.
            if (s_SampleDefaultModes[ModeIndex].Width == RegMode.Width &&
                s_SampleDefaultModes[ModeIndex].Height == RegMode.Height)
            {
                bDuplicate = true;
                break;
            }
        }
        if (!bDuplicate)
        {
            MonitorModes.push_back(CreateIddCxMonitorMode(
                RegMode.Width, RegMode.Height, VSync, Origin));
        }
    }

    // DIAG: full offered list (up to 12 entries) + origin + vsync, per invocation.
    {
        WCHAR list[384] = L"";
        size_t used = 0;
        for (size_t i = 0; i < MonitorModes.size() && i < 12 && used < 340; i++)
        {
            WCHAR one[32];
            _snwprintf_s(one, ARRAYSIZE(one), _TRUNCATE, L"%ux%u,",
                MonitorModes[i].MonitorVideoSignalInfo.activeSize.cx,
                MonitorModes[i].MonitorVideoSignalInfo.activeSize.cy);
            wcscat_s(list, one);
            used = wcslen(list);
        }
        QubesDiag(L"DiagOffer", L"t=%I64u origin=%u vsync=%u n=%u %s",
            GetTickCount64(), (UINT)Origin, VSync, (UINT)MonitorModes.size(), list);
    }

    return MonitorModes;
}

#pragma endregion

extern "C" DRIVER_INITIALIZE DriverEntry;

EVT_WDF_DRIVER_DEVICE_ADD IddSampleDeviceAdd;
EVT_WDF_DEVICE_D0_ENTRY IddSampleDeviceD0Entry;

EVT_IDD_CX_ADAPTER_INIT_FINISHED IddSampleAdapterInitFinished;
EVT_IDD_CX_ADAPTER_COMMIT_MODES IddSampleAdapterCommitModes;

EVT_IDD_CX_PARSE_MONITOR_DESCRIPTION IddSampleParseMonitorDescription;
EVT_IDD_CX_MONITOR_GET_DEFAULT_DESCRIPTION_MODES IddSampleMonitorGetDefaultModes;
EVT_IDD_CX_MONITOR_QUERY_TARGET_MODES IddSampleMonitorQueryModes;

EVT_IDD_CX_MONITOR_ASSIGN_SWAPCHAIN IddSampleMonitorAssignSwapChain;
EVT_IDD_CX_MONITOR_UNASSIGN_SWAPCHAIN IddSampleMonitorUnassignSwapChain;

// Qubes D4v3: session-side control channel (IOCTL_QIDD_RELOAD_MODES)
EVT_IDD_CX_DEVICE_IO_CONTROL IddSampleIoDeviceControl;

struct IndirectDeviceContextWrapper
{
    IndirectDeviceContext* pContext;

    void Cleanup()
    {
        delete pContext;
        pContext = nullptr;
    }
};

struct IndirectMonitorContextWrapper
{
    IndirectMonitorContext* pContext;

    void Cleanup()
    {
        delete pContext;
        pContext = nullptr;
    }
};

// This macro creates the methods for accessing an IndirectDeviceContextWrapper as a context for a WDF object
WDF_DECLARE_CONTEXT_TYPE(IndirectDeviceContextWrapper);

WDF_DECLARE_CONTEXT_TYPE(IndirectMonitorContextWrapper);

extern "C" BOOL WINAPI DllMain(
    _In_ HINSTANCE hInstance,
    _In_ UINT dwReason,
    _In_opt_ LPVOID lpReserved)
{
    UNREFERENCED_PARAMETER(hInstance);
    UNREFERENCED_PARAMETER(lpReserved);
    UNREFERENCED_PARAMETER(dwReason);

    return TRUE;
}

_Use_decl_annotations_
extern "C" NTSTATUS DriverEntry(
    PDRIVER_OBJECT  pDriverObject,
    PUNICODE_STRING pRegistryPath
)
{
    WDF_DRIVER_CONFIG Config;
    NTSTATUS Status;

    WDF_OBJECT_ATTRIBUTES Attributes;
    WDF_OBJECT_ATTRIBUTES_INIT(&Attributes);

    WDF_DRIVER_CONFIG_INIT(&Config,
        IddSampleDeviceAdd
    );

    Status = WdfDriverCreate(pDriverObject, pRegistryPath, &Attributes, &Config, WDF_NO_HANDLE);
    if (!NT_SUCCESS(Status))
    {
        return Status;
    }

    return Status;
}

_Use_decl_annotations_
NTSTATUS IddSampleDeviceAdd(WDFDRIVER Driver, PWDFDEVICE_INIT pDeviceInit)
{
    NTSTATUS Status = STATUS_SUCCESS;
    WDF_PNPPOWER_EVENT_CALLBACKS PnpPowerCallbacks;

    UNREFERENCED_PARAMETER(Driver);

    // Register for power callbacks - in this sample only power-on is needed
    WDF_PNPPOWER_EVENT_CALLBACKS_INIT(&PnpPowerCallbacks);
    PnpPowerCallbacks.EvtDeviceD0Entry = IddSampleDeviceD0Entry;
    WdfDeviceInitSetPnpPowerEventCallbacks(pDeviceInit, &PnpPowerCallbacks);

    IDD_CX_CLIENT_CONFIG IddConfig;
    IDD_CX_CLIENT_CONFIG_INIT(&IddConfig);

    // If the driver wishes to handle custom IoDeviceControl requests, it's necessary to use this callback since IddCx
    // redirects IoDeviceControl requests to an internal queue.
    // Qubes D4v3: enabled for IOCTL_QIDD_RELOAD_MODES (monitor-level replug without a PnP
    // device restart — full restarts disturb the Xen platform device).
    IddConfig.EvtIddCxDeviceIoControl = IddSampleIoDeviceControl;

    IddConfig.EvtIddCxAdapterInitFinished = IddSampleAdapterInitFinished;

    IddConfig.EvtIddCxParseMonitorDescription = IddSampleParseMonitorDescription;
    IddConfig.EvtIddCxMonitorGetDefaultDescriptionModes = IddSampleMonitorGetDefaultModes;
    IddConfig.EvtIddCxMonitorQueryTargetModes = IddSampleMonitorQueryModes;
    IddConfig.EvtIddCxAdapterCommitModes = IddSampleAdapterCommitModes;
    IddConfig.EvtIddCxMonitorAssignSwapChain = IddSampleMonitorAssignSwapChain;
    IddConfig.EvtIddCxMonitorUnassignSwapChain = IddSampleMonitorUnassignSwapChain;

    Status = IddCxDeviceInitConfig(pDeviceInit, &IddConfig);
    if (!NT_SUCCESS(Status))
    {
        return Status;
    }

    WDF_OBJECT_ATTRIBUTES Attr;
    WDF_OBJECT_ATTRIBUTES_INIT_CONTEXT_TYPE(&Attr, IndirectDeviceContextWrapper);
    Attr.EvtCleanupCallback = [](WDFOBJECT Object)
    {
        // Automatically cleanup the context when the WDF object is about to be deleted
        auto* pContext = WdfObjectGet_IndirectDeviceContextWrapper(Object);
        if (pContext)
        {
            pContext->Cleanup();
        }
    };

    WDFDEVICE Device = nullptr;
    Status = WdfDeviceCreate(&pDeviceInit, &Attr, &Device);
    if (!NT_SUCCESS(Status))
    {
        return Status;
    }

    Status = IddCxDeviceInitialize(Device);

    // Create a new device context object and attach it to the WDF device object
    auto* pContext = WdfObjectGet_IndirectDeviceContextWrapper(Device);
    pContext->pContext = new IndirectDeviceContext(Device);

    // DIAG: single-device driver; the global is diagnostic plumbing only.
    g_QubesDiagDevice = Device;
    QubesDiag(L"DiagDeviceAdd", L"t=%I64u", GetTickCount64());

    // Qubes D4v3: register the control device interface and create the reload work item.
    // Deliberately non-fatal: a failure here disables the IOCTL reload path only — the
    // device-restart fallback still reloads modes.
    (void) pContext->pContext->InitDeviceControl();

    return Status;
}

_Use_decl_annotations_
NTSTATUS IddSampleDeviceD0Entry(WDFDEVICE Device, WDF_POWER_DEVICE_STATE PreviousState)
{
    UNREFERENCED_PARAMETER(PreviousState);

    // This function is called by WDF to start the device in the fully-on power state.

    auto* pContext = WdfObjectGet_IndirectDeviceContextWrapper(Device);
    pContext->pContext->InitAdapter();

    return STATUS_SUCCESS;
}

#pragma region Direct3DDevice

Direct3DDevice::Direct3DDevice(LUID AdapterLuid) : AdapterLuid(AdapterLuid)
{

}

Direct3DDevice::Direct3DDevice()
{
    AdapterLuid = LUID{};
}

HRESULT Direct3DDevice::Init()
{
    // The DXGI factory could be cached, but if a new render adapter appears on the system, a new factory needs to be
    // created. If caching is desired, check DxgiFactory->IsCurrent() each time and recreate the factory if !IsCurrent.
    HRESULT hr = CreateDXGIFactory2(0, IID_PPV_ARGS(&DxgiFactory));
    if (FAILED(hr))
    {
        return hr;
    }

    // Find the specified render adapter
    hr = DxgiFactory->EnumAdapterByLuid(AdapterLuid, IID_PPV_ARGS(&Adapter));
    if (FAILED(hr))
    {
        return hr;
    }

    // Create a D3D device using the render adapter. BGRA support is required by the WHQL test suite.
    hr = D3D11CreateDevice(Adapter.Get(), D3D_DRIVER_TYPE_UNKNOWN, nullptr, D3D11_CREATE_DEVICE_BGRA_SUPPORT, nullptr, 0, D3D11_SDK_VERSION, &Device, nullptr, &DeviceContext);
    if (FAILED(hr))
    {
        // If creating the D3D device failed, it's possible the render GPU was lost (e.g. detachable GPU) or else the
        // system is in a transient state.
        return hr;
    }

    return S_OK;
}

#pragma endregion

#pragma region SwapChainProcessor

SwapChainProcessor::SwapChainProcessor(IDDCX_SWAPCHAIN hSwapChain, shared_ptr<Direct3DDevice> Device, HANDLE NewFrameEvent)
    : m_hSwapChain(hSwapChain), m_Device(Device), m_hAvailableBufferEvent(NewFrameEvent)
{
    m_hTerminateEvent.Attach(CreateEvent(nullptr, FALSE, FALSE, nullptr));

    // Immediately create and run the swap-chain processing thread, passing 'this' as the thread parameter
    m_hThread.Attach(CreateThread(nullptr, 0, RunThread, this, 0, nullptr));
}

SwapChainProcessor::~SwapChainProcessor()
{
    // Alert the swap-chain processing thread to terminate
    SetEvent(m_hTerminateEvent.Get());

    if (m_hThread.Get())
    {
        // Wait for the thread to terminate
        WaitForSingleObject(m_hThread.Get(), INFINITE);
    }
}

DWORD CALLBACK SwapChainProcessor::RunThread(LPVOID Argument)
{
    reinterpret_cast<SwapChainProcessor*>(Argument)->Run();
    return 0;
}

void SwapChainProcessor::Run()
{
    // For improved performance, make use of the Multimedia Class Scheduler Service, which will intelligently
    // prioritize this thread for improved throughput in high CPU-load scenarios.
    DWORD AvTask = 0;
    HANDLE AvTaskHandle = AvSetMmThreadCharacteristicsW(L"Distribution", &AvTask);

    RunCore();

    // Always delete the swap-chain object when swap-chain processing loop terminates in order to kick the system to
    // provide a new swap-chain if necessary.
    WdfObjectDelete((WDFOBJECT)m_hSwapChain);
    m_hSwapChain = nullptr;

    AvRevertMmThreadCharacteristics(AvTaskHandle);
}

void SwapChainProcessor::RunCore()
{
    // Get the DXGI device interface
    ComPtr<IDXGIDevice> DxgiDevice;
    HRESULT hr = m_Device->Device.As(&DxgiDevice);
    if (FAILED(hr))
    {
        return;
    }

    IDARG_IN_SWAPCHAINSETDEVICE SetDevice = {};
    SetDevice.pDevice = DxgiDevice.Get();

    hr = IddCxSwapChainSetDevice(m_hSwapChain, &SetDevice);
    if (FAILED(hr))
    {
        return;
    }

    // Acquire and release buffers in a loop
    for (;;)
    {
        ComPtr<IDXGIResource> AcquiredBuffer;

        // Ask for the next buffer from the producer
        IDARG_OUT_RELEASEANDACQUIREBUFFER Buffer = {};
        hr = IddCxSwapChainReleaseAndAcquireBuffer(m_hSwapChain, &Buffer);

        // AcquireBuffer immediately returns STATUS_PENDING if no buffer is yet available
        if (hr == E_PENDING)
        {
            // We must wait for a new buffer
            HANDLE WaitHandles [] =
            {
                m_hAvailableBufferEvent,
                m_hTerminateEvent.Get()
            };
            DWORD WaitResult = WaitForMultipleObjects(ARRAYSIZE(WaitHandles), WaitHandles, FALSE, 16);
            if (WaitResult == WAIT_OBJECT_0 || WaitResult == WAIT_TIMEOUT)
            {
                // We have a new buffer, so try the AcquireBuffer again
                continue;
            }
            else if (WaitResult == WAIT_OBJECT_0 + 1)
            {
                // We need to terminate
                break;
            }
            else
            {
                // The wait was cancelled or something unexpected happened
                hr = HRESULT_FROM_WIN32(WaitResult);
                break;
            }
        }
        else if (SUCCEEDED(hr))
        {
            // We have new frame to process, the surface has a reference on it that the driver has to release
            AcquiredBuffer.Attach(Buffer.MetaData.pSurface);

            // ==============================
            // TODO: Process the frame here
            //
            // This is the most performance-critical section of code in an IddCx driver. It's important that whatever
            // is done with the acquired surface be finished as quickly as possible. This operation could be:
            //  * a GPU copy to another buffer surface for later processing (such as a staging surface for mapping to CPU memory)
            //  * a GPU encode operation
            //  * a GPU VPBlt to another surface
            //  * a GPU custom compute shader encode operation
            // ==============================

            // We have finished processing this frame hence we release the reference on it.
            // If the driver forgets to release the reference to the surface, it will be leaked which results in the
            // surfaces being left around after swapchain is destroyed.
            // NOTE: Although in this sample we release reference to the surface here; the driver still
            // owns the Buffer.MetaData.pSurface surface until IddCxSwapChainReleaseAndAcquireBuffer returns
            // S_OK and gives us a new frame, a driver may want to use the surface in future to re-encode the desktop 
            // for better quality if there is no new frame for a while
            AcquiredBuffer.Reset();
            
            // Indicate to OS that we have finished inital processing of the frame, it is a hint that
            // OS could start preparing another frame
            hr = IddCxSwapChainFinishedProcessingFrame(m_hSwapChain);
            if (FAILED(hr))
            {
                break;
            }

            // ==============================
            // TODO: Report frame statistics once the asynchronous encode/send work is completed
            //
            // Drivers should report information about sub-frame timings, like encode time, send time, etc.
            // ==============================
            // IddCxSwapChainReportFrameStatistics(m_hSwapChain, ...);
        }
        else
        {
            // The swap-chain was likely abandoned (e.g. DXGI_ERROR_ACCESS_LOST), so exit the processing loop
            break;
        }
    }
}

#pragma endregion

#pragma region IndirectDeviceContext

IndirectDeviceContext::IndirectDeviceContext(_In_ WDFDEVICE WdfDevice) :
    m_WdfDevice(WdfDevice)
{
    m_Adapter = {};
}

IndirectDeviceContext::~IndirectDeviceContext()
{
}

void IndirectDeviceContext::InitAdapter()
{
    // ==============================
    // TODO: Update the below diagnostic information in accordance with the target hardware. The strings and version
    // numbers are used for telemetry and may be displayed to the user in some situations.
    //
    // This is also where static per-adapter capabilities are determined.
    // ==============================

    IDDCX_ADAPTER_CAPS AdapterCaps = {};
    AdapterCaps.Size = sizeof(AdapterCaps);

    // Declare basic feature support for the adapter (required)
    AdapterCaps.MaxMonitorsSupported = QUBES_IDD_MAX_MONITORS;
    AdapterCaps.EndPointDiagnostics.Size = sizeof(AdapterCaps.EndPointDiagnostics);
    AdapterCaps.EndPointDiagnostics.GammaSupport = IDDCX_FEATURE_IMPLEMENTATION_NONE;
    AdapterCaps.EndPointDiagnostics.TransmissionType = IDDCX_TRANSMISSION_TYPE_WIRED_OTHER;

    // Declare your device strings for telemetry (required)
    AdapterCaps.EndPointDiagnostics.pEndPointFriendlyName = L"IddSample Device";
    AdapterCaps.EndPointDiagnostics.pEndPointManufacturerName = L"Microsoft";
    AdapterCaps.EndPointDiagnostics.pEndPointModelName = L"IddSample Model";

    // Declare your hardware and firmware versions (required)
    IDDCX_ENDPOINT_VERSION Version = {};
    Version.Size = sizeof(Version);
    Version.MajorVer = 1;
    AdapterCaps.EndPointDiagnostics.pFirmwareVersion = &Version;
    AdapterCaps.EndPointDiagnostics.pHardwareVersion = &Version;

    // Initialize a WDF context that can store a pointer to the device context object
    WDF_OBJECT_ATTRIBUTES Attr;
    WDF_OBJECT_ATTRIBUTES_INIT_CONTEXT_TYPE(&Attr, IndirectDeviceContextWrapper);

    IDARG_IN_ADAPTER_INIT AdapterInit = {};
    AdapterInit.WdfDevice = m_WdfDevice;
    AdapterInit.pCaps = &AdapterCaps;
    AdapterInit.ObjectAttributes = &Attr;

    // Start the initialization of the adapter, which will trigger the AdapterFinishInit callback later
    IDARG_OUT_ADAPTER_INIT AdapterInitOut;
    NTSTATUS Status = IddCxAdapterInitAsync(&AdapterInit, &AdapterInitOut);

    if (NT_SUCCESS(Status))
    {
        // Store a reference to the WDF adapter handle
        m_Adapter = AdapterInitOut.AdapterObject;

        // Store the device context object into the WDF object context
        auto* pContext = WdfObjectGet_IndirectDeviceContextWrapper(AdapterInitOut.AdapterObject);
        pContext->pContext = this;
    }
}

NTSTATUS IndirectDeviceContext::FinishInit(UINT ConnectorIndex, const QubesMonitorSpec& Spec)
{
    if (ConnectorIndex >= QUBES_IDD_MAX_MONITORS)
    {
        return STATUS_INVALID_PARAMETER;
    }

    // ==============================
    // TODO: In a real driver, the EDID should be retrieved dynamically from a connected physical monitor. The EDIDs
    // provided here are purely for demonstration.
    // Monitor manufacturers are required to correctly fill in physical monitor attributes in order to allow the OS
    // to optimize settings like viewing distance and scale factor. Manufacturers should also use a unique serial
    // number every single device to ensure the OS can tell the monitors apart.
    // ==============================

    WDF_OBJECT_ATTRIBUTES Attr;
    WDF_OBJECT_ATTRIBUTES_INIT_CONTEXT_TYPE(&Attr, IndirectMonitorContextWrapper);
    // Qubes D4v3: monitors can now DEPART (IOCTL reload replug). IddCxMonitorDeparture
    // destroys the IDDCX_MONITOR object, so free the monitor context from the object's
    // cleanup callback instead of leaking it (the stock sample never departs a monitor
    // and sets no cleanup here).
    Attr.EvtCleanupCallback = [](WDFOBJECT Object)
    {
        auto* pContext = WdfObjectGet_IndirectMonitorContextWrapper(Object);
        if (pContext)
        {
            pContext->Cleanup();
        }
    };

    // In the sample driver, we report a monitor right away but a real driver would do this when a monitor connection event occurs
    IDDCX_MONITOR_INFO MonitorInfo = {};
    MonitorInfo.Size = sizeof(MonitorInfo);
    MonitorInfo.MonitorType = DISPLAYCONFIG_OUTPUT_TECHNOLOGY_HDMI;
    MonitorInfo.ConnectorIndex = ConnectorIndex;

    MonitorInfo.MonitorDescription.Size = sizeof(MonitorInfo.MonitorDescription);
    MonitorInfo.MonitorDescription.Type = IDDCX_MONITOR_DESCRIPTION_TYPE_EDID;
    // Qubes M1: always report the stable-identity Qubes EDID. Type stays
    // IDDCX_MONITOR_DESCRIPTION_TYPE_EDID; DataSize is the full 128-byte base block.
    // With DataSize != 0 the OS takes monitor modes from
    // EvtIddCxParseMonitorDescription, not GetDefaultDescriptionModes.
    // Per connector (owner 2026-12-18): its own serial and dom0's physical size; kept in the
    // device context so the buffer outlives this call.
    QubesBuildMonitorEdid(ConnectorIndex, Spec, m_Edids[ConnectorIndex]);
    QubesDiag(L"DiagMonitor", L"t=%I64u connector=%u size_mm=%ux%u", GetTickCount64(),
        ConnectorIndex, (UINT)Spec.WidthMm, (UINT)Spec.HeightMm);
    MonitorInfo.MonitorDescription.DataSize = (UINT) sizeof(m_Edids[ConnectorIndex]);
    MonitorInfo.MonitorDescription.pData = m_Edids[ConnectorIndex];

    // ==============================
    // TODO: The monitor's container ID should be distinct from "this" device's container ID if the monitor is not
    // permanently attached to the display adapter device object. The container ID is typically made unique for each
    // monitor and can be used to associate the monitor with other devices, like audio or input devices. In this
    // sample we generate a random container ID GUID, but it's best practice to choose a stable container ID for a
    // unique monitor or to use "this" device's container ID for a permanent/integrated monitor.
    // ==============================

    // Create a container ID
    CoCreateGuid(&MonitorInfo.MonitorContainerId);

    IDARG_IN_MONITORCREATE MonitorCreate = {};
    MonitorCreate.ObjectAttributes = &Attr;
    MonitorCreate.pMonitorInfo = &MonitorInfo;

    // Create a monitor object with the specified monitor descriptor
    IDARG_OUT_MONITORCREATE MonitorCreateOut;
    NTSTATUS Status = IddCxMonitorCreate(m_Adapter, &MonitorCreate, &MonitorCreateOut);
    if (NT_SUCCESS(Status))
    {
        // Create a new monitor context object and attach it to the Idd monitor object
        auto* pMonitorContextWrapper = WdfObjectGet_IndirectMonitorContextWrapper(MonitorCreateOut.MonitorObject);
        pMonitorContextWrapper->pContext = new IndirectMonitorContext(MonitorCreateOut.MonitorObject);

        // Tell the OS that the monitor has been plugged in
        IDARG_OUT_MONITORARRIVAL ArrivalOut;
        Status = IddCxMonitorArrival(MonitorCreateOut.MonitorObject, &ArrivalOut);
        if (NT_SUCCESS(Status))
        {
            // Qubes D4v3: remember the live monitor so IOCTL_QIDD_RELOAD_MODES can
            // depart and re-arrive it without a PnP device restart.
            m_Monitors[ConnectorIndex] = MonitorCreateOut.MonitorObject;
        }
    }

    return Status;
}

// ==============================
// Qubes D4v3: monitor-level mode reload (IOCTL_QIDD_RELOAD_MODES).
// Departure destroys every current monitor object; FinishInit then re-creates one monitor per
// entry of the registry 'Monitors' list (QubesReadRegistryMonitors, re-read here, so a new dom0
// layout takes effect on the same reload), and the arrival-path callbacks re-read the registry
// mode list (QubesReadRegistryModes). No PnP activity is involved — full device restarts
// (devcon/DICS_PROPCHANGE) were observed to disturb the Xen platform device (grant-revoke
// spins, lost event-channel delivery) and remain only as the fallback reload path.
// ==============================

NTSTATUS IndirectDeviceContext::InitDeviceControl()
{
    // Expose the control interface the session side opens.
    NTSTATUS Status = WdfDeviceCreateDeviceInterface(m_WdfDevice, &GUID_DEVINTERFACE_QIDD, nullptr);
    if (!NT_SUCCESS(Status))
    {
        return Status;
    }

    // One reusable work item; concurrent reloads are rejected with STATUS_DEVICE_BUSY.
    WDF_WORKITEM_CONFIG WorkItemConfig;
    WDF_WORKITEM_CONFIG_INIT(&WorkItemConfig, [](WDFWORKITEM WorkItem)
    {
        WDFDEVICE Device = (WDFDEVICE) WdfWorkItemGetParentObject(WorkItem);
        auto* pDeviceContextWrapper = WdfObjectGet_IndirectDeviceContextWrapper(Device);
        IndirectDeviceContext* pContext = pDeviceContextWrapper->pContext;

        NTSTATUS Status = pContext->ReloadModes();

        WDFREQUEST Request = pContext->m_PendingReloadRequest;
        pContext->m_PendingReloadRequest = nullptr;
        InterlockedExchange(&pContext->m_ReloadPending, 0);
        if (Request != nullptr)
        {
            WdfRequestComplete(Request, Status);
        }
    });

    WDF_OBJECT_ATTRIBUTES WorkItemAttr;
    WDF_OBJECT_ATTRIBUTES_INIT(&WorkItemAttr);
    WorkItemAttr.ParentObject = m_WdfDevice;

    return WdfWorkItemCreate(&WorkItemConfig, &WorkItemAttr, &m_ReloadWorkItem);
}

void IndirectDeviceContext::QueueReloadModes(WDFREQUEST Request)
{
    if (m_ReloadWorkItem == nullptr)
    {
        QubesDiag(L"DiagIoctl", L"t=%I64u NOT_READY (no work item)", GetTickCount64());
        WdfRequestComplete(Request, STATUS_DEVICE_NOT_READY);
        return;
    }
    if (InterlockedCompareExchange(&m_ReloadPending, 1, 0) != 0)
    {
        QubesDiag(L"DiagIoctl", L"t=%I64u BUSY (reload pending)", GetTickCount64());
        WdfRequestComplete(Request, STATUS_DEVICE_BUSY);
        return;
    }
    QubesDiag(L"DiagIoctl", L"t=%I64u queued", GetTickCount64());

    // Hand the request to the work item: the IOCTL is completed only after the
    // departure + re-arrival sequence has run, with its status. Departure/arrival are
    // not called on the IddCx IOCTL dispatch thread.
    m_PendingReloadRequest = Request;
    WdfWorkItemEnqueue(m_ReloadWorkItem);
}

NTSTATUS IndirectDeviceContext::ReloadModes()
{
    UINT Present = 0;
    for (UINT i = 0; i < QUBES_IDD_MAX_MONITORS; i++)
    {
        Present += (m_Monitors[i] != nullptr) ? 1 : 0;
    }
    QubesDiag(L"DiagReload", L"t=%I64u enter monitors=%u", GetTickCount64(), Present);
    for (UINT i = 0; i < QUBES_IDD_MAX_MONITORS; i++)
    {
        if (m_Monitors[i] == nullptr)
        {
            continue;
        }
        NTSTATUS Status = IddCxMonitorDeparture(m_Monitors[i]);
        if (!NT_SUCCESS(Status))
        {
            QubesDiag(L"DiagReload", L"t=%I64u departure of connector %u FAILED 0x%08X", GetTickCount64(),
                i, (UINT)Status);
            return Status;
        }
        // The departure destroyed the monitor object (its cleanup callback freed the
        // monitor context).
        m_Monitors[i] = nullptr;
    }

    // Re-create and re-arrive one monitor per dom0 monitor; connector i keeps serial i+1, so
    // each keeps its identity across reloads. The arrival-path callbacks re-read the mode list.
    const auto Monitors = QubesReadRegistryMonitors();
    NTSTATUS FiStatus = STATUS_SUCCESS;
    for (UINT i = 0; i < (UINT)Monitors.size(); i++)
    {
        NTSTATUS Status = FinishInit(i, Monitors[i]);
        if (!NT_SUCCESS(Status) && NT_SUCCESS(FiStatus))
        {
            FiStatus = Status;
        }
    }
    QubesDiag(L"DiagReload", L"t=%I64u exit monitors=%u finishinit=0x%08X", GetTickCount64(),
        (UINT)Monitors.size(), (UINT)FiStatus);
    return FiStatus;
}

IndirectMonitorContext::IndirectMonitorContext(_In_ IDDCX_MONITOR Monitor) :
    m_Monitor(Monitor)
{
}

IndirectMonitorContext::~IndirectMonitorContext()
{
    m_ProcessingThread.reset();
}

void IndirectMonitorContext::AssignSwapChain(IDDCX_SWAPCHAIN SwapChain, LUID RenderAdapter, HANDLE NewFrameEvent)
{
    m_ProcessingThread.reset();

    auto Device = make_shared<Direct3DDevice>(RenderAdapter);
    if (FAILED(Device->Init()))
    {
        // It's important to delete the swap-chain if D3D initialization fails, so that the OS knows to generate a new
        // swap-chain and try again.
        WdfObjectDelete(SwapChain);
    }
    else
    {
        // Create a new swap-chain processing thread
        m_ProcessingThread.reset(new SwapChainProcessor(SwapChain, Device, NewFrameEvent));
    }
}

void IndirectMonitorContext::UnassignSwapChain()
{
    // Stop processing the last swap-chain
    m_ProcessingThread.reset();
}

#pragma endregion

#pragma region DDI Callbacks

_Use_decl_annotations_
NTSTATUS IddSampleAdapterInitFinished(IDDCX_ADAPTER AdapterObject, const IDARG_IN_ADAPTER_INIT_FINISHED* pInArgs)
{
    // This is called when the OS has finished setting up the adapter for use by the IddCx driver. It's now possible
    // to report attached monitors.

    auto* pDeviceContextWrapper = WdfObjectGet_IndirectDeviceContextWrapper(AdapterObject);
    QubesDiag(L"DiagInitFinished", L"t=%I64u status=0x%08X", GetTickCount64(),
        (UINT)pInArgs->AdapterInitStatus);
    if (NT_SUCCESS(pInArgs->AdapterInitStatus))
    {
        // One monitor per dom0 monitor (the registry 'Monitors' list; one when it is absent).
        const auto Monitors = QubesReadRegistryMonitors();
        for (UINT i = 0; i < (UINT)Monitors.size(); i++)
        {
            pDeviceContextWrapper->pContext->FinishInit(i, Monitors[i]);
        }
    }

    return STATUS_SUCCESS;
}

_Use_decl_annotations_
NTSTATUS IddSampleAdapterCommitModes(IDDCX_ADAPTER AdapterObject, const IDARG_IN_COMMITMODES* pInArgs)
{
    UNREFERENCED_PARAMETER(AdapterObject);
    QubesDiag(L"DiagCommit", L"t=%I64u paths=%u", GetTickCount64(), pInArgs->PathCount);

    // For the sample, do nothing when modes are picked - the swap-chain is taken care of by IddCx

    // ==============================
    // TODO: In a real driver, this function would be used to reconfigure the device to commit the new modes. Loop
    // through pInArgs->pPaths and look for IDDCX_PATH_FLAGS_ACTIVE. Any path not active is inactive (e.g. the monitor
    // should be turned off).
    // ==============================

    return STATUS_SUCCESS;
}

_Use_decl_annotations_
NTSTATUS IddSampleParseMonitorDescription(const IDARG_IN_PARSEMONITORDESCRIPTION* pInArgs, IDARG_OUT_PARSEMONITORDESCRIPTION* pOutArgs)
{
    // ==============================
    // Qubes M1: with the stable EDID, THIS callback supplies the monitor modes. The
    // stock sample dispatches by memcmp-ing the incoming EDID against its hardcoded
    // blocks and returns STATUS_INVALID_PARAMETER for anything unknown — for a monitor
    // whose EDID is not in that table the callback yields no modes and the monitor
    // never comes up (the t2/d4v2-stable-edid failure). This driver reports exactly ONE
    // monitor with exactly ONE EDID, so every invocation is necessarily about that
    // monitor: never gate on the EDID content, always answer with the same list the
    // proven EDID-less path returns (BuildQubesMonitorModes = base + registry modes),
    // dynamic count, two-phase buffer protocol, preferred mode idx 0.
    // ==============================

    vector<IDDCX_MONITOR_MODE> MonitorModes = BuildQubesMonitorModes(IDDCX_MONITOR_MODE_ORIGIN_MONITORDESCRIPTOR);
    QubesDiag(L"DiagParse", L"t=%I64u inbuf=%u modes=%u", GetTickCount64(),
        pInArgs->MonitorModeBufferInputCount, (UINT)MonitorModes.size());

    pOutArgs->MonitorModeBufferOutputCount = (UINT) MonitorModes.size();

    if (pInArgs->MonitorModeBufferInputCount == 0)
    {
        // The caller was only asking for a count of modes
        return STATUS_SUCCESS;
    }
    if (pInArgs->MonitorModeBufferInputCount < MonitorModes.size())
    {
        // Guard against the registry growing between the size call and the fill call
        return STATUS_BUFFER_TOO_SMALL;
    }

    copy(MonitorModes.begin(), MonitorModes.end(), pInArgs->pMonitorModes);
    pOutArgs->PreferredMonitorModeIdx = 0;
    return STATUS_SUCCESS;
}

_Use_decl_annotations_
NTSTATUS IddSampleMonitorGetDefaultModes(IDDCX_MONITOR MonitorObject, const IDARG_IN_GETDEFAULTDESCRIPTIONMODES* pInArgs, IDARG_OUT_GETDEFAULTDESCRIPTIONMODES* pOutArgs)
{
    UNREFERENCED_PARAMETER(MonitorObject);

    // ==============================
    // TODO: In a real driver, this function would be called to generate monitor modes for a monitor with no EDID.
    // Drivers should report modes that are guaranteed to be supported by the transport protocol and by nearly all
    // monitors (such 640x480, 800x600, or 1024x768). If the driver has access to monitor modes from a descriptor other
    // than an EDID, those modes would also be reported here.
    // ==============================

    // Qubes M1: same list as EvtIddCxParseMonitorDescription (base + registry modes),
    // built by the shared helper so behavior does not depend on which callback fires.
    // This path only runs for a DataSize == 0 monitor, which M1 no longer reports.
    vector<IDDCX_MONITOR_MODE> MonitorModes = BuildQubesMonitorModes(IDDCX_MONITOR_MODE_ORIGIN_DRIVER);

    if (pInArgs->DefaultMonitorModeBufferInputCount == 0)
    {
        pOutArgs->DefaultMonitorModeBufferOutputCount = (UINT) MonitorModes.size();
    }
    else
    {
        // Guard against the registry changing between the size call and the fill call.
        UINT ModesToCopy = (UINT) MonitorModes.size();
        if (ModesToCopy > pInArgs->DefaultMonitorModeBufferInputCount)
        {
            ModesToCopy = pInArgs->DefaultMonitorModeBufferInputCount;
        }
        copy(MonitorModes.begin(), MonitorModes.begin() + ModesToCopy, pInArgs->pDefaultMonitorModes);

        pOutArgs->DefaultMonitorModeBufferOutputCount = ModesToCopy;
        pOutArgs->PreferredMonitorModeIdx = 0;
    }

    return STATUS_SUCCESS;
}

_Use_decl_annotations_
NTSTATUS IddSampleMonitorQueryModes(IDDCX_MONITOR MonitorObject, const IDARG_IN_QUERYTARGETMODES* pInArgs, IDARG_OUT_QUERYTARGETMODES* pOutArgs)
{
    UNREFERENCED_PARAMETER(MonitorObject);

    vector<IDDCX_TARGET_MODE> TargetModes;

    // Create a set of modes supported for frame processing and scan-out. These are typically not based on the
    // monitor's descriptor and instead are based on the static processing capability of the device. The OS will
    // report the available set of modes for a given output as the intersection of monitor modes with target modes.

    const DWORD VSync = QubesReadModeVSync();

    // A monitor mode is only reachable if a target mode matches it, rate included: publish the
    // configured rate for every built-in size, else raising ModeVSync would empty the intersection
    // and leave the guest with no modes at all.
    if (VSync != QUBES_IDD_MODE_VSYNC)
    {
        for (DWORD ModeIndex = 0; ModeIndex < ARRAYSIZE(s_SampleDefaultModes); ModeIndex++)
        {
            TargetModes.push_back(CreateIddCxTargetMode(
                s_SampleDefaultModes[ModeIndex].Width, s_SampleDefaultModes[ModeIndex].Height, VSync));
        }
    }

    TargetModes.push_back(CreateIddCxTargetMode(3840, 2160, 60));
    TargetModes.push_back(CreateIddCxTargetMode(2560, 1440, 144));
    TargetModes.push_back(CreateIddCxTargetMode(2560, 1440, 90));
    TargetModes.push_back(CreateIddCxTargetMode(2560, 1440, 60));
    TargetModes.push_back(CreateIddCxTargetMode(1920, 1080, 144));
    TargetModes.push_back(CreateIddCxTargetMode(1920, 1080, 90));
    TargetModes.push_back(CreateIddCxTargetMode(1920, 1080, 60));
    TargetModes.push_back(CreateIddCxTargetMode(1600,  900, 60));
    TargetModes.push_back(CreateIddCxTargetMode(1024,  768, 75));
    TargetModes.push_back(CreateIddCxTargetMode(1024,  768, 60));

    // Qubes D4: append the registry-declared modes (at 60 Hz) to the target list too —
    // the OS offers the intersection of monitor and target modes, so a registry mode is
    // only reachable if it is in both. Dedup against the built-ins above.
    const size_t BuiltInCount = TargetModes.size();
    for (const auto& RegMode : QubesReadRegistryModes())
    {
        bool bDuplicate = false;
        for (size_t ModeIndex = 0; ModeIndex < BuiltInCount; ModeIndex++)
        {
            const auto& Existing = TargetModes[ModeIndex].TargetVideoSignalInfo.targetVideoSignalInfo;
            if (Existing.activeSize.cx == RegMode.Width &&
                Existing.activeSize.cy == RegMode.Height &&
                Existing.vSyncFreq.Numerator == VSync)
            {
                bDuplicate = true;
                break;
            }
        }
        if (!bDuplicate)
        {
            TargetModes.push_back(CreateIddCxTargetMode(RegMode.Width, RegMode.Height, VSync));
        }
    }

    pOutArgs->TargetModeBufferOutputCount = (UINT) TargetModes.size();

    if (pInArgs->TargetModeBufferInputCount >= TargetModes.size())
    {
        copy(TargetModes.begin(), TargetModes.end(), pInArgs->pTargetModes);
    }

    return STATUS_SUCCESS;
}

_Use_decl_annotations_
NTSTATUS IddSampleMonitorAssignSwapChain(IDDCX_MONITOR MonitorObject, const IDARG_IN_SETSWAPCHAIN* pInArgs)
{
    auto* pMonitorContextWrapper = WdfObjectGet_IndirectMonitorContextWrapper(MonitorObject);
    pMonitorContextWrapper->pContext->AssignSwapChain(pInArgs->hSwapChain, pInArgs->RenderAdapterLuid, pInArgs->hNextSurfaceAvailable);
    return STATUS_SUCCESS;
}

_Use_decl_annotations_
NTSTATUS IddSampleMonitorUnassignSwapChain(IDDCX_MONITOR MonitorObject)
{
    auto* pMonitorContextWrapper = WdfObjectGet_IndirectMonitorContextWrapper(MonitorObject);
    pMonitorContextWrapper->pContext->UnassignSwapChain();
    return STATUS_SUCCESS;
}

// Qubes D4v3: IddCx redirects device I/O to an internal queue and hands it to this
// callback. Only IOCTL_QIDD_RELOAD_MODES is supported (no input/output buffers). The
// request is NOT completed here — QueueReloadModes hands it to a work item and completes
// it after the departure + re-arrival sequence, so the IddCx dispatch thread never
// blocks on IddCx monitor calls.
_Use_decl_annotations_
VOID IddSampleIoDeviceControl(WDFDEVICE Device, WDFREQUEST Request, size_t OutputBufferLength, size_t InputBufferLength, ULONG IoControlCode)
{
    UNREFERENCED_PARAMETER(OutputBufferLength);
    UNREFERENCED_PARAMETER(InputBufferLength);

    switch (IoControlCode)
    {
    case IOCTL_QIDD_RELOAD_MODES:
    {
        auto* pDeviceContextWrapper = WdfObjectGet_IndirectDeviceContextWrapper(Device);
        pDeviceContextWrapper->pContext->QueueReloadModes(Request);
        break;
    }
    default:
        WdfRequestComplete(Request, STATUS_INVALID_DEVICE_REQUEST);
        break;
    }
}

#pragma endregion
