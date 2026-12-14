#!/usr/bin/env python3
"""carnelian-xtx: het model klaarmaken voor de q4_lite-engine van Carnelian (Qwen4-35B-A3B GSQ-RCO IQ3_S + Q8_0 n-gram + DFlash2 Q8).

Draait met de python van terminal/.venv van de Carnelian-clone, als SERVICE_USER. Hervatbaar: elke stap heeft een eigen afrondmarkering
(<model-dir>/.crn-done/<stap>); een onderbroken stap begint opnieuw, een klare stap wordt overgeslagen.

Stappen (docs/AGENT_SETUP.md van Carnelian, §3-4; bestandsnamen, groottes, SHA-256 en revisies uit terminal/strata_control/):
  1 gguf      shard 1 van ISTA-DASLab (GSQ-RCO IQ3_S, 16,61 GB, revisie 57c1c9fe) + de Q8_0 n-gram-tabel (21,76 GB): grootte + SHA-256 gecontroleerd
  2 split     tools/qwen4_split_gguf.py: shard 1 -> trunk40.gguf (40 blokken, zonder het MTP-blok)
  3 pack      tools/iq_pack.py --compat-bf16 -> pack-gsq-iq3s/ (+ tokenizer/)
  4 profile   tools/qwen4_neutral_profile.py -> expert-profile-40x256.bin
  5 drafter   RadixArk DFlash2-checkpoint (vaste revisie, SHA-256 gecontroleerd) -> tools/dflash2_pack.py -> dflash2-qwen4-q8.pack
  6 mmproj    mmproj-BF16.gguf (de beeldlezer, 0,9 GB) van Unsloth (vaste revisie, SHA-256 gecontroleerd), alleen met --vision yes
"""
import argparse
import hashlib
import json
import os
import subprocess
import sys
import threading
import time
from pathlib import Path

GiB = 1 << 30

# ISTA-DASLab: shard 1 van GSQ-RCO IQ3_S op de revisie die Carnelian/Strata vastpint (terminal/strata_control/qwen4_family.py, GGUF_QUANTS) en de n-gram-tabel
ISTA_REPO = "ISTA-DASLab/Qwen4-35B-A3B-GSQ-RCO-GGUF"
ISTA_REVISION = "57c1c9fe6aeb68330d48cbe970f17e514896ba88"
SHARD1 = ("Qwen4-35B-A3B-GSQ-RCO-IQ3_S-00001-of-00002.gguf", 16_613_949_728,
          "4177fa7433d4f4d98a079d2520ae85316151ed883b2a2f2fd1ab05d18c2d73c6")
NGRAM = ("ngram/Qwen4-35B-A3B-ngram-Q8_0.gguf", 21_760_487_616,
         "537fac733dd303202d4d13e517fd27eb0726b4e6452a45ae6540fa5db067ba0e")     # dezelfde bytes als Unsloth's schijf 2 van de Q6/Q8-quants (GGUF_PLE_SHARDS["Q8_0"])
# Unsloth: de beeldlezer (GGUF_FILES["mmproj"]) op de revisie van GGUF_REVISION
UNSLOTH_REPO = "unsloth/Qwen4-35B-A3B-GGUF"
UNSLOTH_REVISION = "85a51187d937d87d799be9a10fa30732ee31432c"
MMPROJ = ("mmproj-BF16.gguf", 902_822_144, "db3ccef727493272bd338ca87a3e186caaf5fe442118de1c561f7e07ac15a70e")
# RadixArk: de DFlash2-drafter (terminal/strata_control/drafting.py QWEN4_REPO / QWEN4_REVISION / QWEN4_FILES)
DRAFT_REPO = "RadixArk/Qwen4-35B-A3B-Dflash2"
DRAFT_REVISION = "e2d573467f835d61d460885e34eb2b0fdd52f187"
DRAFT_FILES = {
    "config.json": (2072, "62812584d0cb5a1824a8141d7996cd546a97df952fe785a8e6e0c07e96a0801f"),
    "model.safetensors": (790326352, "50dd263ecee4e8e8ec26c1a7c3d3b9630450305483c35cad2f4b60cb7ad3dc9d"),
}


def log(msg):
    print(f"[crn-model {time.strftime('%H:%M:%S')}] {msg}", flush=True)


