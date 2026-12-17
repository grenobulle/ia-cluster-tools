#!/usr/bin/env python3
# ---------------------------------------------------------------------------
# Fichier : monitor.py
# Paquet  : ollama-cluster 2.3.0 (2026-12-16)
# Modifié : 2026-12-16   (dernière modification du contenu de ce fichier)
# Rôle    : Collecteur de mesures : agent (workers) et serveur web + API JSON (master)
# Où      : lancé par 04_monitor.sh
# ---------------------------------------------------------------------------
# monitor.py : moniteur du cluster (bibliothèque standard Python uniquement). Lancé par 04_monitor.sh.
#
#   monitor.py agent    sur chaque worker : mesure la machine et la publie sur http://<ip>:<port>/metrics
#   monitor.py server   sur le master : mesure le master, interroge les agents et llama-server,
#                       sert le tableau de bord web (monitor.html) et l'API JSON
#
# Configuration : variables d'environnement exportées par 04_monitor.sh (voir config.env).
import base64
import collections
import csv
import io
import platform
import struct
import hmac
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from urllib.parse import parse_qs, quote, urlparse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.error import HTTPError, URLError
from urllib.request import Request, urlopen

HERE = os.path.dirname(os.path.abspath(__file__))
CLK_TCK = os.sysconf("SC_CLK_TCK") if hasattr(os, "sysconf") else 100
PAGE = os.sysconf("SC_PAGE_SIZE") if hasattr(os, "sysconf") else 4096


def env(name, default=""):
    v = os.environ.get(name)
    return default if v is None or v == "" else v


def envf(name, default):
    try:
        return float(env(name, str(default)))
    except ValueError:
        return float(default)


def num(x):
    """Valeur numérique ou None ('[N/A]', '[Not Supported]', vide...)."""
    try:
        return float(str(x).strip())
    except (ValueError, TypeError):
        return None


def run(cmd, timeout=4):
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        return r.returncode, r.stdout
    except (OSError, subprocess.SubprocessError):
        return 127, ""


def read(path):
    try:
        with open(path, "r") as f:
            return f.read()
    except OSError:
        return ""


# ---------------------------------------------------------------------------
# Mesures locales d'une machine
# ---------------------------------------------------------------------------
GPU_FIELDS = [
    # (jeu de champs essayé en premier, ..., repli minimal)
    "index,name,utilization.gpu,utilization.memory,memory.used,memory.total,temperature.gpu,power.draw,"
    "power.limit,clocks.sm,clocks.max.sm,clocks.mem,fan.speed,pstate,clocks_throttle_reasons.active",
    "index,name,utilization.gpu,utilization.memory,memory.used,memory.total,temperature.gpu,power.draw,"
    "power.limit,clocks.sm,clocks.max.sm,clocks.mem,fan.speed,pstate",
    "index,name,utilization.gpu,memory.used,memory.total,temperature.gpu,power.draw",
]
THROTTLE = {0x4: "limite de puissance", 0x8: "ralentissement matériel", 0x20: "limite thermique",
            0x40: "ralentissement thermique matériel", 0x80: "frein de puissance matériel"}
WATCH = {"llama-server": "llama-server", "ggml-rpc-server": "ggml-rpc-server", "rpc-server": "ggml-rpc-server"}


def ipv4_of_hex(h):
    try:
        b = bytes.fromhex(h)
        return ".".join(str(x) for x in reversed(b))
    except ValueError:
        return ""



FTYPE = {0: "F32", 1: "F16", 2: "Q4_0", 3: "Q4_1", 7: "Q8_0", 8: "Q5_0", 9: "Q5_1", 10: "Q2_K", 11: "Q3_K_S",
         12: "Q3_K_M", 13: "Q3_K_L", 14: "Q4_K_S", 15: "Q4_K_M", 16: "Q5_K_S", 17: "Q5_K_M", 18: "Q6_K",
         19: "IQ2_XXS", 20: "IQ2_XS", 21: "Q2_K_S", 22: "IQ3_XS", 23: "IQ3_XXS", 24: "IQ1_S", 25: "IQ4_NL",
         26: "IQ3_S", 27: "IQ3_M", 28: "IQ2_S", 29: "IQ2_M", 30: "IQ4_XS", 31: "IQ1_M", 32: "BF16",
         36: "TQ1_0", 37: "TQ2_0", 38: "MXFP4"}
_NUMFMT = {0: "B", 1: "b", 2: "H", 3: "h", 4: "I", 5: "i", 6: "f", 7: "?", 10: "Q", 11: "q", 12: "d"}
GGUF_WANT = ("general.name", "general.basename", "general.finetune", "general.size_label", "general.license",
             "general.file_type", "general.quantization_version", "general.architecture", "tokenizer.ggml.model")
GGUF_ARCH_KEYS = ("context_length", "block_count", "embedding_length", "feed_forward_length",
                  "attention.head_count", "attention.head_count_kv", "expert_count", "expert_used_count",
                  "rope.freq_base", "vocab_size")


def read_gguf(path):
    """Lit uniquement l'en-tête GGUF (métadonnées), jamais les poids. Renvoie un dict ou None."""
    try:
        f = open(path, "rb")
    except OSError:
        return None
    with f:
        def rd(fmt):
            sz = struct.calcsize(fmt)
            b = f.read(sz)
            if len(b) != sz:
                raise ValueError("fin de fichier")
            return struct.unpack("<" + fmt, b)[0]

        def rstr():
            n = rd("Q")
            if n > 1 << 24:
                raise ValueError("chaîne trop longue")
            return f.read(n).decode("utf-8", "replace")

        def rval(ty):
            if ty == 8:
                return rstr()
            if ty in _NUMFMT:
                return rd(_NUMFMT[ty])
            raise ValueError("type GGUF inconnu")

        try:
            if f.read(4) != b"GGUF":
                return None
            version, n_tensors, n_kv = rd("I"), rd("Q"), rd("Q")
            kv, counts = {}, {}
            for _ in range(n_kv):
                key, ty = rstr(), rd("I")
                if ty == 9:
                    et, cnt = rd("I"), rd("Q")
                    counts[key] = cnt
                    if et == 8:
                        for _i in range(cnt):
                            f.seek(rd("Q"), 1)
                    elif et in _NUMFMT:
                        f.seek(cnt * struct.calcsize(_NUMFMT[et]), 1)
                    else:
                        raise ValueError("tableau GGUF inconnu")
                else:
                    v = rval(ty)
                    kv[key] = v
            arch = kv.get("general.architecture", "")
            out = {"gguf_version": version, "tensors": n_tensors}
            for k in GGUF_WANT:
                if k in kv:
                    out[k.split(".", 1)[1] if k.startswith("general.") else k] = kv[k]
            for k in GGUF_ARCH_KEYS:
                if "%s.%s" % (arch, k) in kv:
                    out[k] = kv["%s.%s" % (arch, k)]
            if "tokenizer.ggml.tokens" in counts:
                out["n_vocab"] = counts["tokenizer.ggml.tokens"]
            ft = out.get("file_type")
            if isinstance(ft, int):
                out["quant"] = FTYPE.get(ft, "type %d" % ft)
            return out
        except (ValueError, struct.error, OSError):
            return None


def redact_args(argv):
    out, skip = [], False
    for a in argv:
        if skip:
            out.append("***")
            skip = False
        elif a in ("--api-key", "--api-key-file"):
            out.append(a)
            skip = True
        elif a.startswith("--api-key=") or a.startswith("--api-key-file="):
            out.append(a.split("=", 1)[0] + "=***")
        else:
            out.append(a)
    return out


