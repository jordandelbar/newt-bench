# python3 tools/report.py results/<run>.tar.gz ../newt/default/docs/src/benchmark-data.js
import csv
import datetime as dt
import json
import sys
import tarfile
import tempfile
from pathlib import Path

PROTOCOLS = ("grpc", "http")


def ts(text):
    return dt.datetime.fromisoformat(text.replace("Z", "+00:00"))


def run_dir(arg):
    path = Path(arg)
    if path.is_dir():
        return path
    out = Path(tempfile.mkdtemp())
    with tarfile.open(path) as tar:
        tar.extractall(out, filter="data")
    return next(out.iterdir())


def gpu_samples(root):
    rows = csv.reader(open(root / "gpu-timeseries.csv"), skipinitialspace=True)
    return [
        (dt.datetime.strptime(r[0], "%Y/%m/%d %H:%M:%S.%f").replace(tzinfo=dt.timezone.utc), int(r[3]))
        for r in rows
        if len(r) > 3 and r[3].isdigit()
    ]


def summarize_server(d, events, gpu, concurrency, missing, tag):
    samples = [
        (ts(r["timestamp"]), float(r["cpu_percent"]), float(r["rss_mib"]))
        for r in csv.DictReader(open(d / "container-timeseries.csv"))
        if r["rss_mib"]
    ]
    at = {e["phase"]: ts(e["timestamp"]) for e in events if e["phase"] not in ("measure", "warmup")}
    # A sample covers the second before its timestamp.
    idle = [s for s in samples if at["ready"] + dt.timedelta(seconds=1.2) <= s[0] <= at["idle"]]
    before = int((d / "gpu-memory-before.txt").read_text())
    entry = {
        "idleRssMiB": round(sum(s[2] for s in idle) / len(idle)),
        "idleCpuPct": round(sum(s[1] for s in idle) / len(idle), 1),
        "peakRssMiB": round(max(s[2] for s in samples)),
        "startupS": float((d / "startup-seconds.txt").read_text()),
        "idleGpuMiB": int((d / "gpu-memory-idle.txt").read_text()) - before,
        "peakGpuMiB": max(m for t, m in gpu if at["ready"] <= t <= at["done"]) - before,
        "points": {p: [] for p in PROTOCOLS},
    }
    # A step ends at the next event, a warm-up included.
    steps = [e for e in events if e["phase"] in ("measure", "warmup", "done")]
    for start, end in zip(steps, steps[1:]):
        if start["phase"] != "measure":
            continue
        proto, conc = start["protocol"], int(start["concurrency"])
        result = d / f"{proto}-c{conc}.csv"
        if not result.exists():
            continue
        row = next(csv.DictReader(open(result)))
        # The first 3 s of a step are perf_analyzer ramping up.
        window = [s for s in samples if ts(start["timestamp"]) + dt.timedelta(seconds=3) <= s[0] <= ts(end["timestamp"])]
        cpu = sum(s[1] for s in window) / len(window)
        rate = float(row["Inferences/Second"])
        entry["points"][proto].append({
            "c": conc,
            "rate": round(rate, 1),
            "p50": round(float(row["p50 latency"]) / 1000, 2),
            "p99": round(float(row["p99 latency"]) / 1000, 2),
            "cpuPct": round(cpu),
            "cpuMsPerInf": round(cpu * 10 / rate, 2),  # % of one core over inferences/s, in ms
            "rssMiB": round(max(s[2] for s in window)),
        })
    for proto in PROTOCOLS:
        seen = {p["c"] for p in entry["points"][proto]}
        missing += [f"{tag} {proto} c{c}" for c in concurrency if c not in seen]
    return entry


