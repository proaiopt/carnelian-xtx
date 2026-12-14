#!/usr/bin/env bash
# carnelian-xtx: gedeelde functies. Wordt ge-"source"d door de andere crn-* scripts.
set -o pipefail

CRN_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CRN_NAME=carnelian-xtx; CMD_PREFIX=crn; CARN_DIR_DEFAULT=/opt/ai/carnelian; CONFLICTS=
CARN_URL_DEFAULT=https://github.com/android-imdad/Carnelian.git; CARN_REF_DEFAULT=rx7900xtx
# shellcheck disable=SC1091
[ -f "$CRN_DIR/variant.env" ] && . "$CRN_DIR/variant.env"
CRN_CONF="${CRN_CONF:-/etc/$CRN_NAME/crn.conf}"

# --- standaardwaarden (overschreven door crn.conf) ---
CARN_DIR=$CARN_DIR_DEFAULT
DATA_DIR=/opt/ai/Carnelian-data
SERVICE_USER=carnelian
CARN_URL=$CARN_URL_DEFAULT
CARN_REF=$CARN_REF_DEFAULT
ROCM_DIR=/opt/rocm-10.2
ROCM_URL=https://stable.repo.amd.com/rocm/core/tarball/therock-dist-linux-gfx110X-all-10.2.0.tar.gz
BUILD_JOBS=auto
CONTEXT=262144
VRAM_RESERVE_MIB=768
VISION=yes
VISION_THREADS=auto
VISION_MAX_TOKENS=300
HOST=0.0.0.0
PORT=8080
API_KEY=
MEMORY_LIMIT_MIB=auto
UPDATE_SMOKE_TIMEOUT=1800
GFX=gfx1100

# shellcheck disable=SC1090
[ -f "$CRN_CONF" ] && . "$CRN_CONF"
[ -z "$API_KEY" ] && [ -r "/etc/$CRN_NAME/api-key" ] && API_KEY="$(cat "/etc/$CRN_NAME/api-key")"

TERMINAL_DIR=$CARN_DIR/terminal          # server, tools en .venv van Carnelian (0.2.16-indeling)
VENV=$TERMINAL_DIR/.venv
BUILD_DIR=$CARN_DIR/build-q4-hip         # q4_lite-engine (README van Carnelian)
BUILD_STAMP=$BUILD_DIR/crn-build.json
MODEL_LABEL="ISTA-DASLab/Qwen4-35B-A3B-GSQ-RCO-GGUF IQ3_S + Q8_0 n-gram + DFlash2 Q8"
MODEL_DIR=$DATA_DIR/qwen4-35b-a3b-gsq-iq3s
SERVICE=$CRN_NAME.service
RUNTIME_ENV=/etc/$CRN_NAME/runtime.env
LOG_DIR=/var/log/$CRN_NAME
STATE_DIR=/var/lib/$CRN_NAME
RUN_CONFIG=$DATA_DIR/carnelian-qwen4-iq3s-df2.json
ENGINE_LOG=$DATA_DIR/carnelian-engine.log

c_b=$'\e[1m'; c_g=$'\e[32m'; c_y=$'\e[33m'; c_r=$'\e[31m'; c_0=$'\e[0m'
[ -t 1 ] || { c_b=; c_g=; c_y=; c_r=; c_0=; }
say()  { printf '%s\n' "${c_b}==>${c_0} $*"; }
ok()   { printf '%s\n' "  ${c_g}ok${c_0}  $*"; }
warn() { printf '%s\n' "  ${c_y}!!${c_0}  $*" >&2; }
die()  { printf '%s\n' "  ${c_r}FOUT${c_0} $*" >&2; exit 1; }

need_root() {
  [ "$(id -u)" -eq 0 ] || die "draai dit als root"
  # deze scripts horen in de container: op de Proxmox-host zouden ze er een gebruiker, mappen en pakketten bij zetten
  if [ -d /etc/pve ] && command -v pveversion >/dev/null 2>&1; then
    die "dit is de Proxmox-host: draai dit in de container"
  fi
}

as_user() {   # een commando als SERVICE_USER
  if [ "$(id -un)" = "$SERVICE_USER" ]; then "$@"; else runuser -u "$SERVICE_USER" -- "$@"; fi
}

git_c() { as_user git -C "$CARN_DIR" "$@"; }   # git altijd als SERVICE_USER: geen root-bestanden in de clone

# --- ROCm 10.2 (AMD's tarball, zoals in avalon-xtx-rdna3) ---
rocm_ok() { [ -x "$ROCM_DIR/bin/amdclang++" ] && [ -x "$ROCM_DIR/bin/rocminfo" ]; }