LAUNCH_FLAGS = {"-c": "ctx", "--ctx-size": "ctx", "-ngl": "ngl", "--n-gpu-layers": "ngl", "--gpu-layers": "ngl",
                "--rpc": "rpc", "--tensor-split": "tensor_split", "-ts": "tensor_split", "-np": "parallel",
                "--parallel": "parallel", "-b": "batch", "--batch-size": "batch", "-ub": "ubatch",
                "--ubatch-size": "ubatch", "-t": "threads", "--threads": "threads", "-fa": "flash_attn",
                "--flash-attn": "flash_attn", "--port": "port", "--host": "host", "-ctk": "cache_k",
                "--cache-type-k": "cache_k", "-ctv": "cache_v", "--cache-type-v": "cache_v", "-sm": "split_mode",
                "--split-mode": "split_mode", "-a": "alias", "--alias": "alias", "--mmproj": "mmproj", "-mm": "mmproj", "--models-preset": "models_preset",
                "--models-max": "models_max", "--models-dir": "models_dir"}


def parse_launch(args):
    d = {}
    i = 0
    while i < len(args):
        a = args[i]
        k, v = (a.split("=", 1) + [None])[:2] if a.startswith("--") and "=" in a else (a, None)
        if k in LAUNCH_FLAGS:
            if v is None and i + 1 < len(args) and not args[i + 1].startswith("-"):
                v = args[i + 1]
                i += 1
            d[LAUNCH_FLAGS[k]] = v if v is not None else "on"
        elif k == "--metrics":
            d["metrics"] = "on"
        elif k in ("--api-key", "--api-key-file") or k.startswith("--api-key"):
            d["api_key"] = "on"
        elif k == "--no-models-autoload":
            d["autoload"] = "non"
        elif k == "--models-autoload":
            d["autoload"] = "oui"
        elif k == "--no-mmproj-offload":
            d["mmproj_offload"] = "non (CPU)"
        i += 1
    return d


def dmi(name):
    return read("/sys/class/dmi/id/" + name).strip()


def static_specs(iface):
    cpu = {"model": "", "sockets": 0, "cores": 0, "threads": 0, "mhz_max": None}
    phys, cores, threads = set(), set(), 0
    cur_phys = None
    for line in read("/proc/cpuinfo").splitlines():
        k, _, v = line.partition(":")
        k, v = k.strip(), v.strip()
        if k == "model name" and not cpu["model"]:
            cpu["model"] = " ".join(v.split())
        elif k == "processor":
            threads += 1
        elif k == "physical id":
            cur_phys = v
            phys.add(v)
        elif k == "core id":
            cores.add((cur_phys, v))
    cpu.update({"sockets": len(phys) or 1, "cores": len(cores) or threads, "threads": threads})
    mx = num(read("/sys/devices/system/cpu/cpu0/cpufreq/cpuinfo_max_freq").strip())
    cpu["mhz_max"] = mx / 1000.0 if mx else None
    osn = ""
    for line in read("/etc/os-release").splitlines():
        if line.startswith("PRETTY_NAME="):
            osn = line.split("=", 1)[1].strip().strip('"')
    mem = 0
    for line in read("/proc/meminfo").splitlines():
        if line.startswith("MemTotal:"):
            mem = int(line.split()[1]) * 1024
    machine = {"vendor": dmi("sys_vendor"), "product": dmi("product_name"), "board": dmi("board_name"),
               "bios": dmi("bios_version"), "bios_date": dmi("bios_date"), "os": osn,
               "kernel": platform.release(), "arch": platform.machine(), "python": platform.python_version()}
    nic = {}
    if iface:
        sp = num(read("/sys/class/net/%s/speed" % iface).strip())
        nic = {"iface": iface, "mac": read("/sys/class/net/%s/address" % iface).strip(),
               "mtu": num(read("/sys/class/net/%s/mtu" % iface).strip()),
               "speed_mbps": sp if sp and sp > 0 else None, "duplex": read("/sys/class/net/%s/duplex" % iface).strip()}
    gpus, driver, cuda = [], "", ""
    if shutil.which("nvidia-smi"):
        sets = ["index,name,driver_version,vbios_version,pci.bus_id,compute_cap,memory.total,power.min_limit,"
                "power.max_limit,pcie.link.gen.current,pcie.link.gen.max,pcie.link.width.current,"
                "pcie.link.width.max,clocks.max.sm,clocks.max.mem",
                "index,name,driver_version,vbios_version,pci.bus_id,memory.total,power.min_limit,power.max_limit,"
                "clocks.max.sm,clocks.max.mem",
                "index,name,driver_version,memory.total"]
        for fs in sets:
            rc, o = run(["nvidia-smi", "--query-gpu=" + fs, "--format=csv,noheader,nounits"], 8)
            if rc == 0 and o.strip():
                names = fs.split(",")
                for line in o.splitlines():
                    v = [x.strip() for x in line.split(", ")]
                    if len(v) == len(names):
                        d = dict(zip(names, v))
                        gpus.append({
                            "index": int(num(d.get("index")) or 0), "name": d.get("name"), "vram_mb": num(d.get("memory.total")),
                            "driver": d.get("driver_version"), "vbios": d.get("vbios_version"), "bus": d.get("pci.bus_id"),
                            "compute_cap": d.get("compute_cap"), "power_min": num(d.get("power.min_limit")),
                            "power_max": num(d.get("power.max_limit")), "clock_sm_max": num(d.get("clocks.max.sm")),
                            "clock_mem_max": num(d.get("clocks.max.mem")),
                            "pcie_gen": d.get("pcie.link.gen.current"), "pcie_gen_max": d.get("pcie.link.gen.max"),
                            "pcie_w": d.get("pcie.link.width.current"), "pcie_w_max": d.get("pcie.link.width.max")})
                break
        if gpus:
            driver = gpus[0].get("driver") or ""
        rc, o = run(["nvidia-smi"], 8)
        m = re.search(r"CUDA Version:\s*([\d.]+)", o) if rc == 0 else None
        cuda = m.group(1) if m else ""
    return {"cpu": cpu, "mem_total": mem, "machine": machine, "nic": nic, "gpus": gpus, "driver": driver, "cuda": cuda}


