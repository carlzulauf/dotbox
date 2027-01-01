"""Power and thermal flight recorder, for machines that die without a trace.

  powerlog run          sample once a second into <dir>/<boot id>.csv, fsyncing
                        every line, so a sudden power cut keeps the last second
  powerlog postmortem   at boot: was the last shutdown clean, did the RTC reset
                        (the board lost all power), what the last minutes looked
                        like; also marks this boot as running
  powerlog mark-clean   at shutdown: marks this boot as cleanly stopped
  powerlog report [csv] [--last SECONDS]
                        thermal and battery summary of a log (default: this boot)
  powerlog tail [csv]   follow a log

POWERLOG_DIR (default /var/log/powerlog) and POWERLOG_STATE (default
/var/lib/powerlog/state) override the paths.
"""

import csv
import glob
import json
import os
import re
import statistics
import subprocess
import sys
import time
from datetime import datetime, timezone

LOG_DIR = os.environ.get("POWERLOG_DIR", "/var/log/powerlog")
STATE = os.environ.get("POWERLOG_STATE", "/var/lib/powerlog/state")
KEEP_LOGS = 60  # per-boot CSVs kept, newest first
HHD_STATE = "/etc/hhd/state.yml"

FIELDS = [
    "wall", "boottime_s", "mono_s",
    "ac", "bat_status", "bat_pct", "bat_mv", "bat_ma", "bat_w", "bat_mah",
    "ppt_w", "ppt_avg_w", "hhd_tdp",
    "tctl_c", "edge_c", "acpitz_c", "nvme_c", "wifi_c", "fan_rpm",
    "cpu_busy", "freq_avg_mhz", "freq_max_mhz", "sclk_mhz", "gpu_busy",
    "vddgfx_mv", "vddnb_mv",
    "load1", "mem_avail_mb", "swap_used_mb", "backlight_pct", "top",
]


def read(path, default=""):
    try:
        with open(path) as f:
            return f.read().strip()
    except OSError:
        return default


def num(path, scale=1.0, digits=1):
    v = read(path)
    if not v.lstrip("-").isdigit():
        return ""
    v = int(v) / scale
    return round(v) if digits == 0 else round(v, digits)


def boot_id():
    return read("/proc/sys/kernel/random/boot_id").replace("-", "")


