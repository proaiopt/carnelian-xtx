#!/usr/bin/env python3
"""carnelian-xtx: schrijft het run-config (carnelian-qwen4-iq3s-df2.json) uit profiles/qwen4-dflash2.json.

Het profiel is de config uit docs/AGENT_SETUP.md van Carnelian (stap 5, DFlash2) met de paden ingevuld. Omgevingsafhankelijk, niet
snelheidsrelevant: de ROCm-bibliotheken ("lib_dirs", uit het stempel van crn-engine.sh), de hipBLASLt-tabel (alleen als die bij de
geinstalleerde hipBLASLt past: de engine weigert elke andere), host/poort/sleutel, --memory-limit-mib voor de gesprekscache in een LXC
en de beeldlezer.
"""
import argparse
import json
import os
import sys
from pathlib import Path


def mem_limit(spec):
    if str(spec) == "0":
        return None
    if str(spec) == "auto":
        for line in open("/proc/meminfo", encoding="utf-8"):
            if line.startswith("MemTotal:"):
                return max(4096, int(line.split()[1]) // 1024 - 2048)
        return None
    return int(spec)


def fill(value, subst):
    if isinstance(value, str):
        for k, v in subst.items():
            value = value.replace(k, v)
        return value
    if isinstance(value, list):
        return [fill(v, subst) for v in value]
    if isinstance(value, dict):
        return {k: fill(v, subst) for k, v in value.items()}
    return value


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--profile", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--carnelian-dir", required=True)
    ap.add_argument("--model-dir", required=True)
    ap.add_argument("--data-dir", required=True)
    ap.add_argument("--engine-log", required=True)
    ap.add_argument("--context", required=True)
    ap.add_argument("--vram-reserve-mib", required=True)
    ap.add_argument("--memory-limit-mib", default="auto")
    ap.add_argument("--host", default="")
    ap.add_argument("--port", default="")
    ap.add_argument("--api-key", default=os.environ.get("CRN_API_KEY", ""))
    ap.add_argument("--vision", default="yes", choices=("yes", "no"))
    ap.add_argument("--vision-threads", default="auto")
    ap.add_argument("--vision-max-tokens", default="300")
    a = ap.parse_args()

    carn, model = Path(a.carnelian_dir), Path(a.model_dir)
    info = json.loads((model / "model.json").read_text(encoding="utf-8"))               # geschreven door crn-model.py
    build = json.loads((carn / "build-q4-hip" / "crn-build.json").read_text(encoding="utf-8"))   # geschreven door crn-engine.sh
    exe = Path(build["exe"])
    ctx = int(a.context)
    if ctx < 1024:
        sys.exit("CONTEXT moet minstens 1024 zijn")
    subst = {"@CARN@": str(carn), "@MODEL@": str(model), "@CONTEXT@": str(ctx), "@VRAM_RESERVE_MIB@": str(int(a.vram_reserve_mib)),
             "@ENGINE_LOG@": str(a.engine_log)}
    cfg = fill(json.loads(Path(a.profile).read_text(encoding="utf-8")), subst)

    # alles wat de engine nodig heeft moet er zijn: liever hier stoppen dan een start die midden in het laden faalt
    need = {"engine": exe, "pack index": model / "pack-gsq-iq3s" / "index.txt", "native experts": model / "pack-gsq-iq3s" / "native_experts.txt",
            "trunk GGUF": Path(info["trunk_gguf"]), "PLE GGUF (n-gram Q8_0)": Path(info["ple_gguf"]),
            "expert-profile": Path(info["expert_profile"]), "tokenizer": model / "pack-gsq-iq3s" / "tokenizer" / "vocab.json",
            "chat template": model / "pack-gsq-iq3s" / "tokenizer" / "chat_template.jinja", "DFlash2 pack": Path(info["dflash2_pack"]),
            "draft vocab": carn / "terminal" / "data" / "draft_vocab_en.bin"}
    missing = [f"{what}: {p}" for what, p in need.items() if not Path(p).is_file()]
    if missing:
        sys.exit("ontbreekt:\n  " + "\n  ".join(missing))
    if Path(cfg["exe"]) != exe:
        sys.exit(f"exe in het profiel ({cfg['exe']}) is niet de gebouwde engine ({exe})")
    for flag, want in (("--ple-gguf", info["ple_gguf"]), ("--native", info["trunk_gguf"]), ("--draft-model", info["dflash2_pack"])):
        got = cfg["args"][cfg["args"].index(flag) + 1]
        if Path(got) != Path(want):
            sys.exit(f"{flag} in het profiel ({got}) is niet het bestand van crn-model.py ({want})")

    cfg["lib_dirs"] = [d for d in build["lib_dirs"] if d]
    if not cfg["lib_dirs"]:
        sys.exit("geen lib_dirs in build-q4-hip/crn-build.json")
    table = build.get("hipblaslt_table") or ""
    if table and Path(table).is_file():
        cfg["env"]["STRATA_HIPBLASLT_TUNING"] = table
        print(f"  hipBLASLt-tabel {Path(table).name} (hipBLASLt {build.get('hipblaslt')})")
    else:
        print(f"  geen hipBLASLt-tabel (hipBLASLt {build.get('hipblaslt') or 'onbekend'}): gewone hipBLAS, het prompt is dan trager")

    # beelden: de CPU-lezer (strata-vision, eigen Qwen-toren, geen llama.cpp) blijft in het RAM (~0,9 GB) en gebruikt geen VRAM;
    # de server zet zelf --vision bij de engine-argumenten (zoals setup.py van Carnelian het schrijft)
    vision_note = "uit (VISION=no)"
    vision_exe, mmproj = carn / "build-vision" / "bin" / "strata-vision", info.get("mmproj")
    if a.vision == "yes":
        if not mmproj or not Path(mmproj).is_file():
            vision_note = "uit: geen mmproj-bestand in " + str(model)
        elif not vision_exe.is_file():
            vision_note = f"uit: {vision_exe} ontbreekt"
        else:
            threads = int(a.vision_threads) if a.vision_threads != "auto" else min(len(os.sched_getaffinity(0)) // 2, 16)
            if "--vision" not in cfg["args"]:
                cfg["args"].append("--vision")
            cfg["vision"] = {"exe": str(vision_exe), "mmproj": str(mmproj), "model": str(info["trunk_gguf"]),
                             "gpu": False, "max_tokens": int(a.vision_max_tokens), "threads": max(1, threads)}
            vision_note = f"aan (CPU-lezer, {cfg['vision']['threads']} threads, max {cfg['vision']['max_tokens']} beeldtokens)"
    lim = mem_limit(a.memory_limit_mib)
    if lim and "vision" in cfg and str(a.memory_limit_mib) == "auto":
        lim = max(4096, lim - 1024)         # de lezer houdt ~0,9 GB RAM vast
    if lim:
        cfg["args"] += ["--memory-limit-mib", str(lim)]
    if a.host:
        cfg["host"] = a.host
    if a.api_key:
        cfg["api_key"] = a.api_key
    if a.port:
        cfg["port"] = int(a.port)
    cfg["_crn"] = {"profile": "qwen4-dflash2", "context": ctx, "vision": "vision" in cfg}

    out = Path(a.out)
    tmp = out.with_name(out.name + ".tmp")
    tmp.write_text(json.dumps(cfg, indent=1) + "\n", encoding="utf-8")
    os.replace(tmp, out)
    print("  args " + " ".join(cfg["args"]))
    print("  vision " + vision_note)
    return 0


if __name__ == "__main__":
    sys.exit(main())