class NodeSampler(threading.Thread):
    """Mesure la machine à intervalle régulier ; self.latest = dernier échantillon (dict JSON)."""

    def __init__(self, target_ip, rpc_port, api_port, interval, iface="auto", disks=("/",)):
        super().__init__(daemon=True)
        self.target_ip, self.rpc_port, self.api_port = target_ip, rpc_port, api_port
        self.interval = max(1.0, interval)
        self.iface_cfg, self.disks = iface, [d for d in disks if d]
        self.iface = None
        self.gpu_set = 0
        self.prev = {}
        self.energy_wh = 0.0
        self.latest = {}
        self.specs = None
        self.lock = threading.Lock()

    # -- réseau ---------------------------------------------------------
    def resolve_iface(self):
        if self.iface_cfg not in ("", "auto"):
            return self.iface_cfg
        if self.target_ip:
            rc, out = run(["ip", "-4", "route", "get", self.target_ip], 2)
            m = re.search(r"\bdev (\S+)", out) if rc == 0 else None
            if m and m.group(1) != "lo":
                return m.group(1)
        return ""            # repli : somme des interfaces physiques

    def net_counters(self):
        tot = {"rx_bytes": 0, "rx_packets": 0, "rx_err": 0, "rx_drop": 0,
               "tx_bytes": 0, "tx_packets": 0, "tx_err": 0, "tx_drop": 0}
        for line in read("/proc/net/dev").splitlines()[2:]:
            if ":" not in line:
                continue
            name, rest = line.split(":", 1)
            name = name.strip()
            if self.iface:
                if name != self.iface:
                    continue
            elif name == "lo" or name.startswith(("docker", "veth", "br-", "virbr", "tailscale", "cni", "flannel")):
                continue
            f = rest.split()
            if len(f) < 16:
                continue
            tot["rx_bytes"] += int(f[0]); tot["rx_packets"] += int(f[1]); tot["rx_err"] += int(f[2]); tot["rx_drop"] += int(f[3])
            tot["tx_bytes"] += int(f[8]); tot["tx_packets"] += int(f[9]); tot["tx_err"] += int(f[10]); tot["tx_drop"] += int(f[11])
        return tot

    def tcp_retrans(self):
        lines = read("/proc/net/snmp").splitlines()
        for i, l in enumerate(lines):
            if l.startswith("Tcp:") and i + 1 < len(lines) and lines[i + 1].startswith("Tcp:"):
                h, v = l.split()[1:], lines[i + 1].split()[1:]
                d = dict(zip(h, v))
                try:
                    return int(d.get("OutSegs", 0)), int(d.get("RetransSegs", 0))
                except ValueError:
                    pass
        return 0, 0

    # -- CPU / mémoire ----------------------------------------------------
    def cpu_times(self):
        f = read("/proc/stat").split("\n", 1)[0].split()[1:]
        v = [int(x) for x in f[:8]] if len(f) >= 4 else [0, 0, 0, 0]
        idle = v[3] + (v[4] if len(v) > 4 else 0)
        return sum(v), idle

    def meminfo(self):
        d = {}
        for l in read("/proc/meminfo").splitlines():
            k, _, rest = l.partition(":")
            d[k] = int(rest.split()[0]) * 1024 if rest.split() else 0
        tot, avail = d.get("MemTotal", 0), d.get("MemAvailable", d.get("MemFree", 0))
        return tot, tot - avail, d.get("SwapTotal", 0) - d.get("SwapFree", 0)

    # -- GPU ----------------------------------------------------------------
    def gpus(self):
        if not shutil.which("nvidia-smi"):
            return [], []
        out, fields = "", None
        for i in range(self.gpu_set, len(GPU_FIELDS)):
            rc, o = run(["nvidia-smi", "--query-gpu=" + GPU_FIELDS[i], "--format=csv,noheader,nounits"], 6)
            if rc == 0 and o.strip():
                self.gpu_set, out, fields = i, o, GPU_FIELDS[i].split(",")
                break
        gpus = []
        for line in out.splitlines():
            vals = [x.strip() for x in line.split(", ")]
            if fields is None or len(vals) != len(fields):
                continue
            d = dict(zip(fields, vals))
            thr = []
            raw = d.get("clocks_throttle_reasons.active")
            if raw:
                try:
                    bits = int(raw, 16)
                    thr = [lbl for b, lbl in THROTTLE.items() if bits & b]
                except ValueError:
                    pass
            gpus.append({
                "index": int(num(d.get("index")) or 0), "name": d.get("name", "GPU"),
                "util": num(d.get("utilization.gpu")), "mem_util": num(d.get("utilization.memory")),
                "mem_used": num(d.get("memory.used")), "mem_total": num(d.get("memory.total")),
                "temp": num(d.get("temperature.gpu")), "power": num(d.get("power.draw")),
                "power_limit": num(d.get("power.limit")), "clock_sm": num(d.get("clocks.sm")),
                "clock_sm_max": num(d.get("clocks.max.sm")), "clock_mem": num(d.get("clocks.mem")),
                "fan": num(d.get("fan.speed")), "pstate": d.get("pstate"), "throttle": thr,
            })
        apps = []
        rc, o = run(["nvidia-smi", "--query-compute-apps=pid,process_name,used_memory", "--format=csv,noheader,nounits"], 6)
        if rc == 0:
            for line in o.splitlines():
                v = [x.strip() for x in line.split(", ")]
                if len(v) == 3:
                    apps.append({"pid": int(num(v[0]) or 0), "name": os.path.basename(v[1]), "mem": num(v[2])})
        return gpus, apps

    # -- processus surveillés ------------------------------------------------
    def procs(self, uptime):
        res, cur = [], {}
        for pid in os.listdir("/proc"):
            if not pid.isdigit():
                continue
            try:
                with open("/proc/%s/cmdline" % pid, "rb") as f:
                    argv = f.read().split(b"\0")
                a0 = os.path.basename(argv[0].decode("utf-8", "replace"))
                a1 = argv[1].decode("utf-8", "replace") if len(argv) > 1 else ""
            except OSError:
                continue
            if a0 in WATCH:
                name = WATCH[a0]
            elif a0 == "ollama" and a1 in ("serve", "runner"):
                name = "ollama " + a1
            elif a0 == "vllm" or (a0.startswith("python") and "vllm" in " ".join(x.decode("utf-8", "replace") for x in argv[1:3])):
                name = "vllm"
            else:
                continue
            st = read("/proc/%s/stat" % pid)
            if ")" not in st:
                continue
            f = st.rsplit(")", 1)[1].split()
            try:
                ticks = int(f[11]) + int(f[12])
                start = int(f[19]) / CLK_TCK
                rss = int(f[21]) * PAGE
            except (IndexError, ValueError):
                continue
            cur[pid] = ticks
            cpu = None
            p = self.prev.get("proc", {}).get(pid)
            dt = self.prev.get("t")
            if p is not None and dt:
                cpu = 100.0 * (ticks - p) / CLK_TCK / max(1e-6, time.time() - dt)
            ent = {"pid": int(pid), "name": name, "cpu": cpu, "rss": rss, "uptime": max(0, uptime - start)}
            if name in ("llama-server", "ggml-rpc-server"):
                ent["args"] = redact_args([x.decode("utf-8", "replace") for x in argv[1:] if x])
            res.append(ent)
        self.prev["proc"] = cur
        return res

    # -- connexions TCP établies ------------------------------------------------
    def conns(self):
        rpc_in = rpc_out = api_in = 0
        out_peers, in_peers = set(), set()
        for path in ("/proc/net/tcp", "/proc/net/tcp6"):
            for line in read(path).splitlines()[1:]:
                f = line.split()
                if len(f) < 4 or f[3] != "01":
                    continue
                la, lp = f[1].rsplit(":", 1)
                ra, rp = f[2].rsplit(":", 1)
                lp, rp = int(lp, 16), int(rp, 16)
                if lp == self.rpc_port:
                    rpc_in += 1
                    if len(ra) == 8:
                        in_peers.add(ipv4_of_hex(ra))
                if rp == self.rpc_port:
                    rpc_out += 1
                    if len(ra) == 8:
                        out_peers.add(ipv4_of_hex(ra))
                if lp == self.api_port:
                    api_in += 1
        return {"rpc_in": rpc_in, "rpc_out": rpc_out, "api_in": api_in,
                "rpc_in_peers": sorted(in_peers), "rpc_out_peers": sorted(out_peers)}

    # -- boucle ---------------------------------------------------------------
    def sample(self):
        now = time.time()
        if self.iface is None:
            self.iface = self.resolve_iface()
        pt = self.prev.get("t")
        dt = (now - pt) if pt else None
        up = float(read("/proc/uptime").split()[0]) if read("/proc/uptime") else 0.0
        s = {"ts": now, "host": socket.gethostname(), "uptime_s": up, "interval": self.interval}
        rc, ips = run(["hostname", "-I"], 2)
        s["ips"] = [i for i in ips.split() if "." in i] if rc == 0 else []

        total, idle = self.cpu_times()
        pc = self.prev.get("cpu")
        cpu = None
        if pc and total > pc[0]:
            cpu = 100.0 * (1 - (idle - pc[1]) / (total - pc[0]))
        self.prev["cpu"] = (total, idle)
        mt, mu, sw = self.meminfo()
        try:
            l1, l5, l15 = os.getloadavg()
        except OSError:
            l1 = l5 = l15 = None
        s["cpu"] = {"pct": cpu, "cores": os.cpu_count(), "load1": l1, "load5": l5, "load15": l15}
        s["mem"] = {"total": mt, "used": mu, "swap_used": sw}
        disks = []
        for p in self.disks:
            try:
                u = shutil.disk_usage(p)
                disks.append({"path": p, "total": u.total, "used": u.used})
            except OSError:
                pass
        s["disks"] = disks

        net = self.net_counters()
        out_seg, retr = self.tcp_retrans()
        pn = self.prev.get("net")
        speed = num(read("/sys/class/net/%s/speed" % self.iface).strip()) if self.iface else None
        n = {"iface": self.iface or "toutes (physiques)", "speed_mbps": speed if speed and speed > 0 else None,
             "rx_total": net["rx_bytes"], "tx_total": net["tx_bytes"],
             "rx_bps": None, "tx_bps": None, "rx_pps": None, "tx_pps": None, "err_ps": None, "retrans_pct": None,
             "errors": net["rx_err"] + net["tx_err"], "drops": net["rx_drop"] + net["tx_drop"], "link_pct": None}
        if pn and dt and dt > 0:
            n["rx_bps"] = max(0, net["rx_bytes"] - pn[0]["rx_bytes"]) / dt
            n["tx_bps"] = max(0, net["tx_bytes"] - pn[0]["tx_bytes"]) / dt
            n["rx_pps"] = max(0, net["rx_packets"] - pn[0]["rx_packets"]) / dt
            n["tx_pps"] = max(0, net["tx_packets"] - pn[0]["tx_packets"]) / dt
            de = (net["rx_err"] + net["tx_err"] + net["rx_drop"] + net["tx_drop"]) - \
                 (pn[0]["rx_err"] + pn[0]["tx_err"] + pn[0]["rx_drop"] + pn[0]["tx_drop"])
            n["err_ps"] = max(0, de) / dt
            dseg, dret = out_seg - pn[1], retr - pn[2]
            if dseg > 0:
                n["retrans_pct"] = 100.0 * max(0, dret) / dseg
            if n["speed_mbps"]:
                n["link_pct"] = 100.0 * max(n["rx_bps"], n["tx_bps"]) * 8 / (n["speed_mbps"] * 1e6)
        self.prev["net"] = (net, out_seg, retr)
        s["net"] = n

        gpus, apps = self.gpus()
        s["gpus"], s["gpu_procs"] = gpus, apps
        pw = [g["power"] for g in gpus if g["power"] is not None]
        if pw and dt:
            self.energy_wh += sum(pw) * dt / 3600.0
        s["energy_wh"] = self.energy_wh
        s["procs"] = self.procs(up)
        if self.specs is None:
            try:
                self.specs = static_specs(self.iface)
            except Exception as e:
                sys.stderr.write("caractéristiques : %s\n" % e)
                self.specs = {}
        s["specs"] = self.specs
        s["conns"] = self.conns()
        self.prev["t"] = now
        return s

    def run(self):
        while True:
            t0 = time.time()
            try:
                s = self.sample()
                with self.lock:
                    self.latest = s
            except Exception as e:          # une mesure ratée ne doit jamais tuer le moniteur
                sys.stderr.write("mesure : %s\n" % e)
            time.sleep(max(0.2, self.interval - (time.time() - t0)))

    def snapshot(self):
        with self.lock:
            return dict(self.latest)


