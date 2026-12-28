#!/usr/bin/env python3
"""Helper of run.sh: records runs, compares results across languages, writes
the report. Standard library only.

  report.py record RAW LANG WORKLOAD RUN OUTPUT [DUMP]
  report.py verify RAW WORKLOAD
  report.py write RAW OUTDIR
"""

import datetime
import hashlib
import json
import os
import platform
import statistics
import sys

HERE = os.path.dirname(os.path.abspath(__file__))

# Display order and numbers of the workloads (README.md of this folder).
WORKLOADS = [
    ("tree", "1"),
    ("small-writes", "2"),
    ("history", "3"),
    ("large", "4"),
    ("reads", "5"),
    ("encryption", "6a"),
    ("unlock", "6b"),
    ("seal", "7"),
    ("signatures", "8"),
    ("exchange", "9"),
    ("merge", "10"),
    ("open", "11"),
    ("check", "12"),
]
LANGS = ["dart", "go", "rust", "kotlin", "kotlin-warm", "elixir", "typescript", "blood"]
# Column titles; kotlin-warm is Kotlin's figure after warm-up in one JVM (run.sh, BENCH_WARM).
TITLES = {"dart": "Dart", "go": "Go", "rust": "Rust", "kotlin": "Kotlin", "kotlin-warm": "Kotlin warm",
          "elixir": "Elixir", "typescript": "TypeScript", "blood": "Blood"}
# Phases reported with throughput.
THROUGHPUT = {"large"}


def canonical_hash(path):
    with open(path, "rb") as f:
        data = json.load(f)
    text = json.dumps(data, sort_keys=True, separators=(",", ":"), ensure_ascii=True)
    return hashlib.sha256(text.encode()).hexdigest()


def load(raw):
    with open(raw) as f:
        return [json.loads(line) for line in f if line.strip()]


def record(raw, lang, workload, run, output, dump=None):
    with open(output) as f:
        lines = [line for line in f.read().splitlines() if line.strip()]
    if not lines:
        sys.exit(f"{lang} {workload}: no output")
    r = json.loads(lines[-1])
    if r.get("lang") != lang or r.get("workload") != workload:
        sys.exit(f"{lang} {workload}: the output is for {r.get('lang')} {r.get('workload')}")
    r["run"] = int(run)
    if dump:
        r["dump"] = canonical_hash(dump)
    with open(raw, "a") as f:
        f.write(json.dumps(r, sort_keys=True) + "\n")


def verify(raw, workload):
    """Every run of every language must report the same checks, and the
    dumps of the first runs must be equal."""
    rs = [r for r in load(raw) if r["workload"] == workload]
    first = {}
    bad = []
    for r in rs:
        key = (tuple(r["check"]), r.get("dump"))
        ref = first.setdefault(r["lang"], key)
        if key[0] != ref[0]:
            bad.append(f"{r['lang']} run {r['run']}: check {r['check']} differs from run 1: {list(ref[0])}")
        if "dump" in r and r["dump"] != ref[1]:
            bad.append(f"{r['lang']} run {r['run']}: dump differs from run 1")
    langs = sorted(first)
    for lang in langs[1:]:
        a, b = first[langs[0]], first[lang]
        if a[0] != b[0]:
            bad.append(f"{workload}: {langs[0]} reports {list(a[0])}, {lang} {list(b[0])}")
        if a[1] != b[1]:
            bad.append(f"{workload}: the dumps of {langs[0]} and {lang} differ")
    for line in bad:
        print("MISMATCH " + line, file=sys.stderr)
    sys.exit(1 if bad else 0)


def fmt_time(s):
    if s >= 1:
        return f"{s:.2f} s"
    if s >= 0.001:
        return f"{s * 1e3:.1f} ms"
    return f"{s * 1e6:.0f} µs"


def fmt_size(n):
    if n >= 1 << 20:
        return f"{n / (1 << 20):.1f} MiB"
    return f"{n / 1024:.0f} KiB"


def version(lang):
    if lang == "kotlin-warm":
        lang = "kotlin"
    try:
        with open(os.path.join(HERE, lang, "out", "version.txt")) as f:
            return f.read().strip()
    except OSError:
        return "?"


def read_text(path):
    try:
        with open(path) as f:
            return f.read()
    except OSError:
        return ""


def machine():
    """CPU, cores, memory and operating system, as far as the system tells."""
    cpu = ""
    info = read_text("/proc/cpuinfo")
    for line in info.splitlines():
        if line.lower().startswith(("model name", "hardware", "cpu model")):
            cpu = line.split(":", 1)[1].strip()
            break
    if not cpu or cpu == "-":
        try:
            import subprocess
            out = subprocess.run(["lscpu"], capture_output=True, text=True).stdout
            fields = dict(l.split(":", 1) for l in out.splitlines() if ":" in l)
            vendor = fields.get("Vendor ID", "").strip()
            model = fields.get("Model name", "").strip()
            cpu = " ".join(x for x in (vendor, model if model != "-" else "") if x) or cpu
        except OSError:
            pass
    if not cpu and platform.system() == "Darwin":
        try:
            import subprocess
            cpu = subprocess.run(["sysctl", "-n", "machdep.cpu.brand_string"], capture_output=True,
                                 text=True).stdout.strip()
        except OSError:
            pass
    mem = None
    for line in read_text("/proc/meminfo").splitlines():
        if line.startswith("MemTotal:"):
            mem = int(line.split()[1]) * 1024
    if mem is None and platform.system() == "Darwin":
        try:
            import subprocess
            mem = int(subprocess.run(["sysctl", "-n", "hw.memsize"], capture_output=True, text=True).stdout)
        except (OSError, ValueError):
            pass
    os_name = platform.platform()
    if platform.system() == "Darwin" and platform.mac_ver()[0]:
        os_name = f"macOS {platform.mac_ver()[0]}"
    for line in read_text("/etc/os-release").splitlines():
        if line.startswith("PRETTY_NAME="):
            os_name = line.split("=", 1)[1].strip('"') + f", kernel {platform.release()}"
    return {
        "cpu": cpu or platform.processor() or "?",
        "arch": platform.machine(),
        "cores": os.cpu_count(),
        "memory_gib": round(mem / (1 << 30), 1) if mem else None,
        "os": os_name,
        "python": platform.python_version(),
    }