def fsync_dir(path):
    fd = os.open(path, os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def write_durably(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        f.write(text)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, path)
    fsync_dir(os.path.dirname(path))


class Sensors:
    """Finds sysfs paths once; sensors that are missing log as blanks."""

    def __init__(self):
        self.hwmon = {}
        for d in glob.glob("/sys/class/hwmon/hwmon*"):
            self.hwmon.setdefault(read(d + "/name"), d)
        ps = glob.glob("/sys/class/power_supply/*")
        self.bat = next((p for p in ps if read(p + "/type") == "Battery"), None)
        self.ac = next((p for p in ps if read(p + "/type") == "Mains"), None)
        self.freqs = sorted(glob.glob(
            "/sys/devices/system/cpu/cpu*/cpufreq/scaling_cur_freq"))
        self.gpu_busy = next(iter(glob.glob(
            "/sys/class/drm/card*/device/gpu_busy_percent")), None)
        self.backlight = next(iter(glob.glob("/sys/class/backlight/*")), None)
        self.prev_stat = None
        self.prev_procs = {}
        self.hhd_mtime = None
        self.hhd_tdp = ""

    def h(self, name, file, scale=1000.0, digits=1):
        d = self.hwmon.get(name)
        return num(f"{d}/{file}", scale, digits) if d else ""

    def cpu_busy(self):
        parts = read("/proc/stat").split("\n", 1)[0].split()[1:]
        vals = [int(x) for x in parts]
        idle = vals[3] + vals[4]
        total = sum(vals[:8])
        busy = ""
        if self.prev_stat:
            dt = total - self.prev_stat[0]
            if dt > 0:
                busy = round(100 * (1 - (idle - self.prev_stat[1]) / dt), 1)
        self.prev_stat = (total, idle)
        return busy

    def top(self, n=3):
        """Biggest CPU users since the last sample, as name:jiffies."""
        cur, deltas = {}, []
        for pid in os.listdir("/proc"):
            if not pid.isdigit():
                continue
            stat = read(f"/proc/{pid}/stat")
            if not stat:
                continue
            rp = stat.rfind(")")
            comm = stat[stat.find("(") + 1:rp]
            fields = stat[rp + 2:].split()
            ticks = int(fields[11]) + int(fields[12])  # utime + stime
            cur[pid] = ticks
            prev = self.prev_procs.get(pid)
            if prev is not None and ticks > prev:
                deltas.append((ticks - prev, comm))
        self.prev_procs = cur
        deltas.sort(reverse=True)
        return " ".join(f"{c.replace(' ', '_')}:{d}" for d, c in deltas[:n])

    def tdp(self):
        try:
            m = os.stat(HHD_STATE).st_mtime
        except OSError:
            return ""
        if m != self.hhd_mtime:
            self.hhd_mtime = m
            text = read(HHD_STATE)
            got = {k: re.search(rf"^\s*{k}: (\S+)", text, re.M)
                   for k in ("tdp", "fast_limit", "slow_limit")}
            self.hhd_tdp = "/".join(
                (got[k].group(1) if got[k] else "?")
                for k in ("tdp", "fast_limit", "slow_limit"))
        return self.hhd_tdp

    def sample(self):
        r = {f: "" for f in FIELDS}
        r["wall"] = datetime.now(timezone.utc).isoformat(timespec="milliseconds")
        r["boottime_s"] = round(time.clock_gettime(time.CLOCK_BOOTTIME), 3)
        r["mono_s"] = round(time.clock_gettime(time.CLOCK_MONOTONIC), 3)
        if self.ac:
            r["ac"] = read(self.ac + "/online")
        if self.bat:
            b = self.bat
            r["bat_status"] = read(b + "/status")
            r["bat_pct"] = read(b + "/capacity")
            r["bat_mv"] = num(b + "/voltage_now", 1000, 0)
            r["bat_ma"] = num(b + "/current_now", 1000, 0)
            r["bat_mah"] = num(b + "/charge_now", 1000, 0)
            if r["bat_mv"] != "" and r["bat_ma"] != "":
                r["bat_w"] = round(r["bat_mv"] * r["bat_ma"] / 1e6, 2)
            elif read(b + "/power_now"):
                r["bat_w"] = num(b + "/power_now", 1e6, 2)
        r["ppt_w"] = self.h("amdgpu", "power1_input", 1e6, 2)
        r["ppt_avg_w"] = self.h("amdgpu", "power1_average", 1e6, 2)
        r["hhd_tdp"] = self.tdp()
        r["tctl_c"] = self.h("k10temp", "temp1_input")
        r["edge_c"] = self.h("amdgpu", "temp1_input")
        r["acpitz_c"] = self.h("acpitz", "temp1_input")
        r["nvme_c"] = self.h("nvme", "temp1_input")
        wifi = next((n for n in self.hwmon if n.startswith("iwlwifi")), None)
        if wifi:
            r["wifi_c"] = self.h(wifi, "temp1_input")
        r["fan_rpm"] = self.h("gpdfan", "fan1_input", 1, 0)
        r["sclk_mhz"] = self.h("amdgpu", "freq1_input", 1e6, 0)
        r["vddgfx_mv"] = self.h("amdgpu", "in0_input", 1, 0)
        r["vddnb_mv"] = self.h("amdgpu", "in1_input", 1, 0)
        if self.gpu_busy:
            r["gpu_busy"] = read(self.gpu_busy)
        r["cpu_busy"] = self.cpu_busy()
        fs = [int(v) for v in (read(p) for p in self.freqs) if v.isdigit()]
        if fs:
            r["freq_avg_mhz"] = round(statistics.mean(fs) / 1000)
            r["freq_max_mhz"] = round(max(fs) / 1000)
        r["load1"] = read("/proc/loadavg").split(" ")[0]
        mem = dict(re.findall(r"^(\w+):\s+(\d+)", read("/proc/meminfo"), re.M))
        if "MemAvailable" in mem:
            r["mem_avail_mb"] = int(mem["MemAvailable"]) // 1024
            r["swap_used_mb"] = (int(mem["SwapTotal"]) - int(mem["SwapFree"])) // 1024
        if self.backlight:
            cur, mx = read(self.backlight + "/brightness"), read(self.backlight + "/max_brightness")
            if cur.isdigit() and mx.isdigit() and int(mx):
                r["backlight_pct"] = round(100 * int(cur) / int(mx))
        r["top"] = self.top()
        return r


def memory_config():
    """RAM speed and dedicated VRAM: BIOS settings that a power cut can reset."""
    dmi = sh("dmidecode", "-t", "memory")
    speeds = sorted(set(re.findall(r"Configured Memory Speed: (\d+ \S+)", dmi)))
    vram = [num(p, 1024 * 1024, 0) for p in sorted(glob.glob(
        "/sys/class/drm/card*/device/mem_info_vram_total"))]
    return (f"RAM {', '.join(speeds) or 'unknown'}; "
            f"VRAM {', '.join(f'{v} MB' for v in vram) or 'unknown'}")


def prune():
    logs = sorted(glob.glob(os.path.join(LOG_DIR, "*.csv")),
                  key=os.path.getmtime, reverse=True)
    for old in logs[KEEP_LOGS:]:
        os.remove(old)
    reports = sorted(glob.glob(os.path.join(LOG_DIR, "postmortem-*.txt")),
                     key=os.path.getmtime, reverse=True)
    for old in reports[KEEP_LOGS:]:
        os.remove(old)


def run():
    # flushed: stdout is a pipe to the journal, and a power cut loses the buffer
    print(f"memory config: {memory_config()}", flush=True)
    os.makedirs(LOG_DIR, exist_ok=True)
    prune()
    path = os.path.join(LOG_DIR, boot_id() + ".csv")
    new = not os.path.exists(path)
    sensors = Sensors()
    sensors.cpu_busy()
    sensors.top()
    with open(path, "a", newline="") as f:
        w = csv.DictWriter(f, FIELDS)
        if new:
            w.writeheader()
            fsync_dir(LOG_DIR)
        while True:
            start = time.monotonic()
            try:
                row = sensors.sample()
            except Exception as e:  # never die over one bad read
                print(f"sample failed: {e!r}", file=sys.stderr)
                time.sleep(1)
                continue
            w.writerow(row)
            f.flush()
            os.fsync(f.fileno())
            time.sleep(max(0.0, 1.0 - (time.monotonic() - start)))


def load(path):
    with open(path, newline="") as f:
        return list(csv.DictReader(f))


def floats(rows, key):
    out = []
    for r in rows:
        try:
            out.append(float(r[key]))
        except (ValueError, KeyError, TypeError):
            pass
    return out


def summarize(rows, temp_target=None):
    """Thermal and battery summary lines for a list of samples."""
    if not rows:
        return ["(no samples)"]
    out = []
    span = float(rows[-1]["boottime_s"]) - float(rows[0]["boottime_s"])
    on_bat = [r for r in rows if r.get("ac") == "0"]
    out.append(f"samples: {len(rows)} over {span / 60:.1f} min "
               f"({len(on_bat)} on battery), {rows[0]['wall']} .. {rows[-1]['wall']}")

    def stat(key, unit, label=None):
        v = floats(rows, key)
        if not v:
            return
        p95 = sorted(v)[int(0.95 * (len(v) - 1))]
        out.append(f"{label or key:>10}: max {max(v):6.1f}{unit}  p95 {p95:6.1f}{unit}"
                   f"  mean {statistics.mean(v):6.1f}{unit}")

    stat("tctl_c", "C", "Tctl")
    stat("edge_c", "C", "GPU edge")
    stat("acpitz_c", "C", "ACPI zone")
    stat("nvme_c", "C", "NVMe")
    stat("fan_rpm", "", "fan rpm")
    stat("ppt_w", "W", "PPT")
    stat("bat_w", "W", "battery")

    tctl = floats(rows, "tctl_c")
    if tctl:
        marks = [85, 90, 95, 100]
        if temp_target and temp_target not in marks:
            marks.append(temp_target)
        out.append("  Tctl time at or above: " + ", ".join(
            f"{m}C {sum(1 for t in tctl if t >= m)}s" for m in sorted(marks)))

    # Tctl against package power: the number to compare before/after a repaste.
    buckets = {}
    for r in rows:
        try:
            p, t = float(r["ppt_w"]), float(r["tctl_c"])
        except (ValueError, KeyError):
            continue
        b = int(p // 5) * 5
        buckets.setdefault(b, []).append(t)
    full = {b: ts for b, ts in buckets.items() if len(ts) >= 10}
    if full:
        out.append("  Tctl by PPT (median, n>=10):")
        for b in sorted(full):
            ts = full[b]
            out.append(f"    {b:2d}-{b + 5:2d}W  {statistics.median(ts):5.1f}C"
                       f"  max {max(ts):5.1f}C  n={len(ts)}")

    if on_bat:
        mv = floats(on_bat, "bat_mv")
        pct = floats(on_bat, "bat_pct")
        if mv:
            out.append(f"  battery: {min(mv) / 1000:.3f}-{max(mv) / 1000:.3f} V, "
                       f"{min(pct):.0f}-{max(pct):.0f}%")
        # Sag: voltage at the highest draw vs at the lowest, a sign of weak cells
        pairs = [(float(r["bat_w"]), float(r["bat_mv"])) for r in on_bat
                 if r.get("bat_w") and r.get("bat_mv")]
        if len(pairs) > 20:
            pairs.sort()
            lo, hi = pairs[: len(pairs) // 10], pairs[-(len(pairs) // 10):]
            out.append(
                f"  sag: {statistics.mean(m for _, m in lo) / 1000:.3f} V at "
                f"{statistics.mean(w for w, _ in lo):.1f} W vs "
                f"{statistics.mean(m for _, m in hi) / 1000:.3f} V at "
                f"{statistics.mean(w for w, _ in hi):.1f} W")
    return out


def hhd_temp_target():
    m = re.search(r"^\s*temp_target: (\d+)", read(HHD_STATE), re.M)
    return int(m.group(1)) if m else None


def current_log():
    return os.path.join(LOG_DIR, boot_id() + ".csv")


def report(args):
    last = None
    if "--last" in args:
        i = args.index("--last")
        last = float(args[i + 1])
        args = args[:i] + args[i + 2:]
    path = args[0] if args else current_log()
    rows = load(path)
    if last and rows:
        end = float(rows[-1]["boottime_s"])
        rows = [r for r in rows if float(r["boottime_s"]) >= end - last]
    print(path)
    print("\n".join(summarize(rows, hhd_temp_target())))


def tail(args):
    path = args[0] if args else current_log()
    # (header, field, width, scale): scale converts milli-units to whole units
    cols = [("time", "wall", 8, None), ("ac", "ac", 2, None),
            ("bat%", "bat_pct", 4, None), ("volts", "bat_mv", 6, 1000),
            ("amps", "bat_ma", 6, 1000), ("bat_w", "bat_w", 6, None),
            ("ppt_w", "ppt_w", 6, None), ("tctl", "tctl_c", 5, None),
            ("edge", "edge_c", 5, None), ("fan", "fan_rpm", 5, None),
            ("cpu%", "cpu_busy", 5, None), ("mhz", "freq_avg_mhz", 5, None)]

    def cell(value, width, scale):
        if scale and value:
            try:
                value = f"{float(value) / scale:.2f}"
            except ValueError:
                pass
        return value.rjust(width)

    def show(line):
        row = next(csv.reader([line]))
        if row and row[0] != "wall" and len(row) == len(FIELDS):
            d = dict(zip(FIELDS, row))
            d["wall"] = d["wall"][11:19]
            cells = [cell(d[f], w, sc) for _, f, w, sc in cols]
            print("  ".join(cells + [d["top"]]), flush=True)

    print("  ".join([h.rjust(w) for h, _, w, _ in cols] + ["top"]))
    with open(path) as f:
        for line in f.readlines()[-20:]:
            show(line)
        while True:
            line = f.readline()
            if line:
                show(line)
            else:
                time.sleep(0.5)


def sh(*cmd):
    try:
        return subprocess.run(cmd, capture_output=True, text=True, timeout=60).stdout
    except (OSError, subprocess.TimeoutExpired) as e:
        return f"({cmd[0]} failed: {e})\n"


def postmortem():
    cur = boot_id()
    prev_state = read(STATE)
    write_durably(STATE, f"running {cur}\n")

    try:
        boots = json.loads(sh("journalctl", "--list-boots", "-o", "json"))
    except json.JSONDecodeError:
        boots = []
    ids = [b["boot_id"] for b in boots]
    if cur not in ids or ids.index(cur) == 0:
        print("<5>no previous boot in the journal")
        return
    prev = boots[ids.index(cur) - 1]
    prev_id = prev["boot_id"]
    prev_last = prev["last_entry"] / 1e6

    lines = []
    verdicts = []

    word, state_id = (prev_state.split() + ["", ""])[:2]
    if state_id != prev_id:
        clean = None
        lines.append(f"shutdown marker: none for {prev_id} (state file: {prev_state!r})")
    else:
        clean = word == "clean"
        lines.append(f"shutdown marker: {word}")
    if clean is False:
        verdicts.append("UNCLEAN shutdown")
    elif clean is True:
        verdicts.append("clean shutdown")
    else:
        verdicts.append("shutdown unknown")

    rtc = sh("journalctl", "-b", "0", "-k", "-o", "cat", "-g", "setting system clock to")
    m = re.search(r"setting system clock to (\S+?)(?:Z| UTC)", rtc)
    if m:
        rtc_t = datetime.fromisoformat(m.group(1)).replace(tzinfo=timezone.utc).timestamp()
        reset = rtc_t < prev_last - 120
        lines.append(f"RTC at boot: {m.group(1)}; previous boot's last journal entry: "
                     f"{datetime.fromtimestamp(prev_last, timezone.utc).isoformat()}")
        if reset:
            verdicts.append("RTC RESET (board lost all power, CMOS too)")
            lines.append("  the RTC went backwards: the RTC/CMOS power well lost power, "
                         "so the battery cut out or was disconnected")
    else:
        lines.append("RTC at boot: no rtc_cmos message found")

    logged = re.findall(r"^memory config: (.+)$", sh(
        "journalctl", "-b", prev_id, "-u", "powerlog", "-o", "cat", "--no-pager"), re.M)
    lines.append(f"memory config, previous boot: {logged[-1] if logged else 'not logged'}")
    lines.append(f"memory config, this boot: {memory_config()}")

    lines.append("")
    log = os.path.join(LOG_DIR, prev_id + ".csv")
    if os.path.exists(log):
        rows = load(log)
        if rows:
            r = rows[-1]
            lines.append(f"last powerlog sample: {r['wall']} uptime {float(r['boottime_s']):.0f}s "
                         f"ac={r['ac']} bat={r['bat_pct']}% {r['bat_mv']}mV {r['bat_w']}W "
                         f"ppt={r['ppt_w']}W Tctl={r['tctl_c']}C fan={r['fan_rpm']}")
            if r.get("ac") == "0":
                verdicts.append(f"on battery at {r['bat_pct']}%")
            lines.append("")
            lines.append("last 5 minutes:")
            end = float(rows[-1]["boottime_s"])
            lines += ["  " + s for s in summarize(
                [x for x in rows if float(x["boottime_s"]) >= end - 300], hhd_temp_target())]
            lines.append("")
            lines.append("whole boot:")
            lines += ["  " + s for s in summarize(rows, hhd_temp_target())]
            lines.append("")
            lines.append("last 30 samples:")
            with open(log) as f:
                lines.append("  " + f.readline().rstrip())
                lines += ["  " + l.rstrip() for l in f.readlines()[-30:]]
    else:
        lines.append(f"no powerlog for the previous boot ({log})")

    lines.append("")
    lines.append("pstore (kernel panic / oops dumps saved to EFI by the previous boot):")
    found = [p for p in glob.glob("/var/lib/systemd/pstore/**", recursive=True)
             if os.path.isfile(p) and os.path.getmtime(p) > time.time() - 600]
    lines += [f"  {p}" for p in found] or ["  none"]
    if found:
        verdicts.append("KERNEL PANIC RECORDED")

    lines.append("")
    lines.append("hardware errors (rasdaemon):")
    lines += ["  " + l for l in sh("ras-mc-ctl", "--summary").splitlines()] or ["  none"]

    lines.append("")
    lines.append("previous boot, last 40 warnings and worse:")
    lines += ["  " + l for l in sh("journalctl", "-b", prev_id, "-p", "warning",
                                   "-n", "40", "--no-pager").splitlines()]
    lines.append("")
    lines.append("previous boot, last 25 entries:")
    lines += ["  " + l for l in sh("journalctl", "-b", prev_id, "-n", "25",
                                   "--no-pager").splitlines()]

    summary = f"previous boot {prev_id}: " + "; ".join(verdicts)
    report_path = os.path.join(LOG_DIR, f"postmortem-{prev_id}.txt")
    write_durably(report_path, summary + "\n\n" + "\n".join(lines) + "\n")
    bad = clean is False or any("RESET" in v or "PANIC" in v for v in verdicts)
    print(f"{'<3>' if bad else '<6>'}{summary} (report: {report_path})")


def mark_clean():
    write_durably(STATE, f"clean {boot_id()}\n")


def main():
    cmd, args = (sys.argv[1], sys.argv[2:]) if len(sys.argv) > 1 else ("", [])
    if cmd == "run":
        run()
    elif cmd == "postmortem":
        postmortem()
    elif cmd == "mark-clean":
        mark_clean()
    elif cmd == "report":
        report(args)
    elif cmd == "tail":
        tail(args)
    else:
        print(__doc__)
        sys.exit(0 if cmd in ("-h", "--help") else 2)


if __name__ == "__main__":
    main()
