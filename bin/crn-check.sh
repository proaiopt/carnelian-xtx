#!/usr/bin/env bash
# carnelian-xtx: controleer of de LXC klaar is voor Qwen4-35B-A3B op een RX 7900 XTX. Verandert niets.
. "$(dirname "$(readlink -f "$0")")/crn-lib.sh"
fails=0
bad() { warn "$*"; fails=$((fails + 1)); }

say "container"
ok "virtualisatie: $(systemd-detect-virt -c 2>/dev/null || echo onbekend); kernel $(uname -r) (= de Proxmox-host: amdgpu/KFD komen van daar)"
. /etc/os-release; ok "OS: $PRETTY_NAME, $(nproc) CPU's"
grep -q avx2 /proc/cpuinfo && ok "CPU: AVX2$(grep -q avx512f /proc/cpuinfo && echo ' + AVX-512')" || bad "CPU zonder AVX2"

say "GPU-toegang"
if [ -e /dev/kfd ]; then
  ls -l /dev/kfd | awk '{print "  ok  /dev/kfd " $1 " " $3 ":" $4}'
else bad "/dev/kfd ontbreekt: geef het door in de LXC-config (host/proxmox-lxc.conf)"; fi
rn=$(ls /dev/dri/renderD* 2>/dev/null | head -1)
[ -n "$rn" ] && ls -l /dev/dri/ | sed 's/^/      /' || bad "/dev/dri/renderD* ontbreekt"
if id "$SERVICE_USER" >/dev/null 2>&1; then
  for d in /dev/kfd $rn; do
    [ -e "$d" ] || continue
    if runuser -u "$SERVICE_USER" -- test -r "$d" -a -w "$d" 2>/dev/null; then ok "$SERVICE_USER kan $d openen"
    else bad "$SERVICE_USER kan $d niet openen: gid van het device ($(stat -c %g "$d")) moet render/video in de container zijn"; fi
  done
fi
n=0
for node in /sys/class/kfd/kfd/topology/nodes/*; do
  [ -f "$node/properties" ] || continue
  gid=$(awk '/gfx_target_version/{print $2}' "$node/properties"); [ "${gid:-0}" = 0 ] && continue
  n=$((n + 1))
  ok "KFD node $(basename "$node"): gfx_target_version $gid ($([ "$gid" = 110000 ] && echo 'gfx1100 = RX 7900 XT/XTX/GRE' || echo 'andere kaart'))"
  [ "$gid" = 110000 ] || bad "dit is geen gfx1100: deze installatie is alleen voor de RX 7900 XT/XTX"
done
[ "$n" -ge 1 ] || bad "geen GPU in /sys/class/kfd (amdgpu niet geladen op de host, of /dev/kfd niet doorgegeven)"
[ "$n" -le 1 ] || warn "$n GPU's zichtbaar: de config gebruikt er één (GPU 0)"
for card in /sys/class/drm/card*/device; do
  [ -f "$card/vendor" ] && [ "$(cat "$card/vendor")" = 0x1002 ] || continue
  vr=$(cat "$card/mem_info_vram_total" 2>/dev/null)
  ok "$(basename "$(readlink -f "$card")"): VRAM $((${vr:-0} >> 20)) MiB; PCIe $(cat "$card/current_link_speed" 2>/dev/null) x$(cat "$card/current_link_width" 2>/dev/null)"
done

say "geheugen"
mt=$(awk '/MemTotal/{print int($2/1048576)}' /proc/meminfo)
ok "MemTotal ${mt} GiB"
[ "$mt" -ge 48 ] || warn "minder dan 48 GiB RAM in de container: het model (shard 1 16,6 GB + n-gram-tabel 21,8 GB) wordt via de pagina-cache gelezen; geef de LXC meer RAM"
ml1=$(awk '/Max locked memory/{print $5}' /proc/1/limits 2>/dev/null)
if [ "$ml1" = unlimited ]; then ok "memlock (container-init): unlimited"
else bad "memlock van de container = ${ml1:-?}: zet op de Proxmox-host 'lxc.prlimit.memlock: unlimited' in /etc/pve/lxc/<CTID>.conf en herstart de container"; fi
sw=$(awk '/SwapTotal/{print int($2/1048576)}' /proc/meminfo); [ "$sw" -eq 0 ] && ok "geen swap" || warn "swap ${sw} GiB: zet swap: 0 voor de LXC"

say "opslag"
mkdir -p "$DATA_DIR" "$(dirname "$CARN_DIR")" 2>/dev/null
fs=$(findmnt -no FSTYPE,SOURCE -T "$DATA_DIR" 2>/dev/null); ok "$DATA_DIR op: $fs"
df -h "$DATA_DIR" | tail -1 | awk '{print "  ok  vrij: " $4 " van " $2}'
avail=$(df -Pk "$DATA_DIR" | awk 'NR==2{print int($4/1048576)}')
if [ -f "$MODEL_DIR/model.json" ]; then need=20; else need=100; fi   # model: ~38 GB download + ~16 GB trunk + pack + drafter; ROCm-tarball + build ~15 GB
[ "${avail:-0}" -ge $need ] || bad "minder dan ~$need GB vrij op $DATA_DIR (nu ${avail:-?} GB): vergroot de rootfs van de container"

say "software"
for t in git gcc cmake ninja python3 curl jq; do
  command -v $t >/dev/null && ok "$t $($t --version 2>&1 | head -1 | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' | head -1)" || bad "$t ontbreekt (crn-tools.sh)"
done
echo
[ $fails -eq 0 ] && ok "geen blokkerende problemen" || { warn "$fails blokkerend(e) probleem/problemen"; exit 1; }