rocm_download() {   # $1 = url, $2 = doel; hervat na een afgebroken verbinding (curl -C -) tot het bestand compleet en heel is
  local url="$1" dst="$2" i rc
  for i in $(seq 1 40); do
    curl -fL -C - --connect-timeout 30 --speed-limit 51200 --speed-time 60 -o "$dst" "$url" && rc=0 || rc=$?
    if [ $rc -eq 0 ] && gzip -t "$dst" 2>/dev/null; then return 0; fi
    if [ $rc -eq 33 ] || [ $rc -eq 0 ]; then   # 33 = server kan niet hervatten; 0 maar kapot = slecht bestand: opnieuw vanaf nul
      warn "download onbruikbaar (curl $rc): opnieuw vanaf nul"; rm -f -- "$dst"
    else
      warn "verbinding afgebroken (curl $rc, $(du -m "$dst" 2>/dev/null | cut -f1) MB binnen), poging $i/40: hervatten"
    fi
    sleep 5
  done
  return 1
}

rocm_install() {   # AMD's ROCm-tarball uitpakken in $ROCM_DIR (idempotent)
  rocm_ok && return 0
  local tmp="$ROCM_DIR.part" tgz="$ROCM_DIR.tar.gz.part"   # het archief blijft staan tot het compleet is: een herstart hervat
  say "ROCm downloaden (~2,7 GB, hervat bij een afgebroken verbinding) en uitpakken in $ROCM_DIR"
  install -d "$(dirname "$ROCM_DIR")"
  rocm_download "$ROCM_URL" "$tgz" || { warn "ROCm downloaden mislukte na 40 pogingen ($ROCM_URL)"; return 1; }
  rm -rf "$tmp"; install -d "$tmp"
  tar -xzf "$tgz" -C "$tmp" || { rm -rf "$tmp"; return 1; }
  rm -rf "$ROCM_DIR"; mv "$tmp" "$ROCM_DIR"; rm -f "$tgz"
  chmod -R a+rX "$ROCM_DIR"
  rocm_ok
}

rocm_hipcxx() {   # de HIP-compiler van deze ROCm (zoals rocm_clang in setup.py van Carnelian)
  local d
  for d in "$ROCM_DIR/llvm/bin" "$ROCM_DIR/lib/llvm/bin" "$ROCM_DIR/lib64/llvm/bin"; do
    [ -x "$d/clang++" ] && { printf '%s\n' "$d/clang++"; return 0; }
  done
  return 1
}

rocm_bitcode() {   # de map met de device-bibliotheken
  local d
  for d in "$ROCM_DIR/lib/llvm/amdgcn/bitcode" "$ROCM_DIR/amdgcn/bitcode" "$ROCM_DIR/llvm/amdgcn/bitcode"; do
    [ -d "$d" ] && { printf '%s\n' "$d"; return 0; }
  done
  return 1
}

rocm_libdirs() {   # de mappen met de HIP- en BLAS-bibliotheken (voor lib_dirs in het run-config en LD_LIBRARY_PATH)
  local d
  for d in lib lib64 lib/x86_64-linux-gnu lib/x86_64-unknown-linux-gnu; do
    if compgen -G "$ROCM_DIR/$d/libamdhip64.so*" >/dev/null || compgen -G "$ROCM_DIR/$d/libhipblas.so*" >/dev/null; then
      printf '%s\n' "$ROCM_DIR/$d"
    fi
  done
}

hipblaslt_version() {   # zoals de engine het leest: 1.5.0 -> 100500; leeg als de header ontbreekt
  local h="$ROCM_DIR/include/hipblaslt/hipblaslt-version.h" a b c
  [ -f "$h" ] || return 1
  a=$(sed -n 's/^#define[[:space:]]\+HIPBLASLT_VERSION_MAJOR[[:space:]]\+\([0-9]\+\).*/\1/p' "$h" | head -1)
  b=$(sed -n 's/^#define[[:space:]]\+HIPBLASLT_VERSION_MINOR[[:space:]]\+\([0-9]\+\).*/\1/p' "$h" | head -1)
  c=$(sed -n 's/^#define[[:space:]]\+HIPBLASLT_VERSION_PATCH[[:space:]]\+\([0-9]\+\).*/\1/p' "$h" | head -1)
  [ -n "$a" ] && [ -n "$b" ] && [ -n "$c" ] || return 1
  printf '%d\n' $((a * 100000 + b * 100 + c))
}

build_jobs() {
  if [ "$BUILD_JOBS" = auto ]; then local n; n=$(( $(nproc) / 2 )); [ "$n" -ge 2 ] || n=2; echo "$n"; else echo "$BUILD_JOBS"; fi
}

# de omgeving voor alles wat als SERVICE_USER draait (python in de .venv, downloads, bouwen)
user_env() {
  local home; home=$(getent passwd "$SERVICE_USER" | cut -d: -f6)
  printf '%s\n' "LANG=C.UTF-8" "PYTHONUNBUFFERED=1" "HOME=$home" \
    "PATH=$VENV/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
    "HF_HOME=$DATA_DIR/hf-cache" "HF_HUB_DISABLE_TELEMETRY=1" "PYTHONDONTWRITEBYTECODE=1"
  local v   # een proxy of eigen CA van de omgeving (als die er is) mee doorgeven
  for v in HTTPS_PROXY HTTP_PROXY NO_PROXY https_proxy http_proxy no_proxy SSL_CERT_FILE REQUESTS_CA_BUNDLE PIP_CERT CURL_CA_BUNDLE GIT_SSL_CAINFO; do
    [ -n "${!v:-}" ] && printf '%s=%s\n' "$v" "${!v}"
  done
}

