#!/usr/bin/env bash
# carnelian-xtx: bouwt de q4_lite-engine voor gfx1100 (Qwen4-35B-A3B) met de ROCm uit crn-lib.sh. Draait als root; compileert als SERVICE_USER.
# Dezelfde CMake-opties als docs/AGENT_SETUP.md van Carnelian (stap 2) en de HIP-build van setup.py, met ROCm 10.2 uit $ROCM_DIR.
# Resultaat: $CARN_DIR/build-q4-hip/strata + het stempel build-q4-hip/crn-build.json (lib_dirs, hipBLASLt-tabel). Opnieuw draaien bouwt
# alleen opnieuw als de engine-bron (git-boom van engine/), de ROCm of de opties veranderd zijn.
. "$(dirname "$(readlink -f "$0")")/crn-lib.sh"
need_root
cd "$CARN_DIR" || die "$CARN_DIR bestaat niet (eerst crn-bootstrap)"

R=$ROCM_DIR
rocm_ok || die "ROCm ontbreekt in $ROCM_DIR (rocm_install)"
HIPCXX=$(rocm_hipcxx) || die "geen clang++ in $R/llvm/bin, $R/lib/llvm/bin of $R/lib64/llvm/bin"
BITCODE=$(rocm_bitcode) || die "geen amdgcn/bitcode-map in $R"
hl=""; for d in lib lib64 lib/x86_64-unknown-linux-gnu; do [ -f "$R/$d/cmake/hip-lang/hip-lang-config.cmake" ] && hl=1; done
[ -n "$hl" ] || die "$R mist de HIP-ontwikkelbestanden (cmake/hip-lang/hip-lang-config.cmake onder lib, lib64 of lib/x86_64-unknown-linux-gnu): CMake kan er geen HIP-build mee doen"
[ -f "$R/include/hip/hip_runtime.h" ] || die "$R mist include/hip/hip_runtime.h"
mapfile -t LIBDIRS < <(rocm_libdirs)
[ ${#LIBDIRS[@]} -gt 0 ] || die "geen map met libamdhip64.so/libhipblas.so onder $R"
LDPATH=$(IFS=:; echo "${LIBDIRS[*]}")
PREFIX="$R"; for d in "${LIBDIRS[@]}"; do PREFIX="$PREFIX;$(dirname "$d")"; done
HLT=$(hipblaslt_version || true)
TABLE=""
if [ -n "$HLT" ] && [ -f "$TERMINAL_DIR/tools/hip/gfx1100-hipblaslt-$HLT.txt" ]; then
  TABLE="$TERMINAL_DIR/tools/hip/gfx1100-hipblaslt-$HLT.txt"
  ok "hipBLASLt ${HLT}: tabel $(basename "$TABLE")"
else
  warn "geen hipBLASLt-tabel voor deze ROCm (hipBLASLt ${HLT:-onbekend}; Carnelian levert: $(cd "$TERMINAL_DIR/tools/hip" && ls gfx1100-hipblaslt-*.txt 2>/dev/null | sed 's/gfx1100-hipblaslt-//; s/\.txt//' | tr '\n' ' ')): de engine gebruikt dan gewone hipBLAS (trager prompt)"
fi

FLAGS="-DSTRATA_HIP_EXP_LAYOUTS -DSTRATA_HIP_MMVQ_IL -isystem $R/include --rocm-path=$R --rocm-device-lib-path=$BITCODE"
DEFS=(-DCMAKE_BUILD_TYPE=Release -DSTRATA_GEOMETRY=q4_lite -DSTRATA_ENABLE_HIP=ON -DSTRATA_ENABLE_CUDA=OFF -DSTRATA_BUILD_TESTS=OFF
      -DSTRATA_Q6K_EXPERTS=ON "-DCMAKE_HIP_ARCHITECTURES=$GFX" "-DCMAKE_HIP_COMPILER=$HIPCXX" "-DCMAKE_HIP_COMPILER_ROCM_ROOT=$R"
      "-DCMAKE_PREFIX_PATH=$PREFIX" -DGGML_CCACHE=OFF "-DCMAKE_HIP_FLAGS=$FLAGS")

TREE=$(git_c rev-parse HEAD:engine) || die "git rev-parse HEAD:engine mislukte in $CARN_DIR"
COMMIT=$(git_c rev-parse HEAD)
rocm_ver=$(cat "$R/.info/version" 2>/dev/null || echo onbekend)
CVER=$(cat "$CARN_DIR/CARNELIAN_VERSION" 2>/dev/null || echo dev)
KEY=$(printf '%s\n' "$TREE" "$CVER" "$rocm_ver" "$R" "${DEFS[@]}" | sha256sum | cut -c1-16)
if [ -x "$BUILD_DIR/strata" ] && [ "$(jq -r '.key // empty' "$BUILD_STAMP" 2>/dev/null)" = "$KEY" ]; then
  ok "engine al gebouwd voor deze bron en ROCm ($BUILD_DIR/strata)"
  exit 0
fi

env_build=(env "HIP_PLATFORM=amd" "HIP_COMPILER=clang" "HIP_RUNTIME=rocclr" "ROCM_PATH=$R" "HIP_PATH=$R"
           "PATH=$R/bin:$(dirname "$HIPCXX"):/usr/local/bin:/usr/bin:/bin" "LD_LIBRARY_PATH=$LDPATH"
           "HOME=$(getent passwd "$SERVICE_USER" | cut -d: -f6)" LANG=C.UTF-8)
install -d -o "$SERVICE_USER" -g "$SERVICE_USER" "$BUILD_DIR"
jobs=$(build_jobs)
say "q4_lite-engine voor $GFX compileren (10-30 minuten, eenmalig; $jobs taken)"
as_user "${env_build[@]}" cmake -S "$CARN_DIR/engine" -B "$BUILD_DIR" -G Ninja "${DEFS[@]}" > "$CARN_DIR/build-configure.log" 2>&1 \
  || { tail -30 "$CARN_DIR/build-configure.log"; die "cmake configure mislukte (log: $CARN_DIR/build-configure.log)"; }
if ! as_user "${env_build[@]}" cmake --build "$BUILD_DIR" --target strata -j "$jobs" > "$CARN_DIR/build.log" 2>&1; then
  warn "de build stopte; nog één keer (alleen wat nog mist)"
  as_user "${env_build[@]}" cmake --build "$BUILD_DIR" --target strata -j "$jobs" >> "$CARN_DIR/build.log" 2>&1 \
    || { tail -40 "$CARN_DIR/build.log"; die "engine bouwen mislukte (log: $CARN_DIR/build.log; opnieuw draaien gaat verder)"; }
fi
[ -x "$BUILD_DIR/strata" ] || die "de build is klaar maar $BUILD_DIR/strata bestaat niet"
# de binary moet de q4_lite-vorm hebben: een build met de verkeerde geometrie zou later vaag falen
grep -Eq '^STRATA_GEOMETRY:[A-Z]+=q4_lite[[:space:]]*$' "$BUILD_DIR/CMakeCache.txt" || die "CMakeCache.txt zegt niet STRATA_GEOMETRY=q4_lite ($BUILD_DIR/CMakeCache.txt)"
ver=$(as_user "${env_build[@]}" timeout 60 "$BUILD_DIR/strata" --version 2>&1 | head -1) || true
[ -n "$ver" ] && ok "engine: $ver" || warn "$BUILD_DIR/strata --version gaf geen uitvoer"

libs_json=$(printf '%s\n' "${LIBDIRS[@]}" | jq -R . | jq -s .)
jq -n --arg key "$KEY" --arg exe "$BUILD_DIR/strata" --argjson lib_dirs "$libs_json" --arg rocm "$rocm_ver" --arg rocm_dir "$R" \
      --arg tree "$TREE" --arg commit "$COMMIT" --arg arch "$GFX" --arg hlt "${HLT:-}" --arg table "$TABLE" \
      '{key:$key, exe:$exe, lib_dirs:$lib_dirs, rocm:$rocm, rocm_dir:$rocm_dir, engine_tree:$tree, carnelian_commit:$commit,
        archs:[$arch], geometry:"q4_lite", hipblaslt:$hlt, hipblaslt_table:$table}' > "$BUILD_STAMP.tmp" \
  && chown "$SERVICE_USER:$SERVICE_USER" "$BUILD_STAMP.tmp" && mv "$BUILD_STAMP.tmp" "$BUILD_STAMP"
ok "engine gebouwd: $BUILD_DIR/strata"
