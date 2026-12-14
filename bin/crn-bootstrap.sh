#!/usr/bin/env bash
# carnelian-xtx: installatie in de LXC. Idempotent: opnieuw draaien maakt af wat nog ontbreekt.
#
#   1. toolchain (crn-tools)           4. ROCm 10.2 (tarball) + q4_lite-engine voor gfx1100 (crn-engine) + beeldlezer
#   2. gebruiker + mappen + controle   5. model: download, split, pack, profiel, DFlash2-drafter (crn-model.py)
#   3. Carnelian clonen op vaste       6. run-config, systemd-service, starten, rooktest
#      commit + .venv
#
# Opties: --no-start (alles behalve starten), --skip-check
. "$(dirname "$(readlink -f "$0")")/crn-lib.sh"
need_root
NO_START=0; SKIP_CHECK=0
for a in "$@"; do case "$a" in --no-start) NO_START=1 ;; --skip-check) SKIP_CHECK=1 ;; *) die "onbekende optie $a" ;; esac; done

install -d -m 0755 "/etc/$CRN_NAME" "$LOG_DIR" "$STATE_DIR"
exec > >(tee -a "$LOG_DIR/bootstrap-$(date +%Y%m%d-%H%M%S).log") 2>&1
[ -f "$CRN_CONF" ] || { cp "$CRN_DIR/crn.conf.example" "$CRN_CONF"; warn "nieuw: $CRN_CONF (standaardwaarden; pas aan en draai opnieuw als je wilt)"; }
chmod +x "$CRN_DIR"/bin/*.sh "$CRN_DIR"/bin/*.py "$CRN_DIR"/host/*.sh 2>/dev/null
[ -d "$CRN_DIR/.git" ] && git -C "$CRN_DIR" config core.fileMode false   # anders blokkeert die chmod een latere git pull

say "1/6 toolchain"
"$CRN_DIR/bin/crn-tools.sh" || die "crn-tools mislukte"
cmake_v=$(cmake --version | head -1 | awk '{print $3}')
[ "$(printf '%s\n3.21\n' "$cmake_v" | sort -V | head -1)" = 3.21 ] || die "cmake $cmake_v is ouder dan 3.21 (nodig voor de HIP-build)"

say "2/6 gebruiker $SERVICE_USER"
getent group render >/dev/null || groupadd -r render
getent group video  >/dev/null || groupadd -r video
id "$SERVICE_USER" >/dev/null 2>&1 || useradd -r -m -d "/home/$SERVICE_USER" -s /bin/bash "$SERVICE_USER"
usermod -aG render,video "$SERVICE_USER"
# de gid's van de doorgegeven devices (kunnen afwijken van de groepen van de container)
for d in /dev/kfd /dev/dri/renderD*; do
  [ -e "$d" ] || continue
  g=$(stat -c %g "$d"); gn=$(getent group "$g" | cut -d: -f1)
  [ -n "$gn" ] && usermod -aG "$gn" "$SERVICE_USER" || warn "$d heeft gid $g zonder groep in de container: zie host/proxmox-lxc.conf (gid=)"
done
mkdir -p "$(dirname "$CARN_DIR")" "$DATA_DIR"
install -d -o "$SERVICE_USER" -g "$SERVICE_USER" "$MODEL_DIR"
chown "$SERVICE_USER:$SERVICE_USER" "$DATA_DIR"
ok "$(id "$SERVICE_USER")"
[ -z "$API_KEY" ] && [ "$HOST" != "127.0.0.1" ] && warn "geen API-sleutel: iedereen op het netwerk kan de server gebruiken (API_KEY= in $CRN_CONF)"
[ $SKIP_CHECK -eq 1 ] || { say "controle"; "$CRN_DIR/bin/crn-check.sh" || die "los eerst de problemen hierboven op (of --skip-check)"; }

say "3/6 Carnelian $CARN_URL @ $CARN_REF"
if [ -d "$CARN_DIR" ] && [ ! -d "$CARN_DIR/.git" ] && [ -n "$(ls -A "$CARN_DIR" 2>/dev/null)" ]; then
  die "$CARN_DIR bestaat en is geen git-clone: verplaats of verwijder die map (of zet CARN_DIR= in $CRN_CONF)"
fi
if [ ! -d "$CARN_DIR/.git" ]; then
  install -d -o "$SERVICE_USER" -g "$SERVICE_USER" "$CARN_DIR"
  git_c init -q || die "git init mislukte"
  git_c remote add origin "$CARN_URL" || die "git remote add mislukte"
fi
git_c remote set-url origin "$CARN_URL"
git_c config core.fileMode false
# ondiepe fetch van precies deze ref (commit of branch): de volledige historie (10.000+ commits) is niet nodig
git_c fetch -q --depth 1 origin "$CARN_REF" || die "fetch van '$CARN_REF' mislukte in $CARN_URL (een commit moet volledig zijn, 40 tekens)"
git_c checkout -q -f --detach FETCH_HEAD || die "checkout van $CARN_REF mislukte"
[ -f "$TERMINAL_DIR/serve/server.py" ] && [ -f "$CARN_DIR/engine/CMakeLists.txt" ] || die "$CARN_DIR heeft niet de verwachte indeling (terminal/serve/server.py, engine/CMakeLists.txt)"
ok "Carnelian: $(git_c log -1 --format='%h %cs %s' 2>/dev/null || git_c rev-parse --short HEAD)"
if [ ! -x "$VENV/bin/python" ] || ! "$VENV/bin/python" -m pip --version >/dev/null 2>&1; then
  rm -rf "$VENV"
  user_run python3 -m venv "$VENV" || die "venv maken mislukte"
fi
user_run "$VENV/bin/python" -m pip install -q --disable-pip-version-check -r "$TERMINAL_DIR/requirements.txt" || die "pip install -r terminal/requirements.txt mislukte"
ok "venv: $("$VENV/bin/python" -V)"

STOPPED=()
for c in $CONFLICTS; do   # RAM/GPU vrijmaken: een andere variant mag niet tegelijk draaien
  systemctl is-active -q "$c.service" 2>/dev/null && { systemctl stop "$c.service"; STOPPED+=("$c.service"); warn "$c.service gestopt (dezelfde GPU)"; }
done
trap 'rc=$?; if [ $rc -ne 0 ] && [ ${#STOPPED[@]} -gt 0 ]; then systemctl start "${STOPPED[@]}" && warn "${STOPPED[*]} weer gestart (installatie mislukt)"; fi' EXIT

say "4/6 ROCm 10.2 + q4_lite-engine + beeldlezer (de eerste keer 20-60 minuten)"
rocm_install || die "ROCm uitpakken mislukte ($ROCM_URL)"
ok "ROCm: $ROCM_DIR ($(cat "$ROCM_DIR/.info/version" 2>/dev/null || echo versie onbekend))"
"$ROCM_DIR/bin/rocminfo" 2>/dev/null | grep -qw "$GFX" && ok "rocminfo ziet $GFX" || warn "rocminfo ziet $GFX niet (GPU niet doorgegeven? zie crn-check)"
"$CRN_DIR/bin/crn-engine.sh" || die "engine bouwen mislukte (log hierboven; opnieuw draaien gaat verder)"
[ -x "$BUILD_DIR/strata" ] || die "$BUILD_DIR/strata ontbreekt"
ok "engine: $(jq -c '{carnelian_commit,archs,geometry,rocm,hipblaslt}' "$BUILD_STAMP")"
if [ "$VISION" = yes ]; then
  if vision_build; then ok "beeldlezer: $CARN_DIR/build-vision/bin/strata-vision (CPU, eigen Qwen-toren)"
  else warn "beeldlezer bouwen mislukte: de service start zonder beelden (VISION=no kan ook in $CRN_CONF)"; fi
fi

say "5/6 model $MODEL_LABEL (de eerste keer 30-90 minuten: ~39 GB download + omzetten)"
user_run "$VENV/bin/python" "$CRN_DIR/bin/crn-model.py" --carnelian-dir "$CARN_DIR" --model-dir "$MODEL_DIR" \
  --vision "$VISION" || die "model voorbereiden mislukte (log hierboven; opnieuw draaien gaat verder)"

say "6/6 config en service"
apply_config
unit=/etc/systemd/system/$SERVICE
sed -e "s#^User=.*#User=$SERVICE_USER#; s#^Group=.*#Group=$SERVICE_USER#; s#^WorkingDirectory=.*#WorkingDirectory=$TERMINAL_DIR#" \
    -e "s#/etc/carnelian-xtx/#/etc/$CRN_NAME/#; s#^Description=.*#Description=Carnelian (Qwen4-35B-A3B GSQ-RCO IQ3_S + DFlash2) op RX 7900 XTX ($CRN_NAME)#" \
    "$CRN_DIR/systemd/carnelian-xtx.service" > "$unit"
for c in $CONFLICTS; do sed -i "/^\[Unit\]/a Conflicts=$c.service" "$unit"; done
chmod 0644 "$unit"
systemctl daemon-reload
for c in $CONFLICTS; do   # een andere variant op dezelfde GPU: niet meer automatisch starten (blijft geïnstalleerd)
  if systemctl is-enabled -q "$c.service" 2>/dev/null; then
    systemctl disable -q --now "$c.service"; warn "$c.service gestopt en uit autostart (terug: systemctl disable --now $SERVICE && systemctl enable --now $c.service)"
  fi
done
systemctl enable -q "$SERVICE"
cmds=()
for f in "$CRN_DIR"/bin/crn-*.sh; do
  n=$(basename "$f" .sh); [ "$n" = crn-lib ] && continue
  ln -sf "$f" "/usr/local/bin/$CMD_PREFIX-${n#crn-}"; cmds+=("$CMD_PREFIX-${n#crn-}")
done
ok "commando's in /usr/local/bin: ${cmds[*]}"
if [ $NO_START -eq 1 ]; then ok "klaar (niet gestart): systemctl start $SERVICE"; exit 0; fi

: > "$ENGINE_LOG"; chown "$SERVICE_USER:$SERVICE_USER" "$ENGINE_LOG"   # de engine-log van deze start (de installatie controleert hem hieronder)
systemctl restart "$SERVICE"
say "model laden (de eerste start duurt het langst; volg mee: journalctl -fu $SERVICE)"
if ! wait_loaded "$UPDATE_SMOKE_TIMEOUT"; then
  # de beeldlezer is nieuw in deze installatie: start de service met beelden niet, dan eenmalig zonder beelden
  if [ "$(jq -r '._crn.vision' "$RUN_CONFIG" 2>/dev/null)" = true ]; then
    warn "de service laadde niet met beelden (journal: journalctl -u $SERVICE -n 100); nog één keer zonder beelden"
    journalctl -u "$SERVICE" -n 40 --no-pager 2>/dev/null | sed 's/^/      | /' >&2 || true
    systemctl stop "$SERVICE" 2>/dev/null || true
    VISION=no; apply_config
    systemctl restart "$SERVICE"
    wait_loaded "$UPDATE_SMOKE_TIMEOUT" || die "ook zonder beelden laadde het model niet: journalctl -u $SERVICE -n 200"
    warn "de service draait ZONDER beelden; de oorzaak staat in het journal hierboven. VISION=no staat nu alleen in het run-config, niet in $CRN_CONF"
  else
    die "het model laadde niet binnen ${UPDATE_SMOKE_TIMEOUT}s: journalctl -u $SERVICE -n 200"
  fi
fi
smoke_test && ok "rooktest: antwoord bevat 'Paris'" || die "rooktest mislukte"
if [ "$(jq -r '._crn.vision' "$RUN_CONFIG" 2>/dev/null)" = true ]; then
  if vision_test; then ok "beeldtest: vier kleuren goed gelezen"
  else warn "beeldtest mislukte (tekst werkt wel): beelden niet vertrouwen; uitzetten kan met VISION=no in $CRN_CONF en $CMD_PREFIX-apply"; fi
fi
STOPPED=()   # gelukt: de andere variant blijft uit
# engine-log en journal eerst in een variabele en dan met here-strings doorzoeken: 'cmd | grep -q' faalt onder pipefail (SIGPIPE) bij veel tekst
jr=$( { cat "$ENGINE_LOG" 2>/dev/null; journalctl -u "$SERVICE" --since "-30min" --no-pager 2>/dev/null; } || true)
mkdir -p "$STATE_DIR"; printf '%s\n' "$jr" > "$STATE_DIR/engine-start.log"
if grep -qi 'strata dflash2:' <<<"$jr"; then ok "DFlash2-drafter actief: $(grep -m1 -i 'strata dflash2:' <<<"$jr" | sed 's/^.*strata dflash2: //' | cut -c1-160)"
else warn "'strata dflash2:' niet gevonden in de engine-log of het journal: controleer of de drafter draait: grep -i -e dflash -e draft $ENGINE_LOG"; fi
if grep -q 'expert cache 10240' <<<"$jr"; then ok "alle 10.240 experts in VRAM: $(grep -m1 'expert cache 10240' <<<"$jr" | sed 's/^.*strata [a-z]*: //' | cut -c1-120)"
else warn "'expert cache 10240' niet gevonden: niet alle experts zitten in VRAM (trager): $(grep -m1 -i 'expert cache' <<<"$jr" | cut -c1-200)"; fi
if grep -qi 'hipBLASLt tuning table' <<<"$jr"; then ok "$(grep -m1 -i 'hipBLASLt tuning table' <<<"$jr" | sed 's/^.*strata [a-z]*: //' | cut -c1-200)"; fi
ip=$(hostname -I 2>/dev/null | awk '{print $1}')
echo
ok "Carnelian draait: http://${ip:-<lxc-ip>}:$PORT  (OpenAI: /v1, Anthropic: /v1/messages), Qwen4-35B-A3B GSQ-RCO IQ3_S + DFlash2, context $CONTEXT"
ok "meten kan altijd met: $CMD_PREFIX-bench"