def compare_outputs(by_server, servers, missing, tag):
    outputs = {}
    for s in servers:
        f = by_server[s]["dir"] / "output.json"
        if f.exists():
            outputs[s] = json.loads(f.read_text())[0]["data"]
        else:
            missing.append(f"{tag}/{s} output")
    if "newt" not in outputs:
        return {}
    ref = outputs["newt"]
    top = max(range(len(ref)), key=ref.__getitem__)
    return {
        s: {
            "top1": max(range(len(o)), key=o.__getitem__),
            "top1Matches": max(range(len(o)), key=o.__getitem__) == top,
            "maxAbsDiff": max(abs(a - b) for a, b in zip(o, ref)),
        }
        for s, o in outputs.items()
    }


def summarize(root):
    meta = json.loads((root / "meta.json").read_text())
    servers = meta["servers"]
    images = {
        "newt": meta["newt_image"],
        "triton": meta["triton_image"],
        "triton-ort132": meta["triton_image"],
        "triton-pinned16": meta["triton_image"],
        "triton-old": meta["triton_old_image"],
    }
    events = list(csv.DictReader(open(root / "events.csv")))
    sizes = {row[0]: int(row[2]) for row in csv.reader(open(root / "images.csv"))}
    gpu = gpu_samples(root)
    data = {
        "run": meta["run_id"],
        "newtCommit": meta["newt_commit"],
        "benchCommit": meta["bench_commit"],
        "gpu": next(csv.DictReader(open(root / "gpu.csv"), skipinitialspace=True))["name"],
        "gpuType": meta["gpu_type"],
        "cpu": meta["cpu"],
        "serverCpus": len(meta["server_cpuset"].split(",")),
        "perfAnalyzer": meta["perf_analyzer"],
        "servers": servers,
        "images": {s: images[s] for s in servers},
        "imageGB": {s: sizes[images[s]] / 1e9 for s in servers},
        "rounds": [],
        "outputs": {},
        "missing": [],
    }
    for rnd in range(1, meta["rounds"] + 1):
        passes = {}
        for pass_ in meta["passes"]:
            passes[pass_] = {}
            for server in servers:
                tag = f"round{rnd}/{pass_}/{server}"
                mine = [e for e in events if e["round"] == str(rnd) and e["pass"] == pass_ and e["server"] == server]
                if not mine or mine[-1]["phase"] != "done":
                    data["missing"].append(tag)
                    continue
                passes[pass_][server] = summarize_server(root / tag, mine, gpu, meta["concurrency"], data["missing"], tag)
                passes[pass_][server]["dir"] = root / tag
            data["outputs"][f"round{rnd}/{pass_}"] = compare_outputs(passes[pass_], [s for s in servers if s in passes[pass_]], data["missing"], f"round{rnd}/{pass_}")
            for entry in passes[pass_].values():
                del entry["dir"]
        data["rounds"].append(passes)
    return data


def tables(data):
    servers = data["servers"]
    out = []
    for rnd, passes in enumerate(data["rounds"], 1):
        for pass_, by_server in passes.items():
            for proto in PROTOCOLS:
                out.append(f"\nround {rnd}, {pass_}, {proto}: inferences/s, p99 ms\n")
                out.append("| Concurrency | " + " | ".join(servers) + " |")
                out.append("|---" * (len(servers) + 1) + "|")
                rows = {}
                for s in by_server:
                    for p in by_server[s]["points"][proto]:
                        rows.setdefault(p["c"], {})[s] = f"{p['rate']:.0f}, {p['p99']}"
                for c in sorted(rows):
                    out.append(f"| {c} | " + " | ".join(rows[c].get(s, "") for s in servers) + " |")
    out.append("\nOutputs against newt's: " + json.dumps(data["outputs"], indent=1))
    out.append("Missing: " + (", ".join(data["missing"]) or "nothing"))
    return "\n".join(out)


if __name__ == "__main__":
    data = summarize(run_dir(sys.argv[1]))
    if len(sys.argv) > 2:
        Path(sys.argv[2]).write_text(
            f"// Generated by newt-bench tools/report.py from run {data['run']}.\n"
            f"const BENCH = {json.dumps(data, indent=1)};\n"
        )
    print(tables(data))