user_run() {   # user_run <commando...>: als SERVICE_USER, met schone omgeving, vanuit de terminal-map van Carnelian
  local envs=()
  mapfile -t envs < <(user_env)
  ( cd "$TERMINAL_DIR" && as_user env -i "${envs[@]}" "$@" )
}

auth_header() { [ -n "$API_KEY" ] && printf 'Authorization: Bearer %s' "$API_KEY" || printf 'X-None: 1'; }

wait_loaded() {   # wacht tot /health "loaded": true zegt (max $1 s)
  local t=${1:-600} i=0 body n
  while [ $i -lt "$t" ]; do
    body=$(curl -fsS -m 5 "http://127.0.0.1:$PORT/health" 2>/dev/null || true)
    case "$body" in *'"loaded": true'*|*'"loaded":true'*) return 0 ;; esac
    if ! systemctl is-active --quiet "$SERVICE"; then
      systemctl is-failed --quiet "$SERVICE" && return 2
    fi
    # Restart=on-failure: een crash tijdens het laden is "auto-restart", niet "failed" - ook dat telt als mislukt
    n=$(systemctl show -p NRestarts --value "$SERVICE" 2>/dev/null); [ "${n:-0}" -ge 1 ] 2>/dev/null && return 2
    sleep 5; i=$((i + 5))
  done
  return 1
}

smoke_test() {    # één korte greedy vraag; 0 als het antwoord "Paris" bevat
  local out
  out=$(curl -fsS -m 300 "http://127.0.0.1:$PORT/v1/chat/completions" -H "$(auth_header)" \
        -H 'Content-Type: application/json' \
        -d '{"messages":[{"role":"user","content":"What is the capital of France? Answer with one word."}],
             "max_tokens":64,"temperature":0,"reasoning_effort":"none"}' 2>&1) || { warn "smoke: $out"; return 1; }
  grep -qi 'paris' <<<"$out" && return 0
  warn "smoke: onverwacht antwoord: $(printf '%s' "$out" | head -c 400)"
  return 1
}

vision_build() {   # bouwt de beeldlezer (strata-vision, CPU) uit terminal/tools/vision van Carnelian: eigen Qwen-toren, geen llama.cpp
  local src="$TERMINAL_DIR/tools/vision" bd="$CARN_DIR/build-vision"
  [ -f "$src/CMakeLists.txt" ] || die "$src/CMakeLists.txt ontbreekt in de Carnelian-clone"
  rm -rf "$bd"
  user_run cmake -S "$src" -B "$bd" -G Ninja -DCMAKE_BUILD_TYPE=Release -DSTRATA_PORTABLE=OFF >/dev/null || return 1
  user_run cmake --build "$bd" --target strata-vision -j "$(nproc)" >/dev/null || return 1
  [ -x "$bd/bin/strata-vision" ]
}

vision_test() {   # beeldtest tegen de draaiende server; 0 = vier kleuren goed gelezen
  STRATA_PORT="$PORT" STRATA_API_KEY="$API_KEY" python3 "$CRN_DIR/bin/crn-vision-test.py"
}

apply_config() {   # schrijft het run-config + runtime.env voor systemd
  case "$VISION" in yes|no) ;; *) die "VISION moet yes of no zijn (nu: '$VISION', in $CRN_CONF)" ;; esac
  user_run env CRN_API_KEY="$API_KEY" python "$CRN_DIR/bin/crn-config.py" \
    --profile "$CRN_DIR/profiles/qwen4-dflash2.json" --out "$RUN_CONFIG" \
    --carnelian-dir "$CARN_DIR" --model-dir "$MODEL_DIR" --data-dir "$DATA_DIR" --engine-log "$ENGINE_LOG" --context "$CONTEXT" \
    --vram-reserve-mib "$VRAM_RESERVE_MIB" --memory-limit-mib "$MEMORY_LIMIT_MIB" \
    --vision "$VISION" --vision-threads "$VISION_THREADS" --vision-max-tokens "$VISION_MAX_TOKENS" \
    --host "$HOST" --port "$PORT" || die "crn-config mislukte"
  install -d -m 0755 "/etc/$CRN_NAME"
  cat > "$RUNTIME_ENV" <<EOR
# geschreven door $CRN_NAME (apply_config) - niet met de hand aanpassen
CARN_TERMINAL=$TERMINAL_DIR
STRATA_CONFIG=$RUN_CONFIG
STRATA_HOST=$HOST
STRATA_PORT=$PORT
EOR
  chmod 0644 "$RUNTIME_ENV"
  ok "config: $RUN_CONFIG (context $CONTEXT)"
}