# ---------------------------------------------------------------------------
# llama-server : santé, métriques Prometheus, slots
# ---------------------------------------------------------------------------
class LlamaPoller:
    """Interroge llama-server. En mode routeur (--models-preset / --models-dir) : liste des profils (/models),
    puis /props, /metrics et /slots de chaque modèle CHARGÉ avec ?model=<id>&autoload=false, pour qu'une mesure
    ne déclenche jamais le chargement d'un modèle. Les compteurs de tokens sont additionnés."""

    MAX_INSTANCES = 4

    def __init__(self, base, key):
        self.base, self.key = base.rstrip("/"), key
        self.prev = None
        self.props = {}
        self.props_t = 0
        self.props_id = None
        self.model_path = ""
        self.model_info = {}
        self.meta = {}
        self.last = {"status": "down"}
        self.router_hint = False         # fixé par le serveur d'après la ligne de commande de llama-server

    def get(self, path, timeout=2.0):
        req = Request(self.base + path, headers={"Authorization": "Bearer " + self.key})
        try:
            with urlopen(req, timeout=timeout) as r:
                return r.status, r.read().decode("utf-8", "replace")
        except HTTPError as e:
            try:
                body = e.read().decode("utf-8", "replace")
            except Exception:
                body = ""
            return e.code, body
        except (URLError, OSError, ValueError) as e:
            return None, str(getattr(e, "reason", e))

    def router_models(self):
        """Profils du routeur : [{id, state, failed, exit_code}] ; state = loaded, loading, unloaded, sleeping..."""
        code, body = self.get("/models")
        if code != 200:
            code, body = self.get("/v1/models")
        if code != 200:
            return []
        try:
            data = json.loads(body).get("data") or []
        except (ValueError, AttributeError):
            return []
        res = []
        for m in data:
            if not isinstance(m, dict) or not m.get("id"):
                continue
            st = m.get("status")
            state = st.get("value") if isinstance(st, dict) else (st if isinstance(st, str) else "")
            args = st.get("args") if isinstance(st, dict) else None
            res.append({"id": m["id"], "state": state or "unknown",
                        "args": redact_args([str(a) for a in args]) if isinstance(args, list) else None,
                        "failed": bool(st.get("failed")) if isinstance(st, dict) else False,
                        "exit_code": st.get("exit_code") if isinstance(st, dict) else None})
        return res

    def refresh_props(self, now, mid, q):
        """Propriétés du modèle (/props, /v1/models, en-tête GGUF) : relues toutes les 30 s ou si le modèle change."""
        c, b = self.get("/props" + q)
        if c == 200:
            try:
                p = json.loads(b)
                if mid is None and p.get("role") == "router":
                    self.router_hint = True
                    return "router"
                g = p.get("default_generation_settings", {}) or {}
                self.props = {"path": p.get("model_path") or "",
                              "model": mid or os.path.basename(p.get("model_path") or p.get("model_alias") or ""),
                              "n_ctx": g.get("n_ctx") or (g.get("params") or {}).get("n_ctx"),
                              "slots": p.get("total_slots"), "build": p.get("build_info")}
            except ValueError:
                pass
        c2, b2 = self.get("/v1/models")
        if c2 == 200:
            try:
                data = json.loads(b2).get("data") or [{}]
                md = next((x for x in data if mid and x.get("id") == mid), data[0])
                self.meta = md.get("meta") or {}
                self.meta["id"] = md.get("id")
            except (ValueError, AttributeError, IndexError, TypeError):
                pass
        path = self.props.get("path") or ""
        if path and path != self.model_path:
            self.model_path = path
            try:
                size = os.path.getsize(path)
            except OSError:
                size = None
            self.model_info = {"path": path, "file_size": size, "gguf": read_gguf(path)}
        self.props_t, self.props_id = now, mid
        return None

    def poll(self, now):
        out = {"status": "down", "error": None, "metrics": False}
        code, body = self.get("/health")
        if code is None:
            out["error"] = body
            self.prev = None
            self.last = out
            return out
        out["status"] = "ok" if code == 200 else ("loading" if code == 503 else "error")
        if code != 200:
            self.prev = None
            self.last = out
            return out

        models = self.router_models() if self.router_hint else None
        if models is not None:
            loaded = [m["id"] for m in models if m["state"] == "loaded"]
            out["router"] = {"models": models, "loaded": loaded}
            targets = loaded[:self.MAX_INSTANCES]
        else:
            targets = [None]

        m, slots_busy, slots_total, live_decoded = {}, None, None, 0
        sums = {k: None for k in ("tokens_predicted_total", "prompt_tokens_total", "requests_processing",
                                  "requests_deferred", "kv_cache_tokens", "n_decode_total")}
        kv_ratio, metrics_ok = None, False
        for idx, mid in enumerate(targets):
            q = "" if mid is None else "?model=%s&autoload=false" % quote(mid, safe="")
            if idx == 0 and (not self.props or self.props_id != mid or now - self.props_t > 30):
                if self.refresh_props(now, mid, q) == "router":
                    return self.poll(now)
            c, b = self.get("/metrics" + q)
            if c == 200:
                metrics_ok = True
                mm = {}
                for line in b.splitlines():
                    if line.startswith("#") or not line.strip():
                        continue
                    k, _, v = line.partition(" ")
                    if k.startswith("llamacpp:"):
                        f = num(v)
                        if f is not None:
                            mm[k[9:]] = f
                if idx == 0:
                    m = mm
                for k in sums:
                    if k in mm:
                        sums[k] = (sums[k] or 0) + mm[k]
                if "kv_cache_usage_ratio" in mm:
                    kv_ratio = max(kv_ratio or 0, mm["kv_cache_usage_ratio"])
            elif c in (404, 501) and idx == 0:
                out["error"] = "métriques désactivées : relance 03_start_master.sh (option --metrics)"
            c, b = self.get("/slots" + q)
            if c == 200:
                try:
                    sl = json.loads(b)
                    slots_total = (slots_total or 0) + len(sl)
                    slots_busy = (slots_busy or 0) + sum(1 for s in sl if s.get("is_processing"))
                    live_decoded += sum(int((s.get("next_token") or {}).get("n_decoded") or 0) for s in sl if s.get("is_processing"))
                except (ValueError, AttributeError, TypeError):
                    pass
        out["metrics"] = metrics_ok

        if models is not None and not targets:
            out["model_info"] = None
            out["model"] = None
            out["slots_busy"] = out["slots_total"] = None
            out["gen_tps"] = out["prompt_tps"] = None
            self.prev = None
            self.last = out
            return out

        out.update(self.props)
        out["model_info"] = dict(self.model_info, meta=self.meta)
        out["slots_busy"], out["slots_total"] = slots_busy, slots_total or self.props.get("slots")
        gen_total = sums["tokens_predicted_total"]
        pr_total = sums["prompt_tokens_total"]
        gen_live = (gen_total + live_decoded) if gen_total is not None else None
        out.update({
            "prompt_total": pr_total, "gen_total": gen_live,
            "req_processing": sums["requests_processing"], "req_deferred": sums["requests_deferred"],
            "kv_ratio": kv_ratio, "kv_tokens": sums["kv_cache_tokens"],
            "avg_prompt_tps": m.get("prompt_tokens_seconds"), "avg_gen_tps": m.get("predicted_tokens_seconds"),
            "decode_calls": sums["n_decode_total"],
        })
        out["gen_tps"] = out["prompt_tps"] = None
        ids = tuple(targets)
        if self.prev and gen_live is not None and self.prev.get("ids") == ids:
            dt = now - self.prev["t"]
            if dt > 0:
                if gen_live >= self.prev["gen"]:
                    out["gen_tps"] = (gen_live - self.prev["gen"]) / dt
                if pr_total is not None and self.prev["pr"] is not None and pr_total >= self.prev["pr"]:
                    out["prompt_tps"] = (pr_total - self.prev["pr"]) / dt
        self.prev = {"t": now, "gen": gen_live if gen_live is not None else 0, "pr": pr_total, "ids": ids}
        self.last = out
        return out