def die(msg):
    print(f"FOUT: {msg}", file=sys.stderr, flush=True)
    sys.exit(1)


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(8 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def run(cmd, **kw):
    log("$ " + " ".join(str(c) for c in cmd))
    r = subprocess.run([str(c) for c in cmd], **kw)
    if r.returncode != 0:
        die(f"mislukt (exit {r.returncode}): {' '.join(str(c) for c in cmd)}")


# xet (de parallelle CDN-download van huggingface_hub) brak af met "CAS Client Error ... error sending request": uit.
# De gewone HTTP-download hervat een afgebroken bestand met een Range-verzoek vanaf het .incomplete-bestand.
os.environ["HF_HUB_DISABLE_XET"] = "1"
os.environ.setdefault("HF_HUB_DOWNLOAD_TIMEOUT", "60")
os.environ.setdefault("HF_HUB_ETAG_TIMEOUT", "60")


def hub():
    try:
        import huggingface_hub  # noqa: F401
    except ImportError:
        log("huggingface_hub installeren in de .venv")
        run([sys.executable, "-m", "pip", "install", "--quiet", "--disable-pip-version-check", "huggingface_hub"])
    import huggingface_hub
    return huggingface_hub


def download(hf, model, repo, filename, **kw):
    """hf_hub_download met een regel per minuut in het log (de voortgangsbalk is uit: in een logbestand is die onleesbaar)."""
    stop = threading.Event()

    def beat():
        while not stop.wait(60):
            cur = sum(p.stat().st_size for p in model.rglob("*.incomplete") if p.is_file())
            log(f"  download bezig: {cur / GiB:.1f} GiB binnen in het gedeeltelijke bestand")
    t = threading.Thread(target=beat, daemon=True)
    t.start()
    try:
        for attempt in range(1, 61):
            try:
                return hf.hf_hub_download(repo, filename, local_dir=str(model), **kw)
            except Exception as e:  # verbinding weg, DNS, CDN-fout: hervatten vanaf wat binnen is
                if attempt == 60:
                    raise
                cur = sum(p.stat().st_size for p in model.rglob("*.incomplete") if p.is_file())
                log(f"  download afgebroken ({type(e).__name__}: {str(e)[:160]}); {cur / GiB:.1f} GiB binnen, poging {attempt}/60: hervatten over 15 s")
                time.sleep(15)
    finally:
        stop.set()


def fetch(hf, model, done, mark, repo, remote, size, want_sha, **kw):
    """Een bestand binnenhalen en controleren (grootte + SHA-256); de uitslag van de controle staat in .crn-done/<mark>."""
    dst = model / remote
    marker = done / mark
    if dst.is_file() and dst.stat().st_size == size and marker.exists():
        log(f"al binnen en gecontroleerd: {remote}")
        return dst
    if not dst.is_file() or dst.stat().st_size != size:
        log(f"downloaden: {repo}/{remote} ({size / GiB:.2f} GiB)")
        download(hf, model, repo, remote, **kw)
    if not dst.is_file() or dst.stat().st_size != size:
        die(f"{dst}: grootte {dst.stat().st_size if dst.is_file() else 'geen'} != {size}")
    log(f"SHA-256 controleren: {remote}")
    if sha256(dst) != want_sha:
        dst.unlink(missing_ok=True)
        die(f"{remote}: SHA-256 klopt niet; bestand verwijderd, draai opnieuw")
    marker.write_text("ok\n")
    log(f"{remote}: SHA-256 klopt")
    return dst


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--carnelian-dir", required=True)
    ap.add_argument("--model-dir", required=True)
    ap.add_argument("--vision", default="yes", choices=("yes", "no"))
    a = ap.parse_args()

    carn, model = Path(a.carnelian_dir).resolve(), Path(a.model_dir).resolve()
    tools = carn / "terminal" / "tools"
    py = sys.executable
    if Path(sys.prefix).resolve() != (carn / "terminal" / ".venv").resolve():
        die(f"draai dit met {carn}/terminal/.venv/bin/python (nu: {py})")
    for t in ("qwen4_split_gguf.py", "iq_pack.py", "qwen4_neutral_profile.py", "dflash2_pack.py"):
        if not (tools / t).is_file():
            die(f"{tools / t} ontbreekt in de Carnelian-clone")
    if not (carn / "terminal" / "data" / "draft_vocab_en.bin").is_file():
        die("terminal/data/draft_vocab_en.bin ontbreekt in de Carnelian-clone")
    model.mkdir(parents=True, exist_ok=True)
    done = model / ".crn-done"
    if not (done / "xet-reset").exists():  # restanten van de afgebroken xet-download (andere schrijfvolgorde) kunnen niet hervat worden
        for f in model.rglob("*.incomplete"):
            f.unlink(missing_ok=True)
        done.mkdir(parents=True, exist_ok=True)
        (done / "xet-reset").write_text("ok\n")
    done.mkdir(exist_ok=True)
    os.chdir(model)
    os.environ["PYTHONDONTWRITEBYTECODE"] = "1"
    os.environ["HF_HUB_DISABLE_PROGRESS_BARS"] = "1"
    shard1 = model / SHARD1[0]
    ngram = model / NGRAM[0]
    trunk = model / "qwen4-35b-a3b-gsq-rco-iq3s-trunk40.gguf"
    pack = model / "pack-gsq-iq3s"
    profile = model / "expert-profile-40x256.bin"
    src = model / "dflash2-hf"
    df2_pack = model / "dflash2-qwen4-q8.pack"
    mmproj = model / MMPROJ[0]

    # ---------------------------------------------------------------- 1 gguf
    hf = hub()
    if not (done / "gguf").exists():
        free = os.statvfs(model).f_bavail * os.statvfs(model).f_frsize
        need = sum(s for (f, s) in ((shard1, SHARD1[1]), (ngram, NGRAM[1])) if not f.is_file() or f.stat().st_size != s)
        want = need + (0 if trunk.exists() else 16_200_000_000) + 8 * GiB       # trunk-view + pack + drafter + marge
        if free < want:
            die(f"te weinig schijfruimte in {model}: {free / GiB:.0f} GiB vrij, ~{want / GiB:.0f} GiB nodig")
    fetch(hf, model, done, "shard1-sha", ISTA_REPO, SHARD1[0], SHARD1[1], SHARD1[2], revision=ISTA_REVISION)
    fetch(hf, model, done, "ngram-sha", ISTA_REPO, NGRAM[0], NGRAM[1], NGRAM[2])
    # Carnelian's runbook: de n-gram-tabel ook onder de naam van schijf 2, voor tools die 00002-of-00002 verwachten
    shard2 = model / "Qwen4-35B-A3B-GSQ-RCO-IQ3_S-00002-of-00002.gguf"
    if not shard2.exists():
        shard2.symlink_to(NGRAM[0])
    (done / "gguf").write_text("ok\n")

    # ---------------------------------------------------------------- 2 split
    if not (done / "split").exists() or not trunk.is_file():
        trunk.unlink(missing_ok=True)
        run([py, tools / "qwen4_split_gguf.py", "--gguf", shard1, "--out", trunk])
        if not trunk.is_file() or trunk.stat().st_size < 10 * GiB:
            die(f"{trunk} is niet gemaakt of te klein")
        (done / "split").write_text("ok\n")
    else:
        log("split: klaar")

    # ---------------------------------------------------------------- 3 pack
    need_pack = [pack / "index.txt", pack / "native_experts.txt", pack / "tokenizer" / "vocab.json", pack / "tokenizer" / "chat_template.jinja"]
    if not (done / "pack").exists() or not all(p.is_file() for p in need_pack):
        run([py, tools / "iq_pack.py", "--gguf", trunk, "--compat-bf16", "--out", pack])
        miss = [str(p) for p in need_pack if not p.is_file()]
        if miss:
            die("de pack mist: " + ", ".join(miss))
        (done / "pack").write_text("ok\n")
    else:
        log("pack: klaar")

    # ---------------------------------------------------------------- 4 profile
    if not (done / "profile").exists() or not profile.is_file():
        run([py, tools / "qwen4_neutral_profile.py", profile])
        if not profile.is_file() or profile.stat().st_size < 1024:
            die(f"{profile} is niet gemaakt of te klein")
        (done / "profile").write_text("ok\n")
    else:
        log("profile: klaar")

    # ---------------------------------------------------------------- 5 drafter
    src.mkdir(exist_ok=True)
    if not (done / "drafter").exists() or not df2_pack.is_file():
        for name, (size, want) in DRAFT_FILES.items():
            dst = src / name
            if not dst.is_file() or dst.stat().st_size != size:
                log(f"downloaden: {DRAFT_REPO}@{DRAFT_REVISION[:8]} {name}")
                download(hf, src, DRAFT_REPO, name, revision=DRAFT_REVISION)
            if not dst.is_file() or dst.stat().st_size != size or sha256(dst) != want:
                dst.unlink(missing_ok=True)
                die(f"{name}: grootte/SHA-256 komt niet overeen met de vastgepinde revisie; verwijderd, draai opnieuw")
            log(f"{name}: SHA-256 klopt")
        tmp = model / "dflash2-qwen4-q8.pack.tmp"
        tmp.unlink(missing_ok=True)
        run([py, tools / "dflash2_pack.py", src / "model.safetensors", src / "config.json", tmp])
        if not tmp.is_file() or tmp.stat().st_size < (100 << 20):
            die(f"de drafter-pack is niet gemaakt of te klein ({tmp})")
        os.replace(tmp, df2_pack)
        (done / "drafter").write_text("ok\n")
    else:
        log("drafter: klaar")

    # ---------------------------------------------------------------- 6 mmproj (beelden)
    mm = None
    if a.vision == "yes":
        fetch(hf, model, done, "mmproj-sha", UNSLOTH_REPO, MMPROJ[0], MMPROJ[1], MMPROJ[2], revision=UNSLOTH_REVISION)
        mm = mmproj
        log(f"mmproj: {mmproj.name}")
    else:
        log("mmproj: overgeslagen (VISION=no)")

    (model / "model.json").write_text(json.dumps({
        "shard1": str(shard1), "ple_gguf": str(ngram), "trunk_gguf": str(trunk), "pack": str(pack), "expert_profile": str(profile),
        "dflash2_pack": str(df2_pack), "mmproj": str(mm) if mm else None,
        "ista_repo": ISTA_REPO, "ista_revision": ISTA_REVISION, "draft_repo": DRAFT_REPO, "draft_revision": DRAFT_REVISION}, indent=1) + "\n",
        encoding="utf-8")
    log("model klaar")
    return 0


if __name__ == "__main__":
    sys.exit(main())
