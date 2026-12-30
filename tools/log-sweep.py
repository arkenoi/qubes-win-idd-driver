#!/usr/bin/env python3
"""log-sweep.py - the PROACTIVE LOG SWEEP: find the abnormality in our guest logs BEFORE it causes the crash.

WHY THIS EXISTS (owner, 2026-10-07: "could you look for such abnormalities in logs IN ADVANCE, not waiting
for crashes they cause?" and "use jev proactively"). For days the GUI watchdog logged, at ERROR, on every
guest shutdown: "Process 'gui-agent.exe' (PID N) exited with code 0x40010004 without this service asking it
to - the agent DIED", then relaunched the agent into a session that was ending - three agent instances per
shutdown, each a vchan setup with dom0 - and nobody read it until a dom0 dialog forced a hunt. In the same
logs a REQUESTED stop ended with "WinMain: WatchForEvents failed with error 0xb7" at ERROR: a stale error
code on a clean exit. Both were visible in the logs after every run. This tool reads them after every run.

THE DIVISION OF LABOUR (CLAUDE.md; .claude/skills/jev/SKILL.md): everything deterministic is CODE here -
parsing, normalizing lines to SIGNATURES, counting per signature per log family per boot, joining watchdog
launches and deaths to the shutdown markers, the metric thresholds. Every SEMANTIC judgment - "is this NEW
signature a defect, expected behaviour or noise?", "does this count rise / metric breach indicate a
defect?" - goes to Jev (tools/jev.py), batched as ONE call per run with one question per item (chunked only
past --jev-max questions). jev.py exit 2 = the judge did not run = the sweep is INCOMPLETE, never a pass.

    tools/log-sweep.py decode   <pull.txt> --out <logsdir>
        verifies the collector's stream (mgmt/harness/log-sweep-collect.ps1: base64 blocks + sha256 + line
        counts, the proven transfer shape) and writes <logsdir>/files/*, events.txt, meta.json. A count or
        hash mismatch, a truncated block or a missing END line FAILS (rc 1) - trust counts, not streams.
    tools/log-sweep.py analyze  <logsdir> --baseline <baseline.json> --out <report.json>
                                [--summary <txt>] [--since <utc iso>] [--label <s>] [--workdir <dir>]
                                [--jev-cmd <cmd>] [--jev-max N] [--no-jev]
        <logsdir> is a decode output (meta.json present) or any directory of collected logs (corpus mode:
        families from file names / content). Exit codes: 0 CLEAN, 1 FINDINGS (a metric breach or a
        Jev-classified defect), 3 DATA (a missing, empty, partial or unparseable log), 4 INCOMPLETE (the
        judge did not run, or items were left unjudged). 3 and 4 are never a pass.
    tools/log-sweep.py attribute <log|dir>... [--build <package_version>] [--mark <log>]
        WHICH BUILD WROTE THIS? The one attributor (version_is_prior), for every caller that needs the
        answer without running a whole analysis: tools/sweep-gate.sh, and a human about to read a mixed
        capture. One TSV row per file - path, module, versions, verdict, and the 1-based line numbers of
        the predecessor's and the unattributable lines inside it - then an ATTRIBUTE-RESULT trailer.
        `--mark <log>` prints that file with every line labelled PRIOR/UNATTR/CAND instead.
        Exit 1 = --build was named and NO module in this input declared it, so the input cannot carry a
        verdict about that build and the caller must refuse to grade rather than report counts.
    tools/log-sweep.py baseline-init --out <baseline.json> [--known-defect 'REGEX=ISSUE=REASON']...
                                     [--merge-from <baseline.json>] <report.json>...
        builds / refreshes the tracked baseline from analyze reports: Jev's folded verdicts become the
        statuses (defect -> known-defect, expected -> expected, noise -> benign, low confidence -> unsettled),
        the per-boot maxima become the rise ceilings. The baseline holds normalized PATTERNS and a reason
        each - never captured log content (the repo is public).

LOG FORMATS (designed from the code that writes them):
  agent / watchdog / qrexec / qubesdb / misc windows-utils   [YYYYMMDD.HHMMSS.mmm-TID-L] Function: message
  bridge.log, etw-proxy.log (tools/notifhost/qtb_shared.h BLog)   HH:MM:SS message  (local time, no date)
  installer (packaging/setup/Install-QwtImproved.ps1 Write-Log)   yyyy-MM-dd HH:mm:ss [LEVEL] message
                                                                  + '=== RESULT === {json}' trailers
  msi (msiexec /l*v)                                              MSI (s) (NN:NN) [HH:MM:SS:mmm]: message
  events (the collector's lines)   EV yyyy-MM-dd HH:mm:ss.fff [LogName] id=N level=N Provider: message
  guid / qrexec-dom0 / console (dom0-side, when present in the dir)   plain lines / bracketed timestamps

Stdlib only. Python 3.8+.
"""
from __future__ import annotations

import argparse
import base64
import datetime as dt
import hashlib
import heapq
import json
import os
import re
import subprocess
import sys
import time
from collections import Counter, defaultdict, namedtuple

VERSION = 1
MARK = "LSW "

# ----------------------------------------------------------------------------------------------- constants
# Which of our executables / services / tasks an event-log record must name to count as OURS.
OUR_EXES_RE = re.compile(
    r"(?i)\b(gui-agent|gui-watchdog|wgcbroker|notifhost|etwproxy|qrexec-agent|qrexec-wrapper|qrexec-client-vm|"
    r"qubesdb-daemon|qwtng-netsetup|network-setup|relocate-dir|set-gui-mode|file-receiver|qubes-updates-relay|"
    r"disable-autosleep|toastfire|winid|bind-dirs)(\.exe)?\b")
OUR_SERVICES_RE = re.compile(r"(?i)(QdbDaemon|QrexecAgent|QubesDB daemon|Qubes RPC agent|QubesGuiWatchdog|QgaWatchdog|QwtngNetSetup|Qubes [A-Za-z ]*(DB|qrexec|GUI|PV NIC)|Qubes Windows Tools)")
OUR_TASKS_RE = re.compile(r"(?i)\\?(Qwt[A-Za-z]+|Qubes[A-Za-z]+)")

# INFO lines that are always worth a signature (the task's always-suspicious list, plus the words the agent
# and watchdog use for the same events).
SUSPICIOUS_RE = re.compile(
    r"(?i)\b(died|death|dies|relaunch\w*|restart\w*|crash\w*|fallback|falls back|falling back|timed out|timeout|"
    r"refus\w+|stuck|hung|hang\b|LOST|ANOMALY|A6LEAK|QGAHANDSHAKE|awaiting for a vchan client|vchan client has connected|"
    r"disconnect\w*|not running|going down|exited with code|is gone|asked '.*' to exit|preshutdown|terminat\w+|"
    r"backing off|deaf|withheld|not shown|unmapped unpainted|reaping|reap\b|wedge|exiting)\b")
# Levelless logs (bridge / etw-proxy / plain): E and W by vocabulary; a routine line that merely CONTAINS one of
# these words is still shown to Jev, which is the point.
# CASE-INSENSITIVE, and FAILED is in it. The old list was case-SENSITIVE with only FAIL / failed /
# Failed, so "\bFAIL\b" could not match "FAILED" and neither could the lowercase forms: an
# ALL-CAPS "FAILED:" was invisible to the error vocabulary. That is not hypothetical - it is the
# prefix guest/pvnic-selfprime.ps1's own Fault() writes (`L "FAILED: $why"`), so a REAL PV NIC fault
# was graded WARNING by this gate. Measured 2026-10-08: "...nothing to apply - but an earlier step
# FAILED (...)" came back level=W. Owner the same day: "visible error on actual failure".
# The zero-counter rule above runs FIRST, so "failed=0" is still not an error.
# THE BLOG ERROR/WARNING VOCABULARY WAS DELETED HERE on 2026-10-14, not outranked. It was a
# 188-term error/warning alternation plus SIXTEEN regexes that were exceptions to it
# (BLOG_E_RE, BLOG_W_RE, BLOG_ZERO_COUNTER_RE, BLOG_NONZERO_COUNTER_RE,
# BLOG_BENIGN_CONCLUSION_RE), and every one of those exceptions existed because an earlier guess
# had been wrong. The record, kept because the incidents are the argument:
#   - "absent" inside "/qubes-ip absent, no vif device: no netvm, nothing to apply" was graded a
#     WARNING. That line is guest/pvnic-selfprime's statement that the state is CORRECT - its
#     function is literally named Ok - and it was 12 of the 132 warning lines on a CLEAN cycle,
#     plus 4 more from the bridge's scheduled "LIST trig=retry" matching "retry".
#   - "errors=12" was graded INFO, because \berror\b does not match the plural: a record
#     reporting twelve failures read as routine. Found by the check written for the zero case.
#   - "FAILED:" in ALL CAPS was invisible while the list was case-sensitive, which is the prefix
#     guest/pvnic-selfprime's own Fault() writes - so a REAL PV NIC fault was graded a warning.
#   Jev scored that analyzer-defect class 0.76.
# The writers declare now (tools/notifhost/qtb_shared.h: BLog -> "[INFO] ", BLogW, BLogE), so
# blog_level reads the tag and NOTHING infers a severity from words. A line with no tag is
# recorded as undeclared and reported - a gap to close at the writer, not a riddle to solve here.
# The owner, twice: "NO FUCKING SHAPES", and "severity is wired on logger side and evaluated by
# sweeper irregardless of message text".
KV_PAIR_RE = re.compile(r"(?<![A-Za-z0-9_])[A-Za-z_][A-Za-z0-9_]*=[^\s]+")
STALE_ERR_RE = re.compile(r"failed with error 0x0\b")
# A CRASH IS NOT A FAILED WRITE, AND UNTIL 2026-10-26 THEY SHARED ONE GATE. qubesdb-daemon took
# c0000005 at its own service stop in cell WIN10-reinstall of campaign rel-40243956400-r2
# (QDBSTOPUAF, fixed in 3d532770) and the sweep caught it ONLY as error_lines_undeclared 1 plus
# signatures_unclassified 1 - the same line counted twice by two P2 metrics, either of which a
# `--declare-error` would have excused. A process dying inside our own code is the most severe thing
# this analyser can see in a log, so it gets its own P1 count and no declaration path. The pattern is
# the unhandled-exception filter's own head, which error.c keeps byte-identical for exactly this kind
# of consumer (winutils/src/error.c, ErrUEF).
CRASH_RE = re.compile(r"\bUnhandled exception [0-9a-fA-F]{8}\b")
# `Note: 1:` AND BARE `Rollback` WERE DROPPED FROM THIS SELECTOR, 2026-10-23, and the reason is that
# the 2026-10-08 fix for them was only half of one. That day's measurement (see parse_msi) found that
# `Rollback` alone matched the rollback actions EVERY healthy install SCHEDULES up front - 168 of a
# successful upgrade's 171 error lines - and the fix was to split the level so they became W instead
# of E. That was enough while only ERRORS were gated. On 2026-10-23 signatures_unclassified began
# gating ERROR *and WARNING* at P1, which made the leftover SELECTION load-bearing again: on
# acceptance run 40006931995 win10-clean failed with 13 unclassified signatures, TEN of them these.
#   `Note: 1:`   is the engine's routine probe result - every kept line was `Note: 1: 2 2: <path>
#                3: -2147287038`, i.e. file-not-found while deciding what to install
#                (inprogressinstallinfo.ipi, Wix4CertificateHash, three SendTo\*.lnk shortcuts).
#   `Rollback`   matched `RollbackInfo(...)` scheduling and any PROPERTY NAME containing the word -
#                here WiX's own `Wix4RollbackAddMachineCertificate_X64`, in CustomActionSchedule and
#                two PROPERTY CHANGE lines. Nothing was rolling back; the install succeeded.
# A REAL FAILURE IS UNTOUCHED: a rollback that RAN says `rolled back`, a failed action says
# `Return value 3`, the engine says `MainEngineThread is returning <nonzero>` - all still selected
# AND still E. Jev: narrowing sound 0.90, a real rollback still caught 0.88.
MSI_SUSPECT_RE = re.compile(r"(Return value 3|Installation (failed|success or error status: [1-9])|\bError \d+|-- Error|Failed to|rolled back)")

# Lines that are not log lines and not a defect either: the cmd.exe banner a `type` pull carries, blanks,
# the previous instruments' prefixes, an installer JSON trailer (parsed separately).
IGNORE_LINE_RE = re.compile(r"^(\ufeff?\s*$|Microsoft Windows \[Version|\(c\) Microsoft Corporation|[A-Za-z]:\\.*>|THC |DR |E2EMARK-|=== PRECONDITION ===)")

# The event records the sweep keeps (the collector pre-filters the same way; a corpus pull may carry more).
EV_MARKER_IDS = {1074, 1076, 13, 6005, 6006, 6008, 6009, 6013}
EV_SERVICE_IDS = {7000, 7009, 7011, 7022, 7023, 7024, 7031, 7034, 7036, 7040, 7043, 7045}


TASK_RETURN_CODE_RE = re.compile(r"with return code (-?\d+)")


def task_record_is_failure(eid, msg, rc=None):
    """Is this TaskScheduler 201/203/329 record for one of our tasks actually a FAILURE?

    THE CODE IS THE RECORD'S ResultCode FIELD (rc=N on the EV line, which the collector writes since
    2026-11-12); the English "with return code N" is read only from a capture that predates it.
    MEASURED 2026-11-12 on win11de-os20 (German 25H2): the message is in the guest's language, the one
    201 in the window was a success with code 0, it matched no English pattern, and it was counted -
    task_failures 1 on a guest with no failed task.

    MEASURED 2026-10-09 on win11-acc. task_failures counted every 201 and 203 for one of our tasks,
    and 201 is "Task Scheduler SUCCESSFULLY COMPLETED task X ... with return code N". Our tasks are
    supposed to run and complete at every boot - QubesPvNic, QwtModuleBases,
    QubesPvNicRearm, QwtDeathReporter - so every healthy boot contributed records to a metric whose
    threshold is max 0, and the gate could never read 0 however clean the guest was. In that
    capture's window there were five such records: four with RETURN CODE 0, and one QwtDeathReporter
    with 2147943691 = 0x8007045B = ERROR_SHUTDOWN_IN_PROGRESS - the shutdown reaping a task, which
    this file ALREADY excuses for id=203 and which guest/qwt-report-death.ps1 accepts on its own.
    So: a 201 is a failure only when it carries a NON-ZERO return code that is not one of the
    shutdown codes; a 203 that reached here is a real launch failure, because event_wanted has
    already dropped the shutdown-refused ones. A record with no parsable return code is counted -
    missing data is not an excuse.
    WHAT THIS SIGNAL CANNOT SEE, so that nobody reads more into a 0 than it carries: a task that
    FAILED and still reported return code 0 is indistinguishable from one that worked, in this
    record. That defect surfaces in the task's own log, which the sweep reads separately, not here -
    Jev put this change's residual exactly there (zero-code-failure-missed 0.68).
    """
    if eid == 203:
        return True
    # 329 - "terminated ... due to exceeding the time allocated for execution". A HANG, and the one
    # record that says so: the 201 the same kill writes carries 2147943691, which the shutdown codes
    # below excuse because the shutdown reap leaves it too (measured 2026-10-30, three arms). Stated
    # rather than left to the no-parsable-code branch: 329 carries no return code AT ALL (its
    # EventData is TaskName + TaskInstanceId, measured off the provider manifest on win11r 26300),
    # so it would reach that branch and be counted for the right reason by accident.
    if eid == 329:
        return True
    if rc is not None:
        code = rc
    else:
        m = TASK_RETURN_CODE_RE.search(msg or "")
        if not m:
            return True
        code = int(m.group(1))
    if code == 0:
        return False
    return not SHUTDOWN_RESULT_CODES_RE.search(str(code))


def event_wanted(log, eid, provider, msg):
    if provider == "Qubes Windows Tools":
        return True
    if log == "System":
        if eid in EV_MARKER_IDS:
            return True
        if eid == 12 and provider == "Microsoft-Windows-Kernel-General":
            return True
        # A LOG WAS CLEARED, and this is Windows saying so rather than us inferring it from a count.
        # THE ID LIST LIVES IN TWO PLACES and the first fix changed one: log-sweep-collect.ps1 asked
        # for 104 in the System ids, and without this arm the record was captured into events.txt and
        # then DROPPED here, so a wipe never became a signature and never reached the gate. MEASURED on
        # win11r-sup 2026-11-09: "The Application log file was cleared." sat in events.txt while
        # signatures_unclassified stayed 0. What this replaces could not fire at all - a predicate on
        # "enabled and RecordCount 0", when Windows had already written a record by the time
        # `wevtutil cl` returned (numberOfLogRecords: 1 on the very next read, 4 a minute later).
        if eid == 104 and provider == "Microsoft-Windows-Eventlog":
            return True
        if eid == 1001 and "BugCheck" in provider:
            return True
        if eid == 41 and "Kernel-Power" in provider:
            return True
        if eid == 109 and "Kernel-Power" in provider:
            return True
        if eid in EV_SERVICE_IDS and OUR_SERVICES_RE.search(msg):
            return True
        return False
    if log == "Application":
        return eid in (1000, 1001, 1026) and bool(OUR_EXES_RE.search(msg))
    if "LocalSessionManager" in log:
        return eid in (21, 22, 23, 24, 25, 54)
    if "TaskScheduler" in log:
        if eid not in (201, 203, 329) or not OUR_TASKS_RE.search(msg):
            return False
        # A LAUNCH THE SYSTEM REFUSED BECAUSE IT WAS SHUTTING DOWN IS NOT A TASK FAILURE. Task
        # Scheduler reports id=203 "failed to launch action" with an Error Value, and when that
        # value is ERROR_SHUTDOWN_IN_PROGRESS the scheduler is saying the action never started
        # because the machine was going down - which is the one case guest/qwt-report-death.ps1
        # already accepts on its own (QwtShutdownResultCodes), while this event-level count did not.
        # MEASURED on win11r-err, 2026-10-08: \QwtDeathReporter, id=203, "Error Value: 2147943515"
        # = 0x8007045B, on a CLEAN cycle - one of the 48 undeclared error lines, for a shutdown
        # doing exactly what it should. The codes are matched in both notations because the event
        # text carries the decimal and our own records carry the hex.
        if eid == 203 and SHUTDOWN_LAUNCH_REFUSAL_RE.search(msg):
            return False
        return True
    return False

# Two prefix shapes, both accepted: since 2026-10-07 the numbers are PID:TID (one log file per
# module, so a line has to say which process wrote it), and before that there was one number and
# it was the TID. Guests still hold logs in the old shape, so dropping it would blind the gate.
# ERROR_SHUTDOWN_IN_PROGRESS (win32 1115) and ERROR_SHUTDOWN_CLUSTER_INVALID (1291), the two the
# scheduler has been seen to report while a guest goes down, in the decimal the event text uses and
# the hex our own records use. Anchored to the event's "Error Value" field so a code appearing in a
# task NAME or a message body cannot excuse a real launch failure.
# The same two codes as SHUTDOWN_LAUNCH_REFUSAL_RE, matched as a BARE value, for the "with return
# code N" field of a 201 - where there is no "Error Value:" label to anchor to.
SHUTDOWN_RESULT_CODES_RE = re.compile(r"^(?:2147943515|2147943691)$")
SHUTDOWN_LAUNCH_REFUSAL_RE = re.compile(r"(?i)Error Value:\s*(?:2147943515|2147943691|0x8007045[bB]|0x8007050[bB])\b")

WINUTILS_RE = re.compile(r"^\ufeff?\[(\d{8})\.(\d{6})\.(\d{3})-(\d+)(?::(\d+))?-([IWEDV])\] (?:([A-Za-z0-9_]+): )?(.*)$")
DUMPWINDOWS_ROW_RE = re.compile(r"^0x[0-9a-f]+: \(")   # gui-agent DumpWindows' LogDebugRaw row (main.c)
BLOG_RE = re.compile(r"^\ufeff?(\d\d):(\d\d):(\d\d) (.*)$")
INSTALLER_RE = re.compile(r"^\ufeff?(\d{4})-(\d\d)-(\d\d) (\d\d):(\d\d):(\d\d) \[(INFO|WARN|ERROR|FATAL|DEBUG)\] (.*)$")
RESULT_RE = re.compile(r"^\ufeff?=== RESULT === (\{.*\})\s*$")
# How far the guest's clock may be from this host's UTC before a --since window is untrustworthy.
# The analyze runs within a minute or two of the collection, so this is generous and still catches
# the three-hour skew measured on win11r-logvol.
CLOCK_SKEW_TOLERANCE_S = 300

MSI_RE = re.compile(r"^\ufeff?MSI \([sc]\) \([0-9A-Fa-f:!]+\) \[(\d\d):(\d\d):(\d\d):(\d{3})\]: ?(.*)$")
# rc=N: a TaskScheduler 201's ResultCode field, when the collector carried it (see task_record_is_failure)
EV_RE = re.compile(r"^EV (\d{4})-(\d\d)-(\d\d) (\d\d):(\d\d):(\d\d)\.(\d{3}) \[([^\]]+)\] id=(\d+) level=(\d+)(?: rc=(-?\d+))? ([^:]*): ?(.*)$")
EV_NONE_RE = re.compile(r"^EV NONE \[([^\]]+)\]")
EV_ERR_RE = re.compile(r"^EV ERR \[([^\]]+)\] ?(.*)$")
CONSOLE_RE = re.compile(r"^\[(\d{4})-(\d\d)-(\d\d) (\d\d):(\d\d):(\d\d)\] ?(.*)$")
QREXEC_DOM0_RE = re.compile(r"^(\d{4})-(\d\d)-(\d\d) (\d\d):(\d\d):(\d\d)\.(\d+) qrexec-daemon\[\d+\]: (.*)$")

# EVERY MODULE THAT WRITES THROUGH windows-utils' log.c UNDER ITS OWN NAME (LogInitDefault names the
# file after the executable: `<module>-<yyyyMMdd>.log`, and before the one-file-per-module patch
# `<module>-<yyyyMMdd>-<hhmmss>-<pid>.log`). The shipped executables are the installer's list
# (upstream/ro/qubes-installer-qubes-os-windows-tools/vs2022/installer/*.wxs, less xenagent and
# xenbus_monitor, which are the PV drivers' own); gui-agent, gui-watchdog, the qrexec trio and
# qubesdb-daemon have families of their own below. Ours: the updates relay and its handlers
# (LogStart/LogInit in guest/qubes-updates-relay.cs), the netsetup service and PowerShell, both named
# after the process that loaded the library (docs/ADR-logging.md item 4); the display driver, which loads
# the library at run time as module qubes-idd (driver/IddSampleDriver/Driver.cpp QubesDiag).
WINUTILS_MODULES = ("advertise-tools", "autologon", "clipboard-copy", "clipboard-paste", "file-receiver",
                    "file-sender", "get-image-rgba", "network-setup", "open-in-vm", "open-url", "qubesdb-cmd",
                    "set-gui-mode", "vm-file-editor", "wait-for-logon",
                    "qubes-updates-relay", "relay-handler", "qwtng-netsetup", "powershell", "qubes-idd")
_WU_MOD_RX = "|".join(re.escape(m) for m in WINUTILS_MODULES)

FAMILY_BY_NAME = [
    (re.compile(r"(?i)^gui-agent-\d{8}-\d{6}-\d+\.log$|^agent\d*\.log$|gui-agent.*\.log$"), "agent"),
    (re.compile(r"(?i)^gui-watchdog-.*\.log$|watchdog.*\.log$"), "watchdog"),
    (re.compile(r"(?i)^qrexec-(agent|wrapper|client-vm)-.*\.log$"), "qrexec"),
    (re.compile(r"(?i)^qubesdb-daemon-.*\.log$|^qubesdb.*\.log$"), "qubesdb"),
    (re.compile(r"(?i)^etw-proxy\.log(\.old)?$"), "etwproxy"),
    (re.compile(r"(?i)^bridge\.log(\.old)?$"), "bridge"),
    (re.compile(r"(?i)^qwt-(un)?install\.log$|msi-verbose\.log$|qwt-msi.*\.log$"), "msi"),
    (re.compile(r"(?i)qwt-improved-install\.log$|-final\.log$|-install\.log$"), "installer"),
    (re.compile(r"(?i)^guid\..*\.log$"), "guid"),
    (re.compile(r"(?i)^qrexec\..*\.log$"), "qrexec-dom0"),
    (re.compile(r"(?i)^guest-.*\.log$"), "console"),
    (re.compile(r"(?i)^events\.txt$"), "events"),
    # relocate-dir SHIPS in windows-utils, but it is not a windows-utils-shaped writer: it is a native
    # ntdll image logging through its own NtLog (core-agent/src/relocate-dir/main.c:89), the same
    # `[*]/[D]/[~]/>/-/[!]` shape bind-dirs writes, with no per-line timestamp and no [LEVEL] field. The
    # winutils parser understood NOT ONE of its lines, and because winutils is a STRUCTURED family the
    # unparsed ratio tripped: 9070 unparsed of 9070 scanned on the 4.3.39 campaign's win10 cells and
    # 10234 on the win11 cells -> unaccounted-lines -> INVALID-SWEEP-DATA -> SIX cells ungraded, over a
    # file whose content was never the problem. It goes to the family that already reads that writer.
    (re.compile(r"(?i)^relocate-dir-.*\.log$"), "binddirs"),
    # disable-autosleep is kept from the earlier rule and has no writer in today's trees.
    (re.compile(r"(?i)^(" + _WU_MOD_RX + r"|disable-autosleep)-.*\.log$"), "winutils"),
    # qwt-report-death.ps1's record: `yyyy-MM-dd HH:mm:ss [LEVEL] msg`, the installer's line shape, and
    # the family the content sniffer already gave it - by NAME now, so its baseline keys stay as they are.
    (re.compile(r"(?i)^qwt-deaths\.log$"), "installer"),
    (re.compile(r"(?i)^dism-\d{8}\.log$"), "dism"),
    (re.compile(r"(?i)^bind-dirs.*\.(log|txt)$"), "binddirs"),
    # The PowerShell qrexec services log through core-agent/src/qubes-rpc-services/log.ps1, one
    # file per script per day: "<script>.ps1-YYYYMMDD.log". Their prefix now carries a pid, so
    # WINUTILS_RE matches and the content sniffer would reach the same answer - but by NAME is
    # deterministic, where sniffing depends on the first five lines of whichever file is read.
    (re.compile(r"(?i)^[A-Za-z0-9._-]+\.ps1-\d{8}\.log$"), "winutils"),
    (re.compile(r"(?i)^qwt-fi-.*\.txt$"), "marker"),
]
WINUTILS_FAMILIES = {"agent", "watchdog", "qrexec", "qubesdb", "winutils"}
BLOG_FAMILIES = {"bridge", "etwproxy", "blog"}
STRUCTURED_FAMILIES = WINUTILS_FAMILIES | BLOG_FAMILIES | {"installer", "events", "msi", "dism"}
# WHO OWNS THE LINE. Owner, 2026-10-08, after lifting the blanket no-warnings rule: "in our
# components, though, it stands. warning means something is not quite normal, yet workable."
# That rule can only be measured if the count is SPLIT, because the single biggest warning source on
# a clean cycle is not ours: 135 of 132+ lines were qubesdb-daemon's "QpsRead ... failed: 109", a
# client closing its pipe normally, from a binary qwt-full.yml:513 says is "deliberately NOT built
# (wave 3: boot-critical service)" and therefore ships from the stock MSI.
#   OURS   - this repo builds or ships it: the agent and watchdog, core-agent's qrexec pieces, the
#            windows-utils modules and the PowerShell rpc services (winutils), the toast bridge and
#            ETW proxy, our installer, bind-dirs, and the levelless logs our own scripts write.
#   STOCK  - shipped from the stock QWT MSI and deliberately not built here.
#   OTHER  - not a guest component of ours at all (msiexec's own log, the dom0 side, the PV console,
#            event records), or 'plain', whose owner is by definition unknown.
OUR_FAMILIES   = {"agent", "watchdog", "qrexec", "winutils", "bridge", "etwproxy", "installer", "binddirs", "blog"}

# WHAT ACCOUNTS FOR A FILE (docs/ADR-logging.md item 7, "Kind"). Every file the collector lists (LSW
# ACCT: the whole log directory, item 6's logs at their fixed paths, item 4's old paths) must match
# EXACTLY ONE rule here by name - a log-directory file by its path inside the directory, any other by
# its full path. No match, or two, is `unaccounted-file`; a family found by sniffing, or `plain` as
# the fallback, never accounts for a file. Each rule is (kind, family, full-match regex):
#   log        a product log family
#   legacy     a legacy per-process name: `<module>-<yyyyMMdd>-<hhmmss>-<pid>.log`, written before the
#              one-file-per-module patch and still found on guests a predecessor build ran on
#   oldpath    item 4's "was" column: `stray` when written inside the window by the build under test
#   exception  item 6's logs at their fixed paths
#   state      not a log (item 5's three files, a result record)
#   harness    written by this rig, not by anything that ships
# `family` is the parser the file is read with, and it wins over the collector's hint and over
# FAMILY_BY_NAME, so a file is parsed by the rule that accounts for it. None: the file holds no log
# lines and is checked for its kind only.
ACCT_LOGDIR_RULES = [
    ("log", "agent", r"gui-agent-\d{8}\.log"),
    ("log", "watchdog", r"gui-watchdog-\d{8}\.log"),
    ("log", "qrexec", r"qrexec-(?:agent|wrapper|client-vm)-\d{8}\.log"),
    ("log", "qubesdb", r"qubesdb-daemon-\d{8}\.log"),
    ("log", "winutils", r"(?:" + _WU_MOD_RX + r")-\d{8}\.log"),
    # core-agent/src/qubes-rpc-services/log.ps1 names the file after the script: `<script>.ps1-<d>.log`
    ("log", "winutils", r"[A-Za-z0-9._-]+\.ps1-\d{8}\.log"),
    ("log", "bridge", r"bridge\.log(?:\.old)?"),
    ("log", "etwproxy", r"etw-proxy\.log(?:\.old)?"),
    ("log", "installer", r"qwt-deaths\.log"),
    # the installer's mirror of C:\qwt-improved-install.log (b47325e5)
    ("log", "installer", r"qwt-improved-install\.log"),
    ("log", "binddirs", r"bind-dirs(?:\.prev)?\.log"),
    ("log", "dism", r"dism-\d{8}\.log"),
    ("legacy", "agent", r"gui-agent-\d{8}-\d{6}-\d+\.log"),
    ("legacy", "watchdog", r"gui-watchdog-\d{8}-\d{6}-\d+\.log"),
    ("legacy", "qrexec", r"qrexec-(?:agent|wrapper|client-vm)-\d{8}-\d{6}-\d+\.log"),
    ("legacy", "qubesdb", r"qubesdb-daemon-\d{8}-\d{6}-\d+\.log"),
    ("legacy", "winutils", r"(?:" + _WU_MOD_RX + r")-\d{8}-\d{6}-\d+\.log"),
    # the reboot-cause recorder's old file, `[yyyyMMdd.HHmmss] id=...` with no level (now
    # record-reboot-cause.ps1-<d>.log); "an old path inside the directory takes the legacy kind"
    ("oldpath", "plain", r"reboot-audit\.log"),
    # item 5: not logs - the build under test keeps them in C:\ProgramData\Qubes and bin, so a copy
    # here is an older install's
    ("state", None, r"qwt-death-watermark\.json"),
    ("state", None, r"reboot-audit\.last"),
    ("state", None, r"record-reboot-cause\.ps1"),
    # bind-dirs' per-boot result record (guest/bind-dirs-status.ps1 reads it)
    ("state", None, r"bind-dirs-result\.txt"),
    # mgmt/harness/arm-module-bases.sh writes it INTO the guest log directory
    ("harness", None, r"module-bases\.txt"),
    # mgmt/harness/logvol-lib.sh logvol_prove_roundtrip: the nonce it writes into the directory the
    # product resolves, to prove the log volume round trip (`LVPROOF-<utc>-<pid>-<random>.proof`)
    ("harness", None, r"LVPROOF-\d{8}T\d{6}Z-\d+-\d+\.proof"),
]
ACCT_FIXED_RULES = [
    ("exception", "installer", r"c:\\qwt-improved-install\.log"),
    ("exception", "msi", r"c:\\qwt-(?:un)?install\.log"),
    # stays an "exception" (it writes at C:\, ADR item 6d) but in bind-dirs' family: same NtLog writer
    ("exception", "binddirs", r"c:\\relocate-dir-\d{8}-\d{6}\.log"),
    ("exception", "plain", r"c:\\qubes-win-idd-setup\.log"),
    ("exception", "plain", r"c:\\qubes-de-firstlogon\.log"),
    # the families are the old shapes': `HH:mm:ss [LVL] msg` (updater, activate/deactivate-idd), BLog-like
    # undated (PV NIC, netsetup), DISM's own, and `HH:mm:ss.fff msg` / custom, which no parser reads
    ("oldpath", "blog", r"c:\\programdata\\qubes\\wu\\agent\.log"),
    ("oldpath", "dism", r"c:\\programdata\\qubes\\wu\\dism\.log"),
    ("oldpath", "plain", r"c:\\programdata\\qubes\\wu\\(?:qubes-updates-relay|relay-handler)\.log"),
    ("oldpath", "plain", r"c:\\programdata\\qubes\\vmupdate-shim\.log"),
    ("oldpath", "blog", r"c:\\programdata\\qubes(?:pvnic|netsetup)\.log"),
    ("oldpath", "blog", r"q:\\qwtng-netsetup\.log"),
    ("oldpath", "blog", r"c:\\qwt-idd-(?:de)?activate\.log"),
    # the display driver's hand-written append until it logged through windows-utils (qubes-idd-<d>.log)
    ("oldpath", "plain", r"c:\\programdata\\qubesidd-diag\.log"),
    ("oldpath", "plain", r"c:\\users\\public\\documents\\qubes logs\\reboot-audit\.log"),
]
_ACCT_LOGDIR = [(k, f, re.compile(rx, re.I)) for k, f, rx in ACCT_LOGDIR_RULES]
_ACCT_FIXED = [(k, f, re.compile(rx, re.I)) for k, f, rx in ACCT_FIXED_RULES]


def acct_kinds(origin, key):
    """Every rule that matches: (kind, family) pairs. Exactly one accounts for the file."""
    if origin == "logdir":
        return [(k, f) for k, f, rx in _ACCT_LOGDIR if rx.fullmatch(key or "")]
    return [(k, f) for k, f, rx in _ACCT_FIXED if rx.fullmatch((key or "").lower())]


def acct_rows_of(meta):
    """The collector's ACCT rows, decoded: [{path, origin, rel, written, inwin, bytes, lines}], or
    None when the stream carries no listing (a collector older than the ledger)."""
    if not meta or meta.get("acct") is None:
        return None
    out = []
    for r in meta["acct"]:
        try:
            lines = int(r.get("lines", "-1"))
        except ValueError:
            lines = -1
        path = b64dec_path(r.get("pathb64", ""))
        origin = r.get("origin", "?")
        rel = b64dec_path(r.get("relb64", "")) if r.get("relb64") else ""
        kinds = acct_kinds(origin, rel if origin == "logdir" else path)
        out.append({"path": path, "origin": origin, "rel": rel, "written": r.get("written"),
                    "inwin": r.get("inwin") == "1", "bytes": r.get("bytes"), "lines": lines, "kinds": kinds})
    return out


def account_ledger(rows, by_guest, aliases):
    """docs/ADR-logging.md item 7: one row per listed file, and the problems that make it not
    accounted, all P2 (the instrument's class). `by_guest` maps a lower-cased guest path to its pulled
    LogFile, `aliases` a decode-dropped copy's guest path to the kept copy's (the same file read under
    two candidate directories). `stray` is NOT decided here: it needs the install anchor, which only
    exists once the lines are attributed (stray_problems, called from cmd_analyze).

    THE IDENTITY: total = parsed + continuation + not_pulled + unparsed. `total` and the pulled count
    are the collector's, from the SAME read as the content (its FILE record); parsed is every line the
    family's parser understood (kept, deliberately skipped as routine, or a declared blank/banner),
    continuation a line attached to the record above, unparsed what it did not understand. A file
    that was never pulled has not_pulled = the ACCT row's count. Both sides count by read_lines' rule,
    so a row that does not add up means the transfer or a parser lost or invented a line."""
    problems = []
    for r in rows:
        r["kind"] = r["kinds"][0][0] if len(r["kinds"]) == 1 else None
        r["family"] = r["kinds"][0][1] if len(r["kinds"]) == 1 else None
        r["ledger"] = None
        if len(r["kinds"]) != 1:
            problems.append(("unaccounted-file", r["path"],
                             "no declared rule in tools/log-sweep.py matches this name" if not r["kinds"] else
                             "%d declared rules match this name (%s) - exactly one must"
                             % (len(r["kinds"]), ", ".join("%s/%s" % kf for kf in r["kinds"]))))
            continue
        if r["family"] is None or not r["inwin"]:
            continue          # kind only: a state file, a harness artefact, or last written before the window
        g = r["path"].lower()
        lf = by_guest.get(g) or by_guest.get(aliases.get(g, ""))
        if lf is None:
            total = r["lines"]
            led = {"total": total, "pulled": 0, "parsed": 0, "continuation": 0,
                   "not_pulled": total, "unparsed": 0}
        else:
            total = lf.total_lines if lf.total_lines is not None else -1
            led = {"total": total, "pulled": lf.pulled, "parsed": len(lf.lines) + lf.skipped + lf.ignored,
                   "continuation": lf.continuation, "not_pulled": total - lf.pulled, "unparsed": lf.unparsed}
        r["ledger"] = led
        nums = "total=%(total)d parsed=%(parsed)d continuation=%(continuation)d not_pulled=%(not_pulled)d unparsed=%(unparsed)d" % led
        if total < 0:
            problems.append(("ledger-mismatch", r["path"], "the collector could not read this file, so it has no "
                             "line count to account for (%s)" % nums))
            continue
        if led["parsed"] + led["continuation"] + led["not_pulled"] + led["unparsed"] != total:
            problems.append(("ledger-mismatch", r["path"], "the row does not add up: %s" % nums))
        if led["unparsed"] > 0:
            problems.append(("unaccounted-lines", r["path"], "%d line(s) the %s parser did not understand (%s)"
                             % (led["unparsed"], r["family"], nums)))
        if led["not_pulled"] > 0:
            problems.append(("unpulled-lines", r["path"], "%d line(s) not pulled - %s (%s)"
                             % (led["not_pulled"], "over the collector's size cap: head + W/E/suspicious lines + tail only"
                                if lf is not None else "the file was not pulled at all", nums)))
    return problems


ACCT_PROBLEMS = ("unaccounted-file", "unaccounted-lines", "unpulled-lines", "ledger-mismatch", "stray")


def stray_problems(rows, anchor):
    """`stray`: a file at an OLD PATH last written inside the window - something still writes there.
    A file last written BEFORE THE INSTALL ANCHOR is not the build under test's: on an upgrade cell the
    predecessor runs inside the window and writes its old paths, and an old path carries no version,
    which is the case install_anchor exists for (bridge.log, TaskScheduler). That row is marked
    `predecessor` and reported, never dropped. A declared exception is never `stray`."""
    problems = []
    for r in rows or []:
        if r.get("kind") != "oldpath" or not r["inwin"]:
            continue
        w = parse_iso(r["written"]) if r.get("written") else None
        if anchor is not None and w is not None and w < anchor:
            r["stray"] = "predecessor"
            continue
        r["stray"] = "yes"
        problems.append(("stray", r["path"], "an OLD PATH (docs/ADR-logging.md item 4) last written %s, inside the window%s"
                         % (r.get("written") or "?", "" if anchor is None else
                            " and after the install anchor %s" % anchor.isoformat(sep=" "))))
    return problems


def predecessor_empties(problems, rows, anchor):
    """An EMPTY legacy per-process log last written BEFORE THE INSTALL ANCHOR is the predecessor's, by the
    test stray_problems applies to an old path. Its `empty` entry is taken out of `problems` and returned
    for the expected-empty list, so the file stays in the report by name. A legacy name carries a start
    stamp and a pid, but an empty file carries no version, which is the case the anchor exists for. With
    no anchor (a clean or reinstall cell), or written at or after it, the file stays a data problem."""
    moved = []
    if anchor is None:
        return moved
    for r in rows or []:
        w = parse_iso(r["written"]) if r.get("written") else None
        if r.get("kind") != "legacy" or w is None or w >= anchor:
            continue
        name = os.path.basename(r["path"])
        for p in [p for p in problems if p[0] == "empty" and p[1] == name]:
            problems.remove(p)
            moved.append(("empty-expected", name, "a predecessor's per-process log, last written %s, before the build "
                          "under test first ran (%s)" % (r["written"], anchor.isoformat(sep=" "))))
    return moved
STOCK_FAMILIES = {"qubesdb"}

# Structural thresholds: the owner's rules, as numbers, each with the severity its breach is reported at. A baseline
# may override any of them. P1 = a death of ours or a regression of a closed defect (owner policy 2026-10-07: "deslice
# broker deaths are P1"); P2 = everything else that must not happen.
# THE LOUDNESS CHANNEL. A failure the USER CAN SEE is P1 on this project; the owner has said so
# repeatedly, and said it again on 2026-10-14 about a breach this analyser had labelled P2:
# "it IS fucking p1 because it is a loud failure. and you do not even know it is loud, WHY".
# The answer to WHY was that nothing here read the channel on which a condition reaches the user.
# Put to Jev with that rule as the premise, the channel was named at 0.99 confidence: what dom0 was
# ASKED TO DISPLAY. Nothing else establishes that the user saw anything.
#
# TWO KINDS OF SEND, AND ONLY ONE IS A FAILURE. Forwarding a guest application's toast to dom0 is
# the product WORKING (the notification bridge is intended work). Telling dom0 to show the user that
# OUR component died, is missing, went deaf or threw is the product announcing its own failure - and
# that is loud by definition. The patterns are the ones tools/dom0-sends.sh already captures with,
# split by which of the two they are.
DOM0_SEND_RE = re.compile(
    r"user notification sent|NotifyUser|notify-file|NOTIFYERR|QGANOTIFYERR|QGAERRBOX|QerrReport"
    r"|QerrText|QGANOTIF|QGABROKERMISSING|QGAWGCDEAF|QGAWGCRECREATE|QGAWGCITEMCLOSED|QGADESKSTUCK"
    r"|QGAUACPENDING|QGASTARTDISMISS|qubes\.Notifications|qubes\.NotifyUpdates|qubes\.NotifyTools"
    r"|reported .* update|notify-error|listener-init|listener-denied|deslice-down|broker-died"
    r"|broker-missing|session-changed"
    # `NOTIFY defer` WAS MISSING, AND IT IS THE ONE PATH I ADDED. The deferral fix
    # (NOTIFYLOSTINSESSIONGAP) introduced three lines - "NOTIFY deferred: no route yet ... queued
    # as X", "NOTIFY defer: cannot write X - notification LOST", "NOTIFY defer-drain: X sent rc=N" -
    # and none of them was in this dictionary, so dom0_lost() could not see any of them. The middle
    # one is a REAL loss: the queue write failed, so the message is gone with nothing holding it.
    # Driven 2026-10-16 against this very detector: it returned 0 for that line. I added a loss path
    # to the product and left the gate for lost notifications blind to it - the same shape as
    # count-the-producers, from the producing side.
    r"|NOTIFY one-shot|NOTIFY handoff|NOTIFY defer")


# A LINE THAT RECORDS A SEND HAVING HAPPENED, as opposed to one that configures the route or
# launches the host. "sent ok=1" is the emitter reporting on ITS OWN action, which is why it is
# written at INFO - and why the level of that line says nothing about what the user was shown.
# WHAT THE USER ACTUALLY GOT, not what a line mentions. This was `sent|send ok|user notification
# sent`, paired with "any dom0-path line declared W or E" - and that second arm is what the metric
# got wrong. MEASURED on win11-appvm, acceptance run 38826875627: the one line it called a
# user-visible failure was
#   [W] BrokerReportDeaf: QGAWGCITEMCLOSED hwnd 0x40020 slot 0: Windows closed the capture item,
#       reopened at once
# an internal diagnostic about a condition that RECOVERED IMMEDIATELY. Nothing was sent - that
# cell's bridge.log holds no NOTIFY line at all - and the user saw nothing, while the metric said
# "our own code told dom0 to show the USER that something of ours failed" and raised a P1.
# A notification either reached the user or demonstrably failed to; both are outcomes a line
# RECORDS, and a line that merely names a protocol token records neither. So the test is the
# OUTCOME, which keeps every real case: a delivered send, a lost one, a handoff that reaches
# nobody, and an error box actually shown.
# TWO OUTCOMES, TWO DEFECTS. `dom0_loud_failures` means "a failure the USER CAN SEE". A LOST
# notification is the opposite - the user saw nothing - and counting it in the same metric makes
# that metric's name untrue and its number ambiguous. Both are P1 here ("no doubles, nothing
# lost"), so nothing is excused by separating them; the loss simply gates under its own name.
# MEASURED on win10-reinstall, acceptance run 38826875627: one line, "NOTIFY one-shot: no
# connection to dom0 - notification LOST", was being reported as a user-visible failure.
DOM0_SHOWN_RE = re.compile(r"\bsent\b|\bsend ok\b|user notification sent|shown to the user")
DOM0_LOST_RE  = re.compile(r"notification LOST|reaches nobody|NOT notified")
# A HANDOFF ATTEMPT IS NOT A LOSS, AND IT SAYS SO ONE SECOND BEFORE THE MESSAGE ARRIVES.
# "this message reaches nobody" is written at exactly four sites, ALL inside
# NotifyHandoffToSession (notifhost.cpp:3417/3422/3468/3475 - no console session, no user in the
# session, schtasks /create, schtasks /run), and every one returns false to a caller that reads
# `if (NotifyHandoffToSession(summary, body)) return 0;` - so a false return FALLS THROUGH to the
# ConnUp path. MEASURED on win11-nfy 2026-10-16, consecutive lines in one bridge.log:
#   16:48:18 [WARN]  NOTIFY handoff: no user in session 2 - this message reaches nobody
#   16:48:19 [INFO]  FWD_RTT guest_id=0 seq=1 ms=27 ok=1
#   16:48:19 [ERROR] NOTIFY one-shot: sent ok=1 summary=deferproof-manual
# The message was delivered in 27 ms, `NOTIFY deferred` and `notification LOST` were both absent,
# and this still breached notifications_lost=1 at P1 - the metric that exists to count messages the
# user never got. The phrase itself stays in the pattern: a FINAL loss is free to use it, and the
# six "notification LOST" sites and the "NOT notified" ones (no per-boot token, helper missing,
# per-boot cap) are real and still counted. Only the handoff's recoverable attempt is skipped.
# THE WORDING IS A PRODUCT DEFECT TOO - those four lines assert a delivery failure they cannot know
# about yet - but fixing notifhost.cpp would invalidate the package under acceptance, so it is filed
# (HANDOFFCLAIMSLOSSBEFOREFALLBACK) rather than changed here.
HANDOFF_ATTEMPT_RE = re.compile(r"NOTIFY handoff:")
DOM0_OUTCOME_RE = re.compile(DOM0_SHOWN_RE.pattern + "|" + DOM0_LOST_RE.pattern)
DOM0_SENT_RE = DOM0_OUTCOME_RE   # kept: existing callers name it this


def dom0_loud(files, prior=None):
    """Lines that put one of our failures in front of the USER: LOUD, therefore P1.

    `prior` IS THE BUILD SCOPE, and it is not optional for an upgrade cell. An upgrade cell's window
    legitimately holds lines from TWO binaries - the build the upgrade REPLACED and the build under
    test - and a notification the REPLACED build sent is not a failure of the candidate. MEASURED
    2026-10-19, release 4.3.37 acceptance, win11-upgrade: this metric breached at 2, P1, and BOTH
    rows were the one event 4.3.35.795 produced (its capture helper reported down 30 s after its own
    start; ready 4 s later), which the candidate carries the fix for and did not emit. The signature
    classification and error_lines_undeclared already filtered it - the report printed it under
    "PRIOR BUILD ... the build under test did not emit these" - while this metric counted it and
    failed the cell. Jev: conceals_real_error 0.15, scope_both 0.94.

    THE DICTIONARY IS A DELIBERATE EXCEPTION TO "NO VOCABULARY", AND A NARROW ONE. The rule this
    project fought for is that SEVERITY comes from the writer's declared level, never from guessing
    at English words - that is what made the sweeper trustworthy. This match does not touch
    severity. It answers a different, mechanical question: is this line ON THE DOM0 PATH? And the
    tokens are OUR OWN protocol strings (NOTIFYERR, QGAERRBOX, qubes.Notifications, NOTIFY
    one-shot), fixed in our source, identical on every guest and in every locale - not a word list
    someone guessed at. The owner, having had the vocabulary removed everywhere else: "for loudness
    you do not need jev. simple regexp matching (reintroducing an exception for dictionary we
    dropped) would suffice".

    THE TWO FACTS COMPOSE, and each comes from the right place:
        declared level (the writer said this is a failure)  AND  dictionary (it is a dom0 send)
    A judge is not needed to combine them, and a release gate is better for not depending on one:
    this is deterministic, free, and gives the same answer twice.

    THE LEVEL GATE ALONE WAS A CATEGORY ERROR, AND IT MADE THIS P1 UNABLE TO FIRE. Requiring the
    line's own level to be W or E conflates two different severities: the level of a SEND line
    describes whether the send succeeded, while the thing that matters is what the user was shown.
    An emitter that successfully delivers a failure toast correctly writes INFO - it is reporting
    its own success. MEASURED 2026-10-15 on win10-clean: the guest logged
        [INFO] NOTIFY one-shot: sent ok=1 summary=The PV NIC setup task failed
    dom0 showed the user that a component of ours had failed, and this metric read 0 on that cell,
    with the battery PASSING. A P1 whose max is 0 had never once been able to fire.
    So a line that records a send HAVING HAPPENED counts whatever its level, and the level gate is
    kept only for the other dom0-path lines, where it still does useful work.

    The false positive the level gate used to exclude is excluded by token instead, which is where
    it belonged: "NOTIFHOST launched via Task Scheduler ... args: ...notify-errors..." matches the
    path dictionary but records a LAUNCH, not a send, so DOM0_SENT_RE does not match it.
    """
    loud = []
    for lf in files:
        for l in (lf.all_lines() if hasattr(lf, "all_lines") else getattr(lf, "lines", []) or []):   # FULL VIEW: the prior-build skip below IS this metric's receipt, and GUARD:loudpriorbuild drives it
            msg = getattr(l, "msg", "") or ""
            if "gate: enabled=" in msg or "source=default" in msg:
                continue        # configures the route; sends nothing
            if not DOM0_SEND_RE.search(msg):
                continue        # not on the dom0 path at all
            lvl = getattr(l, "level", None)
            # EITHER the writer declared a failure on the dom0 path, OR the line records that a
            # notification was actually SENT - the second is what the user saw, and its level
            # belongs to the sender's own success, not to the payload.
            # THE OUTCOME IS THE EVIDENCE. The old second arm - any dom0-path line whose writer
            # declared W or E - treated a mention of a protocol token as proof the user was told,
            # and a recovered internal diagnostic raised a P1 on win11-appvm. A line must record
            # what became of a notification; its level then says nothing extra, because a delivered
            # failure is INFO (the sender reporting its own success) and that was the original bug.
            # a send that LANDED is what this metric is named for; a loss is dom0_lost() below
            if DOM0_SHOWN_RE.search(msg) and not DOM0_LOST_RE.search(msg):
                if prior and prior(lf, l):   # GUARD:loudpriorbuild DEFECT: if False:
                    continue                 # the build the upgrade replaced; not the candidate's failure
                loud.append((lf.name, lvl or "?", msg))
    return loud


def dom0_lost(files, prior=None):
    """Notifications our code RAISED and could not deliver - the user was told NOTHING.

    Build-scoped for the same reason as dom0_loud() above: a delivery the REPLACED build lost is
    not the candidate's loss.

    The counterpart to dom0_loud(): same path dictionary, opposite outcome. P1 for the same reason
    and a different one - the owner's standing rule is "no doubles, nothing lost", and a message
    that never arrived is the second half of it. MEASURED on win10-reinstall, acceptance run
    38826875627: "NOTIFY one-shot: no connection to dom0 (policy refusal? no dom0 session?) -
    notification LOST", raised in the gap between the bridge stopping and a session existing.
    """
    lost = []
    for lf in files:
        for l in (lf.all_lines() if hasattr(lf, "all_lines") else getattr(lf, "lines", [])):   # FULL VIEW: see dom0_loud
            msg = getattr(l, "msg", "") or ""
            if not DOM0_SEND_RE.search(msg):
                continue
            if HANDOFF_ATTEMPT_RE.search(msg):   # GUARD:handoffnotloss DEFECT: if False:
                continue
            if DOM0_LOST_RE.search(msg):
                if prior and prior(lf, l):   # GUARD:lostpriorbuild DEFECT: if False:
                    continue
                lost.append((lf.name, getattr(l, "level", None) or "?", msg))
    return lost


def dom0_sends(files):
    """-> (all dom0-bound send lines, the subset announcing our own failure to the user).

    Read from the guest's own logs, which the per-cell collection already preserves - the channel
    needed no new plumbing, only to be READ. A line that merely configures the route ("NOTIFYERR
    gate: enabled=1") is not a send and is excluded, or every boot would look loud.
    """
    allsends, loud = [], []   # `loud` stays empty: the split is Jev's, not a pattern's
    for lf in files:
        for l in (lf.all_lines() if hasattr(lf, "all_lines") else getattr(lf, "lines", []) or []):   # FULL VIEW: see dom0_loud
            msg = getattr(l, "msg", "") or ""
            if "gate: enabled=" in msg or "source=default" in msg:
                continue
            if not DOM0_SEND_RE.search(msg):
                continue
            allsends.append((lf.name, msg))
    return allsends, loud


DEFAULT_THRESHOLDS = {
    "agent_unrequested_deaths": {"max": 0, "severity": "P1", "why": "ADR-supervision 1: an unrequested death of ours is a major error"},
    "agent_deaths_at_shutdown": {"max": 0, "severity": "P1", "why": "a shutdown must stop the agent through the watchdog, never kill it"},
    # P1 BY THE OWNER'S RULING, 2026-10-16: "if we have agent relaunch, it is not p2, it is p1
    # demoted by lack of reporting." The level was P2 because nothing tells the user it happened -
    # which is the reporting hole, not the severity. Rule 1 of this file's own doctrine (below, and
    # docs/ADR-supervision.md 1) already said it: anything of ours that dies unexpectedly is a MAJOR
    # ERROR and must be loud, and a relaunch is never a quiet recovery. So P2 contradicted the rule
    # printed in this same module. NOT the same thing as a restart-only defect, which stays off P1
    # (owner 2026-10-02): that is about a guest being restarted deliberately, not about our agent
    # dying and being put back silently.
    "agent_relaunches_at_shutdown": {"max": 0, "severity": "P1", "why": "something of ours died and was silently put back: a relaunch into an ending session is the 2026-10-07 defect, and the silence is the reporting hole, not a lower severity"},
    "error_lines_undeclared": {"max": 0, "severity": "P2", "why": "owner 2026-10-07: a clean error log is THE gate condition - any error line our own code wrote, and that this run did not declare it caused, is a defect to fix at its cause (never to hide)"},
    "declared_errors_unmatched": {"max": 0, "severity": "P2", "why": "a declared error that never appeared: the stimulus the run claims to have applied did not happen, so the run proved less than it says"},
    "agent_instances_per_shutdown": {"max": 1, "severity": "P2", "why": "one agent per shutdown; three = three vchan setups with dom0"},
    "notifications_lost": {"max": 0, "severity": "P1", "why": "our own code raised a user-facing message and could NOT deliver it - the user was told nothing. The counterpart to dom0_loud_failures, which counts what the user DID see; the owner's rule is 'no doubles, nothing lost' and this is the second half of it"},
    "dom0_loud_failures": {"max": 0, "severity": "P1", "why": "our own code told dom0 to show the USER that something of ours failed - a line on the dom0 notification path that its own writer declared W or E. A failure the user can SEE is P1 on this project; the severity comes from the writer and the path comes from our own protocol tokens, so neither is guessed"},
    "clock_boot_correction_s": {"max": 60, "severity": "P1", "why": "the guest's clock had to be moved this far mid-boot: its RTC does not hold what the guest thinks it holds (qube `timezone` feature vs the guest's own zone). Measured 2026-10-14 at 10800 s - three hours - on every cell, while this analyser SILENTLY SHIFTED 2249 lines to compensate and raised nothing. Every timestamp judgement on such a guest is unsound, and the owner sees a guest whose clock is wrong"},
    "agent_instances_per_boot": {"max": 1, "severity": "P2", "why": "the agent is started once per boot; a second instance is a death or a restart"},
    "agent_ends_unrecorded": {"max": 0, "severity": "P2", "why": "an agent log that stops with no requested stop and no death record"},
    "vchan_setups_per_shutdown": {"max": 0, "severity": "P2", "why": "no new vchan announcement while the guest is going down"},
    "vchan_announce_without_connect": {"max": 0, "severity": "P2", "why": "an announced vchan that dom0 never connected to AND that the agent never withdrew - an announcement the agent takes back on its way out (it logs so) is correct behaviour, not a dangling vchan"},
    "vchan_reconnects": {"max": 0, "severity": "P2", "why": "a second announcement in one instance means the session LOST its daemon - the breach is the loss, not the re-announce: reconnecting is best effort and PERMITTED (owner 2026-10-10), and no suite may require it"},
    "handshake_refusals": {"max": 0, "severity": "P2", "why": "QGAHANDSHAKE: messages refused before the version exchange"},
    "broker_deaths": {"max": 0, "severity": "P1", "why": "QGABROKERDIED outside a fault-injection context - owner policy 2026-10-07: a spontaneous de-slice broker death is P1 (findings/issues.md P1 'A SPONTANEOUS DE-SLICE BROKER DEATH OR HANG IS P1')"},
    "broker_hangs": {"max": 0, "severity": "P1", "why": "QGABROKERHUNG outside a fault-injection context (same policy)"},
    "fi_detection_missing": {"max": 0, "severity": "P1", "why": "an M8 injection record whose detection is absent (QGABROKERHUNG within 2 s of the next registration, then reap + relaunch): the test failing silently is the other half of M8"},
    "fi_context_unproven": {"max": 0, "severity": "P1", "why": "the run was declared fault-injection, but no log carries QGAFAULT-INIT and no injection record is in the capture: the test build / injection was not running (the rz24 lesson); nothing is excused"},
    "closed_defect_recurrence": {"max": 0, "severity": "P1", "why": "a signature whose issue the baseline records as CLOSED recurred: a regression"},
    "helper_deaths": {"max": 0, "severity": "P1", "why": "QGANOTIFBRIDGEEXIT / ETWPROXYSUP exited: the notification bridge or etwproxy died (the broker has its own metric)"},
    "helper_relaunches": {"max": 0, "severity": "P2", "why": "a helper launched more than once in one agent instance (broker relaunches after an injected hang excluded)"},
    "requested_stop_nonzero_exit": {"max": 0, "severity": "P2", "why": "a requested stop must exit 0 (the 0xb7 case)"},
    "errors_during_requested_stop": {"max": 0, "severity": "P2", "why": "no ERROR line between the watchdog's 'asked to exit' and 'is gone'"},
    "error_lines_unattributable": {"max": 0, "severity": "P2", "why": "ERROR lines this capture cannot bill to either build: a module wrote only superseded-version lines before the install turnover, so the candidate wrote no log for it at all. The evidence is incomplete, which is a different verdict from the candidate having logged them (measured 2026-10-22, win10-upgrade of run 39767068509)"},
    "warning_lines_unattributable": {"max": 0, "severity": "P2", "why": "WARNING lines this capture cannot bill to either build - the warning half of error_lines_unattributable, which was gated on 2026-10-22 while this half stayed folded into an informational sum. Same verdict: the evidence is incomplete, which is not the same as the candidate having logged them"},
    "candidate_build_absent": {"max": 0, "severity": "P1", "why": "the build under test was NAMED (--build) and no module in this capture declared it: the capture holds not one line the candidate wrote, so every attribution mechanism is inert and no verdict about the candidate can rest on this pull. install_anchor returns None whenever no module shows a turnover - measured on win11-upgrade of campaign 20261023-050323 - and nothing reported that the filter was inert, because install_anchor is neither gated nor informational"},
    "crash_lines": {"max": 0, "severity": "P1", "why": "our own unhandled-exception filter ran: a process of ours died of an unhandled exception, which is not a failed write and must not share a gate with one. Measured 2026-10-26: QDBSTOPUAF reached the gate only as error_lines_undeclared + signatures_unclassified, two P2 counts over the SAME line, and `--declare-error` would have excused both (Jev: declaration_legitimate 0.06). No declaration excuses this metric"},
    "stale_error_lines": {"max": 0, "severity": "P2", "why": "'failed with error 0x0: The operation completed successfully' is a stale error code"},
    "watchdog_fast_death_backoffs": {"max": 0, "severity": "P2", "why": "the agent died within 10 s of launch, or a launch failed"},
    "service_failures": {"max": 0, "severity": "P1", "why": "System 7022/7023/7024/7031/7034/7043 for one of our services"},
    "wer_crashes": {"max": 0, "severity": "P1", "why": "Application 1000/1001/1026 for one of our executables"},
    "death_events": {"max": 0, "severity": "P1", "why": "Application 4001-4004 under 'Qubes Windows Tools': a supervisor recorded a death"},
    "death_record_mismatch": {"max": 0, "severity": "P2", "why": "a watchdog death line without its 4001 record, or a 4001 without the line (ADR-supervision 2)"},
    "unexpected_shutdowns": {"max": 0, "severity": "P1", "why": "System 6008 / Kernel-Power 41: the previous shutdown was not clean"},
    "bugchecks": {"max": 0, "severity": "P1", "why": "System 1001 BugCheck"},
    "task_failures": {"max": 0, "severity": "P2", "why": "a TaskScheduler record for one of our tasks that is a FAILURE: a 203 launch failure the scheduler did not refuse for shutdown, or a 201 whose return code is non-zero and not a shutdown code. A 201 with return code 0 is a task doing its job and is not counted - counting it made this threshold unreachable on every healthy boot"},
    "signatures_unclassified": {"max": 0, "severity": "P2", "why": "CLASSIFICATION IS OWED on this line - it is an ERROR or WARNING matching no declared class, which is a gap in OUR dictionary, not a statement that the product did anything loud. P2, DEMOTED FROM P1 2026-10-24: the owner asked for coverage - \"lets apply this to errors and warning only\", meaning every error and warning must BE classified as an acceptance gate - and I made an unclassified line a P1, which is the severity reserved for what reaches the user. The two are not the same kind of fact and must not share a class: QGATOASTHOLDLATE, which failed two cells of acceptance run 40037710497, is log-only (toasthold.c makes ZERO QerrReportText calls and is in no notifytexts row), while QGADESLICEDOWN is QERR_SEV_ACTION in notifytexts.h and genuinely reaches dom0. Owner, 2026-10-24: \"if emitting a random error as a toast is classification error THIS is fucking p1, not error itself\" - so a toast that should not have fired is P1 (dom0_loud_failures, which already is), and an unclassified log line is a debt to pay. an ERROR or WARNING line matching no declared class - the three classes are should-be-present, should-not-be-present and normal-operation, and everything else is an ALERT. Counts `new` plus `unsettled`; a decision that is owed is not a class. Growing the dictionary instead of acting on these is what this gate exists to stop (owner 2026-10-23: regexes are fine, but if none matches it should be acted on)"},
    "fallbacks_fired": {"max": 0, "severity": "P1", "why": "project rule: a fallback firing is an anomaly, logged loudly and diagnosed - and it is LOUD TO THE CLIENT, so it is P1 by the owner's standing rule (anything loud to the client that should not happen in normal operation is P1). It was P2 here; the de-slice broker-down report that rides a dom0 toast was filed P2 on that basis, which was wrong"},
    "rise_factor": 2.0,
    "rise_min_delta": 3,
}
INFORMATIONAL_METRICS = ["error_lines", "modules_unattributable", "warning_lines", "warning_lines_ours", "warning_lines_stock",
                         "warning_lines_other", "agent_instances", "boots", "shutdowns", "agent_going_down_exits",
                         "deaths_by_exit_code", "broker_events_excused", "fi_records",
                         # what the build filter set aside, so an exclusion is never silent
                         "error_lines_prior_build", "warning_lines_prior_build", "prior_build_mix",
                         "crash_lines_prior_build", "failure_records_prior_build",
                         # THE SWEEP EXCLUSION ITSELF, as a figure and a per-module list: the lines
                         # cut_predecessor() took out of the graded view at ingestion. Informational
                         # because it is a property of the CAPTURE (an upgrade cell has two builds
                         # in it by construction), never of the build under test - but it is always
                         # printed, including the zero, because the counts below it all depend on it
                         "sweep_excluded_lines", "sweep_excluded_pre_anchor",
                         "sweep_excluded_before_window", "sweep_excluded_detail",
                         # what was declared, with its kind and whether it matched - the audit trail
                         # for the tolerated kind, whose absence deliberately cannot breach
                         "declared_errors_tolerated", "declared_errors_detail",
                         # what the capture DID declare, printed beside candidate_build_absent
                         "candidate_build_absent_detail",
                         # instances forgiven as an orderly service restart, so the forgiveness is
                         # a figure and not an absence
                         "agent_service_restarts"]
SEVERITY_ORDER = {"P1": 0, "P2": 1, "P3": 2}

# FAULT-INJECTION CONTEXT - decided from EVIDENCE in the capture, never from a file name (coordinator, 2026-10-07):
#   * the QGAFAULT-INIT banner (faultinject.c FiInit: "loud unconditionally" on a fault-capable agent build) -> that
#     agent INSTANCE is a test build; every line of it is in FI context;
#   * an M8 injection record the harness captured (scratchpad/design-wf/m8-suspend.ps1 prints
#     "M8|name=<proc>|pid=<n>|suspend=<rc>|t=HH:mm:ss.fff" and "...|resume=<rc>|t=...|alive=<bool>"): the broker hang /
#     death / reap / recovery that falls inside that suspension, for that pid, is the injected one;
#   * the explicit flag the rig wrapper passes (log-sweep.sh --fault-injection -> context.json): DECLARES the context,
#     so the M8 rule set applies, but it excuses nothing by itself - a declared run with neither banner nor record is a
#     breach (fi_context_unproven), because that is a test that did not run its test build.
# Unknown is NOT fault injection: a broker death with no evidence of an injection is a real death, P1.
FI_BANNER_RE = re.compile(r"QGAFAULT-INIT build=")
FI_ARMED_RE = re.compile(r"QGAFAULT-INIT FAULTS ARE ARMED")
M8_RE = re.compile(r"^M8\|name=([A-Za-z0-9_.-]+)\|pid=(\d+)\|(suspend|resume)=(-?\d+)\|t=(\d\d):(\d\d):(\d\d)(?:\.(\d{1,3}))?(?:\|alive=(\w+))?")
BROKER_HUNG_RE = re.compile(r"^QGABROKERHUNG ")
BROKER_DIED_RE = re.compile(r"^QGABROKERDIED .*?pid was (\d+)")
# "terminating THE hung" is what agent/gui-agent/main.c:3484 writes; the article was missing here,
# so this never matched either. Both spellings accepted for old corpora.
BROKER_REAP_RE = re.compile(r"^QGABROKERREAP terminating (?:the )?hung de-slice broker pid (\d+)")
BROKER_BACK_RE = re.compile(r"^QGABROKERBACK ")
BROKER_REG_RE = re.compile(r"^QGABROKERREG hwnd=0x[0-9a-fA-F]+ slot=(\d+)")
M8_DETECT_S = 2.5      # docs/DESIGN-rest-zero-capture.md M8: QGABROKERHUNG within 2 s of the next registration (+0.5 s slack)
M8_RECOVER_S = 10.0    # then the reap and the relaunch (QGABROKERREAP, QGABROKERBACK) within 10 s
M8_RECORD_SLACK_S = 5.0

# The issue references the tracked baseline MUST carry (the audit: `log-sweep.py baseline-audit`). Each row: a regex
# over signature keys, the status the matching entries must have (None = any), and either an issue substring or the
# context the entries must declare. A baseline that lost one of these is refused.
REQUIRED_REFS = [
    (r"QGABROKERDIED de-slice broker STOPPED HEARTBEATING", "known-defect", {"issue": "broker-heartbeat-reap (CLOSED 2026-09-27"}),
    (r"QGABROKERHUNG de-slice broker process is still RUNNING", "expected", {"context": "fault-injection"}),
    (r"QGABROKERDIED de-slice broker STOPPED SERVING", "expected", {"context": "fault-injection"}),
    (r"QGABROKERREAP terminating", "expected", {"context": "fault-injection"}),
    (r"QGABROKERBACK de-slice broker", "expected", {"context": "fault-injection"}),
    (r"AcquireNextFrame\(\) failed with error 0xH: The keyed mutex was abandoned", None, {"issue": "0x887a0026"}),
    (r"QGAWGCRECREATE", None, {"issue": "M7"}),
]

OWNER_PREMISES = """PREMISES (the owner's standing rules; judge against them, not against general log-reading habits):
1. Anything of ours that dies unexpectedly is a MAJOR ERROR and must be loud (docs/ADR-supervision.md 1). A relaunch is never a quiet recovery.
2. A REQUESTED stop (the watchdog asked the agent to exit via Global\\QGA_SHUTDOWN) must be clean: exit code 0, no ERROR lines. An ERROR logged on a requested stop that carries a stale error code (0x0 "The operation completed successfully", or a leftover code such as 0xb7) is a defect of the exit path, not noise.
3. At shutdown exactly one agent instance should exist and the watchdog should stop it. The agent dying with 0x40010004 when the session ends and being relaunched into the ending session (three instances per shutdown, each a vchan setup with dom0) is a KNOWN DEFECT being fixed now.
4. Fallbacks are anomalies: a fallback FIRING is logged loudly and diagnosed, never routine. A fallback REFUSED (e.g. "composite fallback refused") is the designed behaviour.
5. Capabilities are decided at START (CLAUDE.md): a component that was working and stops is a FAILURE of an eligible system, never a capability change.
6. Definitions: DEFECT = evidence of misbehaviour in our components or their supervision, or a log line that misstates what happened. EXPECTED = designed behaviour that is correct in this context (a correct ERROR record of a real death is EXPECTED behaviour of the recorder - the death itself is judged under its own item). NOISE = a line carrying no information about health. INSUFFICIENT-EVIDENCE = the excerpt cannot settle it; say so rather than guess.
7. Judge only from the facts under each item. A line is not a defect merely because it is logged at ERROR, nor expected merely because it recurs.
"""


# ----------------------------------------------------------------------------------------------- helpers
def utcnow_iso():
    return dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def parse_iso(s):
    """Accept 2026-10-07T08:00:00Z, 2026-10-07T08:00:00.123Z, '2026-10-07 08:00:00[.fff]'; returns a naive datetime."""
    if not s:
        return None
    s = s.strip().replace("T", " ").rstrip("Z")
    for fmt in ("%Y-%m-%d %H:%M:%S.%f", "%Y-%m-%d %H:%M:%S"):
        try:
            return dt.datetime.strptime(s, fmt)
        except ValueError:
            pass
    raise ValueError("unparseable time: %r" % s)


def fmt_ts(t):
    return t.strftime("%Y-%m-%d %H:%M:%S.%f")[:-3] if t else "-"


def kv_parse(s):
    out = {}
    for tok in s.split():
        if "=" in tok:
            k, v = tok.split("=", 1)
            out[k] = v
    return out


def b64dec_path(v):
    try:
        return base64.b64decode(v).decode("utf-8", errors="replace")
    except Exception:
        return v


def _dropped_names(d):
    """The names in a namesb64=<b64,...> field, the FILESKIPPED convention. Never raises: an
    undecodable name is NAMED as undecodable rather than dropped, because a silently shortened
    list of what a filter excluded is the defect this whole accounting exists to close."""
    out = []
    for part in [x for x in ((d or {}).get("namesb64") or "").split(",") if x]:
        try:
            out.append(base64.b64decode(part).decode("utf-8", "replace"))
        except Exception:
            out.append("(undecodable)")
    return out


# ----------------------------------------------------------------------------------------------- normalize
_NORM_RULES = [
    (re.compile(r"S-1-5-21(-\d+)+"), "SID"),
    (re.compile(r"S-1-5-\d+"), "SID"),
    (re.compile(r"\{?[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\}?"), "GUID"),
    (re.compile(r"\?\d{4}\?-\?\d\d\?-\?\d\dT[\d:.]+Z?"), "TS"),
    (re.compile(r"\d{4}-\d\d-\d\d[T ]\d\d:\d\d:\d\d(\.\d+)?(Z|[+-]\d\d:?\d\d)?"), "TS"),
    (re.compile(r"\d{8}\.\d{6}\.\d{3}"), "TS"),
    (re.compile(r"\b\d{1,2}:\d\d:\d\d(\.\d+)?\b"), "TS"),
    (re.compile(r"(?i)[A-Z]:\\Users\\[^\\\s]+"), lambda m: "C:\\Users\\USER"),
    (re.compile(r"\b(WIN1[01][A-Z0-9]*-[A-Z0-9-]+|WIN-[A-Z0-9]{6,})\b"), "HOST"),
    (re.compile(r"(Fullscreen desktop name: )\S+"), r"\1VM"),
    (re.compile(r"(?i)(QubesIncoming\\)[^\\\s]+"), r"\1SRC"),
    # a ZERO exit / error code is a different fact from a non-zero one (a requested stop that exits 0 is the designed
    # path; 0xb7 is the defect) - keep that distinction before every other hex is folded into 0xH
    (re.compile(r"\b(exit(?:ed with)? code) 0x0\b"), r"\1 ZERO"),
    # A TASK'S RETURN CODE IS THE FIELD THAT DECIDES WHAT THE RECORD MEANS, AND FOLDING IT AWAY
    # HANDED JEV THE QUESTION WITH THE ANSWER REMOVED. A TaskScheduler 201 says "successfully
    # completed" whatever the action returned; `task_record_is_failure` reads the return code to
    # decide, and SHUTDOWN_RESULT_CODES_RE names the two values that mean "the shutdown reaped it",
    # which is by design and not a failure. The SIGNATURE, though, went through the generic rules
    # below: 2147943691 became `H` and 0 became `N`, so the line Jev classified read "with return
    # code H" - and Jev called three such records DEFECTS at 0.41-0.64 on win10-clean, campaign run
    # 38994277148. It was answering honestly about a string that no longer carried the fact.
    # Worse, the same condition SPLIT: one capture held both `return code H` and `return code N` for
    # the same task, because the two values fold to different tokens.
    # So the code is named before it is folded, exactly as the exit code above is. The names are the
    # sweep's own vocabulary, so a reader and a classifier see the verdict rather than a digit.
    (re.compile(r"\b(with return code) (?:2147943515|2147943691)\b"), r"\1 SHUTDOWNREFUSAL"),   # GUARD:taskrcname DEFECT: (re.compile(r"$^"), r""),
    (re.compile(r"\b(with return code) 0\b"), r"\1 ZERO"),
    # A DATA TABLE IS NOT A LOG EVENT, and two of ours were arriving as thousands of distinct
    # signatures. MEASURED on campaign rel-42356238859, win10-clean: 5389 of the 5562 items in `new`
    # were the bind-dirs relocation manifest, 5387 of them from ONE file - 1570 `[D] <path>`, 1570
    # `[~] <path>`, 1105 `- <name> [A: ...]` and 1144 `> <name> [A: ...]`, one signature per FILE in
    # a Windows user profile, 4732 of them seen exactly once. Every cell was the same shape, and the
    # sweep spent 223-241 Jev calls carrying 5564-6025 questions per cell asking whether a filename
    # in a user profile is a defect - answered `noise` at 0.55-0.68, i.e. mostly under the floor.
    # Jev normalise_the_entry_name 0.98 against excluding them 0.02: the NAME folds and the line
    # SHAPE stays, so a manifest that starts reporting something new still surfaces, while a profile
    # with different files in it stops being news. A per-name allowlist cannot converge - every
    # guest relocates a different profile. The `[*]` status lines of the same file are untouched:
    # those are 16 of the baseline's keys and they are the records that say what the run DID.
    # THE NAMES ARE NOT FOLDED BY THE GENERIC RULES BELOW: `01_Music_..._5_stars.wpl` has no word
    # boundary between a digit and `_`, so `\b\d+\b` never matches inside it. That is why these
    # rules exist and why they run BEFORE the folding.
    (re.compile(r"\[([D~])\] [A-Za-z]:\\.*$"), r"[\1] PATH"),
    (re.compile(r"(^|\|)([->]) .+ \[A: [^]]*\]$"), r"\1\2 NAME [ATTRS]"),
    # mgmt/harness/arm-module-bases.sh writes one of these per loaded kernel module per boot so that
    # tools/resolve-guest-rip.py can resolve a wedge RIP to module+offset. 178 per run across the
    # nine remainder-* reports, 84% of everything they flagged. The baseline holds 6 of them, and a
    # guest that loads a different driver set can never turn that into a converging allowlist.
    (re.compile(r"(MODBASE\b.*?\bname=)\S+"), r"\1NAME"),
    (re.compile(r"\b0x[0-9A-Fa-f]+"), "0xH"),
    (re.compile(r"\b\d+x\d+\b"), "NxN"),                        # window / screen sizes
    (re.compile(r"\b[0-9A-Fa-f]*[A-Fa-f][0-9A-Fa-f]*\b(?<=[0-9A-Fa-f]{8})"), "H"),   # 8+ hex chars with a letter
    (re.compile(r"\b\d{8,}\b"), "H"),
    (re.compile(r"-?\b\d+(\.\d+)?\b"), "N"),
    (re.compile(r"\s+"), " "),
]


# THE AGENT'S OWN EXPECTED EXIT REASONS, mirroring QgaExitIsExpected() in
# agent/include/qga-lifecycle.h over the constants in agent/include/qga-exitcodes.h:
#   0x20514701 NO_GUI_DOMAIN  0x20514702 REQUESTED  0x20514703 SESSION_END  0x20514704 RECONNECT
# A stop that reports one of these named a reason; anything else in that field is a Win32 error and
# is what the stop metrics were written to catch. Module scope because two metrics read it.
# THE FLOOR A JEV VERDICT MUST CLEAR TO DECIDE ANYTHING, and it is not a new policy: baseline-init
# in this same file already classifies `defect`/`expected`/`noise` only at >= 0.5 and calls anything
# below it "unsettled ... a human decision is owed". The analyze path did not read confidence at
# all, so a defect at 0.40 failed an acceptance cell exactly as 1.00 would - the two halves of one
# file disagreeing about what a weak verdict means.
# MEASURED campaign run 38994277148: win10-appvm failed on ONE verdict, `A6LEAK daemon still alive
# and mapping, skipping all revokes` at defect 0.40 - a line whose level is a RECORDED DECISION
# (lowering it to Info was tried on 2026-10-07 and reverted the same day at Jev 0.07, because the
# path leaves grants unrevoked on purpose and an auditor must see it). A sub-floor verdict is
# reported, never silent, and never counted as a decision.
JEV_DEFECT_FLOOR = 0.5

QGA_EXPECTED_EXITS = ("0x0", "0x20514701", "0x20514702", "0x20514703", "0x20514704")


def _version_tuple(v):
    try:
        return tuple(int(x) for x in str(v).split("."))
    except (TypeError, ValueError):
        return None


def module_builds(files, build=None):
    """{module: {"versions": [...], "newest": v}} over the whole capture.

    `build` NAMES THE BUILD UNDER TEST when the caller knows it (the package MANIFEST does), and
    then it wins over "highest version seen" for every module that declared it. Without it the rule
    below is self-calibrating, which is right for an upgrade and WRONG FOR A DOWNGRADE: installing
    an older build over a newer one would make the superseded half the one kept. Jev scored the
    self-calibrating rule 0.61 with 0.39 on "it has a failure mode that matters" - this is it.

    THE WINDOW IS TEMPORAL; THE THING UNDER TEST IS A BUILD. On a quick-upgrade cell - our short
    cycle, so nearly every cell - the OLD build is running when the upgrade starts, writes its last
    lines, and is replaced three minutes later. Both builds therefore run INSIDE one --since window
    and no timestamp separates them. MEASURED on win11-nfy 2026-10-16: gui-agent 4.3.35.795 ran at
    18:53Z and 4.3.36.981 at 18:56Z, logs side by side in one directory, and the sweep billed the
    old build's "WinMain: WatchForEvents failed with error 0x0" and qrexec-agent's pre-fix
    CfgReadMultiString error to the NEW build - whose binaries provably do not contain either string
    (installed gui-agent.exe == the package's reference_binaries hash). Two fixes were reported as
    not working, and a release was briefly suspected of shipping stale binaries, on that one line.
    The 2026-10-09 comment on `insts` found the same class for per-instance metrics and fixed it
    with the time window; this is the half the time window cannot reach.

    SELF-CALIBRATING, so it needs no --build argument and no package knowledge: a module that
    declared ONE version in the capture has no prior build here, whatever that version is. That is
    what keeps the stock modules whole - file-receiver 4.2.2.0, qubesdb-daemon 4.3.1.0, and our own
    qwtng-netsetup 0.0.0.0, which has no version resource at all (measured, same guest).
    """
    seen = {}
    for lf in files:
        for i in lf.inits:
            mod, ver = i.get("module") or lf.module, i.get("version")
            if mod and ver:
                seen.setdefault(mod, set()).add(ver)
    # THE NAMED BUILD WINS ON ITS SERIES, NOT ON AN EXACT STRING - and the exact-string form made
    # this paragraph's promise unreachable on every campaign. `build` is the package MANIFEST's
    # package_version (mgmt/harness/matrix.sh:2716 -> `4.3.37+agent.39cbad1d32e0`); a module
    # declares `4.3.37.1100`. Neither string contains the other, which is why _build_series() exists
    # and why every other site in this file joins on MAJOR.MINOR.PATCH. So `build in vers` was False
    # for every module on every run, `newest` silently fell back to "highest version seen", and the
    # downgrade case the docstring above calls out as the self-calibrating rule's failure mode was
    # NOT actually covered by passing --build. Found by the 2026-10-24 fan-out, which traced the
    # consequence rather than reading the intent.
    # WITHIN the named series the highest revision still wins, because the series is the join and
    # the fourth component moves per CI run.
    bs = _build_series(build)
    out = {}
    for mod, vers in seen.items():
        ranked = sorted(vers, key=lambda v: (_version_tuple(v) is not None, _version_tuple(v) or (), v))
        # EXACT FIRST, THEN THE SERIES. The exact form is what a caller uses to name one build
        # inside a series - log-sweep-selftest T45 drives the DOWNGRADE with --build 9.9.9.0 over a
        # capture declaring 9.9.9.0 and 9.9.9.1, and "the highest revision in the named series"
        # would hand that case back to "highest version seen", which is the failure --build exists
        # for. The series fallback is for the campaign's package_version, which never equals a
        # declared module version.
        if build and build in vers:
            newest = build
        else:
            named = [v for v in ranked if bs and _build_series(v) == bs] if bs else []
            newest = named[-1] if named else ranked[-1]
        out[mod] = {"versions": sorted(vers), "newest": newest}
    return out


def _build_series(v):
    """The MAJOR.MINOR.PATCH of a version or a package_version, or None.

    The two namings must be joined: a package_version is `4.3.37+agent.39cbad1d32e0` while a module
    declares `4.3.37.1059` - same build, and neither string contains the other. The fourth component
    is the build revision and moves per CI run, so the join is on the first three.
    """
    if not v:
        return None
    import re as _re
    m = _re.match(r"\s*(\d+)\.(\d+)\.(\d+)", str(v))
    return (m.group(1), m.group(2), m.group(3)) if m else None


def install_anchor(files, builds):
    """When the BUILD UNDER TEST first ran, or None when this capture shows no turnover.

    THE WINDOW IS TEMPORAL AND THE THING UNDER TEST IS A BUILD - module_builds() says so and fixes
    it by asking each LINE which version wrote it. That answer needs a version, and two of our
    sources do not carry one: `bridge.log` declares no init at all (parse_blog appends none, so
    line_version returns None for every bridge line), and TaskScheduler records come from the
    Windows Event Log, which has no module version by construction. On an upgrade cell their
    predecessor-era entries are billed to the new release and nothing can tell them apart.

    So separate them by WHEN THE NEW BUILD ARRIVED instead of by who wrote them. The anchor is the
    earliest init of the NEWEST version across the modules that show a turnover - the first moment
    any part of the build under test ran. Deliberately the EARLIEST such init, not the latest: it
    excludes as little as possible, so a line this capture cannot attribute is kept whenever there
    is any doubt.

    MEASURED, campaign 20261018-063720 win11-upgrade: boot 1 at 10:14:59, the predecessor agent
    4.3.35.795 running 10:15:52-10:17:30, reboot at 10:19:48, and the first 4.3.36.1019 init at
    10:21:10. The two ETW tier-down lines (10:17:30) and the two task failures (10:17:46, 10:18:00)
    all fall in boot 1, before the build under test existed on that guest.

    None when no module shows two versions - a clean or reinstall cell is therefore untouched, which
    is the property that keeps this from being a blanket time filter.
    """
    turned = {m for m, info in (builds or {}).items() if module_turned_over(info)}
    if not turned:
        return None
    best = None
    for lf in files:
        mod = lf.module
        if mod not in turned:
            continue
        newest = builds[mod]["newest"]
        for i in lf.inits:
            if i.get("version") == newest and i.get("ts") is not None:
                if best is None or i["ts"] < best:
                    best = i["ts"]
    return best


def _declared_version(v):
    """The version a module DECLARED, or None when it declared that it could not read one.

    0.0.0.0 IS "I COULD NOT READ MY VERSION", NOT A VERSION. windows-utils prints four zeroes when
    GetCurrentModuleVersion fails, which is honest in the log and wrong to believe here: our own
    qwtng-netsetup has no version resource at all.

    MEASURED, win11-upgrade of 2026-10-23 (/home/user/qwt-matrix/20261023-061821) - the first
    upgrade cell ever graded on the candidate's own logs. `qwtng-netsetup` came back
    `versions=['0.0.0.0']` from its legacy `Module version:` banner, 0.0.0.0 does not match the
    build under test, and so unattributable()'s first branch billed EVERY versioned line of that
    module to nobody: `error_lines_unattributable = 12 (max 0)` on twelve lines the cell itself
    declares as tolerated, and the cell failed on it with error_lines_undeclared reading 0.
    The twelve are six `QioWriteBuffer: WriteFile failed with error 0xe8: The pipe is being closed.`
    and six `send_command_to_daemon: ... 0xe8`, all from qwtng-netsetup-20261023-092232-3724.log.

    THIS RULE ALREADY EXISTED ON ONE OF THE TWO PATHS. The QWTBIRTH handler has guarded it since
    a577ab05, with a selftest leg, and its comment predicted this exact failure - "turning an
    unversioned module's ERROR line into a P2 breach that no build can own". The legacy
    `Module version:` path was left unguarded, and an entry fixture that predates the birth line
    writes exactly that banner. Hence ONE function, used by both.

    NOT an exclusion of the line: the module simply declares no version, so `versions` stays empty,
    unattributable()'s branch does not fire, and the line is attributed by the ordinary rules like
    any other unversioned line. Nothing is hidden - the alternative shape, dropping DECLARED lines
    out of the attribution count, was put to Jev and warned against at 0.75: a declaration says
    nothing about whether the capture is complete, which is what that metric measures.
    """
    return v if (v and v != "0.0.0.0") else None


def declared_unreadable(lf, l):
    """True when this line's own module DECLARED a version it could not read (0.0.0.0).

    THE DISCRIMINATOR THAT KEEPS OUR INSTALLER OUT OF THE PREDECESSOR'S COLUMN. `_declared_version`
    maps 0.0.0.0 to None at parse time - correctly, because believing it fabricates a build nothing
    can match - and that made such a line indistinguishable from a line with no init record at all.
    The pre-install clause in build_scope() exists for the second kind only: sources that
    STRUCTURALLY cannot carry a version (bridge.log, Windows Event Log / TaskScheduler records).

    MEASURED 2026-10-23 on /home/user/qwt-matrix/20261023-061821/win11-upgrade-guestlogs:
    `qwtng-netsetup`, OUR INSTALLER, wrote 18 lines of which 12 are ERROR, ALL of them before the
    install anchor. It has no version resource, so it prints four zeroes, so it looks version-LESS,
    so the pre-install clause claims it. Run against the code as committed TODAY the prior-build
    predicate is true for all 12. That run's own report.json - written before the
    `_declared_version` fix - instead counted them as `error_lines_unattributable = 12` with
    `error_lines_prior_build = 3`. The route changed; the outcome did not. Either way those 12
    leave `error_lines`, the metric that accuses the candidate, and that is a zero from "nothing
    was considered" reading like a zero from "nothing happened".

    Resolution order mirrors line_version(): the line's own pid, then the init in force at it, then
    the file. Jev scored this discriminator sound at 0.85 ("declared it cannot read its version" vs
    "no init at all" is the right split), against reintroduces-misattribution 0.07.
    """
    if lf is None:
        return False
    pid = str((l.extra or {}).get("pid") or "")
    if pid:
        for i in lf.inits:
            if i.get("pid") is not None and str(i["pid"]) == pid:
                return bool(i.get("version_unreadable"))
    gov = None
    if l.ts is not None:
        for i in lf.inits:
            if i.get("ts") is not None and i["ts"] <= l.ts:
                gov = i
            else:
                break
    if gov is not None:
        return bool(gov.get("version_unreadable"))
    return bool(getattr(lf, "version_unreadable", False))


def _candidate_series(builds, build):
    """The MAJOR.MINOR.PATCH of the build under test: from --build when given, else self-calibrated
    as the newest series among the modules that DO show a turnover."""
    s = _build_series(build)
    if s:
        return s
    cands = {_build_series(i.get("newest")) for i in (builds or {}).values()
             if module_turned_over(i) and _build_series(i.get("newest"))}
    return max(cands) if cands else None


def superseded_series(builds, build=None):
    """The set of MAJOR.MINOR.PATCH series this capture SHOWS were superseded.

    THE FIX FOR is_prior_build's ">= 2 versions IN THIS MODULE" REQUIREMENT. That requirement is
    per-module, and a module whose ONLY log in the capture is the PREDECESSOR's declares one version
    - so nothing was "superseded" as far as that module could tell, and none of its lines could be
    excluded: they were billed to the candidate when --build was not passed (which, per
    module_builds' own comment, is what every campaign did until 2026-10-23) and to nobody when it
    was. MEASURED, win10-upgrade of run 39767068509: gui-agent's only log declared 4.3.35.795 and
    two breaching strings absent from the candidate's source were reported against the release.
    The owner's account of the cost is his own and is not a measurement of this function: "we
    literally fucked around for 3 weeks managing the fallout and false alarms from these upgrades"
    (2026-10-23), of which an entry fixture carrying since-fixed defects is one contributor.

    THE CAPTURE KNOWS MORE THAN THE MODULE DOES. Other modules in the same pull went 4.3.35.795 ->
    4.3.37.1062, so the capture itself establishes that the 4.3.35 series is predecessor-era. A line
    carrying a series in that set is the predecessor's wherever it appears.

    SERIES, NOT THE FOURTH COMPONENT, because the build revision moves per CI run; and derived ONLY
    from modules that demonstrate a turnover, with the candidate's own series removed. That is what
    keeps independently-versioned components whole: in the measured capture file-receiver declares
    4.2.2.0 and qubesdb-daemon 4.3.1.0 - both ship INSIDE the 4.3.37 package and neither series is
    in this set, so both keep being attributed by the ordinary rules. An ABSOLUTE comparison against
    the package version would have condemned every line they wrote, which is hiding in the other
    direction; Jev scored this shape sound at 0.97 against condemns-stock 0.01.
    """
    cand = _candidate_series(builds, build)
    out = set()
    for info in (builds or {}).values():
        vers = info.get("versions") or []
        if not module_turned_over(info):
            continue
        for v in vers:
            s = _build_series(v)
            if s and s != cand:
                out.add(s)
    return out


def line_version(lf, l):
    """The module version that wrote this line, or None when nothing declared one.

    By PID first - since 2026-10-07 one file holds several processes and every line carries its pid -
    and only then by the init in force at the line's timestamp (inits are appended in file order,
    which is chronological).

    A PID IS NOT UNIQUE WITHIN A FILE, AND MATCHING THE FIRST OCCURRENCE IS THE HIDING DIRECTION.
    line_boot() one function below carries this same correction with its own measurement
    ("qubesdb-daemon logs pid 7604 TWICE... Windows hands the same pid out again") and this function
    was left on the first match. MEASURED 2026-10-24 on the shape that matters most - ONE per-day
    gui-agent log spanning an upgrade, pid 800 reused by the new build (the ordinary shape under
    one-log-per-module): all four lines resolved to the PREDECESSOR's init, so the candidate's own
    ERROR line carried version 4.3.35.795, was called the predecessor's, and the ingestion cut moved
    the WHOLE FILE aside - graded view empty, every consumer seeing a capture the candidate kept
    clean. The cut's own anti-hiding guard could not see it either: the guard compares the version a
    line was STAMPED with, and the stamp was the thing that was wrong.
    So: the pid narrows the candidates and the line's POSITION picks which occurrence of that pid it
    is - the last init with this pid at or before the line - with the earliest occurrence as the
    fallback for a line that precedes every init of its pid (a log whose head was rotated away).
    """
    return (line_init(lf, l) or {}).get("version")


def line_init(lf, l):
    """The init record that governs this line - line_version()'s resolution, returning the record (None when none does)."""
    pid = str((l.extra or {}).get("pid") or "")
    if pid:
        own = None
        for i in lf.inits:
            if i.get("pid") is not None and str(i["pid"]) == pid \
                    and i.get("ts") is not None and l.ts is not None and i["ts"] <= l.ts:
                own = i      # keep walking: the LAST such init with this pid governs
        if own is None:
            for i in lf.inits:
                if i.get("pid") is not None and str(i["pid"]) == pid:
                    own = i
                    break
        if own is not None:
            return own
    gov = None
    for i in lf.inits:
        if i.get("ts") is not None and l.ts is not None and i["ts"] <= l.ts:
            gov = i
        else:
            break
    return gov


def legacy_framework(init):
    """True when a pre-QWTBIRTH logging framework opened this init: an INFO-level `Log started` banner and no QWTBIRTH line.

    THE WRITER'S LOGGING FRAMEWORK DECIDES WHEN ITS VERSION CANNOT. qubesdb-daemon declares 4.3.1.0 in the predecessor and
    in the build under test, so on the rel-45823201373 win10-upgrade cell the predecessor's daemon (pid 3480, written before
    the release's msiexec started) was billed to the candidate and its `QpsWrite: [N] client is disconnected` - a line the
    candidate's pipe server logs at DEBUG since 0c61f5e7 - breached the cell. Current winutils/src/log.c writes `Log started`
    at DEBUG (:342) and QWTBIRTH at INFO (:399); 16 clean captures since rel-45079168781 and both reinstall cells of
    rel-45823201373 hold no INFO `Log started` init, and every such init in that campaign's two upgrade cells is a
    predecessor process. Birth time cannot decide this: the release's MSI starts its own daemon before the first turned-over
    module's init, and the upgrade runs a predecessor process after msiexec starts."""
    return bool(init and init.get("legacy_banner") and not init.get("birth"))


def line_boot(lf, l, boots):
    """The boot id this line was written in, from its own init's CLOCK-FREE anchor.

    WHY NOT THE LINE'S TIMESTAMP. cluster_boots attributes a line in a multi-init file with
    `boot_for(l.ts)` - a timestamp lookup - and every Windows guest on this rig is known to run its
    clock through phase shifts of HOURS (the agent's own log jumps 055237 -> 025240 inside one
    file, which is why cluster_boots has a phase correction at all). A timestamp compared against a
    boot table is therefore not a reliable attribution, while `ts - System uptime` is: the uptime is
    the guest's own count since boot and no clock change moves it.

    MEASURED on run 38994277148, win11-upgrade: `network-setup-20261017.log` holds pid 7700 at
    uptime 28.234 s and pid 7852 at uptime 46.062 s - 93 s apart on the wall, 18 s apart in uptime,
    so two DIFFERENT boots (06:57:04 and 06:58:20), and the boot census has exactly those as ids 6
    and 7. The timestamp lookup put BOTH lines in boot 7, so the file reported `boots=[7]` and a
    reader - me - wrote up two boots as one. The owner: "we have log turnover issue when it is not
    recognized over reboots."

    Resolution order mirrors line_version: the line's own pid, then the init in force at it, then
    the timestamp lookup as the last resort (a file with no init at all has no anchor to offer).
    """
    # A PID IS NOT UNIQUE ACROSS BOOTS, so matching the FIRST init with this pid is wrong - and
    # measurably so. In this same capture qubesdb-daemon logs pid 7604 TWICE, at uptime 24.00 s and
    # at 45.70 s, i.e. in two different boots (Windows reuses pids freely and a per-day file keeps
    # both). Taking the first match put every boot-7 line in boot 6 and the file then reported
    # boots=[1,2,3,4,5,6] against a capture whose anchors resolve to all seven. So: pid narrows the
    # candidates - which is what disambiguates the concurrent processes sharing a file, 144 of them
    # in qrexec-wrapper's - and the line's position picks which occurrence of that pid it is.
    i = None
    pid = str((l.extra or {}).get("pid") or "")
    if pid:
        for c in lf.inits:
            if c.get("pid") is not None and str(c["pid"]) == pid and c.get("ts") is not None and c["ts"] <= l.ts:   # GUARD:pidts DEFECT: if c.get("pid") is not None and str(c["pid"]) == pid:
                i = c   # keep walking: the LAST such init with this pid governs
        if i is None:
            # the line precedes every init with its pid (a log whose head was rotated away):
            # fall back to the earliest occurrence of that pid rather than to another process
            for c in lf.inits:
                if c.get("pid") is not None and str(c["pid"]) == pid:
                    i = c
                    break
    if i is None:
        for c in lf.inits:
            if c.get("ts") is not None and c["ts"] <= l.ts:
                i = c
            else:
                break
    bt = (i or {}).get("boot_time")
    if bt is None or not boots:
        return None
    return min(boots, key=lambda b: abs((b["time"] - bt).total_seconds()))["id"]


def module_turned_over(info):
    """True when this module's OWN logs in this capture show a build turnover.

    The question every consumer of the attribution rule has to ask first, and it was written out by
    hand at four sites - inside version_is_prior (where it belongs), inside build_scope's
    unattributable(), and twice inside compute_metrics for prior_build_mix and
    modules_superseded_silent. Hand-written copies of the rule's own test are how this rule came to
    have three implementations; tools/tests/attributor-unique-selftest.sh scans the tree for
    functions carrying the rule's shape, and two unrelated metrics putting both halves of it inline
    in one 400-line function is exactly what it flagged.

    A MODULE THAT SHOWS ONE VERSION CANNOT TELL A TURNOVER HAPPENED. That is not the same as "no
    turnover happened" - the CAPTURE may know better, which is what superseded_series() is for.
    """
    return len((info or {}).get("versions") or []) > 1


def version_is_prior(mod, v, builds, superseded=None):
    """THE ONE ATTRIBUTOR: is a record carrying module `mod` at version `v` the predecessor's?

    ONE IMPLEMENTATION, EVERY GRANULARITY - a line, an agent instance, a whole file. It is a
    function of (module, version) and nothing else, which is why one rule can serve all three:
    the granularities differ only in where the version comes from (line_version() for a line, the
    init record for an instance, the file's own banner for a file).

    WHY IT IS ONE FUNCTION NOW (owner, 2026-10-24: "you claimed to fix predecessor lines from
    being erroneously ingested AT LEAST FOUR TIMES ... AND YOU DO IT OVER AND OVER"). There were
    THREE implementations sharing no code - is_prior_build here, `_inst_prior` inside
    compute_metrics, and `_is_prior_build` in tools/sweep-gate.sh - so each of the four fixes
    reached one consumer and the next surfaced ("self-procreating bugs of bugfixes"). The recorded
    rule that applies is this project's own: a rename breaks every consumer, and a fan-out finds
    them. tools/tests/attributor-unique-selftest.sh asserts that exactly one implementation of this
    rule exists in the tree, and that each consumer routes through THIS function - so a fourth copy
    cannot be added quietly.

    THE RULE. `superseded` is superseded_series()'s capture-wide set. Without it this function can
    only ask the RECORD'S OWN MODULE whether a turnover happened, and a module whose only log in the
    pull is the predecessor's answers no - see superseded_series() for the measured case
    (win10-upgrade of run 39767068509). It defaults to None so a caller that does not pass it gets
    the old two-version behaviour.
    """
    if not mod or mod not in (builds or {}):
        return False
    if not v:
        return False      # AN UNKNOWN VERSION NEVER SHRINKS A COUNT - the GUARD:winsince rule
    info = builds[mod]
    if not module_turned_over(info):
        # This module shows one version, so it cannot tell a turnover happened. The CAPTURE can:
        # if that series is one ANOTHER module shows as superseded, this record is the predecessor's.
        return bool(superseded and _build_series(v) in superseded)
    return v != info["newest"]


def is_prior_build(lf, l, builds, superseded=None):
    """True when this LINE was written by a build the capture itself shows was superseded.

    The line-level entry to version_is_prior(): the version comes from line_version(), which
    resolves it by the line's own pid and then by the init in force at it.
    """
    return version_is_prior(lf.module, line_version(lf, l), builds, superseded)


# NAMED, NOT POSITIONAL, because the consumer list grows and a positional reader cannot be told
# apart from a correct one. log-sweep.py:3830 carried the comment "index unchanged: unattributable
# is [4]" - a note that a previous addition had nearly broken it silently. Fields are appended, so
# an existing index keeps its meaning; new consumers use the name.
BuildScope = namedtuple("BuildScope", "builds anchor pre_install prior unattributable inst_prior superseded candidate_declared_by")


def build_scope(files, build):
    """The build-under-test scope: ONE predicate, and EVERY consumer goes through it.

    module_builds() carries the measurement that forced this. When a source cannot say who wrote
    it, separate the builds by WHEN - see install_anchor: bridge.log declares no version and
    TaskScheduler records carry none, so `is_prior_build` has nothing to test and their
    predecessor-era entries were billed to the new release. `anchor` is None on a capture with no
    turnover, so clean and reinstall cells are untouched.

    THIS IS A FACTORY BECAUSE THE CONSUMER LIST GREW. It was a closure inside compute_metrics with
    a comment claiming it was "the one place it applies", and for that whole time collect_signatures
    - which feeds NEW / ROSE / KNOWN-DEFECT PRESENT, the classes a human reads as a statement about
    the build under test - never asked it. On the 20261018-063720 upgrade cell that printed
    "KNOWN-DEFECT PRESENT: ReleaseFrame ... keyed mutex was abandoned" while the log that emitted it
    declares `Module version: 4.3.35.795`, the binary the upgrade replaced, and the build under test
    excludes exactly that HRESULT at capture.c:1669. A count can be scoped in one place; a
    CLASSIFICATION cannot, so the predicate lives here and the consumers import it.

    NO FAULT-INJECTION KNOB HERE, deliberately (owner, 2026-10-18: "we do NOT want to regularly FI
    tests for breach metering. this is overcomplication. make sure metering works properly once,
    thats it"). It was verified once, on the real capture and in the fixture, both directions - the
    predecessor's entries excluded and the later ones KEPT - and that verification is the record,
    not a knob re-driven on every run.

    Returns a BuildScope: builds, anchor, pre_install, prior, unattributable, inst_prior.
    `pre_install` is exposed because the TaskScheduler count cannot go through `prior` at all:
    Event Log records have no logfile to ask. `prior` and `inst_prior` are the line-level and
    instance-level entries to the ONE attributor, version_is_prior().
    """
    builds = module_builds(files, build)
    anchor = install_anchor(files, builds)
    # THE CAPTURE-WIDE SUPERSEDED SET, computed once: it is what lets a module with a single
    # declared version be attributed at all. See superseded_series().
    sup = superseded_series(builds, build)
    def pre_install(l):
        return bool(anchor and l.ts is not None and l.ts < anchor)
    # `not declared_unreadable(...)`: the pre-install clause is for sources that STRUCTURALLY carry
    # no version, never for a module that declared 0.0.0.0. Without it this clause billed 12 of our
    # own installer's ERROR lines to the predecessor - measured, see declared_unreadable().
    # legacy_framework() applies PER MODULE, only to a module that ALSO wrote a QWTBIRTH init in this capture - proof that
    # this module's build under test writes one. Capture-wide it billed a 4.3.37 candidate's qwtng-netsetup, which still
    # opened with the legacy banner, to the predecessor (build-attribution-selftest P2, a real 2026-10-23 capture).
    birth_mods = {f.module for f in files for i in f.inits if i.get("birth")}
    def prior(lf, l):
        return (is_prior_build(lf, l, builds, sup) or (pre_install(l) and not line_version(lf, l) and not declared_unreadable(lf, l))
                or (lf.module in birth_mods and legacy_framework(line_init(lf, l))))

    # THE THIRD CASE, which fell through BOTH clauses above and was therefore billed to the build
    # under test. MEASURED 2026-10-22 on the win10-upgrade cell of acceptance run 39767068509:
    # gui-agent's only log in the pull declares `Module version: 4.3.35.795`, the build the upgrade
    # REPLACED, and the candidate was 4.3.37.1059 whose source contains neither of the two strings
    # that breached (`tracking falls back to periodic resync`, removed in 33d15de, and the stale
    # `WatchForEvents failed with error 0x0`). The sweep still reported error_lines_prior_build=0
    # and prior_build_mix={} - it excluded nothing - because:
    #   * is_prior_build needs the MODULE to show two or more versions, and this module showed one
    #     (the candidate never wrote a gui-agent log in this cell at all); and
    #   * the pre_install clause deliberately covers only version-LESS lines, trusting
    #     is_prior_build for versioned ones.
    # So a pre-install line carrying a KNOWN but superseded version is decided by neither. It is the
    # same class the docstring above already records twice (the 20261018-063720 cell, and win11-nfy
    # on 2026-10-16 where two fixes were reported as not working and a release was briefly suspected
    # of shipping stale binaries over one line) - and self-calibration cannot close it, because with
    # one version and no external reference there is nothing to compare against.
    #
    # IT IS NOT EXCLUDED, IT IS NAMED. Jev scored the safe shape of this fix at 0.84 for "report the
    # ambiguity, do not exclude" against 0.05 for excluding it - excluding lines is how a gate goes
    # blind, and this project's rule is that a zero from "nothing was considered" must never read
    # like a zero from "nothing happened". So these lines leave the metrics that ACCUSE the
    # candidate and land in a metric of their own, which breaches on its own account: the cell still
    # fails, for what is true (its evidence cannot be attributed) instead of for what is not (the
    # candidate logged errors on its way out).
    # THE DISCRIMINATOR CANNOT COME FROM INSIDE THE CAPTURE, which is why both clauses above are
    # structurally inert here: is_prior_build needs the module to show two versions, and
    # install_anchor returns None unless SOME module does - so a capture whose only log for a module
    # is the predecessor's contains nothing that reveals a turnover at all. Self-calibration has no
    # reference to calibrate against. module_builds' own docstring anticipated this ("`build` NAMES
    # THE BUILD UNDER TEST when the caller knows it (the package MANIFEST does)... Jev scored the
    # self-calibrating rule 0.61 with 0.39 on 'it has a failure mode that matters - this is it'), and
    # --build has existed on the CLI the whole time. The campaign just never passed it.
    #
    # So: when the build under test IS named and a module declares versions that do not include it,
    # the candidate wrote nothing for that module and none of its lines can be the candidate's.
    bmaj = _build_series(build)
    def unattributable(lf, l):
        if prior(lf, l):
            return False                      # already decided, and decided correctly
        mod = (lf.module if lf is not None else None)
        # A STOCK COMPONENT'S VERSION IS NOT OUR PACKAGE'S VERSION, so "none of its declared
        # versions is the build under test" is true of it on EVERY healthy capture and says nothing
        # about missing evidence. MEASURED over all 195 captures on this rig (2026-10-23,
        # scratchpad/backtest-birth-cutoff.py): qubesdb-daemon@4.3.1.0 was 10323 of the 12430
        # unattributable WARNING lines with the build named, and 1733 of 1733 - every single one -
        # with it unnamed. It ships inside the 4.3.37 package and declares 4.3.1.0 because it
        # versions on its own line, exactly as file-receiver declares 4.2.2.0.
        # THIS MATTERS BEYOND TIDINESS: error_lines_unattributable has been GATED at max 0 since
        # 2026-10-22, so a single stock ERROR line fails a cell for an evidence gap that does not
        # exist - and gating the warning half, which this same change does, would have breached on
        # 80 of these on the one upgrade cell measured in full (20261023-061821 win11-upgrade).
        # No module outside STOCK_FAMILIES is spared by this test anywhere in the corpus: no
        # winutils or file-receiver line appears among the unattributable lines at all.
        if lf is not None and lf.family in STOCK_FAMILIES:
            return False
        info = builds.get(mod) if mod else None
        if bmaj and info and info.get("versions"):
            # The module declared versions and NONE of them is the build under test.
            if not any(_build_series(v) == bmaj for v in info["versions"]):
                return bool(line_version(lf, l))
        # The anchor-based shape, kept for a capture that DOES show a turnover: a pre-install line
        # carrying a known but superseded version, which is_prior_build cannot reach because its
        # module shows only one version.
        if not pre_install(l):
            return False
        if not line_version(lf, l):
            return False                      # the pre_install clause above owns version-less lines
        if not info or module_turned_over(info):
            return False                      # is_prior_build could decide it; this is not its case
        return True

    # THE INSTANCE-LEVEL ENTRY, AND IT BELONGS HERE RATHER THAN IN compute_metrics. It lived there
    # as a 15-line private copy called `_inst_prior` carrying the OLD rule (`if
    # len(info["versions"]) < 2: return False`) while the line-level rule one screen away had the
    # capture-wide fallback - which is how "attribution FIXED 2026-10-23" was false on the day it
    # was written, for five consumers: agent_ends_unrecorded, requested_stop_nonzero_exit,
    # vchan_announce_without_connect, agent_ends_unrecorded_prior_build and GUARD:relpriorbuild.
    # An instance has ONE declared version, from the init record it was built out of, so the only
    # thing it needs beyond version_is_prior() is its module - which comes from its file.
    _mod_by_file = {lf.name: lf.module for lf in files}
    def inst_prior(i):
        return (version_is_prior(_mod_by_file.get(i.get("file")), i.get("version"), builds, sup)
                or (_mod_by_file.get(i.get("file")) in birth_mods and bool(i.get("legacy"))))

    # DID THE BUILD UNDER TEST DECLARE ITSELF IN THIS CAPTURE AT ALL? One answer, carried, because
    # the question had grown two independent list comprehensions - compute_metrics' and
    # cmd_attribute's - and the shell gate needs the same one. [(module, version)] when --build was
    # given, so a caller can print WHICH modules declared it; None when it was not, which must not
    # read as 0.
    cand_series = _build_series(build)
    declared_by = ([(lf.module, i.get("version")) for lf in files for i in lf.inits
                    if i.get("version") and _build_series(i["version"]) == cand_series]
                   if cand_series else None)
    # `superseded` IS CARRIED, NOT RECOMPUTED. A reporting caller that recomputed it would pass its
    # own `build` (or None) and could print a different set from the one the predicates used - two
    # answers to one question, which is the whole defect this function is being cured of.
    return BuildScope(builds, anchor, pre_install, prior, unattributable, inst_prior, sup, declared_by)


def normalize(msg):
    s = msg
    for rx, rep in _NORM_RULES:
        s = rx.sub(rep, s)
    s = s.strip()
    return s[:220]


# ----------------------------------------------------------------------------------------------- the model
class Line:
    __slots__ = ("family", "file", "idx", "ts", "level", "func", "msg", "raw", "boot", "extra", "fi",
                 "swept_out")

    def __init__(self, family, file, idx, ts, level, func, msg, raw, extra=None):
        self.family, self.file, self.idx, self.ts, self.level, self.func, self.msg, self.raw = family, file, idx, ts, level, func, msg, raw
        self.boot = None
        self.extra = extra or {}
        self.fi = False          # in a fault-injection context (set by build_structure from evidence)
        # WHY THIS LINE IS NOT IN THE GRADED VIEW, or None when it is. Set by cut_predecessor() and
        # carried ON THE LINE, so that anywhere a swept-out line is rendered, dumped or counted it
        # says so itself rather than depending on which collection it was read from. Owner,
        # 2026-10-24: "partition, keep it clearly marked as sweep exclusion".
        self.swept_out = None

    def key(self):
        if self.family == "events":
            e = self.extra
            return "event|%s|%s|%s|%s|%s" % (self.level, e.get("log"), e.get("id"), e.get("provider"), normalize(self.msg))
        if self.func:
            return "%s|%s|%s: %s" % (self.family, self.level, self.func, normalize(self.msg))
        return "%s|%s|%s" % (self.family, self.level, normalize(self.msg))


class LogFile:
    def __init__(self, path, name, family):
        self.path, self.name, self.family = path, name, family
        self.lines = []          # Line objects the BUILD UNDER TEST wrote (the graded view)
        # THE PREDECESSOR'S LINES, moved here at ingestion by cut_predecessor() so that nothing
        # which grades can reach them by accident. Only the metrics whose job is to report the
        # exclusion read this list; see cut_predecessor() for why they are kept rather than dropped.
        self.prior_lines = []

        self.scanned = 0         # raw lines read
        self.ignored = 0         # banner / blank / known non-log lines
        self.unparsed = 0        # lines the family parser did not understand
        self.skipped = 0         # structured lines deliberately not kept (msi routine, console routine)
        self.continuation = 0    # lines the parser attached to the record above (the ledger's own column)
        self.partial = False
        self.total_lines = None
        self.written = None      # the collector's LastWriteTime (local), for dating BLog lines
        self.problems = []
        # windows-utils instance facts. ONE FILE CAN HOLD SEVERAL PROCESSES since 2026-10-07 (one
        # file per module per day), so the single-value fields below are the LAST init's and are a
        # hint only; `inits` is the real record and `pid` on each LINE is what identifies a process.
        self.inits = []          # [{"ts","pid","uptime_s","boot_time","session","version"}] in order
        self.pid = None
        self.module = None       # from "LogInit: Log started, module name: <mod>"; identifies the BUILD-bearing
                                 # module, since one file is one module and a module can run at two versions
                                 # inside one capture (see module_builds)
        self.session = None
        self.version = None
        # DECLARED-BUT-UNREADABLE IS NOT THE SAME AS UNDECLARED, and conflating them hid twelve of
        # our own installer's ERROR lines. See declared_unreadable().
        self.version_unreadable = False
        self.uptime_s = None
        self.boot_time = None
        self.boot = None

    def all_lines(self):
        """BOTH HALVES OF THE PARTITION: the graded view plus the predecessor's lines.

        For the readers whose CONTENT is the exclusion - the prior-build counters, the signature
        classes, the dom0-notification metrics - because a receipt computed over the graded view
        alone can only ever say "nothing was excluded", and a guard that drives it then cannot fail.
        Everything that GRADES reads `lines`, which cut_predecessor() has already scoped. One
        accessor, so `lines + prior_lines` does not become a new idiom repeated at six sites.
        """
        return self.lines + self.prior_lines if self.prior_lines else self.lines


def family_of(name, hint=None, first_lines=None):
    if hint and hint != "auto":
        return hint
    for rx, fam in FAMILY_BY_NAME:
        if rx.search(name):
            return fam
    for ln in first_lines or []:
        if WINUTILS_RE.match(ln):
            return "winutils"
        if INSTALLER_RE.match(ln):
            return "installer"
        if BLOG_RE.match(ln):
            return "blog"
        if ln.startswith("EV "):
            return "events"
        if MSI_RE.match(ln):
            return "msi"
    return "plain"


def read_lines(path):
    """ONE COUNTING RULE ON BOTH SIDES, because the ledger (account_ledger) compares this count with
    the collector's (docs/ADR-logging.md item 7, "Lines"; Read-LswLines and Get-LswLineCount in
    mgmt/harness/log-sweep-collect.ps1 are the other half): decode by the byte-order mark (UTF-16
    LE/BE, or UTF-8 with the mark dropped), else as UTF-8; split on LF; drop one trailing CR from each
    piece; drop the empty piece after a final LF. Every other piece, an empty one included, is a line;
    an empty file has none. A lone CR is no line break - it used to be one here and in the collector's
    StreamReader.ReadLine, which is the rule the ADR replaced."""
    with open(path, "rb") as f:
        data = f.read()
    if data[:2] == b"\xff\xfe":
        text = data[2:].decode("utf-16-le", errors="replace")
    elif data[:2] == b"\xfe\xff":
        text = data[2:].decode("utf-16-be", errors="replace")
    elif data[:3] == b"\xef\xbb\xbf":
        text = data[3:].decode("utf-8", errors="replace")
    else:
        text = data.decode("utf-8", errors="replace")
    if not text:
        return []
    pieces = text.split("\n")
    if text.endswith("\n"):
        pieces.pop()
    # A NUL HOLE HAS NO LF, so the line written after it starts with the hole's NULs and no parser
    # matched it (an agent's QWTBIRTH lost -> its instance billed to another boot). Stripped here; the
    # count is unchanged and the hole itself is still reported from the raw bytes (nul-hole).
    return [(p[:-1] if p.endswith("\r") else p).lstrip("\x00") for p in pieces]


# ----------------------------------------------------------------------------------------------- parsers
def parse_winutils(lf, raw_lines):
    prev = None
    for i, raw in enumerate(raw_lines):
        lf.scanned += 1
        m = WINUTILS_RE.match(raw)
        if not m:
            if IGNORE_LINE_RE.match(raw) or raw.strip() == "":
                lf.ignored += 1
            elif prev is not None and (raw.startswith(" ") or raw.startswith("\t")):
                prev.msg += " " + raw.strip()      # continuation of a multi-line message
                lf.continuation += 1
            elif prev is not None and lf.family == "agent" and DUMPWINDOWS_ROW_RE.match(raw):
                # gui-agent DumpWindows (main.c) writes one prefixed "### Window dump:" line, then a row per
                # watched window through LogDebugRaw - no prefix. LogLock is taken PER ROW, inside the loop, so
                # another thread's line can land between the header and a row: keyed on the row's shape in an
                # agent log, never on the line before it. At debug level (failproof-gates holds
                # service.gui-agent-debug) it runs every second; run 1's win11-acc failure package had 1329 such
                # rows (all of this shape) graded unparsed, and its sweep went DATA. Counted, NOT appended: a row
                # carries window titles and exe paths, and msg feeds signatures and the Jev wire. Any other
                # unprefixed line stays unparsed.
                lf.continuation += 1
            else:
                lf.unparsed += 1
            continue
        d, t, ms, n1, n2, lvl, func, msg = m.groups()
        pid, tid = (n1, n2) if n2 else ("", n1)   # one number means the old shape: it is the tid
        try:
            ts = dt.datetime(int(d[0:4]), int(d[4:6]), int(d[6:8]), int(t[0:2]), int(t[2:4]), int(t[4:6]), int(ms) * 1000)
        except ValueError:
            lf.unparsed += 1
            continue
        ln = Line(lf.family, lf.name, i, ts, lvl, func or "", msg, raw, {"tid": tid, "pid": pid})
        lf.lines.append(ln)
        prev = ln
        # ONE LINE CARRIES THE WHOLE INIT RECORD, because the six-line banner below it is no
        # longer written on a product session. winutils/src/log.c LogInit
        # (ea61ba28, owner 2026-10-20: "it is NOT normal to have thousands of lines of log during
        # the brief normal run") demoted every LogInit line to LogDebug - and this parser reads
        # THREE facts out of that banner: the module name, the boot (from System uptime) and the
        # version that bills each line to a build. At the product level it now reads none of them.
        # MEASURED, acceptance run 39868919766: all five graded cells reported boots=0
        # agent_instances=0 over 3781-7653 lines, four of them returned CLEAN having attributed
        # nothing, and win10-upgrade FAILED on five ERROR lines belonging to its 4.3.35.795 entry
        # fixture - the only banner-bearing log in the capture, because that image predates the
        # demotion. The four campaigns before it read boots=3..6 agent_instances=3..5 in the same
        # cells.
        #
        # winutils/src/log.c emits those facts as ONE INFO line per process
        # start. tools/sweep-gate.sh:747 already named that marker and :778 already greps for it;
        # the producer did not exist, which is why the gate's own measurement of birth lines per
        # capture went "2484, then 327, then ZERO".
        #
        # MATCHED ON THE MESSAGE, NOT ON `func`. The producer sits in LogInit so __FUNCTION__ makes
        # it `LogInit`, but sweep-life-selftest's fixtures spell it under WinMain, and a birth
        # record is identified by what it says rather than by which function said it.
        if msg.startswith("QWTBIRTH "):
            kv = dict(re.findall(r"(\w+)=(\S+)", msg))
            lf.module = kv.get("module") or lf.module
            # 0.0.0.0 IS "I COULD NOT READ MY VERSION", NOT A VERSION. The producer prints the
            # four zeroes when GetCurrentModuleVersion failed, which is honest in the log and wrong
            # to believe here: our own qwtng-netsetup has no version resource at all. Accepting it
            # would give such a module a `versions` list whose only entry does not match the build
            # under test, and unattributable()'s first branch bills EVERY versioned line of such a
            # module to nobody - turning an unversioned module's ERROR line into a P2 breach that
            # no build can own. Before this patch those lines had no version and were not charged,
            # and that is the behaviour to keep. Jev scored this 0.31 as the worst defect in the
            # first cut of the diff.
            # A RECORD CARRIES THE VERSION ITS OWN BIRTH LINE DECLARED, NEVER THE FILE'S LAST ONE.
            # `lf.version` is file-scoped and survives across instances, so reading the record's
            # version out of it would stamp the PREVIOUS instance's build onto this one whenever a
            # birth line arrives without a readable `ver` - a truncated or interrupted write is
            # exactly the case this parser already handles elsewhere (an unclean shutdown left 7.8
            # KB of NULs mid-file on win10-clean). Mis-billing an instance to the wrong build is
            # the failure the whole attribution path exists to prevent. Jev scored this 0.50 as the
            # worst remaining defect in the second cut.
            own_ver = _declared_version(kv.get("ver"))
            if own_ver:
                lf.version = own_ver
            elif kv.get("ver"):
                # It DECLARED a version and could not read it (0.0.0.0). Keep that fact: it is what
                # separates our own installer from a line whose writer this capture cannot name.
                lf.version_unreadable = True
            # ONE PROCESS IS ONE RECORD, EVEN WHEN BOTH SPELLINGS ARE IN THE FILE. At
            # LOG_LEVEL_DEBUG the demoted six-line banner comes back, so a support capture holds
            # the legacy block AND this line for the SAME process start - and appending here would
            # open a second record for it, doubling agent_instances and breaching
            # agent_instances_per_boot (max 1) on a guest that did nothing wrong. The producer sits
            # at the END of LogInit, after "Running as user ... process ID: N" has already opened a
            # record and set its pid, so the pid is the join: same pid as the open record means
            # FILL it, not append. Jev scored this 0.45 as the worst defect in the first cut.
            bpid = None
            try:
                bpid = int(kv["pid"])
            except (KeyError, ValueError):
                pass
            # THE JOIN IS PID **AND** PROXIMITY, because a pid is reused. A per-day file spans a
            # whole day and Windows hands the same pid out again, so pid alone would merge a later
            # instance into an earlier one that happens to share it and UNDER-count instances. The
            # producer sits at the very end of LogInit, microseconds after "Running as user ...
            # process ID: N" opened the record - measured 0.1 s apart in the debug fixture below -
            # so two seconds is a generous bound that no pid reuse hours later can satisfy.
            rec = None
            if bpid is not None and lf.inits and lf.inits[-1].get("pid") == bpid:
                prev_ts = lf.inits[-1].get("ts")
                if prev_ts is not None and ts is not None \
                        and abs((ts - prev_ts).total_seconds()) <= 2.0:
                    rec = lf.inits[-1]
            if rec is None:
                rec = {"ts": ts, "pid": bpid, "uptime_s": None, "boot_time": None,
                       "session": None, "version": None, "module": lf.module}
                lf.inits.append(rec)
            rec["module"] = rec.get("module") or lf.module
            rec["birth"] = True   # legacy_framework(): a QWTBIRTH-era logger wrote this init
            if own_ver:
                rec["version"] = own_ver
            elif kv.get("ver"):
                # ON THE RECORD, NOT ONLY ON THE FILE - and this half was missing, which made the
                # 0.0.0.0 discriminator inert on every build that ships the birth line.
                # declared_unreadable() resolves by the LINE'S PID FIRST and RETURNS at the matched
                # init record, so a record without this key answers False and the file-level flag
                # set above is never consulted. The legacy path has written both since a577ab05
                # (`lf.inits[-1]["version_unreadable"] = True`); this path wrote only the file's.
                # The consequence is the one _declared_version's docstring measures: our own
                # qwtng-netsetup has no version resource, prints four zeroes, and its 12 declared
                # ERROR lines then read as version-LESS - so the pre-install clause claims them for
                # the predecessor, or unattributable() bills them to nobody and breaches at max 0.
                # Found by the 2026-10-24 fan-out of this rule's readers, not by review.
                rec["version_unreadable"] = True
            if bpid is not None:
                rec["pid"] = bpid
                lf.pid = bpid
            # EACH REMAINING FIELD IS OPTIONAL AND INDEPENDENT. A birth line whose uptime is
            # unreadable must still leave a record carrying the module and the version - the
            # failure this block exists to stop is a record that is never opened at all.
            try:
                rec["session"] = int(kv["session"]); lf.session = rec["session"]
            except (KeyError, ValueError):
                pass
            try:
                rec["uptime_s"] = float(kv["uptime"])
                rec["boot_time"] = ts - dt.timedelta(seconds=rec["uptime_s"])
                lf.uptime_s = rec["uptime_s"]; lf.boot_time = rec["boot_time"]
            except (KeyError, ValueError):
                pass
        if func == "LogInit":
            # THE RECORD IS OPENED BY THE FIRST LINE OF THE INIT, NOT BY THE PID LINE.
            #
            # windows-utils writes the block in this order:
            #     LogInit: Log started, module name: gui-agent
            #     LogInit: System uptime: 14.125 seconds
            #     LogInit: Running as user: SYSTEM, process ID: 3824
            # and this opened the record on the LAST of those three. So "System uptime" - the only
            # clock-free boot anchor there is - was written onto inits[-1], which at that moment is
            # the PREVIOUS process's record, and the FIRST instance in a file had no record to write
            # it to at all, so its estimate was dropped on the floor.
            #
            # MEASURED on the win10-clean fixture built from the real 2026-10-16 capture: four
            # instances at 09:10:32/09:13:54/09:14:54/09:15:56 with uptimes 14.125/10.750/9.453/
            # 10.093 offered THREE estimates - 09:13:43, 09:14:44, 09:15:45 - each one its own
            # instance's value attached to the instance BEFORE it, with 09:10:18 missing. A per-day
            # log therefore under-reports its boots by one and mis-attributes the rest; on a real
            # guest the first boot was only recovered because the watchdog's own log and System
            # 6013 happened to corroborate it.
            mm = re.match(r"Log started, module name: (\S+)", msg)
            if mm:
                lf.module = mm.group(1)
                lf.inits.append({"ts": ts, "pid": None, "uptime_s": None, "boot_time": None,
                                 "session": None, "version": None, "module": lf.module,
                                 "legacy_banner": lvl == "I"})   # legacy_framework(): log.c writes it at DEBUG now
            mm = re.match(r"Running as user: .*, process ID: (\d+)", msg)
            if mm:
                lf.pid = int(mm.group(1))
                # A NEW init record is a NEW PROCESS in this file, not an update to the old one - but
                # only open one here if "Log started" did not already (a rotated file can begin
                # mid-block, and then the pid line is the first thing seen).
                if not lf.inits or lf.inits[-1]["pid"] is not None:   # GUARD:initopen DEFECT: if True:
                    lf.inits.append({"ts": ts, "pid": lf.pid, "uptime_s": None, "boot_time": None,
                                     "session": None, "version": None, "module": lf.module})
                else:
                    lf.inits[-1]["pid"] = lf.pid
            mm = re.match(r"System uptime: ([\d.]+) seconds", msg)
            if mm:
                lf.uptime_s = float(mm.group(1))
                lf.boot_time = ts - dt.timedelta(seconds=lf.uptime_s)
                # A SECOND UPTIME IN ONE RECORD IS A NEW INSTANCE WHOSE "Log started" WAS LOST, and
                # until 2026-10-19 it silently OVERWROTE the previous instance's uptime - which is
                # the one field boot attribution depends on. MEASURED on the 4.3.37 acceptance,
                # win10-clean: an unclean guest shutdown left ~7.8 KB of NUL bytes in the per-day
                # agent log, swallowing pid 3748's "Log started". The lines then parsed as
                #     record 0: pid 3652, uptime 12.421   <- 3748's uptime, 3652's real one lost
                #     record 1: pid 3748, uptime None
                # because the normal order is Log started -> System uptime -> process ID: the
                # uptime arrived while record 0 was still current, and only the pid line opened a
                # new record. Two of three instances were then billed to the NEXT boot, two landed
                # in boot 4, and agent_instances_per_boot read 2 against a max of 1 - a P2 breach
                # on a guest whose own log says every exit was orderly.
                # THE UPTIME IS THE MARKER, which this file's own comment above already argues: it
                # is the only init line that cannot be confused between instances. Opening here
                # makes a lost "Log started" cost nothing but the module name.
                if not lf.inits or lf.inits[-1]["uptime_s"] is not None:
                    lf.inits.append({"ts": ts, "pid": None, "uptime_s": None, "boot_time": None,
                                     "session": None, "version": None, "module": lf.module})
                lf.inits[-1]["uptime_s"] = lf.uptime_s
                lf.inits[-1]["boot_time"] = lf.boot_time
            mm = re.match(r"Session: (\d+)", msg)
            if mm:
                lf.session = int(mm.group(1))
                if lf.inits:
                    lf.inits[-1]["session"] = lf.session
            mm = re.match(r"Module version: (\S+)", msg)
            if mm:
                # _declared_version, NOT the raw text: 0.0.0.0 means the module could not read its
                # own version, and believing it fabricates a build that nothing can match. See that
                # function for the measurement - it failed win11-upgrade on 12 declared lines.
                _dv = _declared_version(mm.group(1))
                if _dv:
                    lf.version = _dv
                    if lf.inits:
                        lf.inits[-1]["version"] = _dv
                else:
                    # Same as the QWTBIRTH path: 0.0.0.0 is a DECLARATION that the module could not
                    # read its version, and it must not read as "no init record at all".
                    lf.version_unreadable = True
                    if lf.inits:
                        lf.inits[-1]["version_unreadable"] = True
    if lf.pid is None:
        # ONLY the old per-process name shape carries a pid: "<module>-<yyyymmdd>-<hhmmss>-<pid>.log".
        # The current shape is "<module>-<yyyymmdd>.log", and `-(\d+)\.log$` read that DATE as a
        # process id - 20261007 - which then keyed every per-instance death and stop join.
        mm = re.search(r"-\d{8}-\d{6}-(\d+)\.log$", lf.name)
        if mm:
            lf.pid = int(mm.group(1))
    if lf.module is None:
        # A rotated file can begin after the "Log started" line, so take the module from the name.
        # Both shapes are "<module>-<date>[-<time>-<pid>].log"; the module never contains a digit run.
        lf.module = re.sub(r"-\d{8}(-\d{6}-\d+)?\.log$", "", lf.name, flags=re.I) or None
        if lf.module and lf.module.lower().endswith(".log"):
            lf.module = lf.module[:-4]


# A DECLARED LEVEL OUTRANKS EVERY WORD. The bridge and etwproxy logs carried no level field, so
# this file assigned one BY VOCABULARY - and the comments above record what that cost: "absent" in
# "/qubes-ip absent, no vif device: no netvm, nothing to apply" graded a warning (12 of 132 warnings
# on a clean cycle), and "errors=12" graded INFO because \berror\b does not match the plural. Jev
# scored that analyzer-defect class 0.76. A vocabulary cannot be repaired by growing it.
#
# The writers now declare: tools/notifhost/qtb_shared.h has BLogE/BLogW, which prefix [ERROR]/[WARN]
# while leaving BLog's routine format untouched (consumers anchor on it - a0-lib.sh:198). So the
# tag is read here and the vocabulary is a FALLBACK for lines that still declare nothing, with the
# number of fallbacks counted so the remaining gap is a figure rather than an assumption.
BLOG_DECLARED_RE = re.compile(r"^\s*\[(ERROR|WARN(?:ING)?|INFO|FATAL|DEBUG)\]\s")
BLOG_UNDECLARED = []          # messages that carried no level, so nothing could judge them

def blog_level(msg):
    """THE WRITER'S DECLARED LEVEL, OR NOTHING. No vocabulary, no guessing.

    This function used to infer a severity from the words in the message: a 188-term error/warning
    vocabulary, plus SIXTEEN more regexes that were exceptions to it - a benign-conclusion list, a
    zero-counter list, a key=value stripper - each one added because an earlier guess had been
    wrong. The comments that used to sit here recorded the cost: "absent" inside "/qubes-ip absent,
    no vif device: no netvm, nothing to apply" was graded a WARNING (that line is
    pvnic-selfprime's statement that the state is CORRECT; its function is named Ok) - 12 of 132
    warning lines on one clean cycle - and "errors=12" was graded INFO because \berror\b does not
    match the plural, so a record reporting twelve failures read as routine. Jev put that
    analyzer-defect class at 0.76.
    A vocabulary cannot be repaired by growing it, and the owner's directive is that severity is
    wired on the logger side and evaluated here IRREGARDLESS of message text.
    So the writers declare: tools/notifhost/qtb_shared.h now has BLog -> "[INFO] ", BLogW, BLogE,
    and every line of the bridge and etw-proxy logs carries a level.
    A line with NO level is NOT guessed. It is recorded as undeclared and reported, because an
    unjudgeable line is a gap in the logging to be closed at the writer, not a riddle to solve here.
    """
    m = BLOG_DECLARED_RE.match(msg)
    if m:
        return {"ERROR": "E", "FATAL": "E", "WARN": "W", "WARNING": "W",
                "INFO": "I", "DEBUG": "D"}[m.group(1)]
    if len(BLOG_UNDECLARED) < 200:
        BLOG_UNDECLARED.append(msg[:120])
    return None                   # undeclared: not an error, not a non-error - unknown



def parse_blog(lf, raw_lines, anchor, cap=None):
    """HH:MM:SS lines. Dated backwards from `anchor` (the file's LastWriteTime, or the capture time): the last
    line's time of day is <= the anchor's (else it was the day before); every earlier line whose time of day is
    later than its successor's is a day earlier again. Without an anchor the lines stay undated.

    `cap` is the capture time. A LastWriteTime LAGS a file still held open - MEASURED 2026-12-16, win10-upgrade
    cell of run 49751866145: the resident notifhost's Z:\\...\\bridge.log read LastWriteTime 12:26:52 with its last
    line at 12:27:16, so "later than the anchor -> the day before" put every 4.3.50.1849 notifhost line on
    2026-12-15, outside the window, and the sweep reported notifhost's newest build silent (INVALID-SWEEP-DATA). A
    last line cannot have been written before the file's last recorded write, so a time of day later than the
    anchor's that still fits on the anchor's day before the capture is that day."""
    items = []
    for i, raw in enumerate(raw_lines):
        lf.scanned += 1
        m = BLOG_RE.match(raw)
        if not m:
            if IGNORE_LINE_RE.match(raw) or raw.strip() == "":
                lf.ignored += 1
            else:
                lf.unparsed += 1
            continue
        hh, mi, ss, msg = m.groups()
        items.append((i, int(hh), int(mi), int(ss), msg, raw))
    date = anchor.date() if anchor else None
    nxt_tod = anchor.time() if anchor else None
    if items and anchor and cap:
        last = dt.datetime.combine(anchor.date(), dt.time(*items[-1][1:4]))
        # `cap` is the collector's BEGIN time and the pull runs after it: a line notifhost writes during the pull is
        # later than the cap and still the anchor's day. An hour covers a pull far slower than any measured (~10 s).
        if anchor < last <= cap + dt.timedelta(hours=1):
            nxt_tod = None                    # the anchor lagged an open handle: the last line is the anchor's day
    dated = [None] * len(items)
    for j in range(len(items) - 1, -1, -1):
        i, hh, mi, ss, msg, raw = items[j]
        tod = dt.time(hh, mi, ss)
        if date is not None:
            # Two notifhost threads can write a second out of order (win10-upgrade, build-4.3.53.1923: 08:53:42 before 08:53:41,
            # which dated the new build's first line a day early). A step back of up to 5 s is that, not midnight.
            if nxt_tod is not None and (dt.datetime.combine(date, tod) - dt.datetime.combine(date, nxt_tod)).total_seconds() > 5:
                date = date - dt.timedelta(days=1)
            dated[j] = dt.datetime.combine(date, tod)
            nxt_tod = tod
    for j, (i, hh, mi, ss, msg, raw) in enumerate(items):
        lf.lines.append(Line(lf.family, lf.name, i, dated[j], blog_level(msg), "", msg, raw))
        # THE BRIDGE LOG'S BIRTH LINE (notifhost BLogBirth, register BRIDGELOGHASNOVERSION): one per notifhost process,
        # after the level prefix. Bridge lines carry no pid, so line_init() bills each to the last birth at or before it.
        body = msg.split("] ", 1)[1] if msg.startswith("[") and "] " in msg else msg
        if body.startswith("QWTBIRTH "):
            kv = dict(re.findall(r"(\w+)=(\S+)", body))
            lf.module = kv.get("module") or lf.module
            try:
                bpid = int(kv["pid"])
            except (KeyError, ValueError):
                bpid = None
            ver = _declared_version(kv.get("ver"))
            rec = {"ts": dated[j], "pid": bpid, "uptime_s": None, "boot_time": None, "session": None,
                   "version": ver, "module": lf.module, "birth": True}
            if ver:
                lf.version = ver
            elif kv.get("ver"):
                rec["version_unreadable"] = True
            lf.inits.append(rec)


# The LogDir mirror's opening line (packaging/setup/Install-QwtImproved.ps1 Write-MirrorLine, b47325e5):
# written once per installer process into qwt-improved-install.log under LogDir, never at C:\.
INSTALLER_MIRROR_RE = re.compile(r"^=== INSTALL-LOG MIRROR === pid=\d+ primary=.* opened=\d{4}-\d\d-\d\d \d\d:\d\d:\d\d$")


def parse_installer(lf, raw_lines):
    run = 0
    for i, raw in enumerate(raw_lines):
        lf.scanned += 1
        m = INSTALLER_RE.match(raw)
        if m:
            y, mo, d, hh, mi, ss, lvl, msg = m.groups()
            ts = dt.datetime(int(y), int(mo), int(d), int(hh), int(mi), int(ss))
            level = {"INFO": "I", "WARN": "W", "ERROR": "E", "FATAL": "E", "DEBUG": "D"}[lvl]
            if msg.startswith("run id:"):
                run += 1
            lf.lines.append(Line(lf.family, lf.name, i, ts, level, "", msg, raw, {"run": run, "fatal": lvl == "FATAL"}))
            continue
        m = RESULT_RE.match(raw)
        if m:
            try:
                r = json.loads(m.group(1))
            except ValueError:
                lf.unparsed += 1
                continue
            ok = r.get("ok")
            stage = r.get("stage", "?")
            err = r.get("error") or ""
            ts = lf.lines[-1].ts if lf.lines else None
            if ok is True:
                lf.lines.append(Line(lf.family, lf.name, i, ts, "I", "RESULT", "stage=%s ok=true" % stage, raw[:300], {"run": run}))
            else:
                detail = r.get("detail") or {}
                flags = sorted(k for k, v in detail.items() if isinstance(v, str) and re.search(r"(?i)fail|error|refused|missing|not ", v))
                lf.lines.append(Line(lf.family, lf.name, i, ts, "E", "RESULT",
                                     "stage=%s ok=false error=%s flags=%s" % (stage, err, ",".join(flags) or "-"), raw[:300], {"run": run}))
            continue
        if IGNORE_LINE_RE.match(raw) or raw.strip() == "" or INSTALLER_MIRROR_RE.match(raw):
            lf.ignored += 1
        elif lf.lines and (raw.startswith(" ") or raw.startswith("\t")):
            lf.lines[-1].msg += " " + raw.strip()
            lf.continuation += 1
        else:
            lf.unparsed += 1


# DISM's own log (/LogPath, guest/qubes-windows-update.ps1 -> dism-<yyyyMMdd>.log, ADR item 2). The
# shapes are taken from a real C:\Windows\Logs\DISM\dism.log (Dism.exe 10.0.18362.1, quoted in
# github.com/nkc3g4/wtg-assistant issue 5): `yyyy-MM-dd HH:mm:ss, <Level> <Component> <msg>`, columns
# space-padded, levels Info / Warning / Error there; and the WIM library's raw trace lines between
# them, `[<pid>] [0x<hresult>] <Function>:(<line>): <msg>`. Any other shape is unparsed - a Perf or
# other level is added when a capture shows one, not before. The level is the one DISM declared; a
# trace line has none, so it takes the HRESULT's severity bit (a failure code is E).
DISM_RE = re.compile(r"^(\d{4})-(\d\d)-(\d\d) (\d\d):(\d\d):(\d\d), (Info|Warning|Error) +(\S+) +(.*)$")
DISM_TRACE_RE = re.compile(r"^\[(\d+)\] \[0x([0-9A-Fa-f]{8})\] (.*)$")


def parse_dism(lf, raw_lines):
    for i, raw in enumerate(raw_lines):
        lf.scanned += 1
        m = DISM_RE.match(raw)
        if m:
            y, mo, d, hh, mi, ss, lvl, comp, msg = m.groups()
            ts = dt.datetime(int(y), int(mo), int(d), int(hh), int(mi), int(ss))
            lf.lines.append(Line(lf.family, lf.name, i, ts, {"Info": "I", "Warning": "W", "Error": "E"}[lvl], "", msg, raw,
                                 {"component": comp}))
            continue
        m = DISM_TRACE_RE.match(raw)
        if m:
            hr = int(m.group(2), 16)
            ts = lf.lines[-1].ts if lf.lines else None
            lf.lines.append(Line(lf.family, lf.name, i, ts, "E" if hr & 0x80000000 else "I", "", m.group(3), raw,
                                 {"pid": m.group(1), "hresult": "0x%08X" % hr}))
            continue
        if raw.strip() == "":
            lf.ignored += 1
        else:
            lf.unparsed += 1


def parse_msi(lf, raw_lines, anchor_date):
    """Only the few lines that can carry a failure; everything else in a verbose MSI log is routine."""
    for i, raw in enumerate(raw_lines):
        lf.scanned += 1
        m = MSI_RE.match(raw)
        if not m:
            if raw.strip() == "" or IGNORE_LINE_RE.match(raw) or raw.startswith(" ") or raw.startswith("=== ") or raw.startswith("Property(") or raw.startswith("MSI (") or raw.startswith("Action "):
                lf.ignored += 1
            else:
                lf.skipped += 1
            continue
        hh, mi, ss, ms, msg = m.groups()
        ts = dt.datetime.combine(anchor_date, dt.time(int(hh), int(mi), int(ss), int(ms) * 1000)) if anchor_date else None
        if MSI_SUSPECT_RE.search(msg):
            # "Rollback" ALONE matched the rollback actions EVERY MSI install schedules up front in
            # case something fails - ActionStart(Name=MsiRollbackInstall),
            # CustomActionSchedule(Action=...Rollback...), RollbackInfo(...), the property adds, the
            # MSI_LUA privilege notices. Measured 2026-10-08 on a VERIFIED-SUCCESSFUL 4.3.36 upgrade
            # (installed hash == the package reference, one product, right version): 168 of the run's
            # 171 error lines were those, drowning the three that were real. A rollback that actually
            # RAN says "rolled back"; an action that failed says "Return value 3"; the engine says
            # "MainEngineThread is returning <nonzero>".
            level = "E" if re.search(r"Return value 3|Installation failed|error status: [1-9]|rolled back"
                                     r"|MainEngineThread is returning [1-9]", msg) else "W"
            lf.lines.append(Line(lf.family, lf.name, i, ts, level, "", msg, raw))
        else:
            lf.skipped += 1


def parse_events(lf, raw_lines):
    for i, raw in enumerate(raw_lines):
        lf.scanned += 1
        m = EV_RE.match(raw)
        if m:
            y, mo, d, hh, mi, ss, ms, log, eid, lvl, rc, prov, msg = m.groups()
            ts = dt.datetime(int(y), int(mo), int(d), int(hh), int(mi), int(ss), int(ms) * 1000)
            lvl = int(lvl)
            level = "E" if lvl in (1, 2) else ("W" if lvl == 3 else "I")
            if not event_wanted(log, int(eid), prov.strip(), msg):
                lf.skipped += 1
                continue
            lf.lines.append(Line(lf.family, lf.name, i, ts, level, "", msg, raw, {"log": log, "id": int(eid), "provider": prov.strip(), "evlevel": lvl,
                                                                              "rc": int(rc) if rc is not None else None}))
            continue
        m = EV_NONE_RE.match(raw)
        if m:
            lf.ignored += 1
            lf.problems.append(("events-none", m.group(1)))
            continue
        m = EV_ERR_RE.match(raw)
        if m:
            lf.ignored += 1
            lf.problems.append(("events-err", "%s: %s" % (m.group(1), m.group(2))))
            continue
        if raw.strip() == "" or IGNORE_LINE_RE.match(raw):
            lf.ignored += 1
        else:
            lf.unparsed += 1


def parse_plain(lf, raw_lines, family):
    for i, raw in enumerate(raw_lines):
        lf.scanned += 1
        if raw.strip() == "" or IGNORE_LINE_RE.match(raw):
            lf.ignored += 1
            continue
        ts, msg = None, raw
        if family == "console":
            m = CONSOLE_RE.match(raw)
            if m:
                y, mo, d, hh, mi, ss, msg = m.groups()
                ts = dt.datetime(int(y), int(mo), int(d), int(hh), int(mi), int(ss))
                if not msg.strip() or re.match(r"^(\[ATTACHED\]|\[DETACHED\]|Logfile Opened|\S+ login: ?)$", msg.strip()):
                    lf.skipped += 1
                    continue
        elif family == "qrexec-dom0":
            m = QREXEC_DOM0_RE.match(raw)
            if m:
                y, mo, d, hh, mi, ss, frac, msg = m.groups()
                ts = dt.datetime(int(y), int(mo), int(d), int(hh), int(mi), int(ss), int((frac + "000000")[:6]))
                if "client sent MSG_DATA_STDOUT" in msg:
                    lf.skipped += 1
                    continue
            elif re.match(r"^(Next ID is \d+, mapping to host ID \d+|Entering loop|Server capabilities:|Unknown capability )", raw):
                lf.skipped += 1
                continue
        elif family == "guid":
            pass
        level = blog_level(msg)
        if family in ("console", "qrexec-dom0") and level == "I" and not SUSPICIOUS_RE.search(msg):
            lf.skipped += 1
            continue
        if family == "guid":
            if re.search(r"Failed|dead|failed", msg):
                level = "E"
            elif re.search(r"EOF|eof", msg):
                level = "W"
        lf.lines.append(Line(family, lf.name, i, ts, level, "", msg.strip(), raw))


def parse_marker(lf, raw_lines):
    """A harness-captured marker file: the M8 injection records it carries (other lines are ignored, not unparsed)."""
    for i, raw in enumerate(raw_lines):
        lf.scanned += 1
        m = M8_RE.match(raw.strip())
        if not m:
            lf.ignored += 1
            continue
        name, pid, kind, rc, hh, mi, ss, ms, alive = m.groups()
        tod = dt.time(int(hh), int(mi), int(ss), int((ms or "0").ljust(3, "0")) * 1000)
        lf.lines.append(Line("marker", lf.name, i, None, "I", "M8", raw.strip(), raw,
                             {"name": name, "pid": int(pid), "kind": kind, "rc": int(rc), "tod": tod, "alive": alive}))


def has_m8_records(raw_lines):
    return any(M8_RE.match(l.strip()) for l in raw_lines[:2000])


def parse_file(lf, raw_lines, anchor, cap=None):
    fam = lf.family
    if fam == "marker":
        parse_marker(lf, raw_lines)
    elif fam in WINUTILS_FAMILIES:
        parse_winutils(lf, raw_lines)
    elif fam in BLOG_FAMILIES:
        parse_blog(lf, raw_lines, anchor, cap)
    elif fam == "installer":
        parse_installer(lf, raw_lines)
    elif fam == "msi":
        parse_msi(lf, raw_lines, anchor.date() if anchor else None)
    elif fam == "events":
        parse_events(lf, raw_lines)
    elif fam == "dism":
        parse_dism(lf, raw_lines)
    else:
        parse_plain(lf, raw_lines, fam)


# ----------------------------------------------------------------------------------------------- loading
def load_context(logsdir):
    """context.json (written by the rig wrapper for --fault-injection) - a DECLARATION, not evidence."""
    p = os.path.join(logsdir, "context.json")
    if not os.path.exists(p):
        return {"declared": False, "source": None, "declared_errors": [], "guest_clock": None}
    try:
        with open(p, encoding="utf-8") as f:
            c = json.load(f)
        # guest_clock: the wrapper's measurement of the guest's clock BEFORE it synced it (log-sweep.sh step 1b:
        # presync_guest_utc, presync_host_utc, presync_skew_s, postsync_guest_utc). Carried into the report as-is;
        # the clockskew data problem is about the sync not taking, this is about what the sync had to correct.
        gc = c.get("guest_clock")
        # declared_errors: [{"pattern": "<regex>", "why": "<the stimulus that caused it>"}]. A DECLARATION
        # BELONGS TO THE RUN THAT CAUSED THE ERROR, never to a global list of errors we have decided to live
        # with - that is the difference between a stimulus and hiding (owner 2026-10-07: "you should not HIDE
        # it, you should find out why it is there and how to get rid of its cause properly"; Jev: a baseline
        # exemption for the gate IS hiding, 0.64).
        de = c.get("declared_errors") or []
        if not isinstance(de, list):
            de = []
        return {"declared": bool(c.get("fault_injection_declared") or c.get("fault_injection")),
                "source": c.get("source"), "declared_errors": de, "guest_clock": gc if isinstance(gc, dict) else None}
    except (OSError, ValueError) as e:
        return {"declared": False, "source": "context.json unreadable: %s" % e, "declared_errors": [], "guest_clock": None}


# QWT's logger rotates <log> -> <log>.old once the live file passes ~1 MB (tools/notifhost/
# qtb_shared.h: MoveFileExW when nFileSizeLow > 1024*1024), and guest/provision-etwproxy-account.ps1
# PRE-CREATES BOTH NAMES as empty files, because the ACE for the rotation rename needs DELETE on
# each of them. So a 0-byte .old is the ordinary state of a log that has not yet reached the
# threshold - it is not missing data, and calling it missing data cost the 2026-10-14 acceptance
# campaign a DATA failure on EVERY cell (rc=3 on an empty etw-proxy.log.old while 37 files and 2631
# QWT-format lines sat beside it), which is exactly the kind of standing false alarm that trains a
# reader to ignore the gate.
#
# THIS IS NOT A NAME ALLOWLIST. The live counterpart must have been collected AND still be under
# the threshold. An empty .old next to a live log that is already over it means the rotation did
# NOT happen, and that stays a problem - which is the condition a name allowlist would have hidden.
ROTATE_BYTES = 1024 * 1024


def rotation_placeholder(name, guest_bytes):
    """Why an empty <log>.old is expected here, or None if its emptiness is a real problem."""
    if not name.endswith(".old"):
        return None
    live = name[:-len(".old")]
    if live not in guest_bytes:
        return None        # no live counterpart in this collection - nothing says it is expected
    n = guest_bytes[live]
    if n >= ROTATE_BYTES:
        return None        # the live log is past the threshold: the rotation owed us this file
    return "rotation target, not yet rotated into (%s is %d B, under the %d B rotation threshold)" % (live, n, ROTATE_BYTES)


def load_logs(logsdir, paths=None):
    """Returns (meta, [LogFile], problems, placeholders). meta is the decode's meta.json or None (corpus mode).

    `paths` is an EXPLICIT FILE LIST instead of a directory, which is what the campaign-level gate
    has: tools/sweep-gate.sh is handed logs that span every cell of a campaign and no single
    directory contains them. Parsing goes through this one loader either way, so there is exactly
    one implementation of "which module and version wrote this file" - see version_is_prior() for
    what a second one cost.
    """
    problems = []
    placeholders = []   # empty files the rotation rule explains; reported, never silently skipped
    meta = None
    mp = os.path.join(logsdir or ".", "meta.json")
    if paths is not None:
        pass          # an explicit list: no decode manifest to read, and no directory to walk
    elif os.path.exists(mp):
        with open(mp, encoding="utf-8") as f:
            meta = json.load(f)
    files = []
    now = None
    # harness-captured markers (log-sweep.sh --marker FILE copies them here; a corpus directory may hold them anywhere)
    mdir = os.path.join(logsdir or ".", "markers") if paths is None else ""
    if os.path.isdir(mdir):
        for n in sorted(os.listdir(mdir)):
            p = os.path.join(mdir, n)
            if os.path.isfile(p):
                files.append(LogFile(p, n, "marker"))
    if meta:
        now = parse_iso((meta.get("begin") or {}).get("now", "").replace("T", " ")) if (meta.get("begin") or {}).get("now") else None
        # GUEST-SIDE sizes by file name, for the rotation rule. The collector's FILE record carries
        # bytes=<n> measured ON THE GUEST, so this does not depend on what the pull capped.
        guest_bytes = {}
        for fe in meta.get("files", []):
            gn = os.path.basename(b64dec_path(fe.get("pathb64", "")) or fe.get("local") or "")
            # ONLY A SIZE WE ACTUALLY READ. An absent or unparseable bytes= must NOT default to 0,
            # because 0 is "under the threshold" and would exempt the rotation file on no evidence -
            # the rule would then pass for a missing field, which is the hole it exists to close.
            # Leaving the name out makes rotation_placeholder() return None, i.e. still a problem.
            if gn and fe.get("bytes") is not None:
                try:
                    guest_bytes[gn] = int(fe["bytes"])
                except (TypeError, ValueError):
                    pass
        # THE LEDGER'S ROWS, read before the files: a file the ledger checks takes the family of the
        # rule that accounts for it, and its per-file problems are the ledger's (unpulled-lines
        # supersedes `partial`, unaccounted-lines `unparseable`) - one problem per fact.
        acct_rows = acct_rows_of(meta)
        ledger_checks = {r["path"].lower(): r["kinds"][0][1] for r in (acct_rows or [])
                         if len(r["kinds"]) == 1 and r["kinds"][0][1] is not None and r["inwin"]}
        for e in meta.get("decode_dedup") or []:
            if (e.get("dropped_path") or "").lower() in ledger_checks:
                ledger_checks[(e.get("kept_path") or "").lower()] = ledger_checks[e["dropped_path"].lower()]
        for fe in meta.get("files", []):
            local = fe.get("local")
            path = os.path.join(logsdir, local) if local else None
            gpath = b64dec_path(fe.get("pathb64", ""))
            name = os.path.basename(gpath or local or "?")
            lf = LogFile(path, name, ledger_checks.get((gpath or "").lower()) or family_of(name, fe.get("family")))
            lf.guest_path = gpath
            lf.ledger = (gpath or "").lower() in ledger_checks
            lf.pulled = int(fe.get("lines", 0) or 0)
            lf.partial = str(fe.get("partial", "0")) == "1"
            lf.total_lines = int(fe.get("total_lines", fe.get("lines", 0)) or 0)
            lf.written = parse_iso(fe["written"]) if fe.get("written") else None
            if fe.get("superseded_by"):
                # A SECOND COPY OF ONE FILE IS NOT A MISSING FILE. decode drops a pulled copy only
                # when it is a strict BYTE PREFIX of another copy of the same basename - the same
                # file read twice because the collector sweeps the union of every candidate LogDir -
                # so the kept copy contains every line this one had. Without this branch the drop
                # read as "listed by the collector but absent from the decode output" and turned a
                # CORRECT dedupe into a DATA verdict: measured on /home/user/qwt-sup/1023-1646,
                # 17 such drops produced 17 `missing` problems. The drops are not silent - decode
                # prints each one with both guest paths and records them in meta["decode_dedup"],
                # and the figure below reports the count.
                continue
            if not path or not os.path.exists(path):
                problems.append(("missing", name, "listed by the collector but absent from the decode output"))   # GUARD:missing DEFECT: pass
                continue
            if int(fe.get("lines", 0) or 0) == 0 and os.path.getsize(path) == 0:
                _why = rotation_placeholder(name, guest_bytes)
                if _why is None:
                    problems.append(("empty", name, "the collector found this log empty (0 lines)"))   # GUARD:empty DEFECT: pass
                else:
                    placeholders.append(("empty-expected", name, _why))
            if lf.partial and not lf.ledger:
                problems.append(("partial", name, "over the collector's size cap: head + W/E/suspicious lines + tail only (%s lines in the file)" % lf.total_lines))
            # A NUL RUN IS LOST DATA, AND LOST DATA IS REPORTED. An unclean guest shutdown can leave
            # a log whose size was extended but whose bytes never reached the disk; the next boot
            # appends after the hole. MEASURED on the 4.3.37 acceptance, win10-clean: ~7.8 KB of NULs
            # in gui-agent-20261019.log swallowed an instance's "Log started" line. The parser no
            # longer mis-attributes because of it (see the uptime arm), but the sweep was absorbing
            # the hole in silence - and this project's rule is that missing data fails rather than
            # reads as a clean run. The collector's `partial` flag does NOT cover it: the file is
            # whole and under the cap, with a hole in the middle.
            try:
                with open(path, "rb") as _fh:
                    _blob = _fh.read()
                _nul = _blob.count(b"\x00")
                if _nul >= 512:
                    problems.append(("nul-hole", name,
                        "%d NUL byte(s) inside the file - data the guest's filesystem never wrote "
                        "(an unclean shutdown extends the size without the bytes); any log line in "
                        "that hole is LOST, so this file is not a complete record" % _nul))
            except OSError:
                pass   # unreadable is already the 'missing'/'fileerr' channel's business
            files.append(lf)
        for fe in meta.get("fileerrs", []):
            problems.append(("fileerr", b64dec_path(fe.get("pathb64", "?")), fe.get("error", "?")))
        if meta.get("skipped") and int(meta["skipped"].get("n", 0)) > 0:
            # THE NAMES, NOT JUST THE COUNT (2026-10-07). "skipped n=5" could not say whether an agent or watchdog log
            # had been dropped, so a verdict of "zero deaths" rested on cross-referencing pids by hand. The collector
            # now sends the names; a dropped log from a family that DECIDES a verdict is a far worse problem than a
            # dropped qrexec-wrapper, and it is called out as such.
            names = []
            b64 = meta["skipped"].get("namesb64") or ""
            for part in [x for x in b64.split(",") if x]:
                try:
                    names.append(base64.b64decode(part).decode("utf-8", "replace"))
                except Exception:
                    names.append("(undecodable)")
            verdict = [n for n in names if n.startswith(("gui-agent-", "gui-watchdog-")) or "install" in n.lower()]
            shown = ", ".join(names[:8]) + (" ..." if len(names) > 8 else "")
            if verdict:
                problems.append(("skipped-verdict", "%d file(s) INCLUDING %d that decide a verdict" % (len(names), len(verdict)),
                                 "the collector hit its file cap and dropped: " + ", ".join(verdict[:6]) +
                                 " - a metric computed without these is not evidence"))
            else:
                problems.append(("skipped", "%s files" % meta["skipped"].get("n"),
                                 "the collector hit its file cap; no agent, watchdog or installer log was dropped" +
                                 (" (dropped: %s)" % shown if shown else "")))
        ev = meta.get("events") or {}
        if ev.get("required_missing") and ev.get("required_missing") != "-":
            # THE WHY-TEXT NAMED THE WRONG FAILURE. The collector reports three distinct reasons
            # (log-sweep-collect.ps1: =norecords, =unreadable, =undecodable) and this printed "could
            # not be read" for every one. On qwt-sup/20261108T021337Z-2316993 it printed "a required
            # event channel could not be read" over a channel the SAME capture recorded as
            # anyid=116 enabled=True records=310 - a sentence contradicted by the evidence beside it.
            reasons = sorted({p.split("=", 1)[1] for p in ev["required_missing"].split(",") if "=" in p})
            why = ", ".join({"norecords": "was read and returned none of the ids the sweep queries",
                             "unreadable": "could not be read",
                             "undecodable": "returned records that would not decode"}.get(r, "reported " + r)
                            for r in reasons) or "could not be read"
            problems.append(("events-required", ev["required_missing"], "a required event channel " + why))
        evp = os.path.join(logsdir, "events.txt")
        if os.path.exists(evp):
            lf = LogFile(evp, "events.txt", "events")
            files.append(lf)
        elif meta.get("events") is not None:
            problems.append(("missing", "events.txt", "the collector announced an event block but none was decoded"))
        if not meta.get("end"):
            problems.append(("truncated", "stream", "the collector's END line is missing - the pull was cut short"))
    elif paths is not None:
        # AN EXPLICIT LIST IS TAKEN AS GIVEN. No name filter and no size rule: the caller chose
        # these files, and a gate that silently dropped one of them would report a verdict over a
        # population the caller cannot see. A path that does not exist is a `missing` problem, which
        # is how the caller finds out rather than being told everything was fine.
        for p in paths:
            if not os.path.isfile(p):
                problems.append(("missing", os.path.basename(p), "not a readable file: %s" % p))
                continue
            files.append(LogFile(p, os.path.basename(p), family_of(os.path.basename(p))))
    else:
        for root, _dirs, names in os.walk(logsdir):
            if os.path.basename(root) == "markers":
                continue
            for n in sorted(names):
                if n in ("meta.json", "pull.txt", "report.json", "summary.txt", "decode.txt", "context.json") or n.endswith((".json", ".png", ".tar")):
                    continue
                p = os.path.join(root, n)
                if os.path.getsize(p) == 0:
                    # Same rotation rule; corpus mode has no collector table, so the live
                    # counterpart's size comes off this disk instead of off the guest.
                    _live = os.path.join(root, n[:-len(".old")]) if n.endswith(".old") else ""
                    _gb = {n[:-len(".old")]: os.path.getsize(_live)} if _live and os.path.exists(_live) else {}
                    _why = rotation_placeholder(n, _gb)
                    if _why is None:
                        problems.append(("empty", n, "0 bytes"))   # (corpus mode: the same gate, no collector table to compare against)
                    else:
                        placeholders.append(("empty-expected", n, _why))
                files.append(LogFile(p, n, family_of(n)))
    for lf in files:
        if not lf.path or not os.path.exists(lf.path):
            continue
        raw = read_lines(lf.path)
        if lf.family == "plain":
            lf.family = family_of(lf.name, None, raw[:5])
        if lf.family in ("plain", "console", "binddirs") and has_m8_records(raw):
            lf.family = "marker"      # evidence is the RECORD in the file, whatever the file is called
        anchor = lf.written or now
        if anchor is None and lf.family in BLOG_FAMILIES | {"msi"}:
            # corpus mode: date BLog lines from the newest windows-utils line in the same directory, if any
            anchor = None
        parse_file(lf, raw, anchor, now)
        structured = lf.family in STRUCTURED_FAMILIES and not getattr(lf, "ledger", False)
        kept = len(lf.lines) + lf.skipped
        if structured and kept == 0 and (lf.scanned - lf.ignored) > 0:
            problems.append(("unparseable", lf.name, "%d lines, none in the %s format" % (lf.scanned, lf.family)))
        elif structured and lf.unparsed > max(5, 0.1 * max(1, lf.scanned)):
            problems.append(("unparseable", lf.name, "%d of %d lines not in the %s format" % (lf.unparsed, lf.scanned, lf.family)))
        if lf.family == "events":
            for kind, what in lf.problems:
                if kind == "events-err":
                    problems.append(("events-err", what.split(":")[0], what))
    # corpus mode: give undated BLog files an anchor from the directory's newest dated line
    newest = max((l.ts for lf in files for l in lf.lines if l.ts), default=None)
    for lf in files:
        if lf.family in BLOG_FAMILIES and lf.lines and all(l.ts is None for l in lf.lines) and newest:
            raw = read_lines(lf.path)
            lf.lines = []
            lf.inits = []   # the undated pass's birth records: their ts is None, and line_init() stops at the first
            lf.scanned = lf.ignored = lf.unparsed = 0
            parse_blog(lf, raw, newest)
    # THE LEDGER (docs/ADR-logging.md item 7), collector streams only: a corpus directory or a file
    # list has no listing of the guest's directory, so nothing here could say what is missing from it.
    if meta is not None:
        rows = acct_rows_of(meta)
        meta["ledger"] = rows
        if rows is not None:
            by_guest = {lf.guest_path.lower(): lf for lf in files if getattr(lf, "guest_path", None)}
            aliases = {(e.get("dropped_path") or "").lower(): (e.get("kept_path") or "").lower()
                       for e in meta.get("decode_dedup") or []}
            problems.extend(account_ledger(rows, by_guest, aliases))
    return meta, files, problems, placeholders


def cut_predecessor(files, build=None, since=None, window_trusted=True):
    """CUT THE PREDECESSOR OFF AT INGESTION: partition every file so the default view - `lf.lines`,
    which every consumer iterates - holds only the build under test's lines.

    THE OWNER'S CALL, 2026-10-24: "cut if off on ingestion, otherwise it is going to take forever and
    be unreliable. and you will rediscover it someday and start your regular panic". He said it after
    watching me fix, one at a time, the sites a fan-out of this rule had just found: ELEVEN places
    decide "is this record the predecessor's?" or re-derive a piece of it, which is eleven places to
    forget, and three of the defects found that day were in sites nobody had looked at since they
    were written. Jev on the fork: partition-at-ingestion 0.99, predicate-per-consumer 0.01.

    PARTITION, NEVER DELETE (delete-at-ingestion scored 0.00). The lines move to `lf.prior_lines`,
    and the metrics whose whole job is to make the exclusion visible read them from there:
    error_lines_prior_build, warning_lines_prior_build, agent_ends_unrecorded_prior_build,
    prior_build_mix, modules_superseded_silent. Deleting them would take the receipt with them, and
    a count that can only ever be 0 is this project's recorded way of turning "nothing was
    considered" into something that reads like "nothing happened".

    THE INIT RECORDS AND THE BOOT CENSUS KEEP BOTH BUILDS (Jev 0.81). A predecessor boot is still a
    boot of the guest, and the TURNOVER is the only thing that establishes attribution at all -
    superseded_series(), install_anchor() and module_builds() are all computed from the inits. Cut
    them and the cut would saw off the branch it stands on.

    UNATTRIBUTABLE LINES STAY IN THE DEFAULT VIEW. "Nobody can say who wrote this" is not "the
    predecessor wrote this": they are gated at max 0 on purpose, so moving them aside would stop the
    gate failing on them, which is the opposite of the point.

    THE RISK THIS GUARDS, because Jev named it the biggest one at 0.89: a mis-attribution HERE
    removes the CANDIDATE's own lines and every consumer downstream then sees a clean capture. Two
    measured instances of exactly that mis-attribution were found on 2026-10-24, in reviewed code
    (declared_unreadable's flag, and the instance generation counter). So this returns a receipt -
    what was moved, per module and version - and refuses to move anything at all when the build
    under test is named and did not declare itself, because on that capture nothing can be
    attributed in either direction.
    """
    scope = build_scope(files, build)
    moved = Counter()
    anchored = Counter()      # excluded by the INSTALL ANCHOR, not by a build attribution
    stale = Counter()
    kept_candidate = 0
    # NOTHING IS MOVED ON A CAPTURE THAT CANNOT NAME THE CANDIDATE. With --build given and no module
    # declaring it, every versioned line looks "not the newest" and a cut here would quietly empty
    # the capture. The gate refuses such a corpus (INVALID-NOBUILD); the analyzer reports it as
    # candidate_build_absent, which is gated at max 0.
    if scope.candidate_declared_by is not None and not scope.candidate_declared_by:
        return scope, {"moved": {}, "cut": False,
                       "why": "the build under test declared itself in no module of this capture"}
    cand_series = _build_series(build)
    plan = []
    for lf in files:
        if not lf.lines:
            continue
        keep, cut, old_run = [], [], []
        for l in lf.lines:
            if scope.prior(lf, l):
                cut.append(l)
                # TWO CAUSES BEHIND prior(), AND THEY MUST NOT SHARE A LABEL. It is
                # `is_prior_build OR (pre-install AND version-less AND not declared-unreadable)`, so
                # a line can leave the graded view either because its BUILD is superseded or because
                # it was written BEFORE THE INSTALL ANCHOR by a source that carries no version at
                # all (bridge.log, TaskScheduler records). MEASURED 2026-10-24 on win11r-sup: the
                # receipt read `SWEEP EXCLUSION (predecessor build): ?@? x624` - 624 lines reported
                # under a build attribution that was never made, which is the opposite of the
                # "clearly marked" the exclusion is supposed to be. The version-less ones get their
                # own label and their own count.
                if version_is_prior(lf.module, line_version(lf, l), scope.builds, scope.superseded):
                    moved["%s@%s" % (lf.module or "?", line_version(lf, l) or "?")] += 1
                else:
                    anchored["%s" % (lf.module or "?")] += 1
            elif since is not None and window_trusted and l.ts is not None and l.ts < since:
                # BEFORE THIS RUN'S WINDOW - A PREVIOUS CAMPAIGN'S LINE, AND A BUILD SCOPE CANNOT
                # REACH IT. Owner, 2026-10-24: "make sure PREVIOUS campaign logs pre-split are not
                # contaminating observations". A per-day log is APPENDED to, so two campaigns on one
                # guest on one day share a file, and both runs' lines carry the SAME candidate
                # build - so `prior` keeps them all and the only thing standing between a previous
                # run's error and this run's verdict is every metric remembering `sel(l.ts)`.
                # MEASURED on acceptance run 40037710497: all EIGHT cells carry lines predating
                # their own window - 1, 49, 53, 166, 24, 19, 116 and 75 of them, 503 in total.
                # `sel` does exclude them from the line-level metrics today, so this is a safety net
                # rather than a repair; it makes "not this run's" structural instead of a discipline
                # 20-odd call sites have to keep, which is exactly how helper_relaunches,
                # errors_during_requested_stop and stale_error_lines each went unscoped.
                # It is a SEPARATE mark from the build exclusion because it is a separate fact: this
                # line's build is fine, its RUN is not.
                #
                # AND IT IS CONDITIONAL ON THE CLOCK, because the comparison is against GUEST-LOCAL
                # timestamps from a guest this rig knows to shift by hours - the agent's own log
                # jumps 055237 -> 025240 inside one file. cmd_analyze already raises a `clockskew`
                # DATA problem in exactly that case and its wording is the ruling: "no --since window
                # can be trusted, so every count may include lines from outside it". So when the
                # clock is NOT trustworthy this clause does nothing and says so: a previous run's
                # error then surfaces as a finding, which is the direction that over-reports. The
                # other direction - dropping THIS run's lines on a shifted clock - is hiding, and Jev
                # refused the unconditional version for it (hides-this-run 0.37, clock_risk 0.31,
                # land 0.47). It is also this project's recorded rule: never anchor freshness on a
                # guest clock.
                old_run.append(l)
                stale["%s@%s" % (lf.module or "?", (l.ts.date().isoformat() if l.ts else "?"))] += 1
            else:
                keep.append(l)
        if cut or old_run:
            plan.append((lf, keep, cut + old_run))
            for l in old_run:
                l.swept_out = "sweep-exclusion:before-this-run"
        kept_candidate += len(keep)
    # THE GUARD FOR THE ONE RISK THAT MATTERS HERE. Jev, asked what a cut at ingestion could get
    # wrong on this project's own recorded failures: hides-the-candidate 0.89, ahead of
    # zero-reads-as-clean 0.10 and loses-the-receipt 0.01. A line the CANDIDATE wrote must never be
    # moved aside - if one is, every consumer downstream sees a capture the candidate kept clean.
    #
    # AND IT IS NOT HYPOTHETICAL. Both mis-attributions found on 2026-10-24 had exactly this
    # direction: module_builds picked the wrong `newest` because --build never matched as an exact
    # string, so the CANDIDATE's error was the one excluded; and a per-day log spanning an upgrade
    # collapsed into one instance stamped with the predecessor's version, taking the candidate's
    # error with it. Both were in reviewed code. So the cut checks its own work against the only
    # fact it cannot get wrong - the series the caller named - and refuses ENTIRELY rather than
    # proceed on a bad plan, because a partial cut is the state nobody could reason about.
    if cand_series:
        wrong = sorted({k for k in moved if _build_series(k.rsplit("@", 1)[-1]) == cand_series})
        if wrong:
            return scope, {"moved": {}, "cut": False, "lines_moved": 0,
                           "why": "REFUSED: the cut would have moved lines the build under test "
                                  "wrote (%s) - the attribution is wrong, not the lines"
                                  % ", ".join(wrong)}
    for lf, keep, cut in plan:
        lf.lines = keep
        for l in cut:
            # MARKED, not merely MOVED. The collection it sits in says where it went; this says why,
            # and travels with the line into any dump, render or count. A line already marked as
            # pre-window keeps that mark: its build was never the question.
            if l.swept_out is None:
                l.swept_out = "sweep-exclusion:predecessor-build"
        lf.prior_lines = (getattr(lf, "prior_lines", None) or []) + cut
    return scope, {"moved": dict(moved), "cut": True, "stale": dict(stale),
                   "anchored": dict(anchored), "lines_anchored": sum(anchored.values()),
                   "lines_moved": sum(moved.values()), "lines_stale": sum(stale.values()),
                   "lines_kept": kept_candidate, "window_trusted": bool(since) and window_trusted,
                   "window_why": ("" if window_trusted else
                                  "this capture's guest clock is not MEASURED-AND-SANE (it needs both "
                                  "--host-utc and the collector's nowutc, and no clockskew problem), so "
                                  "no --since window can be trusted - NOTHING was excluded on it and a "
                                  "previous run's lines may still be in the graded view")}


def records_follow_the_cut(st):
    """THE FAILURE RECORDS build_structure() COPIED OUT OF LINES GO WHERE THE CUT PUT THOSE LINES.

    build_structure() runs BEFORE cut_predecessor(), and has to: the boot census and the instance
    list describe the guest, and need both builds. But it also copies failure records out of the
    lines - the watchdog's death, going-down and fast-death lines, and the 4001-4004 death records -
    and compute_metrics() grades those copies, which the cut never reaches. Without this, a crash of
    the build being REPLACED, mid-install and before the install anchor, breaches
    agent_unrequested_deaths and death_events for the build under test although the cut has moved
    every line the records were taken from.

    NOTHING IS ATTRIBUTED HERE. A record goes where cut_predecessor() put the line it was taken
    from (`swept_out`), so the one decision the cut makes stays the only one. What is set aside is
    kept in st["prior_records"] and reported as failure_records_prior_build, so the exclusion is a
    figure, never a silence. A capture the cut refused to cut carries no mark and moves nothing.

    The Event Log's own failure records - a WER crash of one of our executables, a failure of one of
    our services - are counted from st["events"] in compute_metrics(), which applies the same mark at
    those two counts. The machine's records stay graded whatever the cut says: a BugCheck and an
    unclean shutdown are written at the NEXT boot about the previous one, so the anchor cannot place
    them, and a candidate driver that bugchecks during its install is logged before any part of the
    candidate has run.
    """
    cut = lambda l: l is not None and getattr(l, "swept_out", None) is not None
    prior = {}
    for key in ("deaths", "goingdown", "ev_deaths"):
        prior[key] = [d for d in st[key] if cut(d.get("line"))]
        st[key] = [d for d in st[key] if not cut(d.get("line"))]
    prior["fastdeath"] = [l for l in st["fastdeath"] if cut(l)]
    st["fastdeath"] = [l for l in st["fastdeath"] if not cut(l)]
    for w in st["windows"]:
        w["deaths"] = [d for d in w["deaths"] if not cut(d.get("line"))]
        w["goingdown"] = [d for d in w["goingdown"] if not cut(d.get("line"))]
    st["prior_records"] = prior
    return prior


# ----------------------------------------------------------------------------------------------- structure
def normalize_clock_phase(files, anchor, offset):
    """Shift lines stamped in the guest's PRE-CORRECTION phase back into real time.

    WHY, MEASURED 2026-10-09 on win11-acc. The --since window arrives in real UTC and is compared
    against each line's stamp, but this guest corrects its clock ~60 s into every boot, so lines
    written before the correction carry a stamp one OFFSET too late. Every one of that capture's 35
    error lines is stamped 045801..050338 while the window opened at 033824 real: subtract the
    measured 10800 s and all 35 sit at 015801..020338, an hour and a half BEFORE the window. Counted
    in code: 0 of 35 inside, 35 of 35 outside. The sweep counted them anyway and reported
    error_lines=35 and error_lines_undeclared=35 - the metric carrying the owner's "a clean error log
    is THE gate condition" - for a window in which the guest wrote NONE, plus four more breaches of
    which the highest-scored (agent_relaunches_at_shutdown, Jev defect 0.83) was a 4.3.32 instance's
    line from outside the window entirely.
    The two-clocks check further down names this failure mode already ("every line looked three hours
    newer than the window ... That is a DATA problem ... never something to absorb") but compares the
    guest's clock to the host's AT COLLECTION; by then the guest has been corrected, so that skew
    reads ~0 while the stored pre-correction lines stay 3 h ahead. Necessary, not sufficient.
    THE ANCHOR IS THAT A LINE CANNOT BE STAMPED AFTER IT WAS READ: the collector's clock (the host's,
    via --host-utc, when we have it) bounds every line in the capture, so one stamped later than it
    cannot be in the corrected phase. Nothing is shifted without both an offset and an anchor.
    EACH FIELD IS TESTED ON ITS OWN VALUE, and that is not a detail - it is the difference between
    this working and not. An init's boot_time is ts minus its uptime, so for a long-running process
    the two can sit either side of the anchor; deciding ONCE from ts and applying it to both shifted
    boot_times that were already real, which scattered 1-2 stragglers per boot and reported FIFTEEN
    boots where there are six. Four later attempts chased that by other routes - phase from each
    file's own jumps (unsound: a per-day log is written by many processes CONCURRENTLY, so its lines
    are not time-ordered), mapping an init to its line by timestamp (a LogInit block shares one
    stamp) and by line index (stale for some inits) - and all of them failed the same way. Ask each
    value the one question that applies to it.
    """
    if not offset or anchor is None:
        return 0
    # THE SLACK EXISTS TO PROTECT LINES WRITTEN WHILE THE COLLECTOR WAS RUNNING, which are stamped
    # a little after the anchor and must not be touched: shifting one moves it a whole offset into
    # the PAST, out of the window, and that is the direction that LOSES a finding rather than
    # inventing one (Jev put this change's residual there at 0.96). 300 s covers a long collection
    # while staying 1/36th of this guest's offset, so the two populations do not overlap.
    # A HALF-OFFSET THRESHOLD WAS TRIED AND IS WRONG, because a pre-correction line is a full offset
    # ahead of ITS OWN REAL TIME, not of the anchor: a line written at 01:58 real is stamped 04:58,
    # which is only 1 h 16 m past a 03:42 anchor. With offset/2 it went unshifted and error_lines
    # went straight back to 35.
    # THE LIMIT, stated rather than discovered later: a line written more than (offset - slack)
    # before collection has a stamp BELOW the anchor and is left alone, so a capture reaching back
    # more than ~3 h would mis-attribute its oldest lines. Every --since window this harness uses is
    # minutes to an hour, far inside that.
    slack = dt.timedelta(seconds=300)
    delta = dt.timedelta(seconds=offset)
    moved = 0
    for lf in files:
        for l in lf.lines:
            if l.ts is not None and l.ts > anchor + slack:
                l.ts -= delta
                moved += 1
        for ini in (lf.inits or []):
            for k in ("ts", "boot_time"):
                if ini.get(k) is not None and ini[k] > anchor + slack:
                    ini[k] -= delta
        if lf.boot_time is not None and lf.boot_time > anchor + slack:
            lf.boot_time -= delta
    return moved


def detect_clock_offset(files):
    """The size of the guest's once-per-boot clock correction, measured from the logs being read.

    MEASURED 2026-10-09 on win11-acc. Every Windows guest here boots ~3 h ahead of real UTC and our
    own sync-clock-from-dom0 BootTrigger corrects it ~60 s in, so ONE boot's lines carry TWO clock
    phases - the agent's own log jumps from 055237 to 025240 inside a single file. cluster_boots()
    estimates a boot as "first line's timestamp minus that log's System uptime", which is the right
    anchor, but the RESULT is a timestamp in whichever phase that log's first line was stamped in.
    Two logs from one boot, one opened before the correction and one after, therefore land in
    clusters ~3 h apart, and that is not a hypothetical: the first real run of this sweep reported
    boots=4 with 1@03:39:28 and 4@06:39:31 - the SAME BOOT, three hours and three seconds apart -
    which made agent_instances_per_boot read 5 against a max of 1 and left every other per-boot
    metric unattributable. Counted clock-free from the agent's own LogInit uptime lines, that window
    held six boots, not four.

    A correction is a BACKWARD jump between consecutive lines of one file, which nothing else here
    produces: ordinary jitter is sub-second, and lines are read in file order. The threshold is 600 s
    so no plausible jitter or write-ordering artefact can be mistaken for one, and magnitudes are
    bucketed to the minute before voting because the correction lands a few hundred ms differently
    in every log. Returns 0.0 when no file shows one - a guest whose clock was right at boot, which
    is the state this rig should eventually be in.
    """
    # "ONE FILE" IS NOT ONE SEQUENCE IN events.txt. The docstring above says a backward jump between
    # consecutive lines of one file is produced by nothing but a clock correction. That holds for a
    # log with ONE writer appending in order; it does not hold for the event stream, which is
    # several CHANNELS concatenated, each in its own time order, so every channel boundary is a
    # backward jump of however far apart the two channels' windows are.
    # MEASURED on win10-reinstall, acceptance run 38826875627:
    #   EV 2026-10-16 04:17:02.159 [TerminalServices-LocalSessionManager/Operational]
    #   EV 2026-10-16 04:00:50.316 [TaskScheduler/Operational]
    # a 972 s "correction" that buckets to the 960 this metric reported as a P1 - on a guest whose
    # pre-sync skew was THREE SECONDS. A corpus-wide scan found ZERO backward jumps over 600 s in
    # any single-writer log; the only one was that channel boundary. The same artefact gave
    # win11-reinstall 1260 s, and it appeared on the reinstall cells alone because their event
    # windows straddle the restore.
    # So the sequence is per WRITER: one channel for an event line, the file itself otherwise. A
    # real correction inside a channel is still caught, and the gate is not weakened - the previous
    # value was measuring the collector, not the guest.
    jumps = {}
    for lf in files:
        prev = {}
        for l in lf.lines:
            ts = getattr(l, "ts", None)
            if ts is None:
                continue
            seq = (getattr(l, "extra", None) or {}).get("log") or "\x00file"
            p0 = prev.get(seq)
            if p0 is not None:
                back = (p0 - ts).total_seconds()
                if back > 600:
                    k = int(round(back / 60.0))
                    jumps[k] = jumps.get(k, 0) + 1
            prev[seq] = ts
    if not jumps:
        return 0.0
    return float(max(sorted(jumps), key=lambda k: (jumps[k], k)) * 60)


def _file_pids(lf):
    """Every process id that INITED inside this log file, in order of appearance.

    A windows-utils log is one file per module per DAY, so a module that runs once per boot (or once
    per call, like qrexec-wrapper) writes many init records into one file. lf.pid is whichever came
    last. This is what the file actually holds.
    """
    out = []
    for i in (lf.inits or []):
        p = i.get("pid")
        if p and p not in out:
            out.append(p)
    if not out and lf.pid:
        out = [lf.pid]
    return out


def _file_boots(lf):
    """Every boot id this file's LINES fall in, ascending - the file's real span.

    Read from the lines rather than from lf.boot, because l.boot is already attributed per line
    (cluster_boots falls back to a timestamp lookup for a file with more than one init) while
    lf.boot is the last init's. A file whose lines were never attributed returns [].
    """
    return sorted({l.boot for l in (lf.lines or []) if getattr(l, "boot", None)})


def cluster_boots(files, phase_off=None):
    """Boot times from every windows-utils log (first ts - uptime) and from System 6013/6005; clustered at 150 s."""
    # TOLERANCE. Measured 2026-10-07: this was 150 s, and a test guest boots in ~55 s and is shut down ~30 s after
    # its session comes up - so consecutive boots are 90-110 s apart and TWO REAL BOOTS MERGED INTO ONE. The retest
    # then read as "3 agent instances in one boot" when the logs plainly showed one instance per boot, five boots in
    # a row: a grader artefact that would have been filed against the product. An estimate from a log's own
    # "System uptime" (or System 6013, which states the uptime) is accurate to about a second, so same-boot
    # estimates differ only by clock jitch; 45 s is far beyond that and far below a cycle here.
    #
    # PRECISION MATTERS TOO: the 6005 estimate (the Event Log service started) is a guess at boot - 45 s, which can
    # be tens of seconds out, so it may only JOIN a cluster an exact estimate opened. Letting it open one split a
    # single boot in two, which is the same defect in the other direction.
    BOOT_TOL_S = 45
    est = []
    for lf in files:
        # EVERY INIT IN THE FILE, NOT JUST THE LAST. lf.boot_time is overwritten by each LogInit, so
        # a PER-DAY APPEND log - which is exactly what the agent writes ('gui-agent-<yyyymmdd>.log',
        # opened by every instance of that day) - contributed ONE estimate however many boots it
        # spanned. Measured 2026-10-09: one such file held six LogInit uptimes (263.03, 50.19, 41.91,
        # 44.86, 45.50, 50.91 s - each ~45 s one a fresh boot) and this loop offered a single boot
        # from it. lf.inits already carries each instance's own (timestamp - System uptime), which is
        # the clock-free anchor, so all of them are offered.
        inits = [i.get("boot_time") for i in (lf.inits or []) if i.get("boot_time")]   # GUARD:allinits DEFECT: inits = []
        for bt in inits:
            est.append((bt, lf, True))
        if not inits and lf.boot_time:
            est.append((lf.boot_time, lf, True))
        if lf.family == "events":
            for l in lf.lines:
                if l.extra.get("log") == "System" and l.extra.get("id") == 6013:
                    m = re.search(r"uptime is (\d+) seconds", l.msg)
                    if m:
                        est.append((l.ts - dt.timedelta(seconds=int(m.group(1))), None, True))
                elif l.extra.get("log") == "System" and l.extra.get("id") == 6005:
                    est.append((l.ts - dt.timedelta(seconds=45), None, False))
    est.sort(key=lambda e: e[0])
    boots = []
    # TWO EXACT ESTIMATES 37 s APART ARE TWO BOOTS, AND THE FLAG TO SAY SO IS ALREADY HERE.
    # The comment above states it: an uptime-derived estimate "is accurate to about a second" while
    # the 6005 estimate "can be tens of seconds out" - which is why the latter may only JOIN a
    # cluster. But BOTH were compared with the same 45 s tolerance, so two exact estimates from
    # genuinely distinct boots merged whenever the guest rebooted faster than the tolerance.
    # MEASURED win10-clean 2026-10-17, the installer's own reboot chain: uptime anchors gave boots at
    # 01:30:04, 01:33:44, 01:34:21 and 01:35:30 - one agent instance each, which is correct product
    # behaviour - and the 01:33:44 and 01:34:21 pair, 37 s apart, merged. The merged boot's instance
    # then fell inside the PREVIOUS shutdown window (which ends at the merged boot's time), after an
    # earlier instance had ended in it, and the relaunch test fired: agent_instances_per_boot=2,
    # agent_instances_per_shutdown=2, agent_relaunches_at_shutdown=1, vchan_setups_per_shutdown=1 -
    # FOUR P2 breaches from ONE clustering error, with Jev scoring the relaunch one defect 0.87
    # against a binary whose watchdog log carries ZERO "not running, restarting it" lines and four
    # StartTargetProcess lines from four DIFFERENT watchdog pids, i.e. four service starts.
    # This is not a retune of BOOT_TOL_S: its own comment records the opposite defect (letting an
    # imprecise estimate open a cluster split one boot in two), and its premise that "consecutive
    # boots are 90-110 s apart" is what the installer's reboot chain falsifies. The precision of the
    # estimate decides the tolerance, which is the distinction the `exact` flag already carries.
    # 10 s is far above the ~1 s the exact anchors are accurate to and far below the 37 s measured.
    EXACT_TOL_S = 10
    for t, lf, exact in est:
        if boots and exact and boots[-1]["exact"]:
            _same = abs((t - boots[-1]["exact"][-1]).total_seconds()) <= EXACT_TOL_S   # GUARD:exacttol DEFECT: _same = abs((t - boots[-1]["exact"][-1]).total_seconds()) <= BOOT_TOL_S
        else:
            _same = bool(boots) and abs((t - boots[-1]["times"][-1]).total_seconds()) <= BOOT_TOL_S
        if _same:   # GUARD:boottol DEFECT: if boots and abs((t - boots[-1]["times"][-1]).total_seconds()) <= 150:
            boots[-1]["times"].append(t)
            if exact:
                boots[-1]["exact"].append(t)
        elif exact:
            boots.append({"times": [t], "exact": [t]})
        elif boots:
            near = min(boots, key=lambda b: min(abs((x - t).total_seconds()) for x in b["times"]))
            near["times"].append(t)          # imprecise: joins, never opens
        else:
            boots.append({"times": [t], "exact": []})
    # ONE BOOT, TWO PHASES, ONE CLUSTER. Estimates from the same boot that were stamped either side
    # of the clock correction sit ~offset apart; merging them is what stops a boot being counted
    # twice. Only pairs separated by the MEASURED correction (within the same tolerance the
    # clustering already uses) are merged, so two genuinely distinct boots that happen to be three
    # hours apart are merged only if the guest also corrected its clock by exactly that much - and
    # in that case the earlier estimate is the corrected phase of the later boot anyway.
    # NEVER RE-DETECT ON SHIFTED DATA: normalising leaves backward steps of its own where shifted
    # and unshifted lines meet, and re-detecting read one as a 6120 s "correction" - which, since
    # 01:57:18 + 6120 is 03:39:28, merged the 03:39 boot into the 01:57 one. The caller passes 0 once
    # it has normalised, because that merge and the normalisation answer the SAME question and only
    # one of them may be in force.
    off = detect_clock_offset(files) if phase_off is None else phase_off
    if off:
        i = 0
        while i < len(boots):
            rep_i = boots[i]["times"][len(boots[i]["times"]) // 2]
            j = i + 1
            while j < len(boots):
                rep_j = boots[j]["times"][len(boots[j]["times"]) // 2]
                apart = abs((rep_i - rep_j).total_seconds())
                if abs(apart - off) <= BOOT_TOL_S:   # GUARD:clockphase DEFECT: if False:
                    boots[i]["times"].extend(boots[j]["times"])
                    del boots[j]
                    continue
                j += 1
            i += 1
    for i, b in enumerate(boots):
        b["id"] = i + 1
        # The CORRECTED phase is the truthful one and it is the SMALLER timestamp (the correction
        # moves the clock back), so a merged cluster is labelled with its earliest estimate rather
        # than a median that could fall in either phase.
        b["time"] = min(b["times"]) if off else b["times"][len(b["times"]) // 2]
        b["label"] = "B%d@%s" % (b["id"], fmt_ts(b["time"]))
        del b["times"]
    for lf in files:
        if lf.boot_time:
            # Same two-phase choice: a single-process file whose first line was stamped before the
            # correction would otherwise be assigned to a boot three hours from its own.
            _c = [lf.boot_time] + ([lf.boot_time - dt.timedelta(seconds=off)] if off else [])
            lf.boot = min(boots, key=lambda b: min(abs((b["time"] - x).total_seconds()) for x in _c))["id"]
    # HOW FAR A BOOT MAY REACH FORWARD TO CLAIM A LINE STAMPED BEFORE IT.
    #
    # It exists only to absorb the error in a boot ESTIMATE: a cluster's representative time can sit
    # a little after the true boot instant (a System 6005 estimate is "eventlog start - 45 s" and can
    # be tens of seconds out), and then the first lines of that boot precede their own boot and would
    # fall into the previous one. It is NOT licence to claim a line from before a boot that had not
    # happened yet.
    #
    # It was a flat 150 s, and that is bigger than the gap between consecutive boots on this rig.
    # MEASURED on win10-clean, package 38857675399, 2026-10-16: four boots at 09:10:09, 09:13:43,
    # 09:14:45, 09:15:40 - 214 s, 62 s and 55 s apart - with ONE agent instance each, every one
    # starting ~10 s into its boot (LogInit uptimes 14.1, 10.8, 9.5, 10.1 s) and every one exiting
    # "QGAEXIT ... an expected exit, not a failure". Because the window reached 150 s FORWARD and the
    # loop keeps the LAST boot it admits, boots 2, 3 and 4 all claimed the instance that preceded
    # them, three of the four landed in boot 4, and agent_instances_per_boot read 3 against a max of
    # 1. The owner asked whether the agent was restarting three times a boot. It was not; the grader
    # said so. That is the third time this metric has been manufactured by attribution (see
    # cluster_boots' tolerance note and the clock-phase note below), so the bound is now DERIVED:
    #   * never more than BOOT_TOL_S - two estimates further apart than that are DIFFERENT boots by
    #     this function's own clustering rule, so reaching further contradicts it;
    #   * never more than half the gap to the next boot - a line is never pulled past the midpoint
    #     between two boots, whatever the spacing happens to be.

    def _fwd_allow(i):
        allow = float(BOOT_TOL_S)
        if i + 1 < len(boots):
            allow = min(allow, (boots[i + 1]["time"] - boots[i]["time"]).total_seconds() / 2.0)
        return max(allow, 0.0)

    def boot_for(ts):
        # A LINE'S TIMESTAMP CAN BE IN EITHER CLOCK PHASE, so both are tried and the line is
        # attributed to the boot it most closely FOLLOWS. Without this, every line stamped before the
        # correction is later than all corrected boots and falls into the last bucket: on the first
        # real run that put all SEVEN agent instances in one boot and made agent_instances_per_boot
        # read 7 against a max of 1 - a threshold breach manufactured entirely by the clock.
        if ts is None:
            return boots[-1]["id"] if boots else 0
        cands = [ts]
        if off:
            cands.append(ts - dt.timedelta(seconds=off))   # GUARD:bootphase DEFECT: pass
        best_key, best_id = None, 0
        for c in cands:
            cur, dist = 0, None
            for i, b in enumerate(boots):
                if b["time"] <= c + dt.timedelta(seconds=_fwd_allow(i)):   # GUARD:fwdallow DEFECT: if b["time"] <= c + dt.timedelta(seconds=150):
                    cur, dist = b["id"], (c - b["time"]).total_seconds()
            # A LINE THAT SITS AFTER A BOOT BEATS ONE THAT ONLY FITS INSIDE THE ALLOWANCE. Comparing
            # raw distances preferred the SMALLEST, and a boot admitted by the allowance has a
            # NEGATIVE distance - so the phase that put the line before a boot always won.
            if cur:
                key = (dist < 0, abs(dist))
                if best_key is None or key < best_key:
                    best_key, best_id = key, cur
        return best_id
    for lf in files:
        # A FILE'S BOOT IS ONLY THE FILE'S WHEN THE FILE IS ONE PROCESS. With one file per module per
        # day a file spans boots, and stamping every line with the LAST init's boot put a whole day's
        # lines in one bucket - so a real per-boot rise could hide under a quiet neighbour.
        one_process = len(lf.inits) <= 1
        for l in lf.lines:
            if lf.boot and one_process:
                l.boot = lf.boot
                continue
            # THE LINE'S OWN INIT ANCHOR FIRST, the timestamp lookup only when there is none.
            # `boot_for(l.ts)` compares a guest timestamp against the boot table on a guest whose
            # clock is known to shift by hours, and it put two boots' worth of network-setup
            # records into one boot on win11-upgrade. line_boot() reads ts - System uptime, which
            # no clock change moves.
            l.boot = line_boot(lf, l, boots) or boot_for(l.ts)   # GUARD:lineboot DEFECT: l.boot = boot_for(l.ts)
    return boots


LAUNCH_RE = re.compile(r"^Running process '(.*gui-agent\.exe)' in session (\d+)")

# ONE DEATH, TWO WORDINGS - AND THE METRIC WAS ABOUT TO GO SILENT AT THE NEXT RELEASE.
# agent/watchdog/watchdog.c:498 writes, at HEAD:
#     QGAWDDEATH '<image>' (PID N) exited with code 0xH without this service asking it to - the agent DIED
# and HEAD carries NO "Process '..." form at all (grep for '"Process' in watchdog.c returns nothing).
# Builds up to 4.3.35 wrote the old form, which is what the corpora captured on 2026-10-08 contain.
# Matching only the old form meant agent_unrequested_deaths and agent_deaths_at_shutdown - BOTH P1,
# both max 0 - would read 0 for ever on every build carrying the rename, including the one being cut.
# A run that printed two QGAWDDEATH lines reported agent_unrequested_deaths=0.
# Both wordings are accepted so an old corpus and a new build are read the same way.
DEATH_RE = re.compile(r"^(?:QGAWDDEATH '(?P<img>[^']+)'|Process '(?P<imgold>gui-agent\.exe)') \(PID (?P<pid>\d+)\) exited with code (?P<code>0x[0-9a-fA-F]+) without this service asking it to")   # GUARD:deathwording DEFECT: DEATH_RE = re.compile(r"^Process '(?P<imgold>gui-agent\.exe)'(?P<img>) \(PID (?P<pid>\d+)\) exited with code (?P<code>0x[0-9a-fA-F]+) without this service asking it to")

# THE SECOND, INDEPENDENT BREAK: the caller gates on the LOGGING FUNCTION. The old wording was written
# from WatchdogThread; HEAD writes the decision from JudgeAgentExit, so a corrected regex alone would
# still never be reached. Both names are accepted, and WATCHDOG_DECISION_TAGS below is what stops the
# next rename doing this again.
WATCHDOG_DEATH_FUNCS = ("WatchdogThread", "JudgeAgentExit")

# EVERY DECISION TAG THE WATCHDOG CAN LOG, and what this gate does with it. A tag that is neither
# matched by a regex above nor listed here as deliberately-not-a-death is a VOCABULARY DRIFT: the
# producer learned a word the gate does not know, which is exactly how two P1 metrics became
# unfailable. tools/tests/log-sweep-selftest.sh asserts this list against watchdog.c and FAILS when
# they diverge, so the drift is caught at commit rather than by an audit months later.
WATCHDOG_NOT_A_DEATH_TAGS = (
    "QGAWDREQUESTED",            # exited on request - not a death, by the watchdog's own words
    "QGAWDSESSIONEND",           # left with its session, notice acknowledged
    "QGAWDSESSIONEND-UNNOTICED", # left with its session, notice never seen
    "QGAWDSESSIONEND-REAPED",    # finished its orderly exit and was then reaped
    "QGAWDSESSIONEND-FORCED",    # ended by the system after acknowledging the notice
    "QGAWDNOTICEMISSED",         # ended by the system, notice missed
    "QGAWDRECONNECT",            # exited to reconnect to a gui-daemon that went away
    "QGAWDNOGUIDOMAIN",          # no GUI domain for this qube; not relaunched
    "QGAWDFOREIGN",              # running but not started by this service
    "QGAWDSQUAT", "QGAWDLAUNCH", "QGAWDNOLAUNCH", "QGAWDFAIL", "QGAWDSESSIONSTUCK",
    # Found by the drift check itself, before it was finished - neither was in the first draft of
    # this list, which is the whole argument for having the check rather than a hand-kept list.
    "QGAWDSESSIONCONTINUES",     # a session end was cancelled; launches into it are allowed again
    "QGAWDTRIGGER",              # session arrival bookkeeping: launch, or a reason not to
)
GOINGDOWN_RE = re.compile(r"^Process 'gui-agent\.exe' \(PID (\d+)\) exited with code (0x[0-9a-fA-F]+) while the system is going down")
ASKED_RE = re.compile(r"^service stopping: asked 'gui-agent\.exe' \(PID (\d+)\) to exit")
GONE_RE = re.compile(r"^service stopping: 'gui-agent\.exe' \(PID (\d+)\) is gone, exit code (0x[0-9a-fA-F]+)")
FASTDEATH_RE = re.compile(r"^(Process 'gui-agent\.exe' died within \d+ ms of starting|Starting process '.*' failed)")
EV4001_RE = re.compile(r"\((gui-agent\.exe|wgcbroker\.exe|notifhost\.exe|etwproxy\.exe), PID (\d+)\) exited without being asked to - exit code (0x[0-9a-fA-F]+)")
HELPER_LAUNCH_RE = re.compile(r"(WGCBROKER launched|NOTIFHOST launched|ETWPROXYSUP launched)")
HELPER_DEATH_RE = re.compile(r"(QGANOTIFBRIDGEEXIT|ETWPROXYSUP proxy exited)")     # the broker has its own, context-aware metrics


def m8_records(files, agents):
    """The M8 injection records in the capture, dated from the agent logs (the record carries a time of day only)."""
    dates = sorted({l.ts.date() for lf in agents for l in lf.lines if l.ts})
    recs = []
    pending = {}
    for lf in files:
        if lf.family != "marker":
            continue
        for l in lf.lines:
            e = l.extra
            key = (e["name"], e["pid"])
            if e["kind"] == "suspend":
                if key in pending:
                    recs.append(pending.pop(key))
                pending[key] = {"name": e["name"], "pid": e["pid"], "t_suspend_tod": e["tod"], "t_resume_tod": None, "alive": None,
                                "file": lf.name, "line": l.raw.strip()[:120], "joined": [], "checks": []}
            else:
                r = pending.pop(key, None)
                if r is None:
                    r = {"name": e["name"], "pid": e["pid"], "t_suspend_tod": None, "t_resume_tod": None, "alive": None, "file": lf.name,
                         "line": l.raw.strip()[:120], "joined": [], "checks": []}
                r["t_resume_tod"] = e["tod"]
                r["alive"] = e["alive"]
                recs.append(r)
    recs.extend(pending.values())
    # date each record: the agent-line date nearest to its suspend time (a capture spans a day at most)
    for r in recs:
        tod = r["t_suspend_tod"] or r["t_resume_tod"]
        best = None
        for d in dates:
            cand = dt.datetime.combine(d, tod)
            dist = min((abs((cand - l.ts).total_seconds()) for lf in agents for l in lf.lines if l.ts), default=None)
            if dist is not None and (best is None or dist < best[0]):
                best = (dist, d)
        d = best[1] if best else (dates[-1] if dates else None)
        if d is None:
            r["t_suspend"] = r["t_resume"] = None
            continue
        r["t_suspend"] = dt.datetime.combine(d, r["t_suspend_tod"]) if r["t_suspend_tod"] else None
        r["t_resume"] = dt.datetime.combine(d, r["t_resume_tod"]) if r["t_resume_tod"] else None
        if r["t_suspend"] and r["t_resume"] and r["t_resume"] < r["t_suspend"]:
            r["t_resume"] += dt.timedelta(days=1)
        if r["t_suspend"] is None and r["t_resume"]:
            r["t_suspend"] = r["t_resume"] - dt.timedelta(seconds=60)
        r["t_end"] = (r["t_resume"] or (r["t_suspend"] + dt.timedelta(seconds=60))) + dt.timedelta(seconds=M8_RECORD_SLACK_S)
        r["t_begin"] = r["t_suspend"] - dt.timedelta(seconds=1)
    return [r for r in recs if r.get("t_suspend")]


def broker_events(src):
    """The broker supervision events of one agent instance, in order.

    Takes the INSTANCE's own lines (or a LogFile, for callers that still have one): with one file per
    module per day a file holds every process of the day, so a file's events are not an instance's.
    """
    out = []
    for l in getattr(src, "lines", src):
        if l.func not in ("BrokerSupervise", "BrokerRegister", "WgcLaunch"):
            continue
        m = BROKER_DIED_RE.match(l.msg)
        if m:
            out.append({"kind": "DIED", "ts": l.ts, "pid": int(m.group(1)), "line": l, "heartbeat": "STOPPED HEARTBEATING" in l.msg}); continue
        m = BROKER_REAP_RE.match(l.msg)
        if m:
            out.append({"kind": "REAP", "ts": l.ts, "pid": int(m.group(1)), "line": l}); continue
        if BROKER_HUNG_RE.match(l.msg):
            out.append({"kind": "HUNG", "ts": l.ts, "pid": None, "line": l}); continue
        if BROKER_BACK_RE.match(l.msg):
            out.append({"kind": "BACK", "ts": l.ts, "pid": None, "line": l}); continue
        m = BROKER_REG_RE.match(l.msg)
        if m:
            out.append({"kind": "REG", "ts": l.ts, "pid": None, "slot": int(m.group(1)), "line": l}); continue
        if "WGCBROKER launched" in l.msg:
            out.append({"kind": "LAUNCH", "ts": l.ts, "pid": None, "line": l})
    # a HUNG carries no pid; the DIED / REAP that follow within 2 s do
    for i, e in enumerate(out):
        if e["kind"] in ("HUNG", "BACK") and e["pid"] is None:
            for f in out[i + 1:i + 4]:
                if f["kind"] in ("DIED", "REAP") and f["pid"] and (f["ts"] - e["ts"]).total_seconds() <= 2:
                    e["pid"] = f["pid"]; break
            if e["pid"] is None:
                for f in reversed(out[max(0, i - 3):i]):
                    if f["kind"] in ("DIED", "REAP") and f["pid"] and (e["ts"] - f["ts"]).total_seconds() <= 10:
                        e["pid"] = f["pid"]; break
    return out


def join_fi(files, instances, agents, declared):
    """Mark every line / broker event that is in a fault-injection context, from evidence; run the M8 detection checks."""
    recs = m8_records(files, agents)
    sources = []
    for i in instances:
        # THE INSTANCE'S OWN LINES, not its file's. A file now holds every process of the day, so
        # reading the banner file-wide put ONE fault-injection build's context on every other
        # process of that day - and a line marked fi excuses a P1 broker death outright.
        ilines = i.get("_lines") or []
        i["fi_build"] = any(FI_BANNER_RE.search(l.msg) for l in ilines)   # GUARD:ficontext DEFECT: i["fi_build"] = ("fi" in i["file"].lower())
        i["fi_armed"] = any(FI_ARMED_RE.search(l.msg) for l in ilines)
        i["broker_events"] = broker_events(ilines)
        if i["fi_build"]:
            sources.append("QGAFAULT-INIT banner in %s (pid %s)%s" % (i["file"], i["pid"], " - FAULTS ARE ARMED" if i["fi_armed"] else ""))
            for l in ilines:
                l.fi = True
        for e in i["broker_events"]:
            e["fi"] = bool(i["fi_build"])   # GUARD:fideclared DEFECT: e["fi"] = bool(i["fi_build"]) or bool(declared["declared"])
            e["record"] = None
            if e["kind"] in ("HUNG", "DIED", "REAP", "BACK", "LAUNCH") and not e["fi"]:
                for r in recs:
                    if r["name"].lower().startswith("wgcbro") and r["t_begin"] <= e["ts"] <= r["t_end"] and (e["pid"] is None or e["pid"] == r["pid"]):
                        e["fi"] = True
                        e["record"] = r
                        r["joined"].append("%s %s" % (e["kind"], fmt_ts(e["ts"])))
                        e["line"].fi = True
                        break
    for r in recs:
        if r["name"].lower().startswith("wgcbro"):
            sources.append("M8 record %s: pid %s suspended %s..%s (%s)" % (r["file"], r["pid"], fmt_ts(r["t_suspend"]), fmt_ts(r["t_resume"]),
                                                                            ", ".join(r["joined"]) if r["joined"] else "no broker event joined"))
        else:
            sources.append("M8 record %s: %s pid %s suspended %s..%s (the detection for an agent suspension is on the broker side - not verifiable from the agent log)" % (
                r["file"], r["name"], r["pid"], fmt_ts(r["t_suspend"]), fmt_ts(r["t_resume"])))
    # THE OTHER HALF OF M8: an injected hang the agent did NOT detect is a silent test failure (DESIGN-rest-zero-capture M8)
    missing = 0
    for r in recs:
        if not r["name"].lower().startswith("wgcbro"):
            continue
        lo, hi = r["t_suspend"], (r["t_resume"] or r["t_suspend"] + dt.timedelta(seconds=60))
        evs = [e for i in instances for e in i["broker_events"]]
        regs = [e for e in evs if e["kind"] == "REG" and lo <= e["ts"] <= hi]
        if not regs:
            r["checks"].append("no registration during the suspension: nothing to detect (a control)")
            continue
        reg = regs[0]
        hung = next((e for e in evs if e["kind"] == "HUNG" and reg["ts"] <= e["ts"] <= reg["ts"] + dt.timedelta(seconds=M8_DETECT_S)), None)
        if hung is None:
            missing += 1
            r["checks"].append("MISSING: registration %s during the suspension, no QGABROKERHUNG within %.1f s" % (fmt_ts(reg["ts"]), M8_DETECT_S))
            continue
        reap = next((e for e in evs if e["kind"] == "REAP" and hung["ts"] <= e["ts"] <= hung["ts"] + dt.timedelta(seconds=M8_RECOVER_S)), None)
        back = next((e for e in evs if e["kind"] == "BACK" and hung["ts"] <= e["ts"] <= hung["ts"] + dt.timedelta(seconds=M8_RECOVER_S)), None)
        if reap is None or back is None:
            missing += 1
            r["checks"].append("MISSING: QGABROKERHUNG %s detected (%.0f ms after the registration) but %s within %.0f s" % (
                fmt_ts(hung["ts"]), (hung["ts"] - reg["ts"]).total_seconds() * 1000, "no QGABROKERREAP" if reap is None else "no QGABROKERBACK", M8_RECOVER_S))
        else:
            r["checks"].append("OK: QGABROKERHUNG %.0f ms after the registration, reaped and back within %.0f ms" % (
                (hung["ts"] - reg["ts"]).total_seconds() * 1000, (back["ts"] - hung["ts"]).total_seconds() * 1000))
    evidenced = any(i["fi_build"] for i in instances) or bool(recs)
    ctx = {"fault_injection": bool(evidenced), "declared": bool(declared["declared"]), "declared_source": declared["source"],
           "declared_errors": declared.get("declared_errors", []), "guest_clock": declared.get("guest_clock"),
           "sources": sources, "records": recs, "detection_missing": missing,
           "unproven": bool(declared["declared"] and not evidenced)}
    return ctx
FALLBACK_FIRED_RE = re.compile(r"(?i)(falling back to|falling to [a-z ]*fallback|falls back to|fallback (fired|active|engaged|path taken)|using fallback|on the fallback|DB fallback|signal fallback|tier down)")


def build_structure(files, boots, declared=None):
    agents = [lf for lf in files if lf.family == "agent" and lf.pid is not None]
    watchdogs = [lf for lf in files if lf.family == "watchdog"]
    events = [l for lf in files if lf.family == "events" for l in lf.lines]

    launches, deaths, goingdown, asked, gone, fastdeath, preshutdown = [], [], [], {}, {}, [], []
    for wd in watchdogs:
        for l in wd.lines:
            if l.func == "StartTargetProcess" and LAUNCH_RE.match(l.msg):
                launches.append(l)
            elif l.func in WATCHDOG_DEATH_FUNCS:   # GUARD:deathfunc DEFECT: elif l.func == "WatchdogThread":
                m = DEATH_RE.match(l.msg)
                if m:
                    deaths.append({"pid": int(m.group("pid")), "code": m.group("code").lower(),
                                   "image": m.group("img") or m.group("imgold"),
                                   "ts": l.ts, "line": l, "kind": "unrequested"})
                    continue
                m = GOINGDOWN_RE.match(l.msg)
                if m:
                    goingdown.append({"pid": int(m.group(1)), "code": m.group(2).lower(), "ts": l.ts, "line": l, "kind": "going-down"})
                    continue
                if FASTDEATH_RE.match(l.msg):
                    fastdeath.append(l)
            elif l.func == "StopOwnAgent":
                m = ASKED_RE.match(l.msg)
                if m:
                    asked[int(m.group(1))] = l
                    continue
                m = GONE_RE.match(l.msg)
                if m:
                    gone[int(m.group(1))] = (l, m.group(2).lower())
            elif l.func == "ControlHandlerEx" and l.msg.startswith("preshutdown"):
                preshutdown.append(l)

    # shutdown windows from the event markers (System 1074 / LSM 54 -> System 13 / 6006 / Kernel-Power 109)
    starts = sorted([l for l in events if (l.extra.get("log") == "System" and l.extra.get("id") in (1074, 1076)) or
                     (l.extra.get("id") == 54 and "LocalSessionManager" in str(l.extra.get("log")))], key=lambda l: l.ts)
    ends = sorted([l for l in events if l.extra.get("log") == "System" and l.extra.get("id") in (13, 6006, 109)], key=lambda l: l.ts)
    windows = []
    for s in starts:
        if windows and (s.ts - windows[-1]["start"]).total_seconds() <= 5:
            windows[-1]["markers"].append(s.raw[:200])
            continue
        end = next((e.ts for e in ends if e.ts >= s.ts and (e.ts - s.ts).total_seconds() <= 600), None)
        windows.append({"start": s.ts, "end": end or (s.ts + dt.timedelta(seconds=120)), "approx_end": end is None,
                        "approx": False, "markers": [s.raw[:200]]})
    for p in preshutdown:   # a preshutdown the event markers do not cover: approximate window around it
        if not any(w["start"] - dt.timedelta(seconds=90) <= p.ts <= w["end"] + dt.timedelta(seconds=30) for w in windows):
            windows.append({"start": p.ts - dt.timedelta(seconds=90), "end": p.ts + dt.timedelta(seconds=30), "approx_end": True,
                            "approx": True, "markers": ["(no 1074/54 event in the capture) " + p.raw[:160]]})
    windows.sort(key=lambda w: w["start"])
    # A SHUTDOWN WINDOW ENDS WHEN THE GUEST IS DOWN, NEVER INSIDE THE NEXT BOOT (2026-10-07). An end the capture does
    # not state is approximated as start + 120 s, and a test guest is restarted ~13 s after it halts - so the window
    # swallowed the next boot's agent and every per-window count read one too many: "2 agent instances per shutdown"
    # on a capture whose logs show one launch and one orderly exit per boot. The next boot's own time is the hard
    # bound, and it is known (detect_boots ran before this). (# GUARD:winclamp)
    for w in windows:
        nxt = min([b["time"] for b in boots if b["time"] > w["start"]], default=None)
        if nxt is not None and nxt < w["end"]:   # GUARD:winclamp DEFECT: if False:
            w["end"] = nxt
            w["clamped_at_next_boot"] = True
    for i, w in enumerate(windows):
        w["id"] = i + 1

    # AGENT INSTANCES ARE PER PROCESS, NOT PER FILE. Until 2026-10-07 one agent log file WAS one
    # agent process, so a file could stand in for an instance. The log is now one file per module per
    # day, and reading a file as an instance collapsed every process that ran that day into one
    # instance spanning the whole day - which silently zeroed the metric that exists for the
    # three-instances-per-shutdown defect (agent_instances_per_shutdown), turned
    # agent_relaunches_at_shutdown into 0, and with --since dropped the day-spanning instance
    # altogether so agent_instances_per_boot read 0 and "nothing was running" looked like a clean run.
    #
    # The split is by the PID the patched logger now puts in every line's prefix, GROUPED rather than
    # taken in consecutive runs, because concurrent processes interleave their lines in one file. A
    # log with no pid in its prefix is an OLD one - written when the file really was per-process - so
    # it stays a single instance keyed on the file's own init pid.
    # AN INSTANCE IS DELIMITED BY ITS OWN INIT RECORD, NOT BY ITS PID, and that is the whole
    # mechanism - there is no tolerance and no window in it, so nothing can merge two instances by
    # being close enough in time.
    #
    # WHY IT HAD TO CHANGE. Keying on the pid alone made a pid REUSED IN A LATER BOOT one instance,
    # and `_init` then took the first of its inits - "first init wins". MEASURED, campaign
    # 20261018-172640 clean cell: the accept battery reboots the guest for boot-path acceptance, and
    # pid 4312 wrote TWO inits either side of it -
    #     20:40:18.765  pid 4312  System uptime 37.125 s   -> boot 20:39:41.6
    #     20:42:03.897  pid 4312  System uptime 35.187 s   -> boot 20:41:28.7
    # two boots 107 s apart, each with its own exact uptime - and the table carried ONE record,
    # pid=4312 boot=4 announces=2 helpers={WGCBROKER:2, NOTIFHOST:2, ETWPROXYSUP:2}. Every per-
    # instance metric then double-counted: vchan_reconnects = 1 ("the session LOST its daemon") and
    # helper_relaunches = 3, on a guest that did nothing wrong. Both breached at max 0 and failed
    # the campaign.
    #
    # T53d ALREADY NAMES THIS FAILURE - "one pid in two boots collapses when the first init wins" -
    # and it passes, because it covers a DIFFERENT consumer: the per-file boot publication, not this
    # table. And the fastreboot fixture gives each boot a DIFFERENT pid, so the condition could not
    # arise in it. The fixture was built around the bug rather than at it; it now carries a reused
    # pid, which is the condition itself.
    #
    # THE perfileinst KNOB MOVED TO THE TUPLE, because identity is the tuple now. Left on the `key`
    # line it collapsed nothing - each process still wrote its own init, so the generation split them
    # anyway - and a knob that changes nothing is decoration by this project's own standard (T30
    # caught it the moment the mechanism changed). On the tuple it reproduces the original defect in
    # full: everything in one file as a single instance.
    #
    # NO *NEW* GUARD KNOB for the init generation (asked before writing one: Jev not_needed 0.98). The fixture states
    # the condition - one pid, two inits, two boots - and the real capture already drove it both
    # ways: the pre-fix code produced the breach in campaign 20261018-172640 and the post-fix code
    # splits pid 4312 into two instances. A knob would be a third line in product code for a
    # mechanism two measurements already pin.
    def _instance_groups(lf):
        groups, order, gen, opened = {}, [], {}, {}
        for l in lf.lines:
            pid = (l.extra or {}).get("pid") or ""
            key = int(pid) if pid else lf.pid
            # Its own BIRTH LINE opens a new instance for this pid. A line with no pid in its
            # prefix belongs to an OLD per-process file, where the file IS the instance.
            #
            # BOTH SPELLINGS, AND THAT WAS MISSING. This read only "Log started", the line
            # winutils/src/log.c DEMOTED TO LogDebug; a shipped build writes
            # `LogInit: QWTBIRTH module=... ver=...` at Info instead. So on every current build the
            # generation never advanced, and a per-day log that spans an upgrade - one file, the pid
            # reused, which is the ordinary shape under one-log-per-module - collapsed into ONE
            # instance STAMPED WITH THE PREDECESSOR'S VERSION.
            # MEASURED 2026-10-24 on exactly that fixture: 5 lines, two births (4.3.35.795 then
            # 4.3.37.1100, pid 800 both times) -> `instances=1 version=4.3.35.795`, so inst_prior
            # answered True for it and the CANDIDATE's own ERROR line left every gated per-instance
            # metric. That is hiding, in the one direction this whole path exists to prevent, and it
            # is the third reader of this banner found blind on 2026-10-24 (the others: the campaign
            # gate's extractor, and declared_unreadable's 0.0.0.0 discriminator).
            #
            # THE 2 s PROXIMITY JOIN, because at LOG_LEVEL_DEBUG a capture carries the legacy block
            # AND the birth line for the SAME process start - the parser's own init records join
            # them that way for the same reason (see the QWTBIRTH handler). Without it a debug
            # capture would split one process into two instances and breach
            # agent_instances_per_boot on a guest that did nothing wrong.
            if pid and l.func == "LogInit" \
                    and (str(l.msg).startswith("Log started") or str(l.msg).startswith("QWTBIRTH ")):
                _prev = opened.get(key)
                if _prev is None or l.ts is None or abs((l.ts - _prev).total_seconds()) > 2.0:
                    gen[key] = gen.get(key, 0) + 1
                    opened[key] = l.ts
            k = (key, gen.get(key, 1))   # GUARD:perfileinst DEFECT: k = (lf.name, 1)
            if k not in groups:
                groups[k] = []
                order.append(k)
            groups[k].append(l)
        return [(k, groups[k]) for k in order]

    instances = []
    _segments = []
    for lf in sorted(agents, key=lambda f: (f.lines[0].ts if f.lines else dt.datetime.min)):
        if not lf.lines:
            continue
        for (_pid, _gen), _lines in _instance_groups(lf):
            _segments.append((lf, _pid, _gen, _lines))
    for lf, _pid, _gen, _lines in sorted(_segments, key=lambda t: (t[3][0].ts or dt.datetime.min)):
        # THE Nth INIT THIS PID WROTE, not merely its first - the generation is what distinguishes a
        # reused pid's second life from its first, and the init record is where its boot comes from.
        _pinits = [i for i in lf.inits if i["pid"] == _pid]
        # NEVER BORROW ANOTHER GENERATION'S INIT. The counts can diverge: "Log started" opens a
        # record whose pid is filled by the "Running as user" line that follows, so a log truncated
        # between the two leaves a record with pid None that this filter drops while the generation
        # counter still counted it. Falling back to _pinits[0] there would hand this instance the
        # FIRST init's boot - which is precisely the "first init wins" defect this change exists to
        # remove, reintroduced for the one case nobody looks at. No init means UNKNOWN, and the
        # fallback chain below already handles that.
        _init = _pinits[_gen - 1] if 0 < _gen <= len(_pinits) else None
        # THE INSTANCE'S OWN ANCHOR DECIDES ITS BOOT - not its first LINE's, and not the FILE's.
        # Both of those are wrong for the shape the agent actually writes. `lf.boot` comes from
        # lf.boot_time, which every LogInit overwrites, so in a per-day file it is the LAST
        # instance's boot; the `_lines[0].boot` branch exists to dodge that, but a line's boot is
        # assigned by a forward-reaching window that absorbs estimate error, so a process that
        # starts 13 s after its own boot can be claimed by the NEXT cluster.
        # MEASURED win10-clean 2026-10-17: with the clusters correct (01:33:44 and 01:34:21, 37 s
        # apart), pid 3912 - whose own init says uptime 13.406 s at 01:33:57.838, i.e. boot
        # 01:33:44 - was still attributed to the 01:34:21 cluster, leaving agent_instances_per_boot
        # = 2 on a guest that ran exactly one agent per boot, four boots in a row. Each init record
        # already carries the clock-free (timestamp - System uptime) for ITS OWN process, so it is
        # the thing to match, and nothing else is as precise.
        _ibt = (_init or {}).get("boot_time")
        # THE FALLBACK IS LAST-INIT-WINS, DELIBERATELY, so the anchor override below is observably
        # doing the work. This used to fall back to `_lines[0].boot` for a multi-init file, and once
        # LINES became anchored too (GUARD:lineboot) that fallback was already correct - which left
        # GUARD:instboot injecting a defect that could no longer produce a wrong answer, i.e. a
        # guard that cannot fail. `lf.boot` is the last init's whatever the file holds, so for the
        # per-day files this all exists for it is wrong until the anchor corrects it.
        _bid = lf.boot
        if _ibt and boots:
            _bid = min(boots, key=lambda b: abs((b["time"] - _ibt).total_seconds()))["id"]   # GUARD:instboot DEFECT: pass
        inst = {"pid": _pid, "file": lf.name, "legacy": legacy_framework(_init),
                "boot": _bid,
                "session": (_init or {}).get("session", lf.session) if _init else lf.session,
                "version": (_init or {}).get("version", lf.version) if _init else lf.version,
                "start": _lines[0].ts, "end": _lines[-1].ts, "lines": len(_lines),
                "announces": sum(1 for l in _lines if l.func == "WatchForEvents" and l.msg.startswith("Awaiting for a vchan client")),
                "connects": sum(1 for l in _lines if l.func == "WatchForEvents" and l.msg.startswith("A vchan client has connected")),
                # THE AGENT SAYS WHEN AN UNCONNECTED ANNOUNCEMENT IS THE BENIGN CASE, so read it
                # instead of inferring. gui-agent logs "VCHAN no client ever connected - the vchan
                # announcement is withdrawn before exit" when it takes its announcement back on the
                # way out, which is correct behaviour and not a dangling vchan.
                "withdrew_announce": any(l.func == "WatchForEvents" and "announcement is withdrawn" in l.msg for l in _lines),
                "handshake_refusals": sum(1 for l in _lines if "QGAHANDSHAKE" in l.msg),
                "helper_launches": Counter(HELPER_LAUNCH_RE.search(l.msg).group(1) for l in _lines if HELPER_LAUNCH_RE.search(l.msg)),
                "helper_deaths": sum(1 for l in _lines if HELPER_DEATH_RE.search(l.msg)),
                "exit_logged": any(l.func == "WatchForEvents" and l.msg == "exiting" for l in _lines),
                "end_kind": "unknown", "exit_code": None, "death": None, "stop": None, "errors_during_stop": [], "exit_errors": [], "_lines": _lines}
        # PIDs are recycled across boots: a watchdog record belongs to this instance only if it falls in its lifetime
        lo, hi = inst["start"] - dt.timedelta(seconds=2), inst["end"] + dt.timedelta(seconds=120)
        in_life = lambda ts: ts is not None and lo <= ts <= hi
        d = next((x for x in deaths + goingdown if x["pid"] == _pid and in_life(x["ts"])), None)
        if d:
            inst["end_kind"] = "died" if d["kind"] == "unrequested" else "going-down"
            inst["exit_code"] = d["code"]
            inst["death"] = {"ts": d["ts"], "code": d["code"], "kind": d["kind"], "line": d["line"].raw}
        if _pid in asked and in_life(asked[_pid].ts):
            a = asked[_pid]
            g = gone.get(_pid)
            if g and not in_life(g[0].ts):
                g = None
            inst["end_kind"] = "requested-stop"
            inst["stop"] = {"asked": a.ts, "gone": g[0].ts if g else None, "code": g[1] if g else None, "asked_line": a.raw, "gone_line": g[0].raw if g else None}
            inst["exit_code"] = g[1] if g else None
            hi = (g[0].ts if g else a.ts + dt.timedelta(seconds=10)) + dt.timedelta(milliseconds=500)
            inst["errors_during_stop"] = [l for l in _lines if l.level == "E" and l.ts and a.ts <= l.ts <= hi]   # GUARD:stoperr DEFECT: inst["errors_during_stop"] = []
        inst["exit_errors"] = [l for l in _lines if l.level == "E" and l.ts and (inst["end"] - l.ts).total_seconds() <= 2.0]
        inst["stale_errors"] = [l for l in _lines if l.level == "E" and STALE_ERR_RE.search(l.msg)]
        instances.append(inst)

    # join instances / launches / deaths / announcements to the shutdown windows
    for w in windows:
        lo = w["start"] - dt.timedelta(seconds=2)
        w["instances"] = [i for i in instances if i["start"] <= w["end"] and (i["end"] >= lo)]
        w["launches"] = [l for l in launches if l.ts and lo <= l.ts <= w["end"]]
        w["deaths"] = [d for d in deaths if d["ts"] and lo <= d["ts"] <= w["end"]]
        w["goingdown"] = [d for d in goingdown if d["ts"] and lo <= d["ts"] <= w["end"]]
        # A LAUNCH IS NOT YET A RELAUNCH. The 2 s pre-roll above exists for marker jitter, and with it a launch
        # that happened BEFORE the shutdown marker counted as one INTO it - which is how a BOOT followed five
        # seconds later by a shutdown (the install's own reboot chain) was reported on 2026-10-07 as the very
        # defect that build had just fixed: a P2 breach, Jev 0.73, against a correct binary. The defect is the
        # watchdog starting a NEW agent after one of ours ENDED in that window; a launch with nothing of ours
        # ended before it is the boot's own launch, and a boot that is followed by a shutdown is not it.
        _ends = [i["end"] for i in w["instances"] if i.get("end")] + [d["ts"] for d in w["deaths"] if d.get("ts")]
        w["relaunches"] = [l for l in w["launches"] if any(e <= l.ts for e in _ends)]   # GUARD:relaunchneedsend DEFECT: w["relaunches"] = w["launches"]
        # AN ANNOUNCE IS NOT A SETUP "WHILE GOING DOWN" IF IT IS THE BOOT'S OWN STARTUP ANNOUNCE.
        # This test had no guard at all, while w["relaunches"] three lines up has one for exactly the
        # same confusion - a launch only counts if something of OURS ENDED before it in the window.
        # MEASURED win11-appvm 2026-10-17 (and it breaches three cells of that campaign): window 5
        # opens on a TerminalServices id=54 marker at 03:03:50, three seconds after boot 4 at
        # 03:03:47, and its END is a 120 s GUESS. Inside it the guest's own log shows a textbook
        # correct startup: a FRESH gui-watchdog service LogInit at 03:04:32.923 with uptime 45.593 s
        # (so this boot's watchdog), its StartTargetProcess launching agent 4400, that agent
        # announcing at 03:04:33.842 - 43 s AFTER the window opened and before anything of ours had
        # ended - and later `QGAWDSESSIONEND ... nothing starts in session 1`, the 2026-10-07 guard
        # doing its job. vchan_setups_per_shutdown=1 against a build that behaved perfectly.
        # So the announce carries the same condition as the relaunch: it counts only if one of our
        # instances had already ENDED in this window. The boot's own announce never will.
        _asetup = [l for i in w["instances"] for l in i["_lines"] if l.func == "WatchForEvents" and l.msg.startswith("Awaiting for a vchan client") and lo <= l.ts <= w["end"]]
        w["announces"] = [l for l in _asetup if any(e <= l.ts for e in _ends)]   # GUARD:announceneedsend DEFECT: w["announces"] = _asetup
        w["stops"] = [i for i in w["instances"] if i["stop"] and i["stop"]["asked"] and lo <= i["stop"]["asked"] <= w["end"] + dt.timedelta(seconds=60)]
        w["label"] = "S%d %s..%s%s" % (w["id"], fmt_ts(w["start"]), fmt_ts(w["end"]), " (approximate window)" if w["approx"] or w["approx_end"] else "")

    # death records from the event log (4001-4004)
    ev_deaths = []
    for l in events:
        if l.extra.get("provider") == "Qubes Windows Tools" and l.extra.get("id") in (4001, 4002, 4003, 4004):
            m = EV4001_RE.search(l.msg)
            ev_deaths.append({"exe": m.group(1) if m else "?", "pid": int(m.group(2)) if m else None, "code": m.group(3).lower() if m else None, "ts": l.ts, "line": l})

    ctx = join_fi(files, instances, agents, declared or {"declared": False, "source": None, "declared_errors": []})
    return {"launches": launches, "deaths": deaths, "goingdown": goingdown, "asked": asked, "gone": gone, "fastdeath": fastdeath,
            "preshutdown": preshutdown, "windows": windows, "instances": instances, "ev_deaths": ev_deaths, "events": events,
            "agents": agents, "watchdogs": watchdogs, "context": ctx}


# THE RUN'S OWN ERROR DECLARATIONS, parsed in compute_metrics and needed in compare().
# A line this run DECLARED is classified - that declaration is one of the three classes, with a
# stated reason and an author - so it must not also be counted as matching no class. Carried in a
# module global rather than through `metrics`, because `metrics` is serialised into the report and
# compiled patterns are not JSON. compute_metrics always runs before compare (the analyze path
# calls them in that order), and a stale value cannot leak between runs: this is a single-shot CLI.
_RUN_DECL_RE = []
# A declaration's "not_in_file": the files whose lines it does not cover (see compute_metrics).
_RUN_DECL_NOT_IN_FILE = {}


def _decl_covers(rx, line):
    nf = _RUN_DECL_NOT_IN_FILE.get(rx)
    return bool(rx.search(getattr(line, "raw", "") or "")) and not (nf and nf.search(getattr(line, "file", "") or ""))


def compute_metrics(files, boots, st, since, now=None, build=None):
    """now = the capture time (the collector's clock) - without it the two 'still running?' metrics are not evaluable."""
    m = {}
    # COUNT AND KEEP THE LINES. A metric that reports a number and throws away the lines that made
    # it cannot be diagnosed by anyone - and 12 of the 34 thresholded metrics reached the judge with
    # `evidence: []`, 7 of them P1, including error_lines_undeclared, the one metric that has been
    # blocking this release. `breach_evidence` ended in `if "lines" in b`, a key NO producer ever
    # wrote: compare() emits exactly metric/value/max/severity/why. So the fallback was dead code
    # and the judge was deciding on a metric NAME and a count.
    # The lines ride along in `st`, which breach_evidence already receives, so no signature changes
    # and there is no second place to forget.
    _mlines = {}
    st["metric_lines"] = _mlines
    def _count(_name, _items):
        _lst = list(_items)
        _mlines[_name] = [getattr(_l, "raw", None) or str(_l) for _l in _lst][:40]
        m[_name] = len(_lst)          # SET IT, do not merely return it: the first version of this
        return m[_name]               # helper returned the count at call sites that discarded it,
                                      # and ten metrics vanished from the report. T28/T37/T48/T54
                                      # caught it immediately, which is what those assertions are for.
    inst = st["instances"]
    windows = st["windows"]
    events = st["events"]
    sel = lambda ts: (ts is not None) and (since is None or ts >= since)
    # THE BUILD SCOPE IS ESTABLISHED FIRST, BEFORE ANY METRIC, and that ordering is the fix for a
    # defect this function has now grown THREE times: a metric written ABOVE the scope block is
    # silently unscoped, and nothing says so. errors_during_requested_stop and stale_error_lines
    # were the first two (see their comment below, campaign 20261018-063720); helper_relaunches was
    # the third, found 2026-10-19 on the 4.3.37 acceptance - it breached at 1 on an upgrade cell
    # where the single excess launch was the REPLACED build's, both candidate instances having
    # launched the helper exactly once.
    # THAT COMMENT USED TO END "There is no position left in this function from which the scope is
    # unreachable, so the next metric cannot repeat it." IT DID REPEAT, three more times, and the
    # claim is part of why nobody looked: REACHABLE IS NOT USED. On 2026-10-23 an audit of every
    # GATED per-instance metric found agent_ends_unrecorded, requested_stop_nonzero_exit and
    # vchan_announce_without_connect all unscoped - helper_relaunches was the only one ever fixed -
    # and agent_ends_unrecorded was failing win11-upgrade on the ENTRY FIXTURE's agent. All four are
    # scoped now, and the property is the predicate at each call site, not a promise in this
    # paragraph; log-sweep-selftest asserts every gated per-instance metric carries it.
    _scope = build_scope(files, build)
    _builds, _anchor, _pre_install, _prior, _unattrib = (
        _scope.builds, _scope.anchor, _scope.pre_install, _scope.prior, _scope.unattributable)
    # AN INSTANCE'S OWN BUILD, from the version it recorded at its init: the test applies to a
    # RECORD, and a per-instance metric has no single line to put to `_prior` - which is precisely
    # how helper_relaunches stayed unscoped while the line-level metrics beside it were fixed.
    # IT IS build_scope()'S NOW, not a copy made here. The copy that used to sit on this line
    # carried the pre-2026-10-23 rule for five consumers while the fixed rule was in the same file;
    # see version_is_prior() for the owner's count of how often that was re-fixed one site at a
    # time. The name is kept so every call site below reads unchanged.
    _inst_prior = _scope.inst_prior
    # STILL NEEDED BY errors_during_requested_stop, which puts a LINE of an instance's file to the
    # line-level predicates and therefore needs the LogFile, not the instance. Deleting it with the
    # old `_inst_prior` copy broke that metric with a NameError - caught by log-sweep-selftest T5,
    # which is the leg that drives it.
    _lf_by_name = {lf.name: lf for lf in files}
    m["boots"] = len(boots)
    m["shutdowns"] = len(windows)
    m["agent_instances"] = len(inst)
    m["agent_unrequested_deaths"] = len([d for d in st["deaths"] if sel(d["ts"])])
    m["agent_going_down_exits"] = len([d for d in st["goingdown"] if sel(d["ts"])])
    # --since APPLIES HERE TOO (2026-10-07). These four counted every window in the capture whatever the window
    # asked for, so a re-grade over just the post-install cycles returned the install's own numbers - the installer
    # deliberately stops and starts the agent several times, and that read as shutdown churn. A metric that ignores
    # the window cannot answer the question the window was chosen to ask.
    # The window's own field is "start" (windows.append above). Filtering on a key that does not exist silently
    # zeroed three metrics in the first version of this fix - 0 because nothing was considered, which reads exactly
    # like 0 because nothing happened. A window with no start is KEPT, never dropped: missing data must not shrink a
    # count. (# GUARD:winsince)
    win = [w for w in windows if w.get("start") is None or sel(w["start"])] if since is not None else windows   # GUARD:winsince DEFECT: win = windows
    # insts IS THE WINDOWED INSTANCE LIST AND EVERY THRESHOLDED PER-INSTANCE METRIC MUST USE IT.
    # MEASURED 2026-10-09 on win10-acc: seven thresholded metrics were computed over `inst` - every
    # instance in the capture - so a sweep graded instances from OTHER RUNS and OLDER BUILDS. That
    # guest's only breach was errors_during_requested_stop = 2 (Jev: defect 1.00), and both lines
    # belong to instance pid 3228, "Module version: 4.3.35.795", whose requested stop ran at
    # 04:22:26 while the window opened at 05:32:20 - an older build, an hour outside the window. The
    # logs are per-DAY, so every run's capture contains earlier instances and this fired on all of
    # them. Same family as the --since phase defect: a metric that ignores the window grades another
    # run's work. `agent_instances` stays capture-wide on purpose - it is informational, not graded.
    insts = [i for i in inst if i.get("start") is None or sel(i["start"])] if since is not None else inst   # GUARD:winkey DEFECT: insts = [i for i in inst if sel(i.get("ts"))] if since is not None else inst
    m["shutdowns_in_window"] = len(win)
    m["agent_deaths_at_shutdown"] = sum(len(w["deaths"]) for w in win)
    m["agent_relaunches_at_shutdown"] = sum(len(w["relaunches"]) for w in win)
    m["agent_instances_per_shutdown"] = max([len(w["instances"]) for w in win], default=0)   # GUARD:instances DEFECT: m["agent_instances_per_shutdown"] = 0
    # AN ORDERLY SERVICE RESTART IS NOT A SECOND INSTANCE OF THE BOOT.
    # MEASURED win11-reinstall 2026-10-17: boot 3 held pid 4556 (02:08:36-02:11:04) and pid 7268
    # (02:12:24-02:12:41), and the watchdog log says exactly what happened between them -
    # `ControlHandlerEx: stopping...`, `StopOwnAgent: asked (PID 4556) to exit via
    # Global\QGA_SHUTDOWN`, `is gone, exit code 0x20514702` (QGA_EXIT_REQUESTED), `ServiceMain:
    # exiting`, and then a NEW watchdog service LogInit (pid 7196, uptime 268.843 s, the SAME boot)
    # launching the next agent. A same-version REINSTALL stops the services, replaces the files and
    # starts them again: that is the installer's contract, and both transitions here are orderly.
    # This metric's own `why` is "the agent is started once per boot; a second instance is a death
    # or a restart" - an orderly requested service stop is NEITHER. The sweep already knew the shape
    # (its windowing comment records "the installer deliberately stops and starts the agent several
    # times, and that read as shutdown churn") but that fix was the --since window, and a reinstall
    # happens INSIDE one boot where a window cannot reach it.
    # NARROW: only an instance whose PREDECESSOR IN THE SAME BOOT recorded a stop with a named
    # QGA_EXIT_* reason is forgiven. A death, or a relaunch with no service stop before it, still
    # counts - which is what keeps the 2026-10-07 defect visible.
    def _after_orderly_stop(prev):
        _c = ((prev or {}).get("stop") or {}).get("code")
        return bool(_c) and _c.lower() in QGA_EXPECTED_EXITS and _c.lower() != "0x0"
    per_boot, _prev_in_boot, _svc_restarts = Counter(), {}, 0
    for _i in sorted(insts, key=lambda x: x["start"] or dt.datetime.min):
        _b = _i["boot"]
        if _after_orderly_stop(_prev_in_boot.get(_b)):   # GUARD:svcrestart DEFECT: if False:
            _svc_restarts += 1
        else:
            per_boot[_b] += 1
        _prev_in_boot[_b] = _i
    m["agent_service_restarts"] = _svc_restarts
    m["agent_instances_per_boot"] = max(per_boot.values(), default=0)
    m["vchan_setups_per_shutdown"] = max([len(w["announces"]) for w in win], default=0)
    if now is not None:
        # an instance that announced within the last 30 s of the capture may simply not have been
        # connected yet. AND AN ANNOUNCEMENT THE AGENT WITHDREW IS NOT A DANGLING ONE. MEASURED
        # 2026-10-09 on win11-acc: instance pid 3704 started 263 s into an install boot, announced at
        # 050142, dom0 never attached because the SESSION WAS ENDING, and the agent logged
        # "WatchForEvents: VCHAN no client ever connected - the vchan announcement is withdrawn
        # before exit" and left with 0x20514703 (WM_ENDSESSION) - "an expected exit, not a failure",
        # in its own words. The gate counted that as a defect against a threshold of 0. The product
        # states the benign case explicitly; reading it is the same correction as excusing a 203 the
        # scheduler refused for shutdown. An instance that just STOPS with an unconnected
        # announcement and never says it withdrew still counts, which is the case worth catching.
        # not _inst_prior: an announce without a connect belongs to the instance that announced.
        m["vchan_announce_without_connect"] = len([i for i in insts if not _inst_prior(i) and i["announces"] >= 1 and i["connects"] == 0
                                                   and not i.get("withdrew_announce")   # GUARD:vchanwithdrawn DEFECT: and True
                                                   and (now - i["end"]).total_seconds() > 30])
    else:
        m["vchan_announce_without_connect"] = None
    m["vchan_reconnects"] = sum(max(0, i["announces"] - 1) for i in insts)
    m["handshake_refusals"] = sum(i["handshake_refusals"] for i in insts)
    m["helper_deaths"] = sum(i["helper_deaths"] for i in insts)
    # the broker: a hang / death counts unless EVIDENCE puts it in a fault-injection context (join_fi)
    bev = [e for i in inst for e in i.get("broker_events", [])]
    gate_on = True   # GUARD:brokersev DEFECT: gate_on = False
    m["broker_hangs"] = len([e for e in bev if e["kind"] == "HUNG" and not e["fi"] and sel(e["ts"])]) if gate_on else 0
    m["broker_deaths"] = len([e for e in bev if e["kind"] == "DIED" and not e["fi"] and sel(e["ts"])]) if gate_on else 0
    m["broker_events_excused"] = len([e for e in bev if e["kind"] in ("HUNG", "DIED") and e["fi"]])
    ctx = st["context"]
    m["fi_records"] = len(ctx["records"])
    m["fi_detection_missing"] = ctx["detection_missing"]   # GUARD:fidetect DEFECT: m["fi_detection_missing"] = 0
    m["fi_context_unproven"] = 1 if ctx["unproven"] else 0
    rel = 0
    # `insts`, NOT `inst` - the windowed list every thresholded per-instance metric must use (the
    # convention stated at its definition above); and skip an instance the capture shows was the
    # REPLACED build. MEASURED 2026-10-19, release 4.3.37 acceptance, win11-upgrade cell: this
    # breached at 1, P2, Jev defect 0.55, and the sweep's own instance table already held the answer
    #   pid 4824  4.3.35.795   WGCBROKER launched: 2     <- the build the upgrade REPLACED
    #   pid 8132  4.3.37.1026  WGCBROKER launched: 1
    #   pid 7924  4.3.37.1026  WGCBROKER launched: 1
    # The candidate launched it exactly once in both of its instances. 4.3.35 had two launch sites
    # (its own log shows them 2.6 s apart); this build has one, guarded by g_WgcLaunched.
    for i in insts:
        if _inst_prior(i):   # GUARD:relpriorbuild DEFECT: if False:
            continue
        for h, n in i["helper_launches"].items():
            if h == "WGCBROKER launched":
                excused = len([e for e in i.get("broker_events", []) if e["kind"] == "DIED" and e["fi"]])
                rel += max(0, n - 1 - excused)
            else:
                rel += max(0, n - 1)
    m["helper_relaunches"] = rel
    # A REQUESTED STOP NOW REPORTS *WHY* IT STOPPED, AND THAT IS NOT A NON-ZERO FAILURE.
    # This demanded 0x0 and so breached on the agent correctly naming its own exit reason. MEASURED
    # win11-upgrade and win11-reinstall 2026-10-17: the watchdog logs `asked 'gui-agent.exe' (PID
    # 4336) to exit via Global\QGA_SHUTDOWN` and 773 ms later `is gone, exit code 0x20514702` -
    # which is QGA_EXIT_REQUESTED, "requested through Global\QGA_SHUTDOWN" (agent/include/
    # qga-exitcodes.h:22). The agent exited with the code that NAMES the request it was given.
    # The metric's own `why` still cites "the 0xb7 case" - the stale-GetLastError defect of
    # 2026-10-07 that these reason codes were introduced to FIX, so it predates them.
    # The product already owns this decision: QgaExitIsExpected() in agent/include/qga-lifecycle.h
    # accepts REQUESTED / SESSION_END / RECONNECT / NO_GUI_DOMAIN. The grader uses the same set,
    # kept beside the header it mirrors, and still breaches on anything else - a Win32 error in that
    # field is exactly what this was written to catch.
    # not _inst_prior: a stop code belongs to the build whose instance was asked to stop.
    m["requested_stop_nonzero_exit"] = len([i for i in insts if not _inst_prior(i) and i["stop"]
                                            and i["stop"]["code"] is not None
                                            and i["stop"]["code"].lower() not in QGA_EXPECTED_EXITS])   # GUARD:reqstopreason DEFECT: and i["stop"]["code"] not in (None, "0x0")])
    m["watchdog_fast_death_backoffs"] = len([l for l in st["fastdeath"] if sel(l.ts)])
    if now is not None:
        # BUILD-SCOPED, LIKE EVERY OTHER GATED PER-INSTANCE METRIC. MEASURED on win11-upgrade 2026-10-23
        # (/home/user/qwt-matrix/20261023-064905), the first upgrade cell graded on the candidate's own
        # logs: this read 1 (max 0) and the one instance it counted was pid 5256 declaring 4.3.35.795 -
        # the ENTRY FIXTURE's agent, whose last three lines are ordinary work (`GetRealWindowRect: ...
        # rejecting`, 09:51:03) and which then stops because the MSI stopped the service during the
        # in-place upgrade. The candidate's two instances declare 4.3.37.1062 and neither breaches. So
        # the cell was charged for how the installer stops the build it is REPLACING - the same
        # misattribution matrix.sh's `--build` comment describes for lines: "on an upgrade cell it
        # guesses wrong in the one direction that matters, billing the REPLACED build's errors to the
        # candidate". It is also why the register recorded this as breaching "win10-upgrade and
        # win11-upgrade - AND ONLY THE UPGRADE CELLS" (AGENTENDSUNRECORDEDONINPLACEUPGRADE, filed against
        # the agent's service-stop path): only an upgrade cell has a predecessor agent for the installer
        # to stop. Jev: scope_the_metric_to_the_build_under_test 0.97 at 0.96, is_it_hiding 0.21.
        # INLINE, LIKE ITS SIBLINGS, so the structural leg can see it. T60 in
        # tools/tests/log-sweep-selftest.sh finds every GATED per-instance metric by its
        # `m[...] = len([i for i in insts ...])` shape and requires _inst_prior on that line; written as a
        # two-step assignment this metric became invisible to it and the leg reported only 2 of 3, which
        # is the leg refusing to pass on an extraction that stopped matching. The metric is the thing
        # that must be checkable, so it is spelled the way the check reads.
        m["agent_ends_unrecorded"] = len([i for i in insts if not _inst_prior(i) and i["end_kind"] == "unknown" and (now - i["end"]).total_seconds() > 120 and not i["exit_logged"]])
        # A FIGURE, NOT A SILENCE - the rule the error counts already follow. Non-zero means the
        # REPLACED build had an instance end unrecorded, which is worth seeing (Jev named "the
        # predecessor's death matters" as a risk of scoping, 0.36) and is not the candidate's to answer
        # for. NOT gated, so T60 skips it: it has no `max` to misreport.
        # AND THAT IS A STATED GAP, not an oversight. Jev named it the worst remaining problem at 0.54:
        # with no threshold, a REGRESSION in how the installer stops the old agent would be invisible
        # here. It is left ungated deliberately - it legitimately reads 1 on every upgrade cell today, so
        # max 0 would fail them all, and a global max 1 would let a clean cell regress 0 -> 1 unseen. The
        # rise machinery is per-SIGNATURE ceilings (max_per_boot), not per-metric, so it cannot cover
        # this either. What the predecessor's unrecorded end means for the product - whether our agent
        # should log an exit when the service is stopped under it - stays with the owner in
        # AGENTENDSUNRECORDEDONINPLACEUPGRADE rather than being answered by a number invented here. The
        # death paths themselves are still gated: agent_unrequested_deaths, agent_deaths_at_shutdown and
        # service_failures all carry max 0.
        m["agent_ends_unrecorded_prior_build"] = len([i for i in insts if _inst_prior(i) and i["end_kind"] == "unknown" and (now - i["end"]).total_seconds() > 120 and not i["exit_logged"]])
    else:
        m["agent_ends_unrecorded"] = None   # not evaluable without the capture time (corpus mode)
    # Our components' own Event Log failure records follow the cut, as records_follow_the_cut()
    # explains; `events` is the structure's copy, taken before the cut, so the mark is read here.
    _svc = [l for l in events if l.extra.get("log") == "System" and l.extra.get("id") in (7022, 7023, 7024, 7031, 7034, 7043) and OUR_SERVICES_RE.search(l.msg) and sel(l.ts)]
    _wer = [l for l in events if l.extra.get("log") == "Application" and l.extra.get("id") in (1000, 1001, 1026) and OUR_EXES_RE.search(l.msg) and sel(l.ts)]
    _count("service_failures", [l for l in _svc if not l.swept_out])
    _count("wer_crashes", [l for l in _wer if not l.swept_out])
    m["death_events"] = len([d for d in st["ev_deaths"] if sel(d["ts"])])
    _prior_rec = st.get("prior_records") or {}
    m["failure_records_prior_build"] = {k: n for k, n in (
        ("deaths", len([d for d in _prior_rec.get("deaths", []) if sel(d["ts"])])),
        ("going_down_exits", len([d for d in _prior_rec.get("goingdown", []) if sel(d["ts"])])),
        ("death_events", len([d for d in _prior_rec.get("ev_deaths", []) if sel(d["ts"])])),
        ("fast_death_backoffs", len([l for l in _prior_rec.get("fastdeath", []) if sel(l.ts)])),
        ("service_failures", len([l for l in _svc if l.swept_out])),
        ("wer_crashes", len([l for l in _wer if l.swept_out]))) if n}
    have_wd = bool(st["watchdogs"]) and bool([lf for lf in files if lf.family == "events"])
    mismatch = 0
    if have_wd:
        for d in st["deaths"]:
            if not any(e["pid"] == d["pid"] and e["ts"] and d["ts"] and abs((e["ts"] - d["ts"]).total_seconds()) <= 5 for e in st["ev_deaths"]):
                mismatch += 1
        for e in st["ev_deaths"]:
            if e["exe"] == "gui-agent.exe" and not any(d["pid"] == e["pid"] and e["ts"] and d["ts"] and abs((e["ts"] - d["ts"]).total_seconds()) <= 5 for d in st["deaths"]):
                mismatch += 1
        m["death_record_mismatch"] = mismatch
    else:
        m["death_record_mismatch"] = None   # not evaluable: needs both the watchdog log and the event block
    _count("unexpected_shutdowns", [l for l in events if l.extra.get("log") == "System" and l.extra.get("id") in (6008, 41) and sel(l.ts)])
    _count("bugchecks", [l for l in events if l.extra.get("log") == "System" and l.extra.get("id") == 1001 and "BugCheck" in (l.extra.get("provider") or "") and sel(l.ts)])
    # EVERY METRIC IN THIS FUNCTION IS SCOPED TO THE BUILD UNDER TEST, not just to the time window.
    # The predicate is build_scope()'s. It used to live here, and the comment here used to say
    # "`_prior` is the one place it applies" - which was false: the baseline comparison is a
    # consumer too, and it was the one place that never asked. See build_scope(). It is now
    # established at the TOP of this function, because "below this block" was itself the defect.
    m["prior_build_mix"] = {k: v["versions"] for k, v in sorted(_builds.items()) if module_turned_over(v)}
    # TaskScheduler records are Event Log entries with no module version, so only the anchor can
    # place them.
    _count("task_failures", [l for l in events if "TaskScheduler" in str(l.extra.get("log")) and l.extra.get("id") in (201, 203)
                              and OUR_TASKS_RE.search(l.msg) and sel(l.ts) and not _pre_install(l)
                              and task_record_is_failure(l.extra.get("id"), l.msg, l.extra.get("rc"))])
    m["install_anchor"] = _anchor.isoformat(sep=" ") if _anchor else None
    # ATTRIBUTION THAT COULD NOT RUN MUST FAIL, NOT GRADE GREEN. install_anchor is neither a gated
    # metric nor an informational one, so when it came back None - which it did on win11-upgrade and
    # win11-clean of two campaigns - the whole build filter was inert and NOTHING said so. This is
    # the figure that says so, and it is the property itself rather than a proxy for it: the build
    # under test was NAMED and no module in this capture declared it, so the capture holds not one
    # line the candidate wrote and no verdict about the candidate can rest on it.
    # install_anchor returns None whenever NO module shows a turnover - measured on win11-upgrade of
    # campaign 20261023-050323 (turnover modules 0, anchor None), where the whole build filter was
    # therefore inert and nothing in the report said so.
    # None, not 0, when --build was not passed: a metric that cannot be evaluated must not report a
    # pass. Jev scored this shape correct-and-necessary at 0.96.
    _cand_series = _build_series(build)
    # THE SCOPE'S ANSWER, not a second comprehension over the same inits. Two copies of this
    # question existed (here and in cmd_attribute) and they could disagree on a capture where one
    # of them was edited; the shell gate reads the same one through `attribute`.
    _cand_inits = _scope.candidate_declared_by
    if _cand_series:
        m["candidate_build_absent"] = 0 if _cand_inits else 1
        # A REPORTED FIELD, not a hand-threaded line list: breach_evidence has an explicit arm for
        # this metric (a threaded list alone does not satisfy breach-evidence-selftest's static
        # coverage count, which caught exactly this).
        m["candidate_build_absent_detail"] = [
            "build under test = %s (series %s)" % (build, ".".join(_cand_series)),
            "modules declaring it: %s" % (", ".join("%s@%s" % t for t in sorted(set(_cand_inits))) or "NONE"),
            "versions this capture declares: %s" % (", ".join(
                "%s=%s" % (k, "/".join(v["versions"])) for k, v in sorted(_builds.items())) or "none"),
        ]
    else:
        m["candidate_build_absent"] = None
    # THESE TWO USED TO SIT ABOVE THIS BLOCK, so the rule the comment above states - every
    # line-level metric is scoped to the BUILD UNDER TEST - never reached them. On an UPGRADE cell
    # that means grading the release on the binary it REPLACED, because the entry image's logs are
    # in the swept corpus. Measured, campaign 20261018-063720 win11-upgrade: both breached at Jev
    # defect 1.00 and both came from ONE instance, pid 4404 at 4.3.35.795, while both 4.3.36.1019
    # instances scored zero. Its two lines are that build's own logging on a normal exit -
    # "WindowEventThreadProc: window event thread exiting - tracking falls back to periodic resync"
    # and the stale "WatchForEvents failed with error 0x0" - and THIS build writes neither: it logs
    # "window event thread exiting on request - the agent is leaving" at INFO (main.c:1239,
    # QGA_WINEVT_EXPECTED) and classifies its exit through QgaExitIsExpected. Both wordings appear
    # in the SAME capture, one per build.
    #
    # errors_during_requested_stop IS scoped too, correcting an argument made here first: that OUR
    # installer drives the predecessor's shutdown, so an ERROR between "asked to exit" and "is gone"
    # might be ours. The capture refutes it - neither line reflects HOW it was stopped, both are
    # what that build logged on any exit, and both are already fixed.
    #
    # `_prior` is conservative: it excludes a line only when its module shows two or more versions
    # AND the line's own version is known and is not the newest, so an unknown version never shrinks
    # a count. Both stay on ONE LINE each because the GUARD knob rewrites the single line carrying
    # its marker - a multi-line statement makes the knob undriveable, which the selftest catches.
    m["errors_during_requested_stop"] = sum(len([l for l in i["errors_during_stop"] if not (_lf_by_name.get(i.get("file")) and (_prior(_lf_by_name[i["file"]], l) or _unattrib(_lf_by_name[i["file"]], l)))]) for i in insts)   # GUARD:instwindow DEFECT: m["errors_during_requested_stop"] = sum(len(i["errors_during_stop"]) for i in inst)
    # NO LEVEL FILTER: the filter's own write is LogError today, and a crash recorded at any level is
    # still a crash. The window and attribution filters DO apply, so a crash is billed to the build
    # that logged it exactly as every other count is - never to the candidate by default.
    _count("crash_lines", [l for lf in files for l in lf.lines if CRASH_RE.search(l.msg) and sel(l.ts) and not _prior(lf, l) and not _unattrib(lf, l)])
    # AND THE HALF THE BUILD FILTER TOOK OUT, as a figure. Jev on the filter set: right 0.68 with
    # too_strict 0.26, and the 0.26 is this - `_prior` is what keeps an upgrade cell from billing the
    # entry build's crash to the candidate, but a crash nobody can see is the worse failure. An
    # unattributable crash already breaches through error_lines_unattributable (max 0); a
    # SUPERSEDED-build crash would otherwise leave no trace at all, so it is counted here and
    # reported. Informational, not gated: gating it would fail a candidate for a crash it did not
    # write (the attribution rule this whole analyser is built on).
    m["crash_lines_prior_build"] = len([l for lf in files for l in lf.lines if CRASH_RE.search(l.msg) and sel(l.ts)]) - m["crash_lines"]
    _count("stale_error_lines", [l for lf in files for l in lf.lines if l.level == "E" and STALE_ERR_RE.search(l.msg) and sel(l.ts) and not _prior(lf, l) and not _unattrib(lf, l)])
    # A ZERO FROM "NOTHING WAS CONSIDERED" READS EXACTLY LIKE A ZERO FROM "NOTHING HAPPENED" (the
    # GUARD:winsince lesson, and three metrics lost to it). The filter can only produce that if a
    # superseded module's NEWEST build wrote nothing in the window at all - an upgrade right at the
    # window's end. Named here so the condition is a figure rather than an assumption.
    m["modules_superseded_silent"] = sorted(
        mod for mod, info in _builds.items() if module_turned_over(info)
        and not any(lf.module == mod and sel(l.ts) and line_version(lf, l) == info["newest"]
                    for lf in files for l in lf.lines))
    _count("fallbacks_fired", [l for lf in files for l in lf.lines if FALLBACK_FIRED_RE.search(l.msg) and "fallback refused" not in l.msg and sel(l.ts) and not _prior(lf, l) and not _unattrib(lf, l)])
    # BOTH HALVES OF THE PARTITION, because this list is the DENOMINATOR: `error_lines_prior_build`
    # below is `all - kept - unattributable`, and cut_predecessor() has already moved the
    # predecessor's lines out of `lf.lines`. Reading only the graded view would make that count 0 -
    # the metric whose entire job is to show what the exclusion removed, reporting nothing removed.
    _errs_all = [(lf, l) for lf in files for l in lf.all_lines() if l.level == "E" and sel(l.ts)]
    # UNATTRIBUTABLE lines leave this list the same way prior-build lines do, and for the same
    # reason: they are not the candidate's. The difference is that they are not anyone's that this
    # capture can name, so they are counted below and BREACH on their own account rather than being
    # quietly dropped.
    _errs_unattrib = [l for lf, l in _errs_all if not _prior(lf, l) and _unattrib(lf, l)]
    errs = [l for lf, l in _errs_all if not _prior(lf, l) and not _unattrib(lf, l)]
    # NOT hidden: the excluded lines are a reported figure, because a large count here means the
    # cycle spent most of the window on the old build and the new build was barely exercised.
    m["error_lines_prior_build"] = len(_errs_all) - len(errs) - len(_errs_unattrib)
    # A FIGURE, NOT A SILENCE. Non-zero here means this capture holds ERROR lines it cannot bill to
    # either build: a module that wrote only superseded-version lines before the install turnover,
    # i.e. the candidate wrote no log for that module at all. The cell fails on it (max 0 below),
    # with the module and version named so the next reader does not have to find them.
    # _count, NOT a hand assignment: it sets the metric AND threads the lines breach_evidence
    # prints. The first version of this set m[...] directly and the sweep refused to judge it -
    # "NO EVIDENCE WAS ATTACHED FOR error_lines_unattributable: this metric has no arm in
    # breach_evidence and no line list was threaded for it" - which is the guard working.
    _count("error_lines_unattributable", _errs_unattrib)
    m["modules_unattributable"] = sorted({
        "%s@%s" % (lf.module, line_version(lf, l))
        for lf, l in _errs_all if not _prior(lf, l) and _unattrib(lf, l) and lf.module})
    m["error_lines"] = len(errs)
    # THE OWNER'S GATE CONDITION, 2026-10-07: "Make clean error log the gate condition. Any error is fuckup!"
    # Every error line in our own logs counts, EXCEPT one this run declared it caused (a fault injection, or a
    # cell that ends a helper on purpose). Jev: zero-except-declared-injection 1.00; an exemption from the
    # BASELINE would be hiding (0.64), so the baseline does not excuse anything here - it only says new vs known.
    # TWO KINDS OF DECLARATION, AND ONLY ONE OF THEM IS A CLAIM ABOUT A STIMULUS.
    #   caused    "this run APPLIED something that produces errors" - a fault injection, a cell that
    #             ends a helper on purpose. If it matches nothing the stimulus did not happen and the
    #             run proved less than it claims, so unmatched IS a finding. This is the default.
    #   tolerated "this known line is accepted IF it appears" - an owner override for a condition
    #             that is not a defect and is not fixable here. Its absence is GOOD NEWS, not a
    #             failed stimulus, so it must not breach declared_errors_unmatched.
    # MEASURED 2026-10-17: the owner's declaration of the geometry-changed line (an override, recorded
    # as one) made EVERY cell that does not change resolution breach declared_errors_unmatched -
    # win10-appvm failed the sweep on that alone, with error_lines=0, i.e. a cell whose product wrote
    # no error line at all failed the clean-error-log gate because of the declaration meant to let it
    # pass. The mechanism modelled only the first kind.
    # A tolerated declaration still has to be USED to suppress, so it cannot hide a line it never
    # matched; what changes is only whether its ABSENCE is counted against the run.
    # A DECLARATION CAN NAME THE LOG FILES IT DOES NOT COVER ("not_in_file", a regex on the file's name).
    # The line text alone cannot tell two emitters of one message apart: QioWriteBuffer's "WriteFile
    # failed with error 0xe8" is netsetup's qubesdb client writing to a closing daemon pipe (the receipt
    # the empty-netvm tolerance was written for) AND, since core-agent ae68bbe, the qrexec wrapper's one
    # ERROR line for a failed write to a child's stdin. Tolerated without its file, the wrapper's loss
    # left no undeclared ERROR at all (Opus audit of ae68bbe, measured on gweck-logs-1027
    # qrexec-wrapper-20261027.log:171).
    _decl, _tol, _bad = [], [], 0
    for d in (st.get("context") or {}).get("declared_errors", []):
        pat = d.get("pattern") if isinstance(d, dict) else None
        if not pat:
            _bad += 1
            continue
        try:
            rx = re.compile(pat)
            nf = d.get("not_in_file")
            if nf:
                _RUN_DECL_NOT_IN_FILE[rx] = re.compile(nf)
        except re.error:
            _bad += 1   # a malformed declaration can match nothing, so it counts as one that never appeared
            continue
        _decl.append(rx)
        globals()["_RUN_DECL_RE"] = _decl
        if isinstance(d, dict) and d.get("tolerate"):
            _tol.append(rx)
    def _is_declared(line):
        return any(_decl_covers(rx, line) for rx in _decl)
    _count("error_lines_undeclared", [l for l in errs if not _is_declared(l)])
    # a declaration that matches nothing is itself a finding: the stimulus it names did not happen, so the
    # run proved less than it claims (the same rule as a check that has never been seen to fail) - unless it
    # was declared TOLERATED, which claims no stimulus and whose absence proves nothing was wrong
    m["declared_errors_unmatched"] = _bad + len([1 for rx in _decl
                                                 if rx not in _tol
                                                 and not any(_decl_covers(rx, l) for l in errs)])
    m["declared_errors_tolerated"] = len(_tol)
    # EVERY DECLARATION IS AUDITABLE, because the tolerated kind is the one an author will reach for
    # to make a cell pass (Jev, asked which of these six changes is weakest: tolerated-declarations
    # 0.91). Its absence cannot breach - that is the point of it - so the defence is VISIBILITY: each
    # declaration is reported with its kind and whether it actually matched anything here. A
    # tolerated declaration that matches nothing on any cell of a campaign has earned no place, and
    # this is the field that shows it.
    m["declared_errors_detail"] = [{"pattern": rx.pattern[:120],
                                    "kind": "tolerated" if rx in _tol else "caused",
                                    "matched": sum(1 for l in errs if _decl_covers(rx, l))}
                                   for rx in _decl]
    _warns_all = [(lf, l) for lf in files for l in lf.all_lines() if l.level == "W" and sel(l.ts)]   # both halves: see _errs_all
    _warns_unattrib = [l for lf, l in _warns_all if not _prior(lf, l) and _unattrib(lf, l)]
    warns = [(lf, l) for lf, l in _warns_all if not _prior(lf, l) and not _unattrib(lf, l)]
    # THE WARNING HALF OF THE SAME EVIDENCE GAP, which until now could not breach at all: this
    # figure was `all - kept`, so it LUMPED the predecessor's warnings together with the ones no
    # build in the capture can own, and the sum was informational. The error half has been gated
    # since 2026-10-22; a capture whose unattributable lines happen to be warnings graded green.
    m["warning_lines_prior_build"] = len(_warns_all) - len(warns) - len(_warns_unattrib)
    _count("warning_lines_unattributable", _warns_unattrib)
    m["warning_lines"] = len(warns)
    # SPLIT BY OWNER, so "no warnings on normal operation" is a number about OUR code rather than a
    # number dominated by a stock binary we deliberately do not build. Informational for now: the
    # split has to be seen to be right on real runs before it gates a release, and gating it is then
    # one threshold entry.
    m["warning_lines_ours"]  = len([1 for lf, l in warns if lf.family in OUR_FAMILIES])
    m["warning_lines_stock"] = len([1 for lf, l in warns if lf.family in STOCK_FAMILIES])
    m["warning_lines_other"] = len([1 for lf, l in warns if lf.family not in OUR_FAMILIES and lf.family not in STOCK_FAMILIES])
    codes = Counter(d["code"] for d in st["deaths"] + st["goingdown"])
    for e in st["ev_deaths"]:
        if e["code"] and not any(d["pid"] == e["pid"] for d in st["deaths"] + st["goingdown"]):
            codes[e["code"]] += 1
    m["deaths_by_exit_code"] = dict(codes)
    return m


# ----------------------------------------------------------------------------------------------- signatures
def signature_level_kept(family, level, func):
    """Whether a line at this level can become a signature at all - the rule collect_signatures()
    applies below, in one place, because tools/sweep-preaccount.py imports it: a baseline row for a
    line this refuses is never consulted, so the preflight must not ask for one."""
    if level in ("D", "V"):
        return False
    if level == "I" and family not in ("events", "guid") and func != "RESULT":
        return False
    return True


def collect_signatures(files, since, prior=None):
    """`prior` is build_scope()'s predicate. A signature keeps EVERY occurrence and counts them
    both ways, exactly as the fault-injection split does below: suppressing the line would conceal
    it, and the attribution - not the line - is what was wrong. compare() routes a signature whose
    only occurrences are the predecessor's into its own class, because NEW / ROSE / KNOWN-DEFECT
    PRESENT are all statements about the build under test and none of them can be made about a
    build that did not emit the line.
    """
    sigs = {}
    for lf in files:
        # THE FULL VIEW, because the prior_build CLASS is this function's receipt: a signature whose
        # only occurrences are the predecessor's gets routed into that class by compare(), and after
        # cut_predecessor() the graded view no longer holds those occurrences at all - so reading it
        # would silently empty the class rather than report what the predecessor contributed.
        for l in lf.all_lines():
            if since is not None and l.ts is not None and l.ts < since:
                continue
            is_prior = bool(prior and prior(lf, l))
            # SIGNATURES COME FROM DECLARED ERRORS AND WARNINGS. These two lines used to keep a
            # D/V or I line if the VOCABULARY liked its words - the last place in this file where
            # message text decided anything about our own logs, and the owner's directive is that
            # it decides nothing. A line the writer declared INFO is, by the writer's own
            # statement, not a failure; if a writer declares a failure at INFO that is an emitter
            # defect to fix at the writer, which is the whole direction of this change.
            # The two exemptions that remain are STRUCTURAL, not textual: the events/guid families
            # carry their level in a field of their own, and a RESULT record is a verdict.
            if not signature_level_kept(lf.family, l.level, l.func):
                continue
            k = l.key()
            s = sigs.get(k)
            if s is None:
                s = sigs[k] = {"key": k, "family": lf.family, "level": l.level, "count": 0, "per_boot": Counter(), "files": set(),
                               "examples": [], "first_ts": l.ts, "last_ts": l.ts, "ctx": None, "line": l, "count_fi": 0, "count_nonfi": 0, "nonfi_line": None,
                               "count_prior": 0, "count_cur": 0, "cur_line": None, "count_nonfi_cur": 0, "nonfi_cur_line": None}
            s["count"] += 1
            if is_prior:
                s["count_prior"] += 1
            else:
                s["count_cur"] += 1
                if s["cur_line"] is None:
                    s["cur_line"] = l
            if l.fi:
                s["count_fi"] += 1
            else:
                s["count_nonfi"] += 1
                if s["nonfi_line"] is None:
                    s["nonfi_line"] = l
                # AND THE SAME COUNT SCOPED TO THE BUILD UNDER TEST. out_of_context asks "was this
                # fault-injection-only signature seen WITHOUT a fault injection" - a question about
                # the build under test, which the predecessor's occurrences cannot answer.
                if not is_prior:
                    s["count_nonfi_cur"] += 1
                    if s["nonfi_cur_line"] is None:
                        s["nonfi_cur_line"] = l
            # per boot; with no boot cluster at all (an installer-only or dom0-only directory) per file+run.
            # SCOPED TO THE BUILD UNDER TEST: max_per_boot drives the rise test, and a predecessor-heavy
            # boot must not be able to trip ROSE on the build that replaced it.
            if not is_prior:
                s["per_boot"][l.boot or "%s#%s" % (lf.name, l.extra.get("run", 0))] += 1
            s["files"].add(lf.name)
            if len(s["examples"]) < 3:
                s["examples"].append(l.raw[:300])
            if s["ctx"] is None:
                lo, hi = max(0, l.idx - 2), l.idx + 3
                s["ctx"] = [x.raw[:200] for x in lf.lines if lo <= x.idx < hi and x is not l]
            if l.ts and (s["last_ts"] is None or l.ts > s["last_ts"]):
                s["last_ts"] = l.ts
    return sigs


def lookup_baseline(baseline, key):
    entry = (baseline.get("signatures") or {}).get(key)   # GUARD:lookup DEFECT: entry = None
    if entry is not None:
        return entry, "exact"
    for p in baseline.get("patterns") or []:
        try:
            if re.search(p["regex"], key):
                return p, "pattern"
        except re.error:
            continue
    return None, None


_SIG_FUNCPREFIX = re.compile(r"^([A-Za-z_][A-Za-z0-9_]{2,}(?:[-/][A-Za-z][A-Za-z0-9]+)?):\s")
_SIG_TAG = re.compile(r"\b(QGA[A-Z0-9]{3,}|[A-Z][A-Z0-9]{5,})\b")
# `(class Foo)` AND `(class Foo, NxN)`, plus `field=value`. The comma form is not cosmetic: see
# the measurement in the stale_text block below - requiring the closing paren dropped the class
# from QGADIRECTSUPPRESS and QGADIRECTWAIT and collapsed twelve declarations into two identities.
_SIG_FIELD = re.compile(r"(?:\(class\s+([A-Za-z0-9_.#]+)[,)]|\b([a-z_]{3,})=([A-Za-z0-9_.]+))")


def sig_identity(key):
    """The part of a signature key a REWORD does not touch: (family, level, Function, TAG, fields).

    None when the message carries no `Function: ` prefix - the log macro prepends that via
    __FUNCTION__, so a message without one did not come from one of our emitters and there is no
    function to key on. The TAG may be None; callers that join on identity REQUIRE it, because it
    is the only element that separates two different emitters in the same function at the same
    level with the same interpolated class.
    """
    parts = (key or "").split("|", 2)
    if len(parts) != 3:
        return None
    m = _SIG_FUNCPREFIX.match(parts[2])
    if not m:
        return None
    body = _SIG_FUNCPREFIX.sub("", parts[2], count=1)
    t = _SIG_TAG.search(body)
    fields = tuple(sorted((a or ("%s=%s" % (b, c))) for a, b, c in _SIG_FIELD.findall(body)))
    return (parts[0], parts[1], m.group(1), t.group(1) if t else None, fields)


def compare(sigs, baseline, metrics):
    thr = dict(DEFAULT_THRESHOLDS)
    thr.update(baseline.get("thresholds") or {})
    new, rose, known, unsettled, expected, out_of_context, prior_build = [], [], [], [], [], [], []
    closed_recurrence = 0
    for k, s in sorted(sigs.items()):
        entry, how = lookup_baseline(baseline, k)
        s["baseline"] = entry
        s["match"] = how
        maxb = max(s["per_boot"].values()) if s["per_boot"] else s["count_cur"]
        s["max_per_boot"] = maxb
        # EVERY CLASS BELOW IS A STATEMENT ABOUT THE BUILD UNDER TEST. When the build under test did
        # not emit this line at all, none of them is sayable: it is reported, in full, as the
        # predecessor's. Not dropped - the row stays visible with its real author.
        # NO KNOB OF ITS OWN, and that was asked before it was written (Jev: not_needed 0.97).
        # GUARD:priorbuild, on the predicate every consumer calls, already drives this failure end
        # to end: with prior() always false, count_prior is always 0, this arm never fires and the
        # predecessor's line is graded `new` - accused of being a regression in the release. A
        # second marker would be a second line a sed must replace in place, in a file where two
        # knobs have already broken that way, to expose a failure the first one already exposes.
        if s["count_cur"] == 0 and s["count_prior"] > 0:
            prior_build.append(s)
            continue
        if entry is None:
            is_new = True   # GUARD:new DEFECT: is_new = False
            if is_new:
                new.append(s)
            continue
        status = entry.get("status", "expected")
        if status == "known-defect":
            known.append(s)
            if "CLOSED" in str(entry.get("issue", "")):
                closed_recurrence += s["count_cur"]   # GUARD:closedrec DEFECT: pass
        elif status == "unsettled":
            unsettled.append(s)
        else:
            expected.append(s)
        # expected ONLY under fault injection: seen outside it, it is as good as new - and it feeds the P1 broker metrics
        if entry.get("context") == "fault-injection" and s["count_nonfi_cur"] > 0:
            out_of_context.append(s)
        ceiling = entry.get("max_per_boot")
        if ceiling is not None and status != "known-defect":
            limit = max(int(ceiling * float(thr.get("rise_factor", 2.0)) + 0.999), int(ceiling) + int(thr.get("rise_min_delta", 3)))
            is_rose = maxb > limit   # GUARD:rise DEFECT: is_rose = False
            if is_rose:
                s["rise_limit"] = limit
                rose.append(s)
    metrics["closed_defect_recurrence"] = closed_recurrence
    # IF NO REGEX MATCHES, THAT IS ACTED ON. THIS IS THE DEFAULT THE DESIGN IS BUILT ON.
    #
    # Owner, 2026-10-23: "THERE ARE 3 CLASSES OF LEGIT MESSAGES AND WE DEALT WITH IT FROM THE VERY
    # BEGINNING: SHOULD BE PRESENT, SHOULD NOT BE PRESENT AND NORMAL OPERATION, AND EVERYTHING ELSE
    # IS ALERT" and "REGEXES ARE FINE, BUT IF NONE MATCHES IT SHOULD BE ACTED ON, AND YOU SPENT
    # WEEKS ON THIS MATCHING".
    #
    # The regexes were never the problem. The DEFAULT was: a line matching no declared class landed
    # in `new` or `unsettled`, got printed, got a Jev opinion, and failed nothing. There was no gated
    # metric for it at all. MEASURED on acceptance run 39868919766, win10-upgrade:
    #     NEW SIGNATURES (240; Jev: expected 40, insufficient-evidence 142, noise 87)
    # 240 unmatched lines, 142 of which the classifier of record could not settle, and the cell was
    # graded CLEAN. The answer to that for weeks was to grow the dictionary - it now carries 336
    # signatures - which is the handpicking the three-class design exists to end.
    #
    # `unsettled` counts here too, and deliberately: its own baseline note reads "a human decision is
    # owed". A decision that is owed is not one of the three classes, so it is an ALERT until someone
    # makes it. That is the difference between a holding pen and a gate.
    #
    # NOT INCLUDED, and this is a real gap rather than an omission: the SHOULD-BE-PRESENT class has
    # no gate, because the baseline's `expected` status does not mean it. `expected` means "allowed
    # if seen" - 202 of the 336 carry it, and no cell produces all of them - so gating their absence
    # at max 0 would fail every cell on day one for lines that were never required. Giving that class
    # a real gate needs a `required` declaration that says WHERE each line must appear, which is its
    # own change; see REQUIREDLINESHAVENOABSENCEGATE in findings/issues.md.
    # A RUN WITH NO BASELINE IS A DECLARATION PASS, NOT A GRADED ONE, and that is the ONE exemption.
    # `baseline-init` builds the dictionary FROM a clean run: tools/tests/log-sweep-selftest.sh:740
    # analyzes its clean fixture with no baseline and requires rc=0 before seeding. With no
    # declarations in existence nothing can be classified, so gating the default there would make the
    # dictionary unbootstrappable - it would not catch anything, it would only forbid declaring.
    # This is NOT the softening the three-class design exists to prevent: the exemption is "there are
    # no declarations at all", which cannot grade a cell either. Every path that GRADES passes a
    # baseline - matrix.sh and log-sweep.sh both do, and a leg asserts it - so a capture graded
    # against declarations has no exemption. The idiom is the one this file already uses for a metric
    # that cannot be evaluated: None, which the threshold loop skips.
    # ERRORS AND WARNINGS ONLY (owner 2026-10-23: "lets apply this to errors and warning only").
    # An undeclared INFO line is noise to be declared at leisure; an undeclared ERROR or WARNING is
    # the product saying something is wrong in words nobody has classified, and that is what must be
    # acted on. The de-slice broker-down report is in scope: it is emitted at ERROR in the current
    # build, and the toast that rides it reached the client.
    # A LINE THIS RUN DECLARED IS CLASSIFIED - tested against the RAW line, not the normalised key.
    # MEASURED: matrix.sh declares `InitVchan: QGAVCHANFAIL .*request dropped` for every netvm-free
    # cell, and the first cut of this gate flagged that very line as matching no class, which would
    # have failed every cell on a line the run had already accounted for with a stated reason. The
    # test has to be on the raw text because signature keys are normalised (digits to N, hex to H),
    # so a declaration naming `error 0xe8` can never match the key `error 0xH`. `cur_line` is a real
    # raw line of that signature from the build under test, which is exactly what a declaration was
    # written against.
    def _run_declared(_s):
        _l = _s.get("cur_line") or _s.get("line")
        return any(_decl_covers(_rx, _l) for _rx in globals().get("_RUN_DECL_RE") or [])
    _unclassified_ew = [_s for _s in (new + unsettled)
                        if (_s.get("level") or "") in ("E", "W") and not _run_declared(_s)]
    metrics["signatures_unclassified"] = len(_unclassified_ew) if (baseline or {}).get("signatures") else None
    # NAME THEM, or the gate says "4" and nobody knows which four. This file refuses to judge a
    # metric with no evidence arm - "NO EVIDENCE WAS ATTACHED FOR ...: this metric has no arm in
    # breach_evidence and no line list was threaded for it" - and that guard fired on the first
    # cut of this gate, which is the guard doing its job.
    metrics["signatures_unclassified_keys"] = ["%s  x%s" % (_s.get("key"), _s.get("count"))
                                               for _s in _unclassified_ew]
    breaches = []
    for name, t in thr.items():
        if not isinstance(t, dict) or "max" not in t:
            continue
        v = metrics.get(name)
        if v is None:
            continue
        if v > t["max"]:
            breaches.append({"metric": name, "value": v, "max": t["max"], "severity": t.get("severity", "P2"), "why": t.get("why", "")})
    breaches.sort(key=lambda b: (SEVERITY_ORDER.get(b["severity"], 9), b["metric"]))
    # A DECLARATION ORPHANED BY A DELIBERATE LEVEL CHANGE, WHICH IS HOW THIS GATE BLEW UP.
    # Signature keys are family|LEVEL|text. On 2026-10-10 fc94490 lowered the A6LEAK by-design line
    # from Warning to Info on purpose, with Jev over that site at defect 0.03 - and the two baseline
    # entries declaring it were keyed at W, so they stopped matching, the line arrived as NEW, and it
    # was re-judged per campaign. It came back 0.51, one hundredth over JEV_DEFECT_FLOOR, and failed
    # all three cells of campaign 20261018-010748. Nobody re-derived the baseline when the level
    # moved, and nothing here could see that a declaration had been orphaned.
    # SO IT IS DETECTED BY NAME: a line that arrives as new while a declaration exists for the SAME
    # family and the SAME normalized text at a DIFFERENT level is not a new line - it is a stale
    # declaration. It does not change this run's verdict (the right declaration is a pattern, which
    # is level-agnostic by construction); it is reported so the baseline gets refreshed instead of
    # the line being argued about for three days.
    stale_level = []
    _bsigs = baseline.get("signatures") or {}
    _by_family_text = {}
    for _bk in _bsigs:
        _p = _bk.split("|", 2)
        if len(_p) == 3:
            _by_family_text.setdefault((_p[0], _p[2]), []).append(_bk)
    for _s in new:
        _p = (_s.get("key") or "").split("|", 2)
        if len(_p) != 3:
            continue
        for _bk in _by_family_text.get((_p[0], _p[2]), []):
            if _bk != _s["key"]:
                stale_level.append({"seen": _s["key"], "seen_level": _p[1],
                                    "declared": _bk, "declared_level": _bk.split("|", 2)[1],
                                    "declared_status": (_bsigs.get(_bk) or {}).get("status"),
                                    "count": _s.get("count")})
    # THE OTHER HALF OF THE SAME ROT, AND THE HALF THAT FAILED A CELL. The detector above joins on
    # (family, IDENTICAL text) at a DIFFERENT level, so it sees a level demotion and nothing else.
    # A REWORD is the orthogonal shape - SAME level, DIFFERENT text - and it reported 0 for cell
    # WIN10-reinstall of campaign 40243956400 (2026-10-26), whose only unclassified line was
    #   agent|W|UpdateWindowData: QGACROPLATE hwnd 0xH (class Windows.UI.Core.CoreWindow) mapped
    #   uncropped after N ms, shadow strip visible until cropped                              x1
    # against a declaration reading `... mapped UNCROPPED: the shadow-crop did not resolve within
    # N ms ...` at status=unsettled max_per_boot=1. Same family, level, function, tag and
    # interpolated class; agent fc94490 (2026-10-10) reworded it and the old wording survives only
    # as the comment at agent/gui-agent/main.c:10074. The x1 it was seen at was exactly the
    # max_per_boot it was declared with, so had the declaration matched, THE CELL WOULD HAVE
    # PASSED. fc94490 is also the commit behind the A6LEAK incident the detector above was written
    # for; the reword it did in the same breath was never swept.
    #
    # So a new line is joined to a declaration on the part of the message a reword does not touch:
    #     family | level | Function | TAG | the interpolated field values
    # Every element is load-bearing, and each is there because of a measurement, not taste:
    #   * the TAG cannot be dropped - QGACROPLATE and QGADIRECTDARK are both agent|W|
    #     UpdateWindowData with class Windows.UI.Core.CoreWindow, and collide without it;
    #   * the field capture must accept `(class Foo, NxN)`, not only `(class Foo)` - see
    #     sig_identity; that one paren took the colliding identities from 5 to 3;
    #   * a declaration qualifies only if its tag is QGA-prefixed OR it carries at least one
    #     interpolated field. That predicate is a property of the DECLARATION ITSELF, which is the
    #     whole point: the first version asked instead whether the FAMILY carried a QGA tag
    #     anywhere, and Jev named that the change's worst remaining defect (
    #     qualification_rule_fragile 0.82) because coverage then depends on OTHER declarations and
    #     ends silently when the last of them is repaired away. The predicate exists to keep `msi`
    #     out: msi holds 23 tagged declarations whose "tag" is an uppercase English or SQL word
    #     (WINDOWS, SELECT, UNKNOWN) inside MSI's own `Note:` text, which MSI emits endlessly, and
    #     those three were the only colliding identities left. Using findings/issues.md as an exact
    #     tag vocabulary was tried and REFUTED: its tags are not line-anchored.
    # Measured on the current baseline: 50 identities, 0 collisions, family `agent` only, no msi.
    # The cost is stated rather than hidden - a declaration with a non-QGA tag AND no interpolated
    # field is NOT covered, which drops RESSETTLE (6 identities fewer than the fragile version).
    #
    # REPORT-ONLY, exactly like the detector above: it changes no verdict and no metric. Whether an
    # orphaned declaration should be RESTORED is a judgment on the line, not on the rot - the
    # baseline deliberately does not record sub-floor signatures so they "must keep surfacing as
    # new until a human judges them", and the QGACROPLATE entry above is sub-floor (Jev 0.49). That
    # decision is the owner's and is filed as SIGNATUREKEYISTHEPROSE. This block only makes the rot
    # visible at minute 0 instead of argued about for three days, which is why the other one exists.
    #
    # FALSE POSITIVES, MEASURED: 0 across the 24 gradeable reports of the 178 on this machine (16
    # with signatures_unclassified == 0, 8 with it above 0), with one true positive and both
    # validation arms passing; 154 reports predate the gate and cannot grade it either way. Jev:
    # runtime_identity_join 0.94, land_report_only 0.74, and missing_measurement
    # fp_on_full_campaign 0.99 - the full-campaign rate is OWED, and is filed with the entry above.
    def _joinable(_i):
        """Ours to key on: a QGA-prefixed tag, or any tag plus an interpolated field value."""
        return bool(_i) and _i[3] is not None and (_i[3].startswith("QGA") or bool(_i[4]))

    # ROT MEANS THE DECLARATION MATCHED NOTHING, and that single fact removes the whole
    # false-positive class the second arm would otherwise create. If a function legitimately gains
    # a SECOND log line, its original declaration is still matched by its original line - so the
    # new line is a new line, not a reword, and nothing is reported. A declaration is only a
    # candidate for having been reworded if it matched no signature in this capture at all.
    # `lookup_baseline` returns "exact" only when the declaration's key IS the signature's key, so
    # the matched set is exactly those keys. Pattern matches do not consume a declaration and are
    # correctly absent. A declaration matched only by a PRIOR-BUILD line counts as matched here,
    # which is the conservative direction: it suppresses a report rather than inventing one.
    _matched_decls = set(_k for _k, _s in sigs.items() if _s.get("match") == "exact")
    stale_text = []
    _by_identity = {}
    _by_func = {}
    for _bk in _bsigs:
        _bi = sig_identity(_bk)
        if not _bi:
            continue
        if _joinable(_bi):
            _by_identity.setdefault(_bi, []).append(_bk)
        _by_func.setdefault((_bi[0], _bi[1], _bi[2]), []).append(_bk)
    # THE SECOND ARM, AND IT IS DELIBERATELY WEAKER. The predicate above needs a tag, and that
    # leaves OUR OWN tagless declarations uncovered: measured per family, agent is 50 of 77, while
    # watchdog (9), qubesdb (6) and qrexec (2) are ours, carry a `Function: ` prefix and are covered
    # ZERO. Jev named exactly that - coverage_too_narrow 0.71. For a line with no tag and no
    # interpolated field the only prose-independent thing left is the function, and (family, level,
    # Function) is NOT an identity because one function emits many lines. But where a function has
    # exactly ONE declaration at that level in the whole baseline, a new line from it has only one
    # declaration it could be the reword of. That uniqueness requirement also excludes `msi` by
    # construction rather than by a rule: its `Note:` prefix appears 61 times, so none is unique.
    # It adds 25 declarations (agent 16, watchdog 3, qrexec 2, qubesdb 2, installer 2) and recovers
    # three of the eight at-or-above-floor orphans measured - RESSETTLE, EnsureQubesIddSolo's
    # `IDD solo`, and CaptureStop's `capture thread left in its acquire`.
    # ITS RISK RUNS THE OTHER WAY from the tag arm: a function that legitimately gains a SECOND log
    # line has it joined to the first and reported as rot. On the 24 gradeable reports this arm
    # never fired at all, so its false-positive rate is UNMEASURED, not zero - which is why every
    # row carries `how` and the summary prints which arm found it, so a reader never mistakes a
    # same-function guess for a tag match.
    for _sn in new:   # GUARD:staletext DEFECT: for _sn in []:
        _ni = sig_identity(_sn.get("key") or "")
        if not _ni:
            continue
        _hits, _how = [], "tag"
        if _joinable(_ni):
            _hits = [_b for _b in _by_identity.get(_ni, [])
                     if _b != _sn.get("key") and _b not in _matched_decls]
        if not _hits and _ni[3] is None and not _ni[4]:
            _fk = [_b for _b in (_by_func.get((_ni[0], _ni[1], _ni[2])) or [])
                   if _b not in _matched_decls]
            if len(_fk) == 1 and _fk[0] != _sn.get("key") \
                    and len(_by_func.get((_ni[0], _ni[1], _ni[2])) or []) == 1:
                _hits, _how = list(_fk), "unique-function"
        for _bk in _hits:
            _bent = _bsigs.get(_bk) or {}
            stale_text.append({"seen": _sn["key"], "declared": _bk, "tag": _ni[3], "how": _how,
                               "function": _ni[2], "level": _ni[1], "fields": list(_ni[4]),
                               "declared_status": _bent.get("status"),
                               "declared_max_per_boot": _bent.get("max_per_boot"),
                               "count": _sn.get("count"), "max_per_boot": _sn.get("max_per_boot")})
    # COVERAGE IS REPORTED EVERY RUN, because zero coverage reads exactly like zero rot and that is
    # how a detector becomes decoration without anyone noticing. The predicate above is now a
    # property of each declaration, so it cannot be ended by an edit elsewhere - but a baseline
    # whose declarations all lose their tags or fields would still silence this, and nothing else
    # would say so. A silent fallback is an anomaly, not a pass.
    _uf = [_fk for _fk, _ks in _by_func.items() if len(_ks) == 1
           and not _joinable(sig_identity(_ks[0]))]
    stale_text_index = {"families": sorted(set(_i[0] for _i in _by_identity)),
                        "identities": len(_by_identity),
                        "collisions": sum(1 for _ks in _by_identity.values() if len(_ks) > 1),
                        "unique_function_keys": len(_uf),
                        "declarations": len(_bsigs)}
    return {"new": new, "rose": rose, "known": known, "unsettled": unsettled, "expected": expected, "out_of_context": out_of_context,
            "prior_build": prior_build, "breaches": breaches, "thresholds": thr, "stale_level": stale_level,
            "stale_text": stale_text, "stale_text_index": stale_text_index}


# ----------------------------------------------------------------------------------------------- Jev
def breach_evidence(b, st, metrics):
    name = b["metric"]
    out = []
    if name in ("agent_instances_per_shutdown", "agent_relaunches_at_shutdown", "agent_deaths_at_shutdown", "vchan_setups_per_shutdown"):
        for w in st["windows"]:
            out.append("shutdown %s: markers=%s" % (w["label"], " | ".join(w["markers"])[:300]))
            out.append("  instances alive: %s" % ", ".join("pid %s [%s..%s end=%s code=%s]" % (i["pid"], fmt_ts(i["start"]), fmt_ts(i["end"]), i["end_kind"], i["exit_code"]) for i in w["instances"]))
            for l in w["launches"]:
                out.append("  launch%s: %s" % (" (RELAUNCH - something of ours had already ended in this window)"
                                               if l in w["relaunches"] else " (the boot's own - nothing of ours had ended yet)", l.raw[:200]))
            for d in w["deaths"]:
                out.append("  death: " + d["line"].raw[:220])
            for l in w["announces"]:
                out.append("  vchan announce: " + l.raw[:160])
    elif name in ("errors_during_requested_stop", "requested_stop_nonzero_exit"):
        for i in st["instances"]:
            if i["stop"]:
                out.append("pid %s requested stop: %s -> %s" % (i["pid"], (i["stop"]["asked_line"] or "")[:200], (i["stop"]["gone_line"] or "no 'is gone' line")[:200]))
                for l in i["errors_during_stop"]:
                    out.append("  ERROR during the stop: " + l.raw[:220])
    elif name in ("candidate_build_absent",):
        # The evidence is not a line list - the point is WHICH versions the capture does declare,
        # since that is what tells the reader whether the pull is incomplete or the install failed.
        for s_ in (metrics.get("candidate_build_absent_detail") or []):
            out.append(str(s_)[:300])
    elif name in ("signatures_unclassified",):
        # The three classes are declared in the baseline; these matched none of them and are ERROR or
        # WARNING, so they are ALERTs. Printed in full, because the next reader has to decide which
        # class each belongs in - that decision is the whole point of the gate.
        for _k in (metrics.get("signatures_unclassified_keys") or []):
            out.append("undeclared E/W signature: " + str(_k)[:300])
    elif name in ("agent_unrequested_deaths", "watchdog_fast_death_backoffs", "death_events", "death_record_mismatch"):
        for d in st["deaths"]:
            out.append("death: " + d["line"].raw[:220])
        for l in st["fastdeath"]:
            out.append("backoff: " + l.raw[:220])
        for e in st["ev_deaths"]:
            out.append("event: " + e["line"].raw[:220])
    elif name in ("vchan_announce_without_connect", "vchan_reconnects", "handshake_refusals", "helper_deaths", "helper_relaunches", "agent_ends_unrecorded", "agent_instances_per_boot"):
        for i in st["instances"]:
            out.append("pid %s boot=%s [%s..%s] announces=%s connects=%s helpers=%s helper_deaths=%s end=%s code=%s fi_build=%s" % (
                i["pid"], i["boot"], fmt_ts(i["start"]), fmt_ts(i["end"]), i["announces"], i["connects"], dict(i["helper_launches"]), i["helper_deaths"], i["end_kind"], i["exit_code"], i.get("fi_build")))
    elif name in ("broker_deaths", "broker_hangs", "fi_detection_missing", "fi_context_unproven", "closed_defect_recurrence"):
        c = st["context"]
        out.append("context: fault_injection=%s declared=%s (%s) unproven=%s" % (c["fault_injection"], c["declared"], c["declared_source"], c["unproven"]))
        for s_ in c["sources"]:
            out.append("  evidence: " + s_)
        for r in c["records"]:
            for ch in r["checks"]:
                out.append("  M8 record pid %s suspended %s..%s: %s" % (r["pid"], fmt_ts(r["t_suspend"]), fmt_ts(r["t_resume"]), ch))
        for i in st["instances"]:
            for e in i.get("broker_events", []):
                if e["kind"] in ("HUNG", "DIED", "REAP", "BACK"):
                    out.append("  pid %s %s %s fi=%s%s: %s" % (i["pid"], e["kind"], fmt_ts(e["ts"]), e["fi"], (" (joined to M8 record pid %s)" % e["record"]["pid"]) if e.get("record") else "", e["line"].raw[:160]))
    # THE LINES THE METRIC WAS COUNTED FROM. This used to read `if "lines" in b`, testing a key no
    # producer ever set, so every metric without an arm above reached the judge with evidence: [].
    out.extend((st.get("metric_lines") or {}).get(name) or [])
    if "lines" in b:            # kept: a caller MAY attach lines directly
        out.extend(b["lines"])
    # A FALLBACK FIRING IS AN ANOMALY, SO IT SAYS SO. A breach with no evidence is not a quiet
    # degradation - it is a judge deciding on a metric name and a number, which is how a P1 gets
    # waved through. Naming it in the evidence makes the gap visible to the judge AND to the reader.
    if not out:
        out.append("NO EVIDENCE WAS ATTACHED FOR %s: this metric has no arm in breach_evidence and "
                   "no line list was threaded for it, so the judgement below rests on the metric "
                   "name and the count alone. That is a defect in the sweep, not a clean result."
                   % name)
    return out[:40]


def build_jev_items(cmp, st, metrics, files, since):
    items = []
    n = 0
    for b in cmp["breaches"]:
        n += 1
        items.append({"id": "b%02d_%s" % (n, re.sub(r"[^a-z0-9_]", "_", b["metric"])), "kind": "breach", "metric": b["metric"], "value": b["value"], "max": b["max"],
                      "why": b["why"], "evidence": breach_evidence(b, st, metrics)})
    order = {"E": 0, "W": 1, "I": 2, "D": 3, "V": 3}
    for s in sorted(cmp["new"], key=lambda s: (order.get(s["level"], 9), -s["count"], s["key"])):
        n += 1
        items.append({"id": "n%02d" % n, "kind": "new", "sig": s})
    for s in sorted(cmp["rose"], key=lambda s: (order.get(s["level"], 9), -s["count"], s["key"])):
        n += 1
        items.append({"id": "r%02d" % n, "kind": "rose", "sig": s})
    for s in sorted(cmp["out_of_context"], key=lambda s: (order.get(s["level"], 9), -s["count_nonfi"], s["key"])):
        n += 1
        items.append({"id": "c%02d" % n, "kind": "context", "sig": s})
    return items


def sig_facts(s, st):
    l = s["line"]
    facts = []
    for w in st["windows"]:
        if l.ts and w["start"] - dt.timedelta(seconds=2) <= l.ts <= w["end"]:
            facts.append("first occurrence falls INSIDE shutdown window %s" % w["label"])
    for i in st["instances"]:
        if i["stop"] and l.ts and l.file == i["file"] and i["stop"]["asked"] <= l.ts <= (i["stop"]["gone"] or i["stop"]["asked"]) + dt.timedelta(milliseconds=500):
            facts.append("logged by pid %s DURING ITS REQUESTED STOP (watchdog asked %s, gone %s, exit code %s)" % (i["pid"], fmt_ts(i["stop"]["asked"]), fmt_ts(i["stop"]["gone"]), i["stop"]["code"]))
        if i["death"] and l.file == i["file"] and l.ts and (i["death"]["ts"] - l.ts).total_seconds() <= 3:
            facts.append("pid %s DIED %s (code %s) within 3 s after this line" % (i["pid"], fmt_ts(i["death"]["ts"]), i["death"]["code"]))
    if l.family in ("agent", "watchdog", "qrexec", "qubesdb", "winutils") and l.level == "E" and STALE_ERR_RE.search(l.msg):
        facts.append("the error code is 0x0 (ERROR_SUCCESS) on an ERROR line: a stale GetLastError")
    c = st["context"]
    if s.get("count_fi") or s.get("count_nonfi"):
        facts.append("fault-injection context: %d of %d occurrences carry evidence of an injection (QGAFAULT-INIT banner in the instance, or an M8 record joined by pid+time); capture context fault_injection=%s declared=%s" % (
            s["count_fi"], s["count"], c["fault_injection"], c["declared"]))
    return facts


def jev_state_text(items, meta, boots, st, metrics, label, since):
    out = [OWNER_PREMISES, "CAPTURE: label=%s since=%s files=%d boots=%d shutdown_windows=%d agent_instances=%d" % (
        label, fmt_ts(since) if since else "all", len(st["agents"]) + len(st["watchdogs"]), len(boots), len(st["windows"]), len(st["instances"]))]
    for w in st["windows"]:
        out.append("  shutdown %s: instances=%s relaunches=%d deaths=%d vchan_announces=%d requested_stops=%s" % (
            w["label"], [i["pid"] for i in w["instances"]], len(w["relaunches"]), len(w["deaths"]), len(w["announces"]),
            ["pid %s exit %s" % (i["pid"], i["stop"]["code"]) for i in w["stops"]]))
    out.append("METRICS: " + json.dumps({k: v for k, v in metrics.items() if k != "deaths_by_exit_code"}, sort_keys=True) + " deaths_by_exit_code=" + json.dumps(metrics.get("deaths_by_exit_code")))
    out.append("")
    for it in items:
        out.append("=== ITEM %s (%s) ===" % (it["id"], it["kind"]))
        if it["kind"] == "breach":
            out.append("metric %s = %s, threshold max %s. Rule: %s" % (it["metric"], it["value"], it["max"], it["why"]))
            out.append("Question: does this breach indicate a DEFECT in our components or their supervision, or is it EXPECTED in this capture (e.g. a harness-driven agent restart), NOISE, or undecidable?")
            out.extend("  " + e for e in it["evidence"])
        else:
            s = it["sig"]
            out.append("family=%s level=%s signature=%s" % (s["family"], s["level"], s["key"]))
            out.append("count=%d per_boot=%s files=%d first=%s last=%s" % (s["count"], dict(s["per_boot"]), len(s["files"]), fmt_ts(s["first_ts"]), fmt_ts(s["last_ts"])))
            if it["kind"] == "rose":
                out.append("ROSE: baseline max_per_boot=%s (rise limit %s), observed max per boot=%s; baseline status=%s reason=%s" % (
                    (s["baseline"] or {}).get("max_per_boot"), s.get("rise_limit"), s["max_per_boot"], (s["baseline"] or {}).get("status"), (s["baseline"] or {}).get("reason", "")[:160]))
                out.append("Question: does this RISE in count indicate a defect, or is the higher count expected / noise here?")
            elif it["kind"] == "context":
                out.append("OUT OF CONTEXT: the baseline expects this signature ONLY under fault injection (%s); %d of its %d occurrences have NO evidence of an injection - no QGAFAULT-INIT banner in that agent instance, no M8 suspend record joining them by pid and time. Under the premises an unexcused broker hang/death is a real one." % (
                    (s["baseline"] or {}).get("reason", "")[:160], s["count_nonfi"], s["count"]))
                _nf = s.get("nonfi_cur_line") or s.get("nonfi_line")
                if _nf is not None:
                    out.append("  first unexcused occurrence: " + _nf.raw[:300])
                out.append("Question: is this a DEFECT (a real hang/death outside any injection), EXPECTED, NOISE, or undecidable?")
            else:
                out.append("Question: is this NEW signature (never in the baseline) a DEFECT, EXPECTED behaviour, NOISE, or undecidable from this evidence?")
            for f in sig_facts(s, st):
                out.append("  fact: " + f)
            for e in s["examples"]:
                out.append("  example: " + e)
            for c in (s["ctx"] or [])[:4]:
                out.append("  context: " + c)
        out.append("")
    return "\n".join(out)


def jev_rubric(items):
    q = {}
    for it in items:
        if it["kind"] == "breach":
            judge = "Item %s: metric %s breached its threshold (%s > %s). From the state under 'ITEM %s' only: does this indicate a defect, or is it expected, noise, or undecidable?" % (it["id"], it["metric"], it["value"], it["max"], it["id"])
        elif it["kind"] == "rose":
            judge = "Item %s: a known signature's per-boot count ROSE above its baseline ceiling. From the state under 'ITEM %s' only: does the rise indicate a defect, or is it expected, noise, or undecidable?" % (it["id"], it["id"])
        elif it["kind"] == "context":
            judge = "Item %s: a signature the baseline expects ONLY under fault injection was seen OUTSIDE any evidenced injection. From the state under 'ITEM %s' only, and against the PREMISES: a defect, expected, noise, or undecidable?" % (it["id"], it["id"])
        else:
            judge = "Item %s: a NEW log signature not in the baseline. From the state under 'ITEM %s' only, and against the PREMISES: is it a defect, expected behaviour, noise, or undecidable?" % (it["id"], it["id"])
        q[it["id"]] = {"type": "choice", "instructions": {"judge": judge},
                       "criteria": {"defect": "evidence of misbehaviour in our components or their supervision, or a log line that misstates what happened (e.g. an ERROR with a stale error code on a requested stop)",
                                    "expected": "designed, correct behaviour in this context; a correct record of something that happened",
                                    "noise": "carries no information about the guest's health",
                                    "insufficient-evidence": "the facts given cannot settle it"}}
    return {"questions": q}


def run_jev(items, state_fn, workdir, jev_cmd, chunk, wire_log):
    """One call per run when the items fit; past `chunk` questions the items are split, and each call carries ONLY its
    own items' state (the premises and the capture summary are repeated). A call the instrument refuses for size
    (HTTP 400 max_tokens_exceeded) is split in two and retried - deterministic, bounded, and still the judge's own
    answer; any other instrument failure ends the run INCOMPLETE. Returns (answers, calls, rc, incomplete_reason)."""
    os.makedirs(workdir, exist_ok=True)
    answers = {}
    calls = []
    queue = [items[i:i + chunk] for i in range(0, len(items), chunk)]
    while queue:
        part = queue.pop(0)
        n = len(calls) + 1
        rubric = jev_rubric(part)
        rp = os.path.join(workdir, "jev-rubric-%d.json" % n)
        sp = os.path.join(workdir, "jev-state-%d.txt" % n)
        ap = os.path.join(workdir, "jev-answers-%d.json" % n)
        with open(rp, "w", encoding="utf-8") as f:
            json.dump(rubric, f, indent=1)
        with open(sp, "w", encoding="utf-8") as f:
            f.write(state_fn(part))
        cmd = jev_cmd + [rp, sp, "--out", ap]
        env = dict(os.environ)
        if wire_log:
            env["JEV_WIRE_LOG"] = wire_log
        t0 = time.time()
        try:
            p = subprocess.run(cmd, capture_output=True, text=True, timeout=900, env=env)
            rc, out = p.returncode, (p.stdout + p.stderr)[-4000:]
        except Exception as e:   # the instrument did not run
            rc, out = 2, "%s: %s" % (type(e).__name__, e)
        calls.append({"rubric": rp, "state": sp, "answers": ap, "questions": len(part), "rc": rc, "seconds": round(time.time() - t0, 1), "tail": out[-1500:]})
        if rc != 0:
            if "max_tokens_exceeded" in out and len(part) > 1:
                half = len(part) // 2
                queue[0:0] = [part[:half], part[half:]]
                calls[-1]["split"] = True
                continue
            return answers, calls, rc, "jev.py exited %s on call %d (%d questions): %s" % (rc, len(calls), len(part), out.strip().splitlines()[-1] if out.strip() else "no output")
        try:
            with open(ap, encoding="utf-8") as f:
                a = json.load(f).get("answers", {})
        except (OSError, ValueError) as e:
            return answers, calls, 2, "jev answers unreadable: %s" % e
        for it in part:
            if it["id"] not in a:
                return answers, calls, 2, "no answer for %s" % it["id"]
            answers[it["id"]] = a[it["id"]]
    return answers, calls, 0, None


# ----------------------------------------------------------------------------------------------- report
def sig_json(s, with_examples=True):
    d = {"key": s["key"], "family": s["family"], "level": s["level"], "count": s["count"], "max_per_boot": s.get("max_per_boot"),
         # SORT BY THE STRING, because a boot key can be an int (a clustered boot) or a str ('?' for a line whose boot
         # could not be attributed) and Python will not order those against each other: measured 2026-10-07, the
         # analyzer CRASHED on a real capture ("'<' not supported between instances of 'int' and 'str'") after the
         # boot-attribution change, and the rig wrapper then reported FINDINGS for a run that had produced no report
         # at all. (# GUARD:bootkeysort)
         "per_boot": {str(k): v for k, v in sorted(s["per_boot"].items(), key=lambda kv: str(kv[0]))}, "files": sorted(s["files"]),
         "first": fmt_ts(s["first_ts"]), "last": fmt_ts(s["last_ts"]), "baseline": s.get("baseline"), "match": s.get("match"),
         "count_fi": s.get("count_fi", 0), "count_nonfi": s.get("count_nonfi", 0),
         "count_prior": s.get("count_prior", 0), "count_cur": s.get("count_cur", 0)}
    if "rise_limit" in s:
        d["rise_limit"] = s["rise_limit"]
    if with_examples:
        d["examples"] = s["examples"]
        d["context"] = s.get("ctx")
    if "jev" in s:
        d["jev"] = s["jev"]
    return d


def write_summary(rep, path):
    L = []
    h = rep["header"]
    L.append("LOG SWEEP %s  status=%s rc=%d  since=%s  files=%d lines=%d boots=%d shutdowns=%d agent_instances=%d  (report %s)" % (
        h["label"], rep["status"], rep["rc"], h["since"] or "all", h["files"], h["lines"], h["boots"], h["shutdowns"], h["agent_instances"], h["generated"]))
    # THE LOG DIRECTORY AS IT ACTUALLY IS, independent of what the collector pulled. This is the
    # volume measurement that nothing reported, so "386 files, 368 of them one module's" had to be
    # counted by hand once and was then unavailable to every later run.
    inv = rep["header"].get("inventory")
    if inv:
        try:
            nf, nl, nb = int(inv.get("files", 0)), int(inv.get("lines", 0)), int(inv.get("bytes", 0))
            other = inv.get("otherfiles")
            L.append("LOGDIR INVENTORY: %d files, %d lines, %.1f MiB across %s module(s)%s%s" % (
                nf, nl, nb / 1048576.0, inv.get("modules", "?"),
                ("   + %s non-.log file(s)" % other) if other not in (None, "0") else "",
                "" if inv.get("direxists") == "1" else "   -- THE LOG DIRECTORY DOES NOT EXIST"))
            # RANKED BY LINES, not by file count: one file per module per day flattens the counts to
            # about one each, so ranking by files would show nothing and hide whichever module is
            # actually producing the volume.
            worst = sorted(rep["header"].get("invmodules") or [], key=lambda m: -int(m.get("lines", 0)))[:5]
            for m in worst:
                nm = b64dec_path(m.get("nameb64", "")) or "?"
                unread = int(m.get("unreadable", 0))
                L.append("  %-24s %4s file(s) %9s line(s)%s" % (
                    nm[:24], m.get("files", "?"), m.get("lines", "?"),
                    "   %d UNREADABLE - counted as missing, never as empty" % unread if unread else ""))
        except (TypeError, ValueError):
            L.append("LOGDIR INVENTORY: present but unparseable - %r" % (inv,))
    else:
        L.append("LOGDIR INVENTORY: absent - this stream predates the inventory, so the file and line "
                 "volume for this run is NOT KNOWN (missing data, not zero)")
    acc = rep.get("accounting")
    if acc is None:
        L.append("ACCOUNTED: not computed - this stream carries no accounting listing (LSW ACCT), so "
                 "nothing here says whether every file and line in the log directory was accounted for")
    else:
        _kinds = Counter(p[0] for p in rep["data_problems"] if p[0] in ACCT_PROBLEMS)
        _pred = [r for r in acc["rows"] if r.get("stray") == "predecessor"]
        L.append("ACCOUNTED: %d of %d file(s) (docs/ADR-logging.md item 7)%s%s" % (
            acc["accounted"], acc["files"],
            ("; not: " + ", ".join("%s %d" % kv for kv in sorted(_kinds.items()))) if _kinds else "",
            ("; %d old-path file(s) last written before the install anchor, by the predecessor: %s"
             % (len(_pred), ", ".join(r["path"] for r in _pred))) if _pred else ""))
    # WHAT THE WINDOW EXCLUDED, from the filter's own count. The inventory above and the files=N in
    # the header count DIFFERENT populations (non-recursive *.log vs recursive .log/.txt/.json/.old,
    # windowed), so their difference was never a number anyone should have subtracted - and in
    # campaign 1025-0050 it was subtracted by hand anyway. This line is the one the filter can
    # actually account for.
    drp = rep["header"].get("dropped")
    if drp:
        _nm = _dropped_names(drp)
        _shown = _nm[:8]
        # SAY WHAT IS NOT SHOWN. n is truthful; the names are a sample twice over (the collector
        # records at most 40, this line prints 8), and printing 8 beside "excluded 165" with no
        # note reads as the full set - it misled the author of this very code on 2026-10-25.
        _tail = ""
        if drp.get("n") not in (None, "", "0"):
            _tail = "  -- " + ", ".join(_shown)
            _more = len(_nm) - len(_shown)
            if _more > 0:
                _tail += ", and %d more recorded" % _more
            if drp.get("capped") not in (None, "", "0"):
                _tail += " (+%s not recorded: the collector samples 40)" % drp.get("capped")
        L.append("WINDOW FILTER: examined %s file(s), kept %s, excluded %s as older than the window%s" % (
            drp.get("seen", "?"), drp.get("kept", "?"), drp.get("n", "?"), _tail))
        # ONE NUMBER THAT NO CAP CAN SHORTEN. The newest dropped stamp settles whether anything
        # written during this run was excluded, however many files there were - and the filter's
        # own predicate is LastWriteTimeUtc < since, so it MUST be older. If it is not, a file from
        # this run was dropped or the two stamps are not on the same clock, and that is reported
        # instead of a reassuring exclusion count.
        # newestdropped, NOT newest: `newest` in this file is a MODULE'S newest build, and
        # attributor-unique-selftest.sh keeps a bounded inventory of every function that
        # reads it. A second meaning for that field name put write_summary in that
        # inventory as a seventh attributor - measured, the gate went red 2026-10-25.
        _newest = drp.get("newestdropped")
        if drp.get("n") not in (None, "", "0") and not _newest:
            # MISSING DATA, NOT A CLEAN BILL. A collector predating newestdropped= cannot answer "was
            # anything from THIS run excluded?", and saying nothing makes it read identical to a
            # capture that proved the exclusions were all old - the very silent truncation this
            # accounting exists to end.
            L.append("WINDOW FILTER: this capture's collector reports no newest-excluded stamp, so "
                     "whether any of the %s excluded file(s) was written during this run CANNOT be "
                     "answered from it - re-collect with a current collector to settle it"
                     % drp.get("n"))
        if _newest and _newest != "none":
            # REPORT ONLY. The problem itself is raised in cmd_analyze beside windowunusable, where
            # the collector's own `since` and the problems list are in scope; this function has
            # neither, and writing it here raised NameError on every capture carrying a newest=.
            _since = rep["header"].get("collector_since") or rep["header"].get("since")
            _n = parse_iso(_newest.rstrip("Z"))
            _s = parse_iso((_since or "").rstrip("Z")) if _since else None
            if _n is not None and _s is not None and _n >= _s:
                L.append("WINDOW FILTER: newest excluded stamp %s is AT OR AFTER the window start %s "
                         "- the filter's own predicate forbids that; see the data problem"
                         % (_newest, _since))
            else:
                L.append("WINDOW FILTER: newest excluded stamp %s, window starts %s - nothing "
                         "written during this run was excluded" % (_newest, _since or "?"))
    else:
        L.append("WINDOW FILTER: this stream predates the drop accounting, so what the --since window "
                 "excluded is NOT KNOWN (missing data, not zero)")
    c = rep["context"]
    L.append("CONTEXT: fault_injection=%s declared=%s%s records=%d%s" % (
        str(c["fault_injection"]).lower(), str(c["declared"]).lower(), (" (%s)" % c["declared_source"]) if c["declared"] else "", len(c["records"]),
        "  UNPROVEN: declared but no banner and no record - nothing excused" if c["unproven"] else ""))
    gc = c.get("guest_clock")
    if gc:
        # the wrapper's measurement BEFORE it synced the guest (log-sweep.sh step 1b). A guest still hours off at
        # collect time, with the product's own clock-sync task present, is a finding about the product; the
        # clockskew data problem is about the sync not taking, this line is about what it had to correct.
        sk = gc.get("presync_skew_s")
        L.append("CLOCK: pre-sync skew %s (guest %s, host %s); post-sync guest %s" % (
            ("%+d s" % sk) if isinstance(sk, (int, float)) else "unmeasured", gc.get("presync_guest_utc"), gc.get("presync_host_utc"),
            gc.get("postsync_guest_utc") or "no answer"))
    for s_ in c["sources"]:
        L.append("  evidence: " + s_[:200])
    for r in c["records"]:
        for ch in r["checks"]:
            L.append("  M8 pid %s %s..%s: %s" % (r["pid"], r["t_suspend"], r["t_resume"], ch))
    if h.get("clock_phase_note"):
        L.append("CLOCK PHASE: %s" % h["clock_phase_note"])
    for _k, _n, _w in rep.get("data_placeholders", []):
        L.append("EXPECTED-EMPTY  %s: %s" % (_n, _w))
    if rep["data_problems"]:
        L.append("DATA (%d) - the sweep is not complete; missing data FAILS:" % len(rep["data_problems"]))
        for p in rep["data_problems"]:
            L.append("  %-10s %s: %s" % p)
    # THE SWEEP EXCLUSION, STATED BEFORE EVERYTHING IT SCOPES. Every count, breach and signature
    # class below is about the build under test only, because these lines were taken out of the
    # graded view at ingestion - so a reader is told what was removed and why BEFORE reading a
    # single number that depends on it. A line here is never silence: the figure is always printed,
    # including the zero, and the no-exclusion case prints the reason it did not apply.
    _sx = (rep.get("metrics") or {}).get("sweep_excluded_lines")
    _sxd = (rep.get("metrics") or {}).get("sweep_excluded_detail") or []
    if _sx is not None:
        _sxw = (rep.get("metrics") or {}).get("sweep_excluded_before_window")
        L.append("SWEEP EXCLUSION: %d line(s) written by a build this capture shows was SUPERSEDED, "
                 "and %s line(s) from BEFORE this run's window - a per-day log is appended to, so a "
                 "previous campaign's lines sit in the same file under the same build. Both are out "
                 "of the graded view; kept, not deleted, and still counted in *_prior_build below."
                 % (_sx, ("%d" % _sxw) if _sxw is not None else
                    "NO (the window was not applied - see the detail below; a previous run's lines "
                    "may still be graded)"))
        for _d in _sxd[:12]:
            L.append("  %s" % str(_d)[:200])
        if len(_sxd) > 12:
            L.append("  ... and %d more (full list in report.json metrics.sweep_excluded_detail)" % (len(_sxd) - 12))
    br = rep["breaches"]
    L.append("BREACHES (%d; P1 %d):" % (len(br), len([b for b in br if b.get("severity") == "P1"])))
    for b in br:
        j = b.get("jev")
        L.append("  [%s] %s = %s (max %s)  %s  Jev: %s" % (b.get("severity", "P2"), b["metric"], b["value"], b["max"], b["why"], "%s %.2f" % (j["choice"], j["confidence"]) if j else "not judged"))
        # THE OFFENDING LINES, FOR THE READER. A count with no lines is not something anyone can act
        # on; this section is the first thing read after a failed campaign. Capped, because a breach
        # of 400 would otherwise bury the rest of the summary - and the cap says what it hid.
        _ev = b.get("evidence") or []
        for _l in _ev[:12]:
            L.append("        %s" % str(_l)[:200])
        if len(_ev) > 12:
            L.append("        ... and %d more (full list in report.json breaches[].evidence)" % (len(_ev) - 12))
    ooc = rep["out_of_context"]
    if ooc:
        L.append("OUT OF CONTEXT (%d) - expected only under fault injection, seen without evidence of one:" % len(ooc))
        for s in ooc:
            j = s.get("jev")
            L.append("  %s %-10s x%-4d (unexcused %d) %s  Jev: %s" % (s["level"], s["family"], s["count"], s["count_nonfi"], s["key"][:120], "%s %.2f" % (j["choice"], j["confidence"]) if j else "not judged"))
    # BEFORE THE NEW SIGNATURES, because some of them are not new. A line whose text is declared at
    # a different level is an orphaned declaration, and reading it as a fresh signature is how one
    # unchanged log line failed three cells of a campaign and then sat in the register for three
    # days as a decision the owner owed (SWEEPGATEVERDICTUNSTABLE).
    _sl = rep.get("stale_level") or []
    if _sl:
        L.append("STALE DECLARATIONS (%d) - declared at one level, emitted at another, so the declaration" % len(_sl))
        L.append("  matched nothing and the line below was judged as if it were new. REFRESH THE BASELINE:")
        for d in _sl:
            L.append("  seen %s x%s  declared %s as '%s'" % (d.get("seen_level"), d.get("count"),
                                                             d.get("declared_level"), d.get("declared_status")))
            L.append("    %s" % (d.get("seen") or "")[:150])
    # The REWORD half, in the same place and for the same reason: a line listed below as new may
    # not be new at all. This one names the declaration it should have matched AND what that
    # declaration allows, because the first question a reader asks is whether the line would have
    # been within bounds - for the cell this was built from, it was (x1 against max_per_boot 1).
    _st = rep.get("stale_text") or []
    if _st:
        L.append("STALE DECLARATIONS BY REWORD (%d) - same family, level, function, tag and fields;" % len(_st))
        L.append("  only the PROSE differs, so the declaration matched nothing and the line below was")
        L.append("  judged as if it were new. REFRESH THE BASELINE (or re-anchor it as a pattern):")
        for d in _st:
            # SAY WHICH ARM FOUND IT. `tag` is a match on family/level/function/tag/fields;
            # `unique-function` is a weaker guess - same function, and only one declaration exists
            # for it - whose false-positive rate is unmeasured, because a function that legitimately
            # gains a second line reports here too. A reader must not read the two the same way.
            L.append("  [%s] %s/%s %s x%s (max/boot %s)  declared '%s', allows max/boot %s" % (
                d.get("how") or "tag", d.get("function"), d.get("tag") or "-", d.get("level"),
                d.get("count"), d.get("max_per_boot"), d.get("declared_status"),
                d.get("declared_max_per_boot")))
            L.append("    seen     %s" % (d.get("seen") or "")[:150])
            L.append("    declared %s" % (d.get("declared") or "")[:150])
    _sti = rep.get("stale_text_index") or {}
    if _sti and not _sti.get("identities") and not _sti.get("unique_function_keys"):
        L.append("REWORD DETECTOR COVERS NOTHING - %d declaration(s), qualifying families %s, 0"
                 % (_sti.get("declarations") or 0, _sti.get("families") or []))
        L.append("  identities and 0 unique-function keys. A reworded declaration CANNOT be detected")
        L.append("  in this run. This is not a clean result: a declaration is keyable with a QGA tag,")
        L.append("  a tag plus an interpolated field, or a function declared exactly once - a baseline")
        L.append("  carrying none of those leaves this blind.")
    new = rep["new"]
    jc = Counter((s.get("jev") or {}).get("choice", "unjudged") for s in new)
    L.append("NEW SIGNATURES (%d; Jev: %s):" % (len(new), ", ".join("%s %d" % kv for kv in sorted(jc.items())) or "-"))
    for s in new:
        j = s.get("jev")
        L.append("  %s %-10s x%-4d %s  Jev: %s" % (s["level"], s["family"], s["count"], s["key"][:150], "%s %.2f" % (j["choice"], j["confidence"]) if j else "not judged"))
    if rep.get("prior_build"):
        L.append("PRIOR BUILD (%d) - every occurrence in this window was the build the upgrade REPLACED;" % len(rep["prior_build"]))
        L.append("  the build under test did not emit these, which is not the same as not having them:")
        for s in rep["prior_build"]:
            L.append("  %s %-10s x%-4d %s  [would have been: %s]" % (s["level"], s["family"], s["count"], s["key"][:120],
                                                                     (s["baseline"] or {}).get("status", "NEW")))
    L.append("ROSE (%d):" % len(rep["rose"]))
    for s in rep["rose"]:
        j = s.get("jev")
        L.append("  %s %-10s max/boot %s (baseline %s, limit %s) %s  Jev: %s" % (s["level"], s["family"], s["max_per_boot"], (s["baseline"] or {}).get("max_per_boot"), s.get("rise_limit"), s["key"][:120], "%s %.2f" % (j["choice"], j["confidence"]) if j else "not judged"))
    L.append("KNOWN-DEFECT PRESENT (%d):" % len(rep["known_defects_present"]))
    for s in rep["known_defects_present"]:
        L.append("  %s %-10s x%-4d %s  [%s]" % (s["level"], s["family"], s["count"], s["key"][:130], (s["baseline"] or {}).get("issue", "?")))
    if rep["unsettled_present"]:
        L.append("UNSETTLED IN BASELINE, PRESENT (%d) - a human decision is owed:" % len(rep["unsettled_present"]))
        for s in rep["unsettled_present"]:
            L.append("  %s %-10s x%-4d %s" % (s["level"], s["family"], s["count"], s["key"][:140]))
    m = rep["metrics"]
    L.append("METRICS: " + " ".join("%s=%s" % (k, v) for k, v in sorted(m.items()) if k != "deaths_by_exit_code") + " deaths_by_exit_code=%s" % json.dumps(m.get("deaths_by_exit_code")))
    j = rep["jev"]
    L.append("JEV: calls=%d (%d split for size) questions=%d rc=%s %s wire=%s" % (len(j["calls"]), len([c for c in j["calls"] if c.get("split")]), j["questions"], j["rc"],
                                                                                ("- " + j["incomplete_reason"]) if j.get("incomplete_reason") else "", j["wire_log"]))
    text = "\n".join(L) + "\n"
    if path:
        with open(path, "w", encoding="utf-8") as f:
            f.write(text)
    return text


# ----------------------------------------------------------------------------------------------- analyze
def cmd_analyze(a):
    since = parse_iso(a.since) if a.since else None
    baseline = {"signatures": {}, "patterns": [], "thresholds": {}}
    if a.baseline and a.baseline != "none":
        with open(a.baseline, encoding="utf-8") as f:
            baseline = json.load(f)
    meta, files, problems, placeholders = load_logs(a.logsdir)
    # --since and --host-utc are UTC (the wrapper's contract); the guest's logs and event records are in GUEST LOCAL
    # time. The collector reports the offset (tz=+hh:mm); both instants are shifted by it here, never assumed.
    guest_tz = None
    m = re.match(r"^([+-])(\d\d):(\d\d)$", ((meta or {}).get("begin") or {}).get("tz") or "")
    if m:
        guest_tz = dt.timedelta(hours=int(m.group(2)), minutes=int(m.group(3))) * (1 if m.group(1) == "+" else -1)
    if since is not None and guest_tz is not None:
        since = since + guest_tz
    # A --since WINDOW IS ONLY AS GOOD AS THE GUEST'S CLOCK. The window arrives in UTC and the logs
    # are in guest-local time, converted above with the offset the collector reports - but if the
    # guest's clock itself is wrong, no conversion saves it. MEASURED 2026-10-08 on win11r-logvol:
    # the collector reported tz=+00:00 with now=nowutc=09:50:36 while the host's UTC was 06:50, so
    # the guest believed UTC was three hours later than it was, every line looked three hours newer
    # than the window, and a quiet boot's sweep silently admitted the two shutdown errors from the
    # previous run and the one before it. That is a DATA problem - the sweep is not complete - and
    # never something to absorb, because the direction of the error makes a clean run look dirty and
    # a declared fault-injection window cover lines it never caused.
    # TWO CLOCKS, RECORDED AT THE SAME MOMENT. "now at analyze time" is not the second clock: a
    # corpus analysed hours or days later would read as a huge skew, which is exactly what happened
    # to this suite's own fixtures on the first attempt. The wrapper records the HOST's UTC when it
    # runs the collector and passes it here; with no --host-utc there is no second clock and nothing
    # is claimed either way.
    if a.host_utc and meta and (meta.get("begin") or {}).get("nowutc"):
        guest_now = parse_iso((meta["begin"]["nowutc"] or "").rstrip("Z"))
        host_now = parse_iso(a.host_utc.rstrip("Z"))
        if guest_now is not None and host_now is not None:
            skew = (guest_now - host_now).total_seconds()
            if abs(skew) > CLOCK_SKEW_TOLERANCE_S:
                problems.append(("clockskew", a.logsdir,
                    "the guest's clock is %+.0f s from the host's at collection time (guest said %s, tz %s; "
                    "host said %s) - no --since window can be trusted, so every count may include lines from "
                    "outside it" % (skew, meta["begin"]["nowutc"], (meta["begin"] or {}).get("tz"), a.host_utc)))
    # THE WINDOW AGAINST THE CLOCK THAT APPLIES IT - and NEITHER number comes from this side.
    # The check above needs --host-utc, a second clock recorded by the wrapper; this one needs
    # nothing but the collector's own BEGIN line, which carries both `nowutc` (the guest's UTC at
    # collection) and `since` (the window it was handed). The guest filters on LastWriteTimeUtc
    # >= since using THAT clock, so if its own `now` is EARLIER than `since` the window begins in
    # the guest's future and no file it has ever written can satisfy the filter. Not a skew to
    # tolerate: a window that cannot match anything.
    # MEASURED, campaign 1025-0050 (the EU DST transition): four cells collected with
    # since=00:54:47Z while the guests' own clocks read 00:10 to 00:34 - 20 to 44 minutes BEHIND
    # the start of the window - and each sweep reported a quiet, complete-looking corpus built from
    # the handful of files the gui-agent/gui-watchdog `$always` exemption carried through. The
    # existing clockskew check let the worst of them (win10-clean, -3604 s) past, because it was
    # satisfied by the phase correction; this one is unconditional and would have fired at minute 0
    # of the first cell.
    if meta and (meta.get("begin") or {}).get("nowutc") and (meta["begin"] or {}).get("since"):
        _gnow = parse_iso((meta["begin"]["nowutc"] or "").rstrip("Z"))
        _gsince = parse_iso((meta["begin"]["since"] or "").rstrip("Z"))
        if _gnow is not None and _gsince is not None and _gnow < _gsince:
            _d = (meta or {}).get("dropped") or {}
            _dn = _d.get("n")
            problems.append(("windowunusable", a.logsdir,
                "the collector's own clock (%s) is %.0f s BEFORE the start of the --since window it was "
                "handed (%s), so every file the guest has written looks older than the window to the guest "
                "and the filter can only match files it was told to keep regardless%s - this sweep measured "
                "a window the guest could not see into, and a quiet result from it means nothing"
                % (meta["begin"]["nowutc"], (_gsince - _gnow).total_seconds(), meta["begin"]["since"],
                   (" (collector reports %s file(s) dropped by this filter, %s kept)" % (_dn, _d.get("kept"))
                    if _dn not in (None, "") else ""))))
    # THE NEWEST EXCLUDED STAMP MUST BE OLDER THAN THE WINDOW START - that is the --since filter's
    # own predicate. If it is not, a file written DURING this run was dropped, or the two stamps are
    # not on the same clock; either way the exclusion count cannot be read as "only old files".
    # This is the one number no name-list cap can shorten, which is why it and not the sample of
    # names is what settles "was anything from this run excluded?" (campaign 40142194040's
    # WIN10-upgrade cell reported 165 exclusions and 40 names, and 40 of 165 cannot answer it).
    _dr = (meta or {}).get("dropped") or {}
    # newestdropped, NOT newest - see write_summary. This site is worse than the other one:
    # cmd_analyze is ALREADY a legitimate reader of a module's newest (the downgrade warning),
    # so a second meaning for the field name here is invisible to the inventory that A1b keeps
    # rather than merely wrong in it.
    _dnewest = _dr.get("newestdropped")
    _dsince = ((meta or {}).get("begin") or {}).get("since")
    if _dnewest and _dnewest != "none" and _dsince:
        _pn = parse_iso(_dnewest.rstrip("Z"))
        _ps = parse_iso((_dsince or "").rstrip("Z"))
        if _pn is not None and _ps is not None and _pn >= _ps:
            problems.append(("dropnewestinwindow", a.logsdir,
                "the NEWEST file the --since filter excluded (%s) is at or after the start of the "
                "window it was given (%s), which the filter's own predicate forbids - a file written "
                "during this run was dropped, or the two stamps are not on the same clock. The "
                "exclusion count (%s file(s)) cannot be read as 'only old files'."
                % (_dnewest, _dsince, _dr.get("n"))))
    if not files:
        problems.append(("missing", a.logsdir, "no log files at all"))
    # BEFORE ANY WINDOW IS APPLIED OR ANY BOOT CLUSTERED: put every line in ONE clock phase so the
    # --since window means what it says. The HOST's clock is the anchor when we have it
    # (mgmt/harness/log-sweep.sh passes --host-utc, recorded on this side as the collector ran); the
    # guest's own `now` is the fallback for a corpus analysed without it, and is itself a guest clock.
    _anchor = parse_iso(a.host_utc.rstrip("Z")) if a.host_utc else None
    if _anchor is not None and guest_tz is not None:
        _anchor = _anchor + guest_tz   # the lines it bounds are guest-local, like the window
    if _anchor is None and meta and (meta.get("begin") or {}).get("now"):
        _anchor = parse_iso((meta.get("begin") or {}).get("now"))
    _phase_offset = detect_clock_offset(files)
    _shifted = normalize_clock_phase(files, _anchor, _phase_offset)
    # REPORTED, NOT a data problem: a data problem sets rc=3 and says the sweep is incomplete, and
    # this is the opposite - the lines are usable now. It goes in the header and the summary, because
    # a correction nobody can see is indistinguishable from a lie.
    _phase_note = None
    if _shifted:
        _phase_note = ("%d line(s) were stamped ahead of real time and have been shifted back by the %.0f s "
                       "correction this guest applies mid-boot (anchor %s), so the --since window and every "
                       "per-boot count mean what they say; the guest's clock, not this sweep, is what needs "
                       "fixing" % (_shifted, _phase_offset, fmt_ts(_anchor)))
    boots = cluster_boots(files, 0 if _shifted else _phase_offset)
    _ctx = load_context(a.logsdir)
    st = build_structure(files, boots, _ctx)
    # THE PRE-SYNC SKEW IS NOW GRADED, NOT ONLY PRINTED. log-sweep.sh has always measured the
    # guest's clock against the host's BEFORE anything corrects it (step 1b, presync_skew_s) and
    # carried it into the summary's CLOCK line - and nothing ever failed on it, however large.
    # That was tolerable only while the product pulled the clock at boot: the correction produced a
    # backward jump, and clock_boot_correction_s graded THAT. The boot pull is gone (2026-10-28,
    # docs/ADR-clock.md), so no jump is produced and the jump-based detectors have no input - a
    # guest an hour out for a whole boot would read clean. This reads the two clocks directly and
    # needs no correction to have happened, which is why it is the one that survives the removal.
    # The tolerance is the SAME LOGSWEEP_MAX_SKEW_S the wrapper already hands clock_correct.
    # A DISTINCT KEY ON PURPOSE: `clockskew` means the harness's own sync did not take, and
    # _clock_ok below keys on exactly that string to decide the predecessor cut. This is a
    # different finding - the guest BOOTED out of sync - and must not move that cut.
    _gc = (_ctx or {}).get("guest_clock") or {}
    _psk, _maxsk = _gc.get("presync_skew_s"), _gc.get("max_skew_s")
    if isinstance(_psk, (int, float)) and isinstance(_maxsk, (int, float)) and abs(_psk) > _maxsk:
        problems.append(("bootclockskew", a.logsdir,
            "the guest booted %+d s out from dom0, over the %d s maximum, measured before anything "
            "corrected it (guest %s, host %s) - dom0's hourly qvm-sync-clock push is what closes "
            "this now, so a guest still out at collect time either missed it or cannot take it"
            % (_psk, _maxsk, _gc.get("presync_guest_utc"), _gc.get("presync_host_utc"))))
    # THE CUT, AND IT GOES HERE: AFTER the structure, BEFORE the metrics.
    #
    # After, because the boot census and the instance list describe the GUEST, not the build - a
    # predecessor boot is still a boot, and the TURNOVER is the only thing that establishes
    # attribution at all (Jev: keep the inits and the boots, 0.81). Before, because everything that
    # GRADES reads `lf.lines`: every line-level metric in compute_metrics, every signature
    # collect_signatures classifies, and from there the baseline that gets written. One cut scopes
    # all of them, instead of one predicate per consumer at eleven sites and counting - which is
    # how this rule came to be re-fixed four times. See cut_predecessor().
    # A MEASURED CLOCK, NOT MERELY THE ABSENCE OF A COMPLAINT. Two conditions, and the second is the
    # one that was missing: no ("clockskew", ...) problem was raised above AND the comparison that
    # raises it was actually possible - `--host-utc` plus the collector's own `nowutc`, the two
    # clocks recorded at the same moment. Without them there is no second clock, the skew is
    # UNMEASURED, and treating unmeasured as good is how a shifted guest would have let the window
    # drop THIS run's lines. Jev refused the first cut for that path and was still at clock_risk
    # 0.48 with only the problem-absence test; an unmeasured clock now means the window is not
    # applied at all, which over-reports instead.
    _clock_measured = bool(a.host_utc) and bool((meta or {}).get("begin", {}).get("nowutc"))
    _clock_ok = _clock_measured and not any(p[0] == "clockskew" for p in problems)
    _cut_scope, _cut = cut_predecessor(files, getattr(a, "build", None), since, _clock_ok)
    records_follow_the_cut(st)
    problems.extend(stray_problems((meta or {}).get("ledger"), _cut_scope.anchor))
    placeholders.extend(predecessor_empties(problems, (meta or {}).get("ledger"), _cut_scope.anchor))
    now = parse_iso((meta.get("begin") or {}).get("now")) if meta and (meta.get("begin") or {}).get("now") else None
    metrics = compute_metrics(files, boots, st, since, now, getattr(a, "build", None))
    # NAMED, NEVER SILENT: what the cut moved, per module and version, is a reported field. An
    # exclusion that stops being nameable cannot be seen to be wrong, and a wrong exclusion here is
    # the failure mode Jev scored highest (hides-the-candidate 0.89).
    metrics["sweep_excluded_lines"] = _cut.get("lines_moved", 0)
    metrics["sweep_excluded_pre_anchor"] = _cut.get("lines_anchored", 0)
    # None, NEVER 0, when the window could not be applied: a zero here would read as "no previous
    # run's lines were present" when what happened is "nobody looked".
    metrics["sweep_excluded_before_window"] = (_cut.get("lines_stale", 0)
                                               if _cut.get("window_trusted") else None)
    metrics["sweep_excluded_detail"] = (
        ["SWEEP EXCLUSION (predecessor build): %s x%d" % (k, v)
         for k, v in sorted(_cut.get("moved", {}).items())]
        + ["SWEEP EXCLUSION (written before the install anchor, no version to attribute): %s x%d" % (k, v)
           for k, v in sorted(_cut.get("anchored", {}).items())]
        + ["SWEEP EXCLUSION (before this run's window): %s x%d" % (k, v)
           for k, v in sorted(_cut.get("stale", {}).items())]
        + ([ "WINDOW NOT APPLIED: %s" % _cut["window_why"] ] if _cut.get("window_why") else [])
        if _cut.get("cut") else ["NO SWEEP EXCLUSION APPLIED: %s" % _cut.get("why", "?")])
    # THE CORRECTION THIS ANALYSER APPLIES IS ITSELF A MEASUREMENT, AND IT HAS TO BE GRADED.
    # normalize_clock_phase() exists so the --since window means what it says, and it worked - but
    # it also ABSORBED the defect: on 2026-10-14 every cell's guest ran three hours ahead at boot,
    # 2249 lines were shifted back, the note went in the header, and nothing failed. A tool that
    # measures a 10800 s error and compensates for it has not reported it; it has hidden it behind
    # its own competence. The offset is now a metric with a threshold, so the guest's clock being
    # wrong fails the sweep instead of being quietly accommodated.
    metrics["clock_boot_correction_s"] = int(abs(_phase_offset or 0))
    # THE BUILD FILTER'S TWO WAYS OF BEING WRONG, BOTH MADE INTO FAILURES RATHER THAN NOTES.
    # Jev on the filter, 2026-10-16: not hiding (0.30 against a baseline exemption's 0.64), an
    # unattributable line must still count (0.75), but `sufficient` on the zero question held only
    # 0.55 with needs-hard-failure at 0.30, and the self-calibrating rule scored 0.61 with 0.39 on
    # "it has a failure mode that matters". It does, and it is a DOWNGRADE: the rule calls the
    # HIGHEST version in the capture the build under test, so a cell that installs an older build
    # over a newer one would filter out exactly the half being tested. --build names the build when
    # the caller knows it (the package MANIFEST does), and a disagreement is reported, never
    # silently preferred.
    if metrics.get("modules_superseded_silent"):   # GUARD:silentbuild DEFECT: if False:
        problems.append(("build-scope", ",".join(metrics["modules_superseded_silent"]),
                         "an upgraded module's NEWEST build wrote no line in the window, so its "
                         "zero means nothing was considered, not that nothing happened"))
    _bu = getattr(a, "build", None)
    if _bu:
        _down = sorted(m for m, i in module_builds(files).items()
                       if _bu in i["versions"] and i["newest"] != _bu)
        if _down:
            problems.append(("build-scope", ",".join(_down),
                             "--build %s is not the newest version these modules declared - a "
                             "downgrade, so the filter is scoped to --build, not to newest" % _bu))
    # LOUDNESS, DECIDED NOT JUDGED: a dom0-path line whose own writer declared W or E.
    #
    # AND A RUN'S OWN NOTIFICATIONS DO NOT COUNT AGAINST IT - the same exemption, from the same
    # channel, that error_lines_undeclared already honours ("every error line counts EXCEPT one this
    # run declared it caused"; Jev: zero-except-declared-injection 1.00). MEASURED 2026-10-16 on
    # win11-nfy: dom0_loud_failures breached at 6, P1, and ALL SIX were notifications a suite fired
    # on purpose - "gate default check", "acceptance probe: a human should act" x2, "Render witness:
    # a human should see this", and two deferral probes of mine. Zero were the product telling dom0
    # about a failure of its own. notify-errors-guest-test EXISTS to put user-visible error toasts
    # on the dom0 desktop and ends on a photograph of one, so any sweep over that window counts them
    # for ever. A P1 that fires on the test's own fixtures devalues the one signal built to be
    # trusted (LOUDNESSUNREADABLE, DOM0LOUDNEVERFIRES), which is worse than it being noisy.
    # DECLARING IS NOT A FREE PASS: declared_errors_unmatched already fails a declaration that
    # matches nothing, so a run that claims a notification it did not fire is itself a finding.
    # The declarations compute_metrics (above) compiled and scoped, read through _decl_covers as _run_declared reads
    # them, so one scoped away from a file ("not_in_file") does not cover that file's lines here either.
    def _declared_line(fname, raw):
        _ln = argparse.Namespace(file=fname, raw=raw)
        return any(_decl_covers(_rx, _ln) for _rx in globals().get("_RUN_DECL_RE") or [])
    # THE SAME SCOPE THE METRICS USE. Recomputed rather than threaded through compute_metrics
    # so there is one factory and no second implementation; module_builds is O(lines).
    # COMPUTED BEFORE THE TWO P1 METRICS BELOW, not after. It sat after them until 2026-10-19, which
    # is the whole defect: the signatures were build-scoped and these were not.
    _sig_prior = build_scope(files, getattr(a, "build", None)).prior   # by NAME: see BuildScope
    _loud = [x for x in dom0_loud(files, _sig_prior) if not _declared_line(x[0], x[2])]
    metrics["dom0_loud_failures"] = len(_loud)
    _lost = [x for x in dom0_lost(files, _sig_prior) if not _declared_line(x[0], x[2])]
    metrics["notifications_lost"] = len(_lost)
    # THESE TWO ARE COUNTED HERE, NOT IN compute_metrics, so they need their lines threaded here or
    # they reach the judge as a bare number like the other ten did. Both line lists are already in
    # hand; the old code discarded them at len().
    _ml = st.setdefault("metric_lines", {})
    _ml["dom0_loud_failures"] = [x[2] for x in _loud][:40]
    _ml["notifications_lost"] = [x[2] for x in _lost][:40]
    sigs = collect_signatures(files, since, _sig_prior)
    cmp = compare(sigs, baseline, metrics)
    items = build_jev_items(cmp, st, metrics, files, since)
    # THE SAME LINES THE JUDGE GETS, ON THE BREACH ITSELF. The judge was given evidence and the
    # human reader was not: the summary's BREACHES section printed only "[P2] metric = 7 (max 0)",
    # which is why finding what error_lines_undeclared was counting meant grepping captures by hand.
    # Attaching it here also puts it in report.json, so an archived run can be re-read later - which
    # is how the appvm blindness was finally measured, off archived captures.
    for _it in items:
        if _it.get("kind") != "breach":
            continue
        for _b in cmp["breaches"]:
            if _b["metric"] == _it["metric"]:
                _b["evidence"] = _it.get("evidence") or []

    repo = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    workdir = a.workdir or os.path.join(repo, "scratchpad", "log-sweep", time.strftime("%Y%m%dT%H%M%SZ", time.gmtime()) + "-" + re.sub(r"[^A-Za-z0-9_-]", "_", a.label or "run"))
    wire_log = os.environ.get("JEV_WIRE_LOG") or os.path.join(repo, "scratchpad", "jev-wire.jsonl")
    jev_cmd = a.jev_cmd.split() if a.jev_cmd else [sys.executable, os.path.join(repo, "tools", "jev.py")]
    answers, calls, jrc, jreason = {}, [], 0, None
    if items:
        if a.no_jev:
            jrc, jreason = 2, "--no-jev: %d item(s) left unjudged" % len(items)
        else:
            answers, calls, jrc, jreason = run_jev(items, lambda part: jev_state_text(part, meta, boots, st, metrics, a.label, since),
                                                   workdir, jev_cmd, a.jev_max, wire_log)
    judged_defects = []
    judged_sub_floor = []   # defect verdicts below JEV_DEFECT_FLOOR: reported, not fatal
    for it in items:
        ans = answers.get(it["id"])
        if ans:
            j = {"choice": ans.get("choice"), "confidence": ans.get("confidence"), "probabilities": ans.get("probabilities")}
            if it["kind"] == "breach":
                for b in cmp["breaches"]:
                    if b["metric"] == it["metric"]:
                        b["jev"] = j
            else:
                it["sig"]["jev"] = j
            is_defect = (j["choice"] == "defect")   # GUARD:defect DEFECT: is_defect = False
            _jconf = (j.get("confidence") or 0)
            if is_defect and _jconf < JEV_DEFECT_FLOOR:   # GUARD:defectfloor DEFECT: if False:
                # Below the floor this file already uses elsewhere: reported, and owed a human
                # decision, but not a verdict that fails a release on its own.
                judged_sub_floor.append({"id": it["id"], "choice": j["choice"], "confidence": _jconf,
                                         "key": (it.get("sig") or {}).get("key", it.get("metric"))})
                is_defect = False
            if is_defect:
                judged_defects.append(it["id"])

    incomplete = (jrc != 0)   # GUARD:jev2 DEFECT: incomplete = False
    if problems:
        status, rc = "DATA", 3
    elif incomplete:
        status, rc = "INCOMPLETE", 4
    elif cmp["breaches"] or judged_defects:
        status, rc = "FINDINGS", 1
    else:
        status, rc = "CLEAN", 0
    # a data problem never hides findings: the report still carries them
    c = st["context"]
    rep = {
        "version": VERSION, "status": status, "rc": rc,
        "context": {"fault_injection": c["fault_injection"], "declared": c["declared"], "declared_source": c["declared_source"], "unproven": c["unproven"],
                    "guest_clock": c.get("guest_clock"),   # GUARD:presyncskew DEFECT: "guest_clock": None,
                    "sources": c["sources"], "detection_missing": c["detection_missing"],
                    "records": [{"file": r["file"], "name": r["name"], "pid": r["pid"], "t_suspend": fmt_ts(r["t_suspend"]), "t_resume": fmt_ts(r["t_resume"]),
                                 "alive_after": r["alive"], "joined": r["joined"], "checks": r["checks"]} for r in c["records"]]},
        "out_of_context": [sig_json(s) for s in cmp["out_of_context"]],
        "header": {"label": a.label, "since": fmt_ts(since) if since else None,
                   # the window the FILTER ran against, which is the collector's, not ours
                   "collector_since": ((meta or {}).get("begin") or {}).get("since"),
                   "generated": utcnow_iso(), "logsdir": os.path.abspath(a.logsdir),
                   "baseline": a.baseline, "files": len(files), "lines": sum(lf.scanned for lf in files), "boots": len(boots), "shutdowns": len(st["windows"]),
                   "clock_offset_s": _phase_offset, "clock_phase_shifted_lines": _shifted, "clock_phase_note": _phase_note,
                   # CORPUS MODE HAS NO META (load_logs returns None for a plain directory of
                   # collected logs), so this must not reach into it - reading it unguarded crashed
                   # `analyze <dir>` outright, and no test covered that mode.
                   "inventory": (meta or {}).get("inventory"), "invmodules": (meta or {}).get("invmodules") or [],
                   "dropped": (meta or {}).get("dropped"),
                   # AN EXCLUSION IS NEVER SILENT. Every copy decode dropped as a strict byte prefix
                   # of another copy of the same file, with both guest paths, so a reader can see
                   # that the union collector pulled one file twice and which copy was kept.
                   "files_deduped": len((meta or {}).get("decode_dedup") or []),
                   "dedup": (meta or {}).get("decode_dedup") or [],
                   "agent_instances": len(st["instances"]), "collector": meta.get("begin") if meta else None},
        "data_problems": problems,
        "data_placeholders": placeholders,
        # docs/ADR-logging.md item 7. None when the stream carries no listing (a collector older than
        # the ledger, or a corpus directory): "not computed", never "everything accounted".
        "accounting": (None if (meta or {}).get("ledger") is None else {
            "files": len(meta["ledger"]),
            "accounted": len([r for r in meta["ledger"] if not any(p[0] in ACCT_PROBLEMS and p[1] == r["path"] for p in problems)]),
            "rows": [{"path": r["path"], "origin": r["origin"], "kind": r.get("kind"), "family": r.get("family"),
                      "written": r.get("written"), "inwin": r["inwin"], "lines": r["lines"],
                      "ledger": r.get("ledger"), "stray": r.get("stray")} for r in meta["ledger"]]}),
        # A FILE RECORD MAY NOT CLAIM ONE BOOT AND ONE PID WHEN THE FILE SPANS SEVERAL.
        # `lf.pid` and `lf.boot` are LAST-INIT-WINS: every LogInit overwrites them, so a per-day
        # append log - which is what every windows-utils module writes, `<module>-<yyyymmdd>.log` -
        # was published here as belonging to its last process and last boot however many it held.
        # MEASURED on run 38994277148, win11-upgrade: `network-setup-20261017.log` was reported
        # `pid 7852, boot 7` while holding pid 7700 at uptime 28.234 s (boot 6, 06:57:04) AND pid
        # 7852 at uptime 46.062 s (boot 7, 06:58:13) - two boots, one run each. The boot CENSUS had
        # both (cluster_boots offers every init), and per-line attribution falls back to a timestamp
        # lookup when a file has more than one init, so the metrics were not wrong; the published
        # record was, and it is what a reader reads. `qrexec-wrapper-20261017.log` is the extreme
        # case: one process per CALL, 1344 lines, published as `pid 2100, boot 7`.
        # I read that record, took "boot 7" at face value, and wrote up two boots as one - which is
        # the whole reason this is a defect and not a cosmetic nicety. The owner: "we have log
        # turnover issue when it is not recognized over reboots."
        # SO: the span is published. `pids` and `boots` list what the file actually holds, and the
        # singular `pid`/`boot` stay ONLY when the file is unambiguous - null otherwise, so a
        # consumer that wants one value gets no answer instead of the wrong one.
        "files": [{"name": lf.name, "family": lf.family, "scanned": lf.scanned, "parsed": len(lf.lines), "ignored": lf.ignored, "unparsed": lf.unparsed, "skipped": lf.skipped,
                   "partial": lf.partial,
                   "pid": (lf.pid if len(_file_pids(lf)) <= 1 else None),
                   "boot": (lf.boot if len(_file_boots(lf)) <= 1 else None),
                   "pids": _file_pids(lf), "boots": _file_boots(lf),
                   "spans_boots": len(_file_boots(lf)) > 1, "spans_processes": len(_file_pids(lf)) > 1,
                   "version": lf.version} for lf in files],
        "boots": [{"id": b["id"], "time": fmt_ts(b["time"])} for b in boots],
        "shutdowns": [{"id": w["id"], "start": fmt_ts(w["start"]), "end": fmt_ts(w["end"]), "approximate": w["approx"] or w["approx_end"], "markers": w["markers"],
                       "instances": [i["pid"] for i in w["instances"]], "launches": len(w["launches"]), "deaths": [(d["pid"], d["code"]) for d in w["deaths"]],
                       "going_down": [(d["pid"], d["code"]) for d in w["goingdown"]], "vchan_announces": len(w["announces"]),
                       "requested_stops": [{"pid": i["pid"], "exit_code": i["stop"]["code"], "errors_during_stop": len(i["errors_during_stop"])} for i in w["stops"]]} for w in st["windows"]],
        "instances": [{"pid": i["pid"], "file": i["file"], "boot": i["boot"], "session": i["session"], "version": i["version"], "start": fmt_ts(i["start"]), "end": fmt_ts(i["end"]),
                       "fi_build": i.get("fi_build"), "fi_armed": i.get("fi_armed"),
                       "broker_events": [{"kind": e["kind"], "ts": fmt_ts(e["ts"]), "pid": e["pid"], "fi": e.get("fi"), "record_pid": e["record"]["pid"] if e.get("record") else None} for e in i.get("broker_events", []) if e["kind"] != "REG"],
                       "lines": i["lines"], "announces": i["announces"], "connects": i["connects"], "handshake_refusals": i["handshake_refusals"],
                       "helper_launches": dict(i["helper_launches"]), "helper_deaths": i["helper_deaths"], "end_kind": i["end_kind"], "exit_code": i["exit_code"],
                       "stop": ({"asked": fmt_ts(i["stop"]["asked"]), "gone": fmt_ts(i["stop"]["gone"]), "code": i["stop"]["code"]} if i["stop"] else None),
                       "errors_during_stop": [l.raw[:300] for l in i["errors_during_stop"]], "exit_errors": [l.raw[:300] for l in i["exit_errors"]],
                       "stale_errors": [l.raw[:300] for l in i["stale_errors"]]} for i in st["instances"]],
        "metrics": metrics, "thresholds": {k: v for k, v in cmp["thresholds"].items() if isinstance(v, dict)},
        "breaches": cmp["breaches"], "judged_defects": judged_defects,
        "judged_sub_floor": judged_sub_floor, "loud_failures": [list(x) for x in _loud],
        # STALE DECLARATIONS TRAVEL WITH THE REPORT, or the finding dies with the process that found
        # it - the whole point is that the baseline gets refreshed rather than re-argued.
        "stale_level": cmp.get("stale_level") or [],
        "stale_text": cmp.get("stale_text") or [],
        "stale_text_index": cmp.get("stale_text_index") or {},
        "new": [sig_json(s) for s in cmp["new"]], "rose": [sig_json(s) for s in cmp["rose"]],
        "known_defects_present": [sig_json(s, False) for s in cmp["known"]], "unsettled_present": [sig_json(s, False) for s in cmp["unsettled"]],
        "prior_build": [sig_json(s, False) for s in cmp["prior_build"]],
        "expected_present": len(cmp["expected"]),
        "signatures": {k: sig_json(s, False) for k, s in sorted(sigs.items())},
        "jev": {"calls": calls, "questions": len(items), "rc": jrc, "incomplete_reason": jreason, "wire_log": wire_log, "workdir": workdir},
    }
    with open(a.out, "w", encoding="utf-8") as f:
        json.dump(rep, f, indent=1, default=str)
    text = write_summary(rep, a.summary)
    sys.stdout.write(text)
    return rc


# ----------------------------------------------------------------------------------------------- decode
PULL_RE = re.compile(r"^PULL name=(\S+) lines=(\d+) bytes=(\d+) sha256=([0-9a-f]{64}) b64lines=(\d+)$")
PULLEND_RE = re.compile(r"^PULLEND name=(\S+) b64lines=(\d+)$")
FORK_STAMP_RE = re.compile(r"^\[?(\d{8}\.\d{6}(?:\.\d{3})?|\d{4}-\d\d-\d\d[ T]\d\d:\d\d:\d\d(?:\.\d+)?)")


def merge_forked_copy(keep, other):
    """(text, common_bytes) for two pulled copies of one log that share whole stamped lines and then
    diverge - the shared lines once, then both tails interleaved by line stamp - or None when they are
    not provably one history forked by a copy (see the caller)."""
    for c in (keep, other):
        fe = c["fe"]
        if str(fe.get("partial", "0")) == "1" or str(fe.get("total_lines", fe.get("lines"))) != str(fe.get("lines")):
            return None
    a, b = keep["text"], other["text"]
    common = a.rfind("\n", 0, len(os.path.commonprefix([a, b]))) + 1
    if common == 0 or not FORK_STAMP_RE.match(a):
        return None
    tails = []
    for src, tail in enumerate((a[common:], b[common:])):
        stamp, rows = None, []
        for i, line in enumerate(tail.split("\n")):
            m = FORK_STAMP_RE.match(line)
            if m:
                stamp = m.group(1)
            elif stamp is None:
                return None
            rows.append((stamp, src, i, line))
        tails.append(rows)
    return a[:common] + "\n".join(r[3] for r in heapq.merge(*tails)), common


def cmd_decode(a):
    with open(a.pullfile, encoding="utf-8", errors="replace") as f:
        lines = [ln.rstrip("\r\n").replace("\0", "") for ln in f]
    meta = {"begin": None, "logdir": None, "files": [], "fileerrs": [], "skipped": None, "events": None, "end": None, "decode": [], "pullfile": os.path.abspath(a.pullfile)}
    blocks, cur = {}, None
    for ln in lines:
        if not ln.startswith(MARK):
            continue
        body = ln[len(MARK):]
        if body.startswith("BEGIN "):
            meta["begin"] = kv_parse(body[6:])
        elif body.startswith("LOGDIR "):
            meta["logdir"] = kv_parse(body[7:])
        elif body.startswith("FILE "):
            meta["files"].append(kv_parse(body[5:]))
        elif body.startswith("FILEERR "):
            meta["fileerrs"].append(kv_parse(body[8:]))
        elif body.startswith("FILESKIPPED "):
            meta["skipped"] = kv_parse(body[12:])
        elif body.startswith("DROPPED "):
            # What the --since filter excluded, as the filter itself counted it. ABSENT means an
            # older collector that could not say; n=0 means it said nothing was dropped.
            meta["dropped"] = kv_parse(body[8:])
        elif body.startswith("INVENTORY "):
            # What the guest's log directory actually holds, independent of the collection cap.
            meta["inventory"] = kv_parse(body[10:])
        elif body.startswith("INVMODULE "):
            meta.setdefault("invmodules", []).append(kv_parse(body[10:]))
        elif body.startswith("ACCT "):
            meta.setdefault("acct", []).append(kv_parse(body[5:]))
        elif body.startswith("ACCTEND "):
            meta["acctend"] = kv_parse(body[8:])
            meta.setdefault("acct", [])       # an EMPTY listing is a listing; no ACCTEND is none
        elif body.startswith("EVENTS "):
            meta["events"] = kv_parse(body[7:])
        elif body.startswith("PULL "):
            m = PULL_RE.match(body)
            if m:
                cur = m.group(1)
                blocks[cur] = {"lines": int(m.group(2)), "bytes": int(m.group(3)), "sha": m.group(4), "b64n": int(m.group(5)), "b64": [], "end_n": None}
        elif body.startswith("B|"):
            if cur:
                blocks[cur]["b64"].append(body[2:])
        elif body.startswith("PULLEND "):
            m = PULLEND_RE.match(body)
            if m and cur == m.group(1):
                blocks[cur]["end_n"] = int(m.group(2))
            cur = None
        elif body.startswith("END "):
            meta["end"] = kv_parse(body[4:])
    os.makedirs(os.path.join(a.out, "files"), exist_ok=True)
    rc = 0
    # THE INTEGRITY GATE: announced base64 line count, byte count, sha256 and line count must all agree, and the
    # stream must carry its END line. Trust counts, not streams (the toast-hold pull lesson).
    strict = True   # GUARD:truncated DEFECT: strict = False
    if meta["begin"] is None:
        print("DECODE: no BEGIN line - this is not a collector stream"); rc = 1
    if meta["end"] is None and strict:
        print("DECODE: no END line - the stream was CUT SHORT"); rc = 1
    # THE LEDGER'S LISTING IS COUNTED LIKE A BLOCK: a row lost in transfer would read as a file that
    # is not there, which is the one thing the ledger exists to say.
    if meta.get("acct") is not None or meta.get("acctend") is not None:
        _an = (meta.get("acctend") or {}).get("n")
        if _an is None or str(len(meta.get("acct") or [])) != _an:
            print("DECODE: ACCT rows %d, announced %s - the accounting listing is TRUNCATED"
                  % (len(meta.get("acct") or []), _an if _an is not None else "nowhere (no ACCTEND line)")); rc = 1

    def verify(name, b):
        if b is None:
            return None, "MISSING block"
        if strict and (len(b["b64"]) != b["b64n"] or b["end_n"] != b["b64n"]):
            return None, "base64 line count %d != announced %d / end %s - TRUNCATED transfer" % (len(b["b64"]), b["b64n"], b["end_n"])
        try:
            data = base64.b64decode("".join(b["b64"]), validate=True)
        except (ValueError, base64.binascii.Error) as e:
            return None, "base64 invalid (%s)" % e
        if strict and (len(data) != b["bytes"] or hashlib.sha256(data).hexdigest() != b["sha"]):
            return None, "bytes/sha mismatch (%d vs %d)" % (len(data), b["bytes"])
        text = data.decode("utf-8", errors="replace")
        # the pieces of the "\n"-joined block: NO line and ONE empty line both send zero bytes, and
        # the announced count is what tells them apart
        n = len(text.split("\n")) if (text or b["lines"] == 1) else 0
        if strict and n != b["lines"]:
            return None, "%d lines decoded, %d announced" % (n, b["lines"])
        return text, None

    used = set()
    by_base = {}
    for fe in meta["files"]:
        name = fe.get("id")
        path = b64dec_path(fe.get("pathb64", ""))
        base = os.path.basename(path.replace("\\", "/")) or name
        local = base if base not in used else "%s.%s" % (base, name)
        used.add(local)
        text, err = verify(name, blocks.get(name))
        if err:
            print("DECODE %s (%s): %s" % (name, base, err)); rc = 1
            meta["decode"].append({"id": name, "path": path, "ok": False, "error": err})
            continue
        with open(os.path.join(a.out, "files", local), "w", encoding="utf-8") as f:
            # ONE "\n" AFTER EVERY BLOCK THAT HOLDS A LINE, so read_lines - which drops the empty piece
            # after a final LF - counts exactly what was announced. The old "unless it already ends in
            # \n" made a file whose last line is empty read one line short.
            f.write(text + "\n" if blocks[name]["lines"] > 0 else "")
        fe["local"] = os.path.join("files", local)
        by_base.setdefault(base, []).append({"fe": fe, "id": name, "path": path, "local": local, "text": text})
        meta["decode"].append({"id": name, "path": path, "ok": True, "lines": blocks[name]["lines"], "bytes": blocks[name]["bytes"]})
        print("DECODE %s (%s): OK lines=%s bytes=%s sha256=%s partial=%s" % (name, base, blocks[name]["lines"], blocks[name]["bytes"], blocks[name]["sha"][:12], fe.get("partial", "0")))

    # ONE LOGICAL FILE PULLED TWICE IS NOT TWO FILES, AND COUNTING IT TWICE FABRICATES EVIDENCE.
    # The collector sweeps the UNION of every directory a module could have resolved its LogDir to
    # (Get-LswLogDirCandidates, added 2026-10-23 because a bound log volume left the real directory
    # unswept). When the SAME file is present in two of those directories the pull carries it twice,
    # and the loop above kept both under `<base>.<id>` - so every line in it was counted twice.
    #
    # MEASURED, the first supervision-gate run on a guest (2026-10-23, /home/user/qwt-sup/1023-1646):
    # 21 of the capture's 88 files had a second copy. gui-agent-20261023-194816-5484.log was pulled
    # from Z:\qwt-logs\win11r-sup and from Q:\Qubes Logs, decoding to 17754 and 19861 bytes of
    # text, so ONE process start (pid 5484) opened TWO instance records: agent_instances read 6 for
    # 5 real instances and `agent_instances_per_boot` read 2 against a max of 1 - a P2 breach, and
    # cell L2 FAIL, on a guest whose agent had in fact started exactly once in every boot. (That
    # same run had two REAL findings, which the dedupe leaves exactly as they were.)
    #
    # THE TEST IS A BYTE PREFIX, NOT A HASH, because the two copies are the same file read at two
    # moments and are therefore almost never identical: the second read is longer. If the shorter is
    # a strict prefix of the longer, the longer CONTAINS it and dropping the shorter loses nothing.
    # Of those 21, gui-agent / gui-watchdog / qubesdb-daemon were prefixes; bridge.log and
    # etw-proxy.log DIVERGED - genuinely different files with one name in two directories - and both
    # of those are KEPT, because dropping either would lose lines. An exclusion is never silent here:
    # every drop is printed and recorded in meta.json.
    meta["decode_dedup"] = []
    for base, copies in sorted(by_base.items()):
        if len(copies) < 2:
            continue
        longest = max(copies, key=lambda c: len(c["text"]))
        for c in copies:
            if c is longest or not c["text"] or not longest["text"].startswith(c["text"]):
                continue
            try:
                os.remove(os.path.join(a.out, "files", c["local"]))
            except OSError as e:
                print("DECODE DEDUP %s: could not remove %s (%s)" % (base, c["local"], e)); rc = 1
                continue
            c["fe"].pop("local", None)
            c["fe"]["superseded_by"] = longest["id"]
            meta["decode_dedup"].append({"dropped": c["local"], "dropped_id": c["id"], "dropped_path": c["path"],
                                         "dropped_bytes": len(c["text"]), "kept": longest["local"],
                                         "kept_id": longest["id"], "kept_path": longest["path"],
                                         "kept_bytes": len(longest["text"])})
            print("DECODE DEDUP %s: dropped %s (%d bytes, %s) - a strict prefix of %s (%d bytes, %s)"
                  % (base, c["local"], len(c["text"]), c["path"], longest["local"], len(longest["text"]), longest["path"]))
        # A COPY THAT FORKED IS ONE HISTORY, NOT TWO FILES. The guest binder copies the old LogDir
        # across and points LogDir at the volume, but a module already running keeps its handle on
        # the OLD file until it exits: what it writes after the copy lands only there, and the next
        # process start writes only to the new directory. The copies then share every line up to the
        # copy and diverge after it, neither a prefix of the other, and keeping both counted the
        # shared part twice.
        # MEASURED 2026-11-29, win11-clean cell smoke of run 46180326113: gui-agent-20261129.log
        # shared 265 lines between Z: and Q:, then Q: held pid 4532's last 25 lines (to its stop at
        # 00:17:54) and Z: the next three boots - agent_instances_per_boot read 2,
        # agent_instances_per_shutdown 2 and agent_ends_unrecorded 1 on a guest whose agent started
        # once per boot. 22f602a5 moved the bind after the user session, so it now lands while the
        # agent writes; before, it landed before the agent started and the old copy was a prefix.
        # The merge needs whole shared lines starting with a stamped one (two files that were never
        # one share none - the divergent pair above stays KEPT), two complete pulls, and a stamp on
        # each tail's first line; anything else keeps both copies, as before.
        for c in copies:
            if c is longest or "local" not in c["fe"] or "local" not in longest["fe"]:
                continue
            merged = merge_forked_copy(longest, c)
            if merged is None:
                continue
            text, common = merged
            try:
                with open(os.path.join(a.out, "files", longest["local"]), "w", encoding="utf-8") as f:
                    f.write(text + "\n")
                os.remove(os.path.join(a.out, "files", c["local"]))
            except OSError as e:
                print("DECODE DEDUP %s: forked copies could not be merged (%s)" % (base, e)); rc = 1
                continue
            n = str(len(text.split("\n")))
            longest["fe"]["lines"] = n
            if "total_lines" in longest["fe"]:
                longest["fe"]["total_lines"] = n
            c["fe"].pop("local", None)
            c["fe"]["superseded_by"] = longest["id"]
            meta["decode_dedup"].append({"dropped": c["local"], "dropped_id": c["id"], "dropped_path": c["path"],
                                         "dropped_bytes": len(c["text"]), "kept": longest["local"],
                                         "kept_id": longest["id"], "kept_path": longest["path"],
                                         "kept_bytes": len(text), "merged_fork_at": common})
            print("DECODE DEDUP %s: merged %s (%d bytes, %s) into %s (%s) - one history forked after %d shared bytes, both tails kept in stamp order, now %s lines"
                  % (base, c["local"], len(c["text"]), c["path"], longest["local"], longest["path"], common, n))
            longest["text"] = text
        # THE SURVIVOR TAKES THE PLAIN NAME. Which copy got `<base>` and which got `<base>.<id>`
        # depends only on the order the collector happened to list the directories, so without this
        # the kept file keeps a `.fNN` suffix whenever the SHORTER copy was pulled first - which is
        # what happened on the measured capture (Z: short, listed first; Q: long, kept as `.f20`).
        # A name that encodes pull order is a name the next reader cannot predict.
        if "local" in longest["fe"] and longest["local"] != base:
            if not any(c is not longest and "local" in c["fe"] and c["local"] == base for c in copies):
                try:
                    os.replace(os.path.join(a.out, "files", longest["local"]), os.path.join(a.out, "files", base))
                    longest["fe"]["local"] = os.path.join("files", base)
                    for e in meta["decode_dedup"]:
                        if e.get("kept") == longest["local"]:
                            e["kept"] = base
                    longest["local"] = base
                except OSError as e:
                    print("DECODE DEDUP %s: kept copy could not take the plain name (%s)" % (base, e))
    for base, copies in sorted(by_base.items()):
        kept = [c for c in copies if "local" in c["fe"]]
        if len(kept) > 1:
            print("DECODE DEDUP %s: %d copies KEPT - their contents diverge, so each carries lines the others do not (%s)"
                  % (base, len(kept), ", ".join("%s=%db" % (c["local"], len(c["text"])) for c in kept)))
    if meta["events"] is not None:
        text, err = verify("events", blocks.get("events"))
        if err:
            print("DECODE events: %s" % err); rc = 1
        else:
            with open(os.path.join(a.out, "events.txt"), "w", encoding="utf-8") as f:
                f.write(text + ("\n" if text and not text.endswith("\n") else ""))
            print("DECODE events: OK lines=%s bytes=%s" % (blocks["events"]["lines"], blocks["events"]["bytes"]))
    for fe in meta["fileerrs"]:
        print("DECODE FILEERR %s: %s" % (b64dec_path(fe.get("pathb64", "?")), fe.get("error", "?")))
    with open(os.path.join(a.out, "meta.json"), "w", encoding="utf-8") as f:
        json.dump(meta, f, indent=1)
    print("DECODE %s: files=%d ok=%d errors=%d" % ("OK" if rc == 0 else "FAILED", len(meta["files"]), sum(1 for d in meta["decode"] if d["ok"]), sum(1 for d in meta["decode"] if not d["ok"])))
    return rc


# ----------------------------------------------------------------------------------------------- baseline-init
def cmd_baseline_init(a):
    sigs = {}
    seen_reports = []
    skipped_prior = []
    for rp in a.reports:
        with open(rp, encoding="utf-8") as f:
            rep = json.load(f)
        seen_reports.append(os.path.basename(rp))
        jev_by_key = {s["key"]: s.get("jev") for s in rep.get("new", []) + rep.get("rose", []) if s.get("jev")}
        # A BASELINE IS A STATEMENT ABOUT THE BUILD UNDER TEST, so it is built from that build's
        # lines only. The report's signature table carries every occurrence, the predecessor's
        # included, and adopting those would write the mis-attribution into the baseline PERMANENTLY
        # - as "expected", under the new build's name, outliving the capture that explains it.
        # Reported, never silent: a skipped key is named below, because a baseline that quietly
        # declines to learn a signature reads exactly like one that has already learnt it.
        for k, s in rep.get("signatures", {}).items():
            if int(s.get("count_cur") or 0) == 0 and int(s.get("count_prior") or 0) > 0:
                skipped_prior.append(k)
                continue
            e = sigs.setdefault(k, {"family": s["family"], "level": s["level"], "max_per_boot": 0, "seen": 0, "jev": None, "prior": s.get("baseline")})
            e["max_per_boot"] = max(e["max_per_boot"], int(s.get("max_per_boot") or 0))
            e["seen"] += int(s.get("count_cur") or s.get("count") or 0)
            j = jev_by_key.get(k)
            if j and (e["jev"] is None or (j.get("confidence") or 0) > (e["jev"].get("confidence") or 0)):
                e["jev"] = j
    rules, fi_rules, ref_rules = [], [], []
    for kd in a.known_defect or []:
        parts = kd.split("=", 2)
        if len(parts) != 3:
            print("bad --known-defect (want REGEX=ISSUE=REASON): %r" % kd); return 2
        rules.append((re.compile(parts[0]), parts[1], parts[2]))
    for kd in a.expected_in_fi or []:
        parts = kd.split("=", 2)
        if len(parts) != 3:
            print("bad --expected-in-fi (want REGEX=ISSUE=REASON): %r" % kd); return 2
        fi_rules.append((re.compile(parts[0]), parts[1], parts[2]))
    for kd in a.issue_ref or []:
        parts = kd.split("=", 1)
        if len(parts) != 2:
            print("bad --issue-ref (want REGEX=ISSUE): %r" % kd); return 2
        ref_rules.append((re.compile(parts[0]), parts[1]))
    out = {"version": VERSION, "generated": utcnow_iso(), "source_reports": seen_reports,
           "note": "normalized SIGNATURE patterns + a reason each; never captured log content. status: expected | benign | known-defect | unsettled. "
                   "max_per_boot is the rise ceiling (rise = > max(ceiling*rise_factor, ceiling+rise_min_delta)).",
           "thresholds": {k: v for k, v in DEFAULT_THRESHOLDS.items()}, "patterns": [], "signatures": {}}
    counts = Counter()
    for k in sorted(sigs):
        e = sigs[k]
        j = e["jev"]
        status, reason, issue, context = None, "", None, None
        for rx, iss, rsn in rules:
            if rx.search(k):
                status, issue, reason = "known-defect", iss, rsn
                break
        if status is None:
            for rx, iss, rsn in fi_rules:
                if rx.search(k):
                    status, issue, reason, context = "expected", iss, rsn, "fault-injection"
                    break
        if status is None and e.get("prior") and e["prior"].get("status") in ("expected", "benign", "known-defect", "unsettled"):
            status, reason, issue, context = e["prior"]["status"], e["prior"].get("reason", ""), e["prior"].get("issue"), e["prior"].get("context")
        if status is None:
            if j is None:
                status, reason = "unsettled", "never judged (no Jev answer in the source reports)"
            elif j.get("choice") == "defect" and (j.get("confidence") or 0) >= 0.5:
                status, reason, issue = "known-defect", "Jev: defect %.2f on the corpus - unfiled; confirm and file or downgrade" % j["confidence"], "unfiled"
            elif j.get("choice") == "expected" and (j.get("confidence") or 0) >= 0.5:
                status, reason = "expected", "Jev: expected %.2f on the corpus" % j["confidence"]
            elif j.get("choice") == "noise" and (j.get("confidence") or 0) >= 0.5:
                status, reason = "benign", "Jev: noise %.2f on the corpus" % j["confidence"]
            else:
                status, reason = "unsettled", "Jev: %s %.2f on the corpus (below 0.5) - a human decision is owed" % (j.get("choice"), j.get("confidence") or 0)
        for rx, iss in ref_rules:
            if rx.search(k):
                issue = iss
        ent = {"status": status, "reason": reason, "max_per_boot": e["max_per_boot"], "family": e["family"], "level": e["level"]}
        if issue:
            ent["issue"] = issue
        if context:
            ent["context"] = context
        if j:
            ent["jev"] = {"choice": j.get("choice"), "confidence": j.get("confidence")}
        out["signatures"][k] = ent
        counts[status] += 1
    for rx, iss, rsn in rules:
        out["patterns"].append({"regex": rx.pattern, "status": "known-defect", "issue": iss, "reason": rsn})
    for rx, iss, rsn in fi_rules:
        out["patterns"].append({"regex": rx.pattern, "status": "expected", "context": "fault-injection", "issue": iss, "reason": rsn})
    # CARRY FORWARD WHAT THESE REPORTS DID NOT SEE. A refresh is built from the reports it is given,
    # so regenerating from one campaign leaves ONLY that campaign's signatures - and a win11-only
    # run would drop every win10 entry, which the next win10 campaign would then meet as "new" and
    # fail on, for a gap the refresh itself created. Measured 2026-10-18: the tracked baseline was
    # eight days old and a three-cell win11 campaign reported 312 NEW SIGNATURES against it, while
    # only three analyze reports survive on this rig - so a plain regeneration was the only route
    # available and it would have silently narrowed the gate.
    # A carried entry keeps its status and SAYS it was carried without being re-observed, so a
    # baseline cannot accumulate stale approvals invisibly.
    carried = 0
    if getattr(a, "merge_from", None):
        with open(a.merge_from, encoding="utf-8") as f:
            prev = json.load(f)
        mark = "carried from %s, not seen in these reports" % (prev.get("generated") or os.path.basename(a.merge_from))
        for k, v in (prev.get("signatures") or {}).items():
            if k in out["signatures"]:
                continue
            ent = dict(v)
            r = str(ent.get("reason") or "")
            ent["reason"] = ("%s [%s]" % (r, mark)) if r else mark
            ent["carried"] = True
            out["signatures"][k] = ent
            counts[ent.get("status") or "unsettled"] += 1
            carried += 1
        have = {p.get("regex") for p in out["patterns"]}
        for pat in (prev.get("patterns") or []):
            if pat.get("regex") not in have:
                out["patterns"].append(pat)
        out["merged_from"] = {"file": os.path.basename(a.merge_from),
                              "generated": prev.get("generated"), "carried": carried}
    with open(a.out, "w", encoding="utf-8") as f:
        json.dump(out, f, indent=1, sort_keys=False)
    if carried:
        print("CARRIED %d signature(s) forward from %s (not seen in these reports)" % (carried, a.merge_from))
    if skipped_prior:
        print("NOT LEARNT: %d signature(s) appeared only in the build the upgrade replaced, so they say nothing about the build under test:" % len(skipped_prior))
        for k in sorted(set(skipped_prior)):
            print("  " + k[:150])
    print("BASELINE %s: %d signatures (%s), %d patterns, from %d report(s)" % (a.out, len(out["signatures"]), ", ".join("%s %d" % kv for kv in sorted(counts.items())), len(out["patterns"]), len(seen_reports)))
    return 0


# ----------------------------------------------------------------------------------------------- attribute
def cmd_attribute(a):
    """WHICH BUILD WROTE THIS? - the ONE attributor, exposed so nothing has to re-implement it.

    THE TWO CALLERS AND WHY THEY EXIST.
    (1) tools/sweep-gate.sh, the CAMPAIGN-level gate. It used to parse the banner itself, with
        `_sg_modver` grepping `module name:` and `Module version:` - the two lines
        winutils/src/log.c DEMOTED TO DEBUG, replaced by one INFO line
        `LogInit: QWTBIRTH module=<m> ver=<a.b.c.d> ...` from
        the same LogInit. MEASURED 2026-10-24 on a real capture
        (scratchpad/dedup-test/logs/files): the candidate's `gui-agent-20261023.log` carries
        `QWTBIRTH module=gui-agent ver=4.3.37.1066` and ZERO legacy banner lines, so `_sg_modver`
        returned EMPTY on it, while the 4.3.35.795 entry fixture - an image predating the demotion -
        was read fine. Over that capture the gate's whole index came out as seven modules with ONE
        version each, every one of them the predecessor's, on a capture that provably holds both
        builds. That is why a campaign gate "could not attribute anything" and why adding a
        capture-wide superseded set to it moved `unaccounted` 26 -> 26: the candidate was invisible
        to it, not absent from the corpus. Two spellings of one fact is two implementations; this
        subcommand is the one.
    (2) A HUMAN READING A LOG (owner 2026-10-24: "make sure it wont happen when you decide to peek
        into logs youself"). Reading a mixed capture by eye is the same mis-attribution with no
        instrument at all, and `--mark` is the answer: it prints the file with every line labelled,
        so a predecessor's error cannot be read as the candidate's.

    OUTPUT, one TSV row per input file, then one ATTRIBUTE-RESULT trailer:
        path <TAB> module <TAB> versions <TAB> verdict <TAB> prior_lines <TAB> unattributable_lines
        <TAB> module_newest <TAB> before_window_lines
    verdict is prior | candidate | unattributable | mixed | unknown. `prior_lines` and
    `unattributable_lines` are 1-based line numbers in the DECODED text (what sweep-gate's `_text`
    prints), so a consumer can drop exactly those lines of a file that holds both builds.
    EXIT: 0 attributed, 1 the named build declared itself NOWHERE in this input (the caller must
    refuse to grade - the corpus cannot carry a verdict about a build that is not in it), 2 nothing
    could be read.
    """
    # AN OPTION THAT LANDED IN THE FILE LIST IS A LOST OPTION, NOT A MISSING FILE. Callers pass
    # `-- <files>` so a log named like a flag cannot be eaten; everything after `--` is positional,
    # so an option written AFTER it is silently swallowed - measured here: `attribute <dir> --
    # <files> --mark <f>` ignored --mark and printed the plain table, with `--mark` reported as one
    # more unreadable path among 26. A `--build` lost that way would be worse: the gate would
    # self-calibrate and never say so.
    stray = [p for p in a.inputs if p.startswith("--")]
    if stray:
        print("attribute: %s came after `--`, so it was read as a FILE, not an option. Put options "
              "before `--`." % ", ".join(stray), file=sys.stderr)
        return 2
    paths = []
    for p in a.inputs:
        if os.path.isdir(p):
            for root, _d, names in os.walk(p):
                paths.extend(os.path.join(root, n) for n in sorted(names))
        else:
            paths.append(p)
    if not paths:
        print("ATTRIBUTE-RESULT files=0 readable=0 - no input", file=sys.stderr)
        return 2
    _meta, files, problems, _ph = load_logs("", paths=paths)
    if not files:
        for kind, what, why in problems[:10]:
            print("attribute: %s %s: %s" % (kind, what, why), file=sys.stderr)
        print("ATTRIBUTE-RESULT files=%d readable=0 - nothing parsed" % len(paths), file=sys.stderr)
        return 2
    scope = build_scope(files, a.build)
    since = parse_iso(a.since) if getattr(a, "since", None) else None
    # THE BUILD UNDER TEST DECLARED ITSELF, or it did not - build_scope()'s answer, the same one
    # compute_metrics reports as candidate_build_absent. None when --build was not given: there is
    # no claim to check, and "-" must not read like a 0 that passed.
    cand_declared = None if scope.candidate_declared_by is None else bool(scope.candidate_declared_by)
    counts = Counter()
    rows = []
    for lf in files:
        vers = sorted({i.get("version") for i in lf.inits if i.get("version")})
        pri, una, old_run = [], [], []
        known = 0
        for l in lf.lines:
            # THE WINDOW IS ASKED OF EVERY LINE, versioned or not: "a previous campaign wrote this"
            # does not depend on anyone declaring a build, which is precisely why the build scope
            # cannot answer it. Reported separately from `prior` because it is a separate fact.
            if since is not None and l.ts is not None and l.ts < since:
                old_run.append(l.idx + 1)
                continue
            if not line_version(lf, l):
                continue
            known += 1
            if scope.prior(lf, l):
                pri.append(l.idx + 1)
            elif scope.unattributable(lf, l):
                una.append(l.idx + 1)
        if not known:
            verdict = "unknown"
        elif len(pri) == known:
            verdict = "prior"
        elif len(una) == known:
            verdict = "unattributable"
        elif pri or una:
            verdict = "mixed"
        else:
            verdict = "candidate"
        counts[verdict] += 1
        # `*` FOR A WHOLE FILE, a list only for a mixed one. A homogeneous file is dropped or kept
        # entire, and printing all 167 line numbers of each of 41 files would make the gate's input
        # larger than the logs it is grading.
        rows.append((lf.path or lf.name, lf.module or "", ",".join(vers), verdict,
                     "*" if verdict == "prior" else (",".join(str(n) for n in pri) or "-"),
                     "*" if verdict == "unattributable" else (",".join(str(n) for n in una) or "-"),
                     # THE MODULE'S NEWEST VERSION IN THIS INPUT, so a consumer can say "superseded
                     # by X" without ordering versions itself. tools/sweep-gate.sh did that ordering
                     # in bash (`sort -V | tail -1`) beside its own copy of the rule; a shell that
                     # has to rank versions is a shell with an implementation of this in it.
                     (scope.builds.get(lf.module) or {}).get("newest") or "",
                     ",".join(str(n) for n in old_run) or "-"))
    if a.mark:
        want = os.path.abspath(a.mark)
        for lf in files:
            if os.path.abspath(lf.path or "") != want:
                continue
            tag = {}
            for l in lf.lines:
                tag[l.idx] = ("PRIOR " if scope.prior(lf, l) else
                              "UNATTR" if scope.unattributable(lf, l) else
                              "CAND  " if line_version(lf, l) else "?     ")
            raw = read_lines(lf.path)
            for i, line in enumerate(raw):
                print("%s %6d | %s" % (tag.get(i, "?     "), i + 1, line))
            break
        else:
            print("attribute: --mark %s is not one of the inputs" % a.mark, file=sys.stderr)
            return 2
    else:
        for r in rows:
            print("\t".join(r))
    print("ATTRIBUTE-RESULT files=%d readable=%d prior=%d candidate=%d unattributable=%d mixed=%d "
          "unknown=%d build=%s candidate_build_absent=%s superseded=%s"
          % (len(paths), len(files), counts["prior"], counts["candidate"], counts["unattributable"],
             counts["mixed"], counts["unknown"], a.build or "-",
             "-" if cand_declared is None else ("0" if cand_declared else "1"),
             ";".join(sorted(".".join(s) for s in scope.superseded)) or "-"))
    return 1 if cand_declared is False else 0


# ----------------------------------------------------------------------------------------------- baseline-audit
def cmd_baseline_audit(a):
    """The tracked baseline must carry the issue references REQUIRED_REFS names; a baseline that lost one is refused."""
    with open(a.baseline, encoding="utf-8") as f:
        b = json.load(f)
    entries = [(k, v) for k, v in (b.get("signatures") or {}).items()] + [(p.get("regex", ""), p) for p in (b.get("patterns") or [])]
    failures = []
    audit_on = True   # GUARD:issuerefs DEFECT: audit_on = False
    for rx_s, status, need in REQUIRED_REFS:
        rx = re.compile(rx_s)
        hits = [(k, v) for k, v in entries if rx.search(k) or (rx_s in k)]
        if not hits:
            failures.append("no baseline entry or pattern matches /%s/" % rx_s)
            continue
        for k, v in hits:
            if status and v.get("status") != status:
                failures.append("%s: status %s, want %s" % (k[:90], v.get("status"), status))
            if "issue" in need and need["issue"] not in str(v.get("issue", "")):
                failures.append("%s: issue %r lacks %r" % (k[:90], v.get("issue"), need["issue"]))
            if "context" in need and v.get("context") != need["context"]:
                failures.append("%s: context %r, want %r" % (k[:90], v.get("context"), need["context"]))
    if not audit_on:
        failures = []
    if failures:
        print("BASELINE-AUDIT FAIL %s: %d required reference(s) missing" % (a.baseline, len(failures)))
        for f in failures:
            print("  " + f)
        return 1
    print("BASELINE-AUDIT OK %s: %d required reference rows present" % (a.baseline, len(REQUIRED_REFS)))
    return 0


# ----------------------------------------------------------------------------------------------- main
def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    d = sub.add_parser("decode"); d.add_argument("pullfile"); d.add_argument("--out", required=True)
    an = sub.add_parser("analyze"); an.add_argument("logsdir"); an.add_argument("--baseline", required=True); an.add_argument("--out", required=True)
    an.add_argument("--summary"); an.add_argument("--since")
    # The build under test, e.g. 4.3.36.981 (the package MANIFEST's file version). Without it the
    # build filter calls the highest version in the capture the build under test, which is right
    # for an upgrade and wrong for a downgrade.
    an.add_argument("--build")
    an.add_argument("--host-utc", help="this host's UTC at the moment the collector ran, so the guest's "
                                       "clock can be checked against a second clock rather than against now"); an.add_argument("--label", default="run"); an.add_argument("--workdir")
    an.add_argument("--jev-cmd", help="override the judge command (tests use a stub)")
    an.add_argument("--jev-max", type=int, default=25, help="questions per call; more items = more calls, each with its own items' state")
    an.add_argument("--no-jev", action="store_true", help="do not call the judge: any item to judge makes the run INCOMPLETE")
    bi = sub.add_parser("baseline-init"); bi.add_argument("reports", nargs="+"); bi.add_argument("--out", required=True)
    bi.add_argument("--known-defect", action="append", help="REGEX=ISSUE=REASON: force known-defect on matching signature keys (repeatable)")
    bi.add_argument("--expected-in-fi", action="append", help="REGEX=ISSUE=REASON: expected ONLY in a fault-injection context (repeatable)")
    bi.add_argument("--issue-ref", action="append", help="REGEX=ISSUE: set the issue reference on matching keys, status unchanged (repeatable)")
    bi.add_argument("--merge-from", help="an existing baseline.json: carry forward every signature these reports did not see, so a refresh built from one campaign cannot DROP another OS family's coverage")
    ba = sub.add_parser("baseline-audit"); ba.add_argument("baseline")
    at = sub.add_parser("attribute", help="which build wrote each of these logs (the ONE attributor)")
    at.add_argument("inputs", nargs="+", help="log files and/or directories of them")
    at.add_argument("--build", help="the build under test (a package_version or a module version); "
                                    "without it the newest series showing a turnover is assumed")
    at.add_argument("--since", help="this run's window start: lines older than it are a PREVIOUS run's "
                                    "and are reported in their own column, because a per-day log is "
                                    "appended to and a build scope cannot tell two runs apart")
    at.add_argument("--mark", help="print THIS input file with every line labelled PRIOR/UNATTR/CAND, "
                                   "for reading a mixed capture by hand")
    a = ap.parse_args(argv)
    if a.cmd == "decode":
        return cmd_decode(a)
    if a.cmd == "analyze":
        return cmd_analyze(a)
    if a.cmd == "attribute":
        return cmd_attribute(a)
    if a.cmd == "baseline-audit":
        return cmd_baseline_audit(a)
    return cmd_baseline_init(a)


if __name__ == "__main__":
    sys.exit(main())