# ---------------------------------------------------------------------------
# Serveur : collecte + état + alertes
# ---------------------------------------------------------------------------
# ---------------------------------------------------------------------------
# Catalogue : modèles disponibles (profils du routeur, Ollama) et options activées
# ---------------------------------------------------------------------------
PRESET_ALIASES = {"c": "ctx", "ctx-size": "ctx", "ngl": "ngl", "n-gpu-layers": "ngl", "gpu-layers": "ngl",
                  "ts": "tensor_split", "tensor-split": "tensor_split", "fa": "flash_attn", "flash-attn": "flash_attn",
                  "np": "parallel", "parallel": "parallel", "ctk": "cache_k", "cache-type-k": "cache_k",
                  "ctv": "cache_v", "cache-type-v": "cache_v", "m": "model", "model": "model", "mm": "mmproj",
                  "mmproj": "mmproj", "load-on-startup": "load_on_startup", "stop-timeout": "stop_timeout"}
SECRET_WORDS = ("key", "token", "password", "secret")


def parse_preset(path):
    """Lit un fichier INI de profils llama-server : (section [*], {profil: options}). Les clés sont normalisées
    (ctx, ngl, tensor_split, mmproj...) ; les autres sont gardées dans 'extra'. Aucun secret n'est renvoyé."""
    glob, profs, cur = {}, {}, None
    with open(path, encoding="utf-8", errors="replace") as f:
        for raw in f:
            line = raw.strip()
            if not line or line[0] in "#;":
                continue
            if line[0] == "[" and line.endswith("]"):
                name = line[1:-1].strip()
                cur = glob if name == "*" else profs.setdefault(name, {})
                continue
            if cur is None or "=" not in line:
                continue
            k, v = [x.strip() for x in line.split("=", 1)]
            if any(w in k.lower() for w in SECRET_WORDS):
                continue
            cur[k] = v
    return glob, profs


def preset_profile(glob, prof):
    """Options effectives d'un profil : [*] puis surcharges du profil."""
    merged = dict(glob)
    merged.update(prof)
    out, extra = {}, {}
    for k, v in merged.items():
        key = PRESET_ALIASES.get(k.lstrip("-"))
        if key:
            out[key] = v
        elif k != "version":
            extra[k] = v if len(v) <= 60 else v[:57] + "..."
    out["extra"] = extra
    return out


class Catalog(threading.Thread):
    """Inventaire rafraîchi hors de la boucle de mesure : profils du routeur (fichier de profils
    effectif lu sur le master) et modèles Ollama (API locale : /api/tags, /api/ps, /api/show mis en cache)."""

    def __init__(self, get_launch, base_dir, interval=15.0):
        super().__init__(daemon=True)
        self.get_launch, self.base_dir, self.interval = get_launch, base_dir, interval
        self.lock = threading.Lock()
        self.data = {"preset": None, "ollama": {"status": "unknown", "models": []}}
        self.show_cache = {}
        host = env("OLLAMA_HOST", "127.0.0.1:11434").strip()
        host = host.replace("0.0.0.0", "127.0.0.1")
        self.ollama = host if "://" in host else "http://" + host

    def http(self, path, body=None, timeout=2.5):
        req = Request(self.ollama + path, data=json.dumps(body).encode() if body is not None else None,
                      headers={"Content-Type": "application/json"})
        with urlopen(req, timeout=timeout) as r:
            return json.loads(r.read().decode("utf-8", "replace"))

    def read_ollama(self):
        res = {"status": "down", "url": self.ollama, "models": []}
        try:
            res["version"] = self.http("/api/version").get("version")
            tags = self.http("/api/tags").get("models") or []
            try:
                running = {m.get("name"): m for m in (self.http("/api/ps").get("models") or [])}
            except (URLError, OSError, ValueError):
                running = {}
        except (URLError, OSError, ValueError):
            return res
        res["status"] = "ok"
        shown = 0
        for m in tags:
            name, dg, d = m.get("name") or m.get("model"), m.get("digest"), m.get("details") or {}
            caps = self.show_cache.get(dg)
            if caps is None and shown < 12:
                shown += 1
                try:
                    caps = self.http("/api/show", {"model": name}).get("capabilities") or []
                except (URLError, OSError, ValueError):
                    caps = None
                if caps is not None:
                    self.show_cache[dg] = caps
            r = running.get(name)
            res["models"].append({"name": name, "size": m.get("size"), "family": d.get("family"),
                                  "params": d.get("parameter_size"), "quant": d.get("quantization_level"),
                                  "caps": caps or [], "loaded": r is not None,
                                  "vram": (r or {}).get("size_vram"), "expires": (r or {}).get("expires_at")})
        res["models"].sort(key=lambda x: (not x["loaded"], x["name"] or ""))
        return res

    def read_preset(self):
        lp = self.get_launch() or {}
        path = lp.get("models_preset")
        if not path:
            return None
        res = {"path": path, "profiles": [], "error": None}
        try:
            glob, profs = parse_preset(path)
        except OSError as e:
            res["error"] = "fichier de profils illisible : %s" % (e.strerror or e)
            return res
        for name, prof in profs.items():
            o = preset_profile(glob, prof)
            mp = o.get("model") or ""
            try:
                o["file_size"] = os.path.getsize(mp) if mp else None
            except OSError:
                o["file_size"] = None
            o["name"] = name
            res["profiles"].append(o)
        return res

    def run(self):
        """Profils relus toutes les 5 s (simple lecture de fichier), Ollama toutes les 15 s."""
        ol, last_ol = {"status": "unknown", "models": []}, 0.0
        while True:
            try:
                if time.time() - last_ol >= self.interval:
                    ol, last_ol = self.read_ollama(), time.time()
                pr = self.read_preset()
                with self.lock:
                    self.data = {"preset": pr, "ollama": ol, "ts": time.time()}
            except Exception as e:
                sys.stderr.write("catalogue : %s\n" % e)
            time.sleep(5)

    def snapshot(self):
        with self.lock:
            return self.data