def write(raw, outdir):
    rs = load(raw)
    langs = [l for l in LANGS if any(r["lang"] == l for r in rs)]
    numbers = dict(WORKLOADS)
    order = {w: i for i, (w, _) in enumerate(WORKLOADS)}
    # (workload, phase) -> lang -> {seconds: [...], ops, bytes}
    phases, sizes, checks = {}, {}, {}
    phase_order = {}
    for r in sorted(rs, key=lambda r: (order.get(r["workload"], 99), r["run"])):
        w = r["workload"]
        for i, p in enumerate(r["phases"]):
            phase_order.setdefault((w, p["name"]), i)
            e = phases.setdefault((w, p["name"]), {}).setdefault(
                r["lang"], {"seconds": [], "ops": p["ops"], "bytes": p.get("bytes", 0)})
            e["seconds"].append(p["seconds"])
        if r["run"] == 1:
            for name, n in r["sizes"].items():
                sizes.setdefault((w, name), {})[r["lang"]] = n
            checks.setdefault(w, {})[r["lang"]] = r["check"]
    keys = sorted(phases, key=lambda k: (order.get(k[0], 99), phase_order[k]))

    scale = rs[0]["scale"] if rs else None
    runs = max((r["run"] for r in rs), default=0)
    meta = {
        "date": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%d %H:%M UTC"),
        "scale": scale,
        "runs": runs,
        "machine": machine(),
        "toolchains": {l: version(l) for l in langs},
    }
    results = []
    for k in keys:
        for lang, e in phases[k].items():
            s = e["seconds"]
            results.append({
                "workload": k[0], "phase": k[1], "lang": lang, "ops": e["ops"], "bytes": e["bytes"],
                "seconds": s, "median": statistics.median(s), "min": min(s), "max": max(s),
            })
    out = {"meta": meta, "results": results,
           "sizes": [{"workload": w, "name": n, "lang": l, "bytes": b}
                     for (w, n), by in sorted(sizes.items(), key=lambda x: order.get(x[0][0], 99))
                     for l, b in by.items()],
           "checks": checks}
    with open(os.path.join(outdir, "results.json"), "w") as f:
        json.dump(out, f, indent=1)
        f.write("\n")

    md = ["# Amqhora benchmark results", ""]
    m = meta["machine"]
    md.append(f"{meta['date']}; scale {scale}, {runs} runs per workload.")
    md.append("")
    md.append(f"- Machine: {m['cpu']} ({m['arch']}), {m['cores']} cores, "
              f"{m['memory_gib'] or '?'} GiB RAM; {m['os']}")
    md.append("- Toolchains: " + "; ".join(f"{TITLES.get(l, l)}: {v}" for l, v in meta["toolchains"].items()
                                           if l != "kotlin-warm"))
    md.append("")
    md.append("Wall time of the timed operations only: median, then the fastest run in brackets. "
              "Every language gave the same results (checks and dumps); see `README.md` for the workloads.")
    if "kotlin-warm" in langs:
        md.append("")
        md.append("*Kotlin* is a new JVM per run, like every other language. *Kotlin warm* repeats the workload "
                  "in one JVM and reports the last repetition (`BENCH_WARM`, default 5): the figure of a "
                  "long-running process after JIT compilation.")
    md.append("")
    md.append("| # | Workload | Phase | Ops | " + " | ".join(TITLES.get(l, l) for l in langs) + " |")
    md.append("|---|---|---|--:|" + "--:|" * len(langs))
    for k in keys:
        w, name = k
        ops = next(iter(phases[k].values()))["ops"]
        cells = []
        for lang in langs:
            e = phases[k].get(lang)
            if not e:
                cells.append("–")
                continue
            med, low = statistics.median(e["seconds"]), min(e["seconds"])
            cell = f"{fmt_time(med)} ({fmt_time(low)})"
            if w in THROUGHPUT and e["bytes"] and med > 0:
                cell += f", {e['bytes'] / (1 << 20) / med:.0f} MiB/s"
            cells.append(cell)
        md.append(f"| {numbers.get(w, '?')} | {w} | {name} | {ops:,} | " + " | ".join(cells) + " |")
    if sizes:
        md += ["", "File sizes after the workload (first run):", ""]
        md.append("| # | Workload | File | " + " | ".join(TITLES.get(l, l) for l in langs) + " |")
        md.append("|---|---|---|" + "--:|" * len(langs))
        for (w, name), by in sorted(sizes.items(), key=lambda x: order.get(x[0][0], 99)):
            cells = [fmt_size(by[l]) if l in by else "–" for l in langs]
            md.append(f"| {numbers.get(w, '?')} | {w} | {name} | " + " | ".join(cells) + " |")
    with open(os.path.join(outdir, "results.md"), "w") as f:
        f.write("\n".join(md) + "\n")


def main(argv):
    if len(argv) >= 6 and argv[0] == "record":
        record(*argv[1:7])
    elif len(argv) == 3 and argv[0] == "verify":
        verify(argv[1], argv[2])
    elif len(argv) == 3 and argv[0] == "write":
        write(argv[1], argv[2])
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main(sys.argv[1:])