def gpu_summary(s):
    g = s.get("gpus") or []
    util = [x["util"] for x in g if x.get("util") is not None]
    used = sum(x["mem_used"] for x in g if x.get("mem_used") is not None)
    tot = sum(x["mem_total"] for x in g if x.get("mem_total") is not None)
    pw = [x["power"] for x in g if x.get("power") is not None]
    tmp = [x["temp"] for x in g if x.get("temp") is not None]
    return {
        "gpu": sum(util) / len(util) if util else None,
        "vram": 100.0 * used / tot if tot else None,
        "vram_mb": used if g else None,
        "pw": sum(pw) if pw else None,
        "tmp": max(tmp) if tmp else None,
    }


def hist_point(s):
    n, c = s.get("net") or {}, s.get("cpu") or {}
    p = gpu_summary(s)
    m = s.get("mem") or {}
    p.update({"t": s["ts"], "rx": n.get("rx_bps"), "tx": n.get("tx_bps"), "cpu": c.get("pct"),
              "mem": 100.0 * m["used"] / m["total"] if m.get("total") else None, "load": c.get("load1")})
    return p


class Server:
    def __init__(self):
        self.interval = max(1.0, envf("MONITOR_INTERVAL", 2))
        self.workers = env("WORKER_IPS").split()
        self.agent_port = int(envf("MONITOR_AGENT_PORT", 9101))
        self.key = env("API_KEY")
        self.rpc_port = int(envf("WORKER_PORT", 50052))
        self.api_port = int(envf("API_PORT", 8080))
        hist_min = envf("MONITOR_HISTORY_MIN", 60)
        self.maxlen = int(hist_min * 60 / self.interval) + 10
        host = env("API_HOST", "127.0.0.1")
        host = "127.0.0.1" if host in ("0.0.0.0", "", "::") else host
        self.llama = LlamaPoller("http://%s:%d" % (host, self.api_port), self.key)
        first = self.workers[0] if self.workers else ""
        self.local = NodeSampler(first, self.rpc_port, self.api_port, self.interval,
                                 env("MONITOR_IFACE", "auto"), env("MONITOR_DISKS", "/").split())
        self.lock = threading.Lock()
        self.nodes = []
        self.nodes.append(self._node("master", "master", "master", env("MASTER_IP")))
        for i, ip in enumerate(self.workers):
            self.nodes.append(self._node("w%d" % (i + 1), "worker %d" % (i + 1), "worker", ip))
        self.tok_hist = collections.deque(maxlen=self.maxlen)
        self.llama_state = {"status": "down"}
        self.alerts = []
        self.started = time.time()
        self.log_dir = env("MONITOR_LOG_DIR")
        self.log_warned = False
        self.catalog = Catalog(self.launch_params, env("SCRIPT_DIR", "."))
        self.catalog.start()

    def _node(self, nid, short, role, ip):
        return {"id": nid, "short": short, "role": role, "ip": ip, "ok": False, "error": "pas encore de données",
                "rtt_ms": None, "last_ok": None, "sample": None, "point": None,
                "hist": collections.deque(maxlen=self.maxlen)}

    def fetch_agent(self, n):
        t0 = time.time()
        req = Request("http://%s:%d/metrics" % (n["ip"], self.agent_port), headers={"Authorization": "Bearer " + self.key})
        try:
            with urlopen(req, timeout=2.5) as r:
                s = json.loads(r.read().decode("utf-8"))
            return n, s, (time.time() - t0) * 1000.0, None
        except HTTPError as e:
            return n, None, None, "agent : HTTP %d%s" % (e.code, " (clé API différente ?)" if e.code == 401 else "")
        except (URLError, OSError, ValueError) as e:
            return n, None, None, "agent injoignable (%s)" % getattr(e, "reason", e)

    def alerts_for(self, now):
        al = []

        def add(level, node, msg):
            al.append({"level": level, "node": node, "msg": msg})

        st = self.llama_state
        if st["status"] == "down":
            add("info", "master", "llama-server arrêté ou injoignable")
        elif st["status"] == "loading":
            add("info", "master", "llama-server charge le modèle")
        elif st["status"] == "error":
            add("serious", "master", "llama-server répond avec une erreur")
        elif st.get("router") is not None and not st["router"]["loaded"]:
            add("info", "master", "routeur actif : aucun modèle chargé (chargement à la première requête)")
        elif not st.get("metrics"):
            add("warning", "master", st.get("error") or "métriques llama-server indisponibles")
        if st.get("router") is not None:
            bad = [m["id"] for m in st["router"]["models"] if m.get("failed")]
            if bad:
                add("warning", "master", "profil(s) en échec au chargement : %s" % ", ".join(bad))
        master = self.nodes[0]["sample"] or {}
        peers = set((master.get("conns") or {}).get("rpc_out_peers") or [])
        for n in self.nodes:
            s = n["sample"]
            name = n["short"]
            if not n["ok"]:
                add("critical", name, "hors ligne : %s" % n["error"])
                continue
            if now - (n["last_ok"] or 0) > 3 * self.interval:
                add("warning", name, "données anciennes")
            for g in (s.get("gpus") or []):
                lab = "GPU %d" % g["index"]
                if g.get("temp") is not None and g["temp"] >= 90:
                    add("critical", name, "%s à %d °C" % (lab, g["temp"]))
                elif g.get("temp") is not None and g["temp"] >= 83:
                    add("warning", name, "%s chaud : %d °C" % (lab, g["temp"]))
                if g.get("mem_total") and g.get("mem_used") is not None and g["mem_used"] / g["mem_total"] > 0.95:
                    add("warning", name, "%s : VRAM à %d %%" % (lab, 100 * g["mem_used"] / g["mem_total"]))
                if g.get("throttle"):
                    add("warning", name, "%s bridé : %s" % (lab, ", ".join(g["throttle"])))
            net = s.get("net") or {}
            if (net.get("link_pct") or 0) > 85:
                add("warning", name, "lien réseau saturé à %d %%" % net["link_pct"])
            if (net.get("retrans_pct") or 0) > 2:
                add("warning", name, "retransmissions TCP : %.1f %%" % net["retrans_pct"])
            if (net.get("err_ps") or 0) > 0:
                add("warning", name, "erreurs ou paquets perdus sur %s" % net.get("iface"))
            mem = s.get("mem") or {}
            if mem.get("total") and mem["used"] / mem["total"] > 0.93:
                add("warning", name, "mémoire vive à %d %%" % (100 * mem["used"] / mem["total"]))
            for d in s.get("disks") or []:
                if d["total"] and d["used"] / d["total"] > 0.95:
                    add("warning", name, "disque %s plein à %d %%" % (d["path"], 100 * d["used"] / d["total"]))
            names = [p["name"] for p in s.get("procs") or []]
            if n["role"] == "worker":
                if "ggml-rpc-server" not in names:
                    add("warning", name, "ggml-rpc-server non lancé (02_start_worker.sh)")
                elif st["status"] == "ok" and n["ip"] not in peers and not (s.get("conns") or {}).get("rpc_in"):
                    add("warning", name, "worker non connecté à llama-server")
            gp = [p for p in s.get("gpu_procs") or [] if p["name"].startswith("ollama")]
            if gp and n["role"] == "master" and st["status"] != "ok":
                add("info", name, "Ollama occupe de la VRAM (%d Mo)" % sum(p["mem"] or 0 for p in gp))
        order = {"critical": 0, "serious": 1, "warning": 2, "info": 3}
        al.sort(key=lambda a: order.get(a["level"], 9))
        return al

    def collect_loop(self):
        pool = ThreadPoolExecutor(max_workers=max(2, len(self.workers)))
        while True:
            t0 = time.time()
            try:
                self.collect_once(pool)
            except Exception as e:
                sys.stderr.write("collecte : %s\n" % e)
            time.sleep(max(0.2, self.interval - (time.time() - t0)))

    def collect_once(self, pool):
        now = time.time()
        futs = [pool.submit(self.fetch_agent, n) for n in self.nodes[1:]]
        lp = self.launch_params()
        if lp:
            self.llama.router_hint = bool(lp.get("models_preset") or lp.get("models_dir"))
        llama = self.llama.poll(now)
        local = self.local.snapshot()
        results = [f.result() for f in futs]
        with self.lock:
            m = self.nodes[0]
            if local:
                m.update({"ok": True, "error": None, "sample": local, "last_ok": now, "rtt_ms": 0.0})
                m["point"] = hist_point(local)
                m["hist"].append(m["point"])
            for n, s, rtt, err in results:
                if s is not None:
                    n.update({"ok": True, "error": None, "sample": s, "last_ok": now, "rtt_ms": rtt})
                    n["point"] = hist_point(s)
                    n["hist"].append(n["point"])
                else:
                    n.update({"ok": False, "error": err, "rtt_ms": None})
            self.llama_state = llama
            tp = {"t": now, "gen": llama.get("gen_tps"), "prompt": llama.get("prompt_tps")}
            self.tok_hist.append(tp)
            llama["point"] = tp
            self.alerts = self.alerts_for(now)
            if self.log_dir:
                self.write_log(now, tp)

    CSV_FIELDS = ["time", "epoch", "node", "ip", "gpu_pct", "vram_pct", "vram_mb", "power_w", "temp_c", "cpu_pct",
                  "mem_pct", "load1", "rx_Bps", "tx_Bps", "gen_tps", "prompt_tps"]

    @staticmethod
    def _fmt(v):
        return "" if v is None else ("%.3f" % v if isinstance(v, float) else v)

    def _row(self, node, ip, p, tp=None):
        t = p["t"] if p else tp["t"]
        row = {"time": time.strftime("%Y-%m-%dT%H:%M:%S", time.localtime(t)), "epoch": "%.1f" % t, "node": node, "ip": ip}
        if p:
            for k, key in (("gpu_pct", "gpu"), ("vram_pct", "vram"), ("vram_mb", "vram_mb"), ("power_w", "pw"),
                           ("temp_c", "tmp"), ("cpu_pct", "cpu"), ("mem_pct", "mem"), ("load1", "load"),
                           ("rx_Bps", "rx"), ("tx_Bps", "tx")):
                row[k] = self._fmt(p.get(key))
        if tp:
            row["gen_tps"], row["prompt_tps"] = self._fmt(tp.get("gen")), self._fmt(tp.get("prompt"))
        return row

    def write_log(self, now, tp):
        """Journal continu (MONITOR_LOG_DIR) : un fichier CSV par jour, une ligne par nœud et par mesure."""
        try:
            os.makedirs(self.log_dir, exist_ok=True)
            path = os.path.join(self.log_dir, "cluster-perf-%s.csv" % time.strftime("%Y%m%d", time.localtime(now)))
            new = not os.path.exists(path)
            with open(path, "a", newline="") as f:
                w = csv.DictWriter(f, self.CSV_FIELDS)
                if new:
                    w.writeheader()
                for n in self.nodes:
                    if n["ok"] and n["point"]:
                        w.writerow(self._row(n["short"], n["ip"], n["point"]))
                w.writerow(self._row("cluster", "", None, tp))
        except OSError as e:
            if not self.log_warned:
                sys.stderr.write("journal : %s\n" % e)
                self.log_warned = True

    def export(self, minutes, fmt):
        cutoff = time.time() - minutes * 60 if minutes else 0
        with self.lock:
            nodes = [(n["short"], n["ip"], [p for p in n["hist"] if p["t"] >= cutoff]) for n in self.nodes]
            toks = [p for p in self.tok_hist if p["t"] >= cutoff]
            specs = {n["short"]: (n["sample"] or {}).get("specs") for n in self.nodes}
            model = self.llama_state.get("model_info")
            launch = self.effective_launch()
        stamp = time.strftime("%Y%m%d-%H%M%S")
        if fmt == "json":
            body = json.dumps({"exported_at": time.strftime("%Y-%m-%dT%H:%M:%S"), "interval_s": self.interval,
                               "window_min": minutes or None, "model": model, "router": self.llama_state.get("router"), "launch": launch,
                               "catalog": self.catalog.snapshot(), "options": self.options(), "specs": specs,
                               "nodes": {s: {"ip": ip, "samples": pts} for s, ip, pts in nodes},
                               "tokens": toks}, indent=1)
            return body, "application/json; charset=utf-8", "cluster-perf-%s.json" % stamp
        rows = []
        for s, ip, pts in nodes:
            rows += [self._row(s, ip, p) for p in pts]
        rows += [self._row("cluster", "", None, tp) for tp in toks]
        rows.sort(key=lambda r: float(r["epoch"]))
        buf = io.StringIO()
        w = csv.DictWriter(buf, self.CSV_FIELDS)
        w.writeheader()
        w.writerows(rows)
        return "\ufeff" + buf.getvalue(), "text/csv; charset=utf-8", "cluster-perf-%s.csv" % stamp

    def launch_params(self):
        """Paramètres de lancement de llama-server sur le master (clé API masquée)."""
        s = self.nodes[0]["sample"] or {}
        for p in s.get("procs") or []:
            if p["name"] == "llama-server" and p.get("args"):
                return dict(parse_launch(p["args"]), command=" ".join(p["args"]))
        return {}

    def effective_launch(self):
        """Comme launch_params ; en mode routeur, y ajoute les paramètres réels du modèle chargé (contexte, -ngl,
        mmproj... propres à son profil) quand le routeur les fournit dans /models."""
        lp = self.launch_params()
        r = self.llama_state.get("router") or {}
        for m in r.get("models") or []:
            if m.get("state") == "loaded" and m.get("args"):
                lp = dict(lp, **parse_launch(m["args"]))
                break
        return lp

    def options(self):
        """Options de l'inférence : [{key, label, state (on|off|default), value, note}] d'après la ligne de commande
        réelle de llama-server (et, en mode routeur, les paramètres du modèle chargé)."""
        ln = self.effective_launch()
        r = self.llama_state.get("router")
        cat = self.catalog.snapshot()
        pr = cat.get("preset") or {}
        profs = pr.get("profiles") or []
        up = bool(ln) or self.llama_state.get("status") not in (None, "down")
        out = []

        def add(key, label, state, value="", note=""):
            out.append({"key": key, "label": label, "state": state, "value": value, "note": note})

        def val(k, label, note=""):
            v = ln.get(k)
            add(k, label, "on" if v else "default", v or "défaut", note)

        add("router", "Mode routeur (plusieurs profils)", "on" if r is not None else "off",
            "%d profil(s)" % len(profs) if r is not None and profs else "", "un seul modèle chargé au lancement" if r is None else "")
        if r is not None:
            add("models_max", "Modèles chargés simultanément", "on", ln.get("models_max") or "1", "0 = illimité")
            add("autoload", "Chargement automatique à la demande", "off" if ln.get("autoload") == "non" else "on",
                "non" if ln.get("autoload") == "non" else "oui")
        mm = ln.get("mmproj") or any(p.get("mmproj") for p in profs)
        add("mmproj", "Vision (mmproj)", "on" if mm else "off",
            (ln.get("mmproj") or "").split("/")[-1] if ln.get("mmproj") else ("selon profil" if mm else "texte seul"))
        add("mmproj_offload", "Projecteur vision sur GPU", "off" if ln.get("mmproj_offload") else "on",
            ln.get("mmproj_offload") or "oui", "" if mm else "sans objet (pas de vision)")
        val("ctx", "Contexte (-c)")
        val("ngl", "Couches sur GPU (-ngl)")
        add("rpc", "Workers RPC", "on" if ln.get("rpc") else "off", ("%d : %s" % (len(ln["rpc"].split(",")), ln["rpc"])) if ln.get("rpc") else "aucun (master seul)")
        add("tensor_split", "Répartition des couches (tensor-split)", "on" if ln.get("tensor_split") else "default", ln.get("tensor_split") or "automatique")
        add("flash_attn", "Flash attention", "off" if ln.get("flash_attn") in ("off", "0") else ("on" if ln.get("flash_attn") else "default"), ln.get("flash_attn") or "défaut (auto)")
        add("cache", "Quantification du cache K / V", "on" if (ln.get("cache_k") or ln.get("cache_v")) else "default", "%s / %s" % (ln.get("cache_k") or "f16", ln.get("cache_v") or "f16"))
        val("parallel", "Requêtes parallèles (slots, -np)")
        val("split_mode", "Mode de répartition (-sm)")
        val("threads", "Threads CPU")
        add("metrics", "Métriques Prometheus (--metrics)", "on" if ln.get("metrics") else "off", "oui" if ln.get("metrics") else "non")
        add("api_key", "Clé API exigée", "on" if ln.get("api_key") else "off", "oui" if ln.get("api_key") else "non (API ouverte)")
        add("listen", "Écoute de l'API", "on" if up else "off", "%s:%s" % (ln.get("host") or "?", ln.get("port") or self.api_port),
            "ouverte au réseau" if ln.get("host") in ("0.0.0.0", "::") else "locale")
        ol = cat.get("ollama") or {}
        add("ollama", "Ollama", "on" if ol.get("status") == "ok" else "off",
            ("v%s · %d modèle(s)" % (ol.get("version") or "?", len(ol.get("models") or []))) if ol.get("status") == "ok" else "arrêté ou injoignable",
            ol.get("url") or "")
        return out

    def cluster(self):
        up = [n for n in self.nodes if n["ok"]]
        gp = [g for n in up for g in (n["sample"].get("gpus") or [])]
        util = [g["util"] for g in gp if g.get("util") is not None]
        used = sum(g["mem_used"] for g in gp if g.get("mem_used") is not None)
        tot = sum(g["mem_total"] for g in gp if g.get("mem_total") is not None)
        pw = [g["power"] for g in gp if g.get("power") is not None]
        tmp = [(g["temp"], n["short"]) for n in up for g in (n["sample"].get("gpus") or []) if g.get("temp") is not None]
        rx = sum((n["sample"].get("net") or {}).get("rx_bps") or 0 for n in up)
        tx = sum((n["sample"].get("net") or {}).get("tx_bps") or 0 for n in up)
        return {
            "nodes_up": len(up), "nodes_total": len(self.nodes), "gpu_count": len(gp),
            "gpu_util_avg": sum(util) / len(util) if util else None, "gpu_util_max": max(util) if util else None,
            "vram_used": used, "vram_total": tot, "power_w": sum(pw) if pw else None,
            "energy_wh": sum(n["sample"].get("energy_wh") or 0 for n in up),
            "rx_bps": rx, "tx_bps": tx, "temp_max": max(tmp)[0] if tmp else None,
            "temp_max_node": max(tmp)[1] if tmp else None,
            "uptime_s": time.time() - self.started,
        }

    def state(self):
        with self.lock:
            nodes = []
            for n in self.nodes:
                nodes.append({k: n[k] for k in ("id", "short", "role", "ip", "ok", "error", "rtt_ms", "last_ok", "sample", "point")})
            return {"ts": time.time(), "interval": self.interval, "hostname": socket.gethostname(),
                    "cluster": self.cluster(), "llama": self.llama_state, "launch": self.effective_launch(), "catalog": self.catalog.snapshot(),
                    "options": self.options(), "alerts": self.alerts, "nodes": nodes}

    def history(self):
        with self.lock:
            return {"interval": self.interval,
                    "nodes": {n["id"]: list(n["hist"]) for n in self.nodes}, "tokens": list(self.tok_hist)}


# ---------------------------------------------------------------------------
# HTTP
# ---------------------------------------------------------------------------
def send(h, code, body, ctype="application/json; charset=utf-8", extra=None):
    data = body if isinstance(body, bytes) else body.encode("utf-8")
    h.send_response(code)
    h.send_header("Content-Type", ctype)
    h.send_header("Content-Length", str(len(data)))
    h.send_header("Cache-Control", "no-store")
    for k, v in (extra or {}).items():
        h.send_header(k, v)
    h.end_headers()
    if h.command != "HEAD":
        h.wfile.write(data)


def make_agent_handler(sampler, key):
    class H(BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def do_GET(self):
            if self.path.split("?")[0] == "/healthz":
                return send(self, 200, '{"ok":true}')
            if self.path.split("?")[0] != "/metrics":
                return send(self, 404, '{"error":"not found"}')
            tok = (self.headers.get("Authorization") or "")[7:]
            if not key or not hmac.compare_digest(tok, key):
                return send(self, 401, '{"error":"unauthorized"}')
            send(self, 200, json.dumps(sampler.snapshot()))
    return H


def make_server_handler(srv, auth):
    html_path = os.path.join(HERE, "monitor.html")

    class H(BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def authed(self):
            if not auth:
                return True
            hv = self.headers.get("Authorization") or ""
            if hv.startswith("Basic "):
                try:
                    got = base64.b64decode(hv[6:]).decode("utf-8")
                    if hmac.compare_digest(got, auth):
                        return True
                except Exception:
                    pass
            send(self, 401, "Authentification requise", "text/plain; charset=utf-8",
                 {"WWW-Authenticate": 'Basic realm="Cluster IA"'})
            return False

        def do_GET(self):
            path = self.path.split("?")[0]
            if path == "/healthz":
                return send(self, 200, '{"ok":true}')
            if not self.authed():
                return
            if path in ("/", "/index.html"):
                try:
                    with open(html_path, "rb") as f:
                        return send(self, 200, f.read(), "text/html; charset=utf-8")
                except OSError:
                    return send(self, 500, "monitor.html introuvable", "text/plain; charset=utf-8")
            if path == "/api/state":
                return send(self, 200, json.dumps(srv.state()))
            if path == "/api/history":
                return send(self, 200, json.dumps(srv.history()))
            if path == "/api/export":
                q = parse_qs(urlparse(self.path).query)
                try:
                    minutes = max(0, int(q.get("minutes", ["0"])[0]))
                except ValueError:
                    minutes = 0
                fmt = "json" if q.get("format", ["csv"])[0] == "json" else "csv"
                body, ctype, name = srv.export(minutes, fmt)
                return send(self, 200, body, ctype, {"Content-Disposition": 'attachment; filename="%s"' % name})
            send(self, 404, '{"error":"not found"}')
    return H


def main():
    mode = sys.argv[1] if len(sys.argv) > 1 else ""
    if mode == "agent":
        port = int(envf("MONITOR_AGENT_PORT", 9101))
        bind = env("BIND_ADDR", "0.0.0.0")
        key = env("API_KEY")
        interval = envf("MONITOR_INTERVAL", 2)
        smp = NodeSampler(env("MASTER_IP"), int(envf("WORKER_PORT", 50052)), int(envf("API_PORT", 8080)),
                          interval, env("MONITOR_IFACE", "auto"), env("MONITOR_DISKS", "/").split())
        smp.start()
        httpd = ThreadingHTTPServer((bind, port), make_agent_handler(smp, key))
        httpd.daemon_threads = True
        print("agent de mesure : http://%s:%d/metrics (clé API requise)" % (bind, port), flush=True)
    elif mode == "server":
        srv = Server()
        srv.local.start()
        threading.Thread(target=srv.collect_loop, daemon=True).start()
        port = int(envf("MONITOR_PORT", 8090))
        bind = env("MONITOR_HOST", "0.0.0.0")
        httpd = ThreadingHTTPServer((bind, port), make_server_handler(srv, env("MONITOR_AUTH")))
        httpd.daemon_threads = True
        print("tableau de bord : http://%s:%d/  (%d nœud(s) : master + %d worker(s))" %
              (bind, port, 1 + len(srv.workers), len(srv.workers)), flush=True)
    else:
        sys.stderr.write("usage : monitor.py agent|server\n")
        return 2
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
