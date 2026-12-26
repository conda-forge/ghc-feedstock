#!/bin/bash

# macOS /bin/bash is 3.2 and rattler-build picks the wrapper's bash before activation (prefix-dev/rattler-build#2865); re-run the wrapper under conda-forge bash 5
if [ "${BASH_VERSINFO[0]:-0}" -lt 5 ] && [ -z "${GHC_BUILD_REEXEC:-}" ] && [ -x "${BUILD_PREFIX:-}/bin/bash" ]; then
  echo "build.sh: bash ${BASH_VERSION} too old, re-exec under ${BUILD_PREFIX}/bin/bash"
  export GHC_BUILD_REEXEC=1
  exec "${BUILD_PREFIX}/bin/bash" "$0" "$@"
fi
echo "build.sh: running under bash ${BASH_VERSION}"

set -exu

[[ "${BASH_VERSINFO[0]}" -ge 5 ]] || { echo "build.sh: bash >= 5 required (got ${BASH_VERSION})"; exit 1; }

# ===========================================================================
# GHC 9.10.3 build. The whole flow is in main(); helpers are defined below it
# and main is invoked on the last line of the file.
#
# Native lanes use `hadrian install`.
#
# win-64 (MinGW-w64 UCRT, MSYS2 bash): native lane with the quickest flavour and the
# mingw_* helpers at the end of the file (bindist install instead of `hadrian install`).
#
# Cross-built lanes (build_platform != target_platform, osx-64 on osx-arm64): a
# ${target_platform} ghc compiled on a ${build_platform} machine. stage0 =
# build-machine ghc, stage1 = build->target cross compiler, stage2 = target ghc
# (built by stage1), installed from the hadrian bindist.
#
# Cross compilers (native linux-64 and osx-arm64 lanes, see cc_targets): after the
# native ghc is installed, a stage1 compiler for each target is built from a
# pristine copy of the source tree, in a subshell, and installed into its own
# root lib/ghc-cross-compilers/<conda-triplet>/. Only bin/<conda-triplet>-* links
# and an activate.d/deactivate.d fragment are added outside that root. hadrian
# treats this as CrossCompiling: the stage0 programs (host arch) are copied to
# stage1 and only the stage1 target libraries are built (bignum=native, bundled
# libffi, terminfo off).
# ===========================================================================
main() {
  init_config
  save_pristine_tree
  setup_cabal

  # --- native or cross-built ghc ---
  if [[ "${is_cross}" == 1 ]]; then
    cross_setup_toolchain
    cross_configure
    cross_patch_system_config
    cross_build_hadrian
    cross_build_stages
    cross_install_bindist "${PREFIX}"
    cross_fix_install_layout
  else
    native_setup_toolchain
    native_build_hadrian
    native_configure
    native_build_stages
    native_install
  fi

  # --- install and activation of the native (or cross-built) ghc ---
  finalize_settings
  finalize_package_db
  install_extras
  link_dynamic_libs
  install_activation

  # --- stage1 cross compilers, each self-contained in its own root ---
  build_cross_compilers
}

# ---------------------------------------------------------------------------
# Logging
# ---------------------------------------------------------------------------

log_seq=0

# Background loop: print "[heartbeat] <phase> <elapsed>" every 60s until killed
heartbeat() {
  { set +x; } 2>/dev/null
  local phase="$1" start="$2" sleeper=""
  trap 'kill "${sleeper}" 2>/dev/null; exit 0' TERM
  while true; do
    sleep 60 >/dev/null 2>&1 &
    sleeper=$!
    wait "${sleeper}"
    local el=$(( SECONDS - start ))
    echo "[heartbeat] ${phase} $(( el / 60 ))m$(( el % 60 ))s"
  done
}

# run_and_log <phase> cmd args...
# Output goes to ${SRC_DIR}/_logs/NN-<phase>.log; on failure the error lines and
# the log tail are shown and the command's exit code is returned.
run_and_log() {
  { set +x; } 2>/dev/null
  local phase="$1"
  shift
  log_seq=$(( log_seq + 1 ))
  local nn log start hb rc el
  nn=$(printf '%02d' "${log_seq}")
  mkdir -p "${SRC_DIR}/_logs" || return 1
  log="${SRC_DIR}/_logs/${nn}-${phase}.log"
  start=${SECONDS}

  echo "==== [${nn}] ${phase}: start"
  heartbeat "${phase}" "${start}" &
  hb=$!
  # Trace only the real command, not the plumbing
  set -x
  if "$@" >"${log}" 2>&1; then rc=0; else rc=$?; fi
  { set +x; } 2>/dev/null
  kill "${hb}" 2>/dev/null || true
  wait "${hb}" 2>/dev/null || true

  el=$(( SECONDS - start ))
  if [[ "${rc}" -ne 0 ]]; then
    echo "*** FAILED: ${phase} (exit ${rc}) log: ${log} ***"
    echo "---- error lines (max 40) ----"
    { grep -nE 'error|FAILED|Error [0-9]|cannot|undefined reference' "${log}" | grep -v -i 'warning' | head -n 40; } || true
    echo "---- 'error:' lines with 6 lines of context (max 200) ----"
    { grep -n -A6 -E 'error:' "${log}" | head -n 200; } || true
    echo "---- tail -n 200 ----"
    tail -n 200 "${log}" || true
    set -x
    return "${rc}"
  fi
  echo "==== [${nn}] ${phase}: done in $(( el / 60 ))m$(( el % 60 ))s"
  set -x
}

# hadrian_run <phase> hadrian-args...   (the common hadrian flags are appended)
# S1_LINK (win-64 per-target link opts, empty elsewhere) goes on every hadrian call:
# hadrian re-links the stage1 exes when link.opts differ between invocations.
hadrian_run() {
  local phase="$1"
  shift
  # HADRIAN_JOBS (optional) overrides the -j of the hadrian array; the later -j wins
  local jobs_override=()
  if [[ -n "${HADRIAN_JOBS:-}" ]]; then
    jobs_override=("-j${HADRIAN_JOBS}")
  fi
  run_and_log "${phase}" "${hadrian[@]}" "${jobs_override[@]}" "$@" "${HADRIAN_FLAGS[@]}" "${S1_LINK[@]}"
}

# Generate RTS headers first; hadrian (seen on 9.2) does not order them before rts C compiles
# (cross: genapply also force-includes the stage1 target headers, see
# fix-genapply-cross-target-regs.patch)
build_rts_headers() {
  local rc=0 rts_config_log="${SRC_DIR}/_build/stage1/rts/build/config.log"
  hadrian_run hadrian-rts-headers \
    _build/stage1/rts/build/include/DerivedConstants.h \
    _build/stage1/rts/build/include/ghcautoconf.h \
    _build/stage1/rts/build/include/ghcplatform.h || rc=$?
  if [[ "${rc}" -ne 0 ]]; then
    if ! is_unix; then
      mingw_diag_stage0_ghc "rts headers failed"
    fi
    local hdr_log
    for hdr_log in "${SRC_DIR}"/_logs/*-hadrian-rts-headers.log; do
      [[ -f "${hdr_log}" ]] || continue
      echo "==== ${hdr_log} (tail -n 120)"
      tail -n 120 "${hdr_log}" || true
    done
    if [[ -f "${rts_config_log}" ]]; then
      echo "==== rts configure failed; config.log conftest section (${rts_config_log})"
      grep -n -B3 -A25 'checking whether the C compiler works' "${rts_config_log}" \
        || tail -n 80 "${rts_config_log}" || true
    fi
    local ffi_log
    for ffi_log in "${SRC_DIR}"/_build/stage1/libffi/build/*/config.log; do
      [[ -f "${ffi_log}" ]] || continue
      echo "==== stage1 libffi config.log tail (${ffi_log}); env CC=${CC:-} CFLAGS=${CFLAGS:-}"
      tail -n 60 "${ffi_log}" || true
    done
    return "${rc}"
  fi
  if [[ "${is_cross:-0}" == 1 && "${target_platform}" == linux-ppc64le ]]; then
    patch_ppc64le_ghcplatform
  fi
}

# linux-ppc64le cross: configure only defines powerpc64_HOST_ARCH in ghcplatform.h; add the
# little-endian define so StgCRunAsm.S builds StgRun (fix-stgcrun-ppc64le-abi-v2.patch drops
# the ELFv1 C StgRun under _CALL_ELF==2)
patch_ppc64le_ghcplatform() {
  local ghcplatform_h="${SRC_DIR}/_build/stage1/rts/build/include/ghcplatform.h"
  if [[ -f "${ghcplatform_h}" ]]; then
    perl -pi -e 's/(#define powerpc64_HOST_ARCH\s+1)/$1\n#define powerpc64le_HOST_ARCH  1/' "${ghcplatform_h}"
    echo "Patched ${ghcplatform_h}: added powerpc64le_HOST_ARCH"
  else
    echo "WARNING: ${ghcplatform_h} not found"
  fi
  grep -n 'HOST_ARCH' "${ghcplatform_h}" || true
  grep -n 'target-platform-full\|target-arch' "${SRC_DIR}/hadrian/cfg/system.config" || true
  grep -n 'archOS_arch\|ArchPPC' "${SRC_DIR}"/hadrian/cfg/*.target || true
}

# ---------------------------------------------------------------------------
# Common setup
# ---------------------------------------------------------------------------

# Detect the bootstrap ghc: the conda ghc package ($BUILD_PREFIX/bin) first, ghc-bootstrap
# ($BUILD_PREFIX/ghc-bootstrap/bin) as fallback.
# Exports BOOTSTRAP_{GHC,GHC_PKG,BINDIR,LIBDIR,SETTINGS}.
detect_bootstrap_ghc() {
  local exe="" root="" name
  for name in ghc ghc.exe; do
    if [[ -f "${BUILD_PREFIX}/bin/${name}" ]]; then
      exe="${BUILD_PREFIX}/bin/${name}"
      root="ghc package"
      break
    fi
  done
  if [[ -z "${exe}" ]]; then
    for name in ghc ghc.exe; do
      if [[ -f "${BUILD_PREFIX}/ghc-bootstrap/bin/${name}" ]]; then
        exe="${BUILD_PREFIX}/ghc-bootstrap/bin/${name}"
        root="ghc-bootstrap"
        break
      fi
    done
  fi
  if [[ -z "${exe}" ]]; then
    echo "build.sh: ERROR: no bootstrap ghc found: neither ${BUILD_PREFIX}/bin/ghc nor ${BUILD_PREFIX}/ghc-bootstrap/bin/ghc exists"
    exit 1
  fi

  export BOOTSTRAP_GHC="${exe}"
  export BOOTSTRAP_BINDIR
  BOOTSTRAP_BINDIR="$(dirname "${exe}")"
  local ext=""
  [[ "${exe}" == *.exe ]] && ext=".exe"
  if [[ -f "${BOOTSTRAP_BINDIR}/ghc-pkg${ext}" ]]; then
    export BOOTSTRAP_GHC_PKG="${BOOTSTRAP_BINDIR}/ghc-pkg${ext}"
  else
    # Versioned name of the BOOTSTRAP compiler (not the version being built)
    local bootstrap_ver="" candidate=""
    bootstrap_ver="$("${exe}" --numeric-version 2>/dev/null | tr -d '\r')" || bootstrap_ver=""
    if [[ -n "${bootstrap_ver}" && -f "${BOOTSTRAP_BINDIR}/ghc-pkg-${bootstrap_ver}${ext}" ]]; then
      candidate="${BOOTSTRAP_BINDIR}/ghc-pkg-${bootstrap_ver}${ext}"
    else
      for candidate in "${BOOTSTRAP_BINDIR}"/ghc-pkg-*; do
        [[ -f "${candidate}" ]] && break
        candidate=""
      done
    fi
    if [[ -z "${candidate}" ]]; then
      echo "build.sh: ERROR: no ghc-pkg next to ${exe}"
      exit 1
    fi
    export BOOTSTRAP_GHC_PKG="${candidate}"
  fi

  local libdir
  libdir="$("${BOOTSTRAP_GHC}" --print-libdir)" || { echo "build.sh: ERROR: ${BOOTSTRAP_GHC} --print-libdir failed"; exit 1; }
  if [[ "${build_platform:-}" == win-* ]] && command -v cygpath >/dev/null 2>&1; then
    libdir="$(cygpath -u "${libdir}")"
  fi
  export BOOTSTRAP_LIBDIR="${libdir}"
  export BOOTSTRAP_SETTINGS="${BOOTSTRAP_LIBDIR}/settings"
  if [[ ! -f "${BOOTSTRAP_SETTINGS}" ]]; then
    echo "build.sh: ERROR: bootstrap settings file not found: ${BOOTSTRAP_SETTINGS}"
    exit 1
  fi
  echo "build.sh: bootstrap ghc layout: ${root}: ghc=${BOOTSTRAP_GHC} ghc-pkg=${BOOTSTRAP_GHC_PKG} libdir=${BOOTSTRAP_LIBDIR} settings=${BOOTSTRAP_SETTINGS}"
}

# Platform predicate: linux-* and osx-* are unix, everything else is the MinGW-w64
# UCRT build run under MSYS2 bash (rattler-build interpreter: bash)
is_unix() {
  [[ "${target_platform}" == linux-* || "${target_platform}" == osx-* ]]
}

init_config() {
  if ! is_unix; then
    # Paths, PATH, toolchain, CABAL and CABAL_DIR (before the bootstrap detection)
    mingw_env
  fi
  detect_bootstrap_ghc
  if ! is_unix; then
    # mingw_env ran before detection: put the bootstrap bin dir on PATH now (cabal needs ghc)
    export PATH="$(cygpath -u "${BOOTSTRAP_BINDIR}"):${PATH}"
    # conda ghc (bin/ghc.exe) or ghc-bootstrap (ghc-bootstrap/bin/ghc), whichever was detected
    export GHC
    GHC="$(cygpath -m "${BOOTSTRAP_GHC}")"
    "${GHC}" --version
  fi

  # Hadrian (seen on 9.2) races on DerivedConstants.h with many jobs
  hadrian_jobs=$(( ${CPU_COUNT:-1} > 4 ? 4 : ${CPU_COUNT:-1} ))

  if is_unix; then
    export MergeObjsCmd="${LD_GOLD:-${LD}}"
    export M4="${BUILD_PREFIX}/bin/m4"
    export PYTHON="${BUILD_PREFIX}/bin/python"
    export PATH="${BOOTSTRAP_BINDIR}${PATH:+:}${PATH:-}"

    export CABAL="${BUILD_PREFIX}/bin/cabal"
    export CABAL_DIR="${SRC_DIR}/.cabal"
  fi

  if [[ "${build_platform:-${target_platform}}" != "${target_platform}" ]]; then
    is_cross=1
  else
    is_cross=0
  fi

  # ffi-include-dir/ffi-lib-dir are single-valued and used for every stage, so they must
  # point at the target libffi (riscv64 stage0 include is blanked in cross_patch_system_config)
  ffi_root="${PREFIX}"

  CONFIGURE_ARGS=(
    --prefix="${PREFIX}"
    --with-system-libffi=yes
    --with-curses-includes="${PREFIX}"/include
    --with-curses-libraries="${PREFIX}"/lib
    --with-ffi-includes="${ffi_root}"/include
    --with-ffi-libraries="${ffi_root}"/lib
    --with-gmp-includes="${PREFIX}"/include
    --with-gmp-libraries="${PREFIX}"/lib
    --with-iconv-includes="${PREFIX}"/include
    --with-iconv-libraries="${PREFIX}"/lib
  )
  # win-64: perf+no_profiled_libs (perf is being retried on 9.14; it caused 32-bit
  # relocation overflow on 9.6.7). perf needs the static libffi, see mingw_ffi_static_build.
  # unix: perf = compiler and libraries -O2 with profiling libs. GHC_FLAVOUR in the
  # environment overrides the default.
  if is_unix; then
    FLAVOUR="${GHC_FLAVOUR:-perf}"
  else
    FLAVOUR="${GHC_FLAVOUR:-perf+no_profiled_libs}"
  fi
  # riscv64 NCG Cmm objects carry R_RISCV_HI20 relocs, so the dynamic rts link fails: static only
  if [[ "${target_platform}" == "linux-riscv64" && "${FLAVOUR}" != *no_dynamic_libs* ]]; then
    FLAVOUR="${FLAVOUR}+no_dynamic_libs"
  fi
  echo "hadrian flavour: ${FLAVOUR}"
  HADRIAN_FLAGS=(--flavour="${FLAVOUR}" --docs=none --progress-info=none)
  # Per-target stage1 link opts, set by mingw_system_config on win-64
  S1_LINK=()

  # Warning noise silencers for the C compiler (clang). -Wno-strict-prototypes also
  # ships in the installed settings (via extra_cflags, as before); the unused-argument
  # one is build-time only and is stripped in finalize_settings
  unused_arg_flag="-Wno-unused-command-line-argument"
  build_warn_flags="-Wno-strict-prototypes ${unused_arg_flag}"

  system_config="${SRC_DIR}/hadrian/cfg/system.config"

  # Triple prefix of the tools written into GHC settings files (the target's tools for
  # the cross compilers, where it is overridden by cc_setup_toolchain)
  settings_tc="${CONDA_TOOLCHAIN_HOST:-}"
  # Where the osx iconv shim lives (each cross compiler keeps its own in its root)
  iconv_compat_dir="${PREFIX}/lib/ghc-${PKG_VERSION}/lib"

  # Stage1 cross compilers shipped with the native ghc of this lane
  # Platform of the ghc being built: the lane's, or the cross target inside the cross compiler loop
  tgt_platform="${target_platform}"
  cc_targets=()
  if [[ "${is_cross}" == 0 ]]; then
    if [[ "${target_platform}" == "linux-64" ]]; then
      cc_targets=(linux-aarch64 linux-ppc64le linux-riscv64)
    elif [[ "${target_platform}" == "linux-aarch64" ]]; then
      cc_targets=(linux-64 linux-ppc64le linux-riscv64)
    elif [[ "${target_platform}" == "osx-arm64" ]]; then
      cc_targets=(osx-64)
    fi
  fi
}

setup_cabal() {
  mkdir -p "${CABAL_DIR}"
  "${CABAL}" user-config init
  run_and_log cabal-update "${CABAL}" v2-update
}

# Append $2 to the value of settings key $1 in file $3 (once)
append_setting() {
  KEY="$1" VAL="$2" perl -pi -e 's#("\Q$ENV{KEY}\E", ")([^"]*)#$1.$2.(index($2,$ENV{VAL})<0 ? " $ENV{VAL}" : "")#e' "$3"
}

# Use the prefixed conda tools in a GHC settings file
use_conda_tools() {
  TC="${settings_tc}" perl -pi -e 's#"[/\w]*?(ar|clang|clang\+\+|ld|ranlib|llc|objdump|opt)"#"$ENV{TC}-$1"#' "$1"
}

update_settings() {
  local cflags="${extra_cflags:+${extra_cflags} }${unused_arg_flag}"
  append_setting "C compiler flags" "${cflags}" "$1"
  append_setting "C++ compiler flags" "${cflags}" "$1"
  append_setting "C compiler link flags" "${extra_link}" "$1"
  append_setting "ld flags" "${extra_ld}" "$1"
  use_conda_tools "$1"
  if [[ "${target_platform}" == osx-* ]]; then
    use_osx_settings_tools "$1"
  fi
}

# osx: llvm-ar, and the prefixed clang/llc/opt/ranlib, in a settings file
use_osx_settings_tools() {
  perl -pi -e 's#("ar command", ")[^"]*#$1llvm-ar#; s#("ar flags", ")[^"]*#$1qcs#' "$1"
  TC="${settings_tc}" perl -pi -e 's#("(clang|llc|opt|ranlib) command", ")[^"]*#$1$ENV{TC}-$2#' "$1"
}

# Set the value of key $1 in system.config to $2
set_system_config() {
  KEY="$1" VAL="$2" perl -pi -e 's#^(\Q$ENV{KEY}\E[ \t]*=).*#$1 $ENV{VAL}#' "${system_config}"
}

# Add the build-time warning silencers to every stage's C args in system.config
add_build_warn_flags_to_system_config() {
  FLAGS="${build_warn_flags}" perl -pi -e 's#^(conf-cc-args-stage[012][ \t]*=.*?)\s*$#$1 $ENV{FLAGS}\n#' "${system_config}"
}

locate_hadrian() {
  local hadrian_bin
  hadrian_bin=$(find "${SRC_DIR}"/hadrian/dist-newstyle/build -name hadrian -type f | head -1)
  hadrian=("${hadrian_bin}" "-j${hadrian_jobs}" --directory "${SRC_DIR}")
}

# cabal_build_hadrian <cabal-options...>
cabal_build_hadrian() {
  pushd "${SRC_DIR}/hadrian" >/dev/null
  run_and_log hadrian-cabal-build "${CABAL}" v2-build "$@" hadrian
  popd >/dev/null
}

# Shim so that linking against conda-forge libiconv resolves _iconv_open
build_iconv_compat() {
  mkdir -p "${iconv_compat_dir}"
  ${CC} -dynamiclib -o "${iconv_compat_dir}/libiconv_compat.dylib" "${RECIPE_DIR}/osx_iconv_compat.c" \
    -L"${PREFIX}/lib" -liconv \
    -Wl,-rpath,"${PREFIX}/lib" \
    -install_name "${iconv_compat_dir}/libiconv_compat.dylib"
  # Static copy for programs built by the installed ghc (settings link it by path)
  ${CC} -c -fPIC -o "${iconv_compat_dir}/libiconv_compat.o" "${RECIPE_DIR}/osx_iconv_compat.c" \
    -I"${PREFIX}/include"
  llvm-ar rcs "${iconv_compat_dir}/libiconv_compat.a" "${iconv_compat_dir}/libiconv_compat.o"
  rm -f "${iconv_compat_dir}/libiconv_compat.o"
}

# osx flags shared by the native and cross lanes (also builds the iconv shim)
setup_osx_flags() {
  extra_cflags="-fno-lto -Wno-strict-prototypes"
  extra_link="-fno-lto -Wl,-L${PREFIX}/lib -Wl,-liconv -Wl,-L${iconv_compat_dir} -Wl,-liconv_compat"
  extra_ld="-L${PREFIX}/lib -liconv -L${iconv_compat_dir} -liconv_compat"
  build_iconv_compat
}

# osx autoconf environment shared by the native and cross lanes
setup_osx_autoconf_env() {
  # Only archiver that avoids mismatched arch errors when linking
  export AR=llvm-ar
  export ac_cv_path_ac_pt_CC=""
  export ac_cv_path_ac_pt_CXX=""
  export DEVELOPER_DIR=""
  local tool
  for tool in AR CC CXX LD RANLIB; do
    export ac_cv_prog_${tool}="${!tool}"
    export ac_cv_path_${tool}="${!tool}"
  done
}

# osx host environment for running the freshly built (host arch) tools
setup_osx_dyld_env() {
  # osx-arm64: DYLD_INSERT_LIBRARIES aborts arm64e system binaries; use the
  # fallback path so stage1 tools find conda dylibs (libtinfow) without
  # shadowing system libraries
  if [[ "${target_platform}" != "osx-arm64" ]]; then
    export DYLD_INSERT_LIBRARIES="${PREFIX}/lib/libiconv.dylib:${iconv_compat_dir}/libiconv_compat.dylib"
    export DYLD_LIBRARY_PATH="${BUILD_PREFIX}/lib:${PREFIX}/lib:${DYLD_LIBRARY_PATH:-}"
  else
    export DYLD_FALLBACK_LIBRARY_PATH="${PREFIX}/lib:${BUILD_PREFIX}/lib:/usr/local/lib:/usr/lib"
  fi
}

# ---------------------------------------------------------------------------
# NATIVE lane
# ---------------------------------------------------------------------------

native_setup_toolchain() {
  if [[ "${target_platform}" == osx-* ]]; then
    # build_alias/host_alias interfere with configure scripts
    unset build_alias
    unset host_alias

    triple="${CONDA_TOOLCHAIN_HOST}"
    setup_osx_flags

    setup_osx_dyld_env
    export LIBRARY_PATH="${PREFIX}/lib${LIBRARY_PATH:+:}${LIBRARY_PATH:-}"

    setup_osx_autoconf_env
    update_settings "${BOOTSTRAP_SETTINGS}"
  elif ! is_unix; then
    mingw_build_stub_libs
    mingw_bootstrap_settings
  else
    arch=$(uname -m)
    triple="${arch}-unknown-linux"
    # configure's C++ stdlib probe runs a bare clang++ (not on PATH); preset it like the osx path
    export CXX_STD_LIB_LIBS="stdc++"
    extra_cflags="-Wno-strict-prototypes"
    extra_link="-Wl,-L${BUILD_PREFIX}/lib -Wl,-L${PREFIX}/lib -Wl,-rpath,${BUILD_PREFIX}/lib -Wl,-rpath,${PREFIX}/lib"
    extra_ld="-L${BUILD_PREFIX}/lib -L${PREFIX}/lib -rpath ${BUILD_PREFIX}/lib -rpath ${PREFIX}/lib"

    export LIBRARY_PATH="${BUILD_PREFIX}/lib:${PREFIX}/lib${LIBRARY_PATH:+:}${LIBRARY_PATH:-}"
    export LD_LIBRARY_PATH="${BUILD_PREFIX}/lib:${PREFIX}/lib${LD_LIBRARY_PATH:+:}${LD_LIBRARY_PATH:-}"
  fi
}

native_build_hadrian() {
  if [[ "${target_platform}" == osx-* ]]; then
    hadrian=("${SRC_DIR}"/hadrian/build "-j${hadrian_jobs}")
  elif ! is_unix; then
    mingw_hadrian
  else
    cabal_build_hadrian -j
    locate_hadrian
  fi
}

native_configure() {
  if ! is_unix; then
    mingw_ffi_static_build
    run_and_log configure mingw_configure
    mingw_system_config
    return 0
  fi
  # configure wrongly detects -no-pie support with clang, see fix-no-pie-detection-configure.patch
  run_and_log configure env CONF_GCC_SUPPORTS_NO_PIE=YES \
    CC="${CC}" CXX="${CXX}" ac_cv_prog_CC="${CC}" ac_cv_prog_CXX="${CXX}" ./configure \
    --build="${triple}" --host="${triple}" "${CONFIGURE_ARGS[@]}"

  if [[ "${target_platform}" == osx-* ]]; then
    perl -pi -e "s#${BUILD_PREFIX}/bin/##" "${system_config}"
    perl -pi -e 's#(=\s+)(ar)$#$1llvm-$2#' "${system_config}"
    perl -pi -e "s#(=\\s+)(clang|clang\\+\\+|llc|nm|opt|ranlib)\$#\$1${triple}-\$2#" "${system_config}"
    perl -pi -e "s#(conf-gcc-linker-args-stage[12].*?= )#\$1-Wl,-L${PREFIX}/lib -Wl,-rpath,${PREFIX}/lib #" "${system_config}"
    perl -pi -e "s#(conf-ld-linker-args-stage[12].*?= )#\$1-L${PREFIX}/lib -rpath ${PREFIX}/lib #" "${system_config}"
  fi
  add_build_warn_flags_to_system_config
}

native_build_stages() {
  hadrian_run hadrian-stage1-exe-ghc-bin stage1:exe:ghc-bin
  if is_unix; then
    update_settings "${SRC_DIR}"/_build/stage0/lib/settings
  else
    mingw_stage0_settings
  fi
  build_rts_headers
  if is_unix; then
    build_stage1_lib_ghc
    update_settings "${SRC_DIR}"/_build/stage0/lib/settings
  else
    mingw_build_stage1_lib
  fi
  hadrian_run hadrian-stage2-exe-ghc-bin stage2:exe:ghc-bin --freeze1
  if is_unix; then
    update_settings "${SRC_DIR}"/_build/stage1/lib/settings
  else
    mingw_check_static_ffi "${SRC_DIR}/_build/stage1/bin/ghc.exe"
    hadrian_run hadrian-stage2-exe-ghc-pkg stage2:exe:ghc-pkg --freeze1
    hadrian_run hadrian-stage2-exe-hsc2hs stage2:exe:hsc2hs --freeze1
    mingw_stage1_settings
  fi
  # hadrian binary-dist/install ship _build/stage1 only (Rules/BinaryDist.hs); stage2 libs are not packaged.
  # win-64 still builds them: skipping them breaks the bindist cwrapper link (undefined WinMain).
  if ! is_unix; then
    mingw_build_stage2_lib
  fi
}

# build_extra_libs_dyn <stageN> [extra hadrian args...]
# Stage1 libraries that are installed but are not dependencies of lib:ghc / ghc-bin / ghc-pkg /
# hsc2hs (ghc-experimental, integer-gmp, ghc-compact, xhtml) and are not in the boot-lib
# prebuild. Built inside the final -j4 install/binary-dist only the v/p ways may exist when
# cabal-copy needs the dyn lib. Build each up front at -j1 (HADRIAN_JOBS) and check the dyn
# lib. Win-64 skips this.
build_extra_libs_dyn() {
  local stage="$1"
  shift
  is_unix || return 0
  local pkg ext bdir f pdir
  if [[ "${target_platform}" == osx-* ]]; then ext=dylib; else ext=so; fi
  # Prebuilt because binary-dist -j4 races on their dyn_hi/.so (seen with ghc-experimental
  # on 9.10.3 and parsec on 9.12.5 ppc64le and haddock-library on 9.14.2
  # linux-64/ppc64le: Types.p_dyn_hi missing).
  for pkg in ghc-experimental integer-gmp ghc-compact xhtml parsec haddock-library; do
    case "${pkg}" in
      haddock-library) pdir="utils/haddock/${pkg}" ;;
      *) pdir="libraries/${pkg}" ;;
    esac
    bdir="${SRC_DIR}/_build/${stage}/${pdir}/build"
    export HADRIAN_JOBS=1
    if ! hadrian_run "hadrian-${stage}-lib-${pkg}" "${stage}:lib:${pkg}" "$@"; then
      unset HADRIAN_JOBS
      return 1
    fi
    unset HADRIAN_JOBS
    # riscv64 is built without dynamic libraries
    if [[ "${tgt_platform}" == "linux-riscv64" ]]; then
      continue
    fi
    if compgen -G "${bdir}/libHS${pkg}-*-inplace-ghc*.${ext}" >/dev/null; then
      continue
    fi
    echo "WARNING: ${pkg} dyn library missing in ${bdir}; rebuilding it at -j1" >&2
    f=""
    for f in "${bdir}"/libHS${pkg}-*-inplace.a; do
      [[ -e "${f}" ]] || { f=""; break; }
      break
    done
    if [[ -n "${f}" ]]; then
      f="${f##*/}"
      f="_build/${stage}/${pdir}/build/${f%-inplace.a}-inplace-ghc${PKG_VERSION}.${ext}"
      export HADRIAN_JOBS=1
      hadrian_run "hadrian-${stage}-lib-${pkg}-dyn" "${f}" "$@" || echo "WARNING: ${pkg} dyn rebuild failed" >&2
      unset HADRIAN_JOBS
    else
      echo "WARNING: no ${pkg} .a found; cannot derive the dyn path" >&2
    fi
    ls "${bdir}" >&2 || true
  done
  return 0
}

native_install() {
  if is_unix; then
    build_extra_libs_dyn stage1 --freeze1
    hadrian_run hadrian-install install --prefix="${PREFIX}" --freeze1 --freeze2
  else
    mingw_install
  fi
}

# ---------------------------------------------------------------------------
# CROSS-BUILT lane (osx-64 on osx-arm64); the stage0 and configure helpers are
# shared with the cross compilers
# ---------------------------------------------------------------------------

# Stage0 tools run on the build machine (shared by the cross-built lane and the cross
# compilers). Sets build_triple, stage0_cflags and CC/LD/AR_STAGE0.
cross_setup_stage0_tools() {
  build_triple="${CONDA_TOOLCHAIN_BUILD}"
  export CC_STAGE0="${CC_FOR_BUILD:-${BUILD_PREFIX}/bin/${build_triple}-clang}"
  export LD_STAGE0="${BUILD_PREFIX}/bin/${build_triple}-ld"
  export AR_STAGE0="${BUILD_PREFIX}/bin/${build_triple}-ar"

  if [[ "${target_platform}" == osx-* ]]; then
    stage0_cflags="--target=${build_triple}"
    # CC_FOR_BUILD may point at the target-prefixed clang; pin the build-triple one
    export CC_STAGE0="${BUILD_PREFIX}/bin/${build_triple}-clang"
    export AR_STAGE0="${BUILD_PREFIX}/bin/llvm-ar"
  else
    # Two sysroots: build machine for stage0, target for stage1
    stage0_cflags="--sysroot=${BUILD_PREFIX}/${build_triple}/sysroot"
    local stage0_settings
    stage0_settings="${BOOTSTRAP_SETTINGS}"
    append_setting "C compiler flags" "${stage0_cflags}" "${stage0_settings}"
    append_setting "C compiler link flags" "${stage0_cflags}" "${stage0_settings}"
  fi
}

# configure's cached paths for the prefixed target tools; args are NAME:tool pairs
export_target_tool_cache() {
  local tool
  for tool in "$@"; do
    export "ac_cv_path_${tool%%:*}=${BUILD_PREFIX}/bin/${triple}-${tool#*:}"
  done
}

# riscv64 NCG prints lui %hi(<const>); clang's integrated assembler leaves it as an
# HI20 reloc that overflows near 2^31, so assemble target code with GNU as
riscv64_gnu_as_opts() {
  S1_LINK+=(
    "stage1.*.ghc.hs.opts += -opta-fno-integrated-as"
    "stage2.*.ghc.hs.opts += -opta-fno-integrated-as"
  )
}

cross_setup_toolchain() {
  triple="${CONDA_TOOLCHAIN_HOST}"
  target_defs=""
  unset build_alias
  unset host_alias

  cross_setup_stage0_tools

  cross_args=()
  # stage1 hadrian links the target libs (gmp, iconv) from the host prefix
  export LIBRARY_PATH="${PREFIX}/lib${LIBRARY_PATH:+:}${LIBRARY_PATH:-}"
  if [[ "${target_platform}" == osx-* ]]; then
    ghc_build="${build_triple}"
    ghc_target="${triple}"
    target_cflags=""
    setup_osx_flags

    export CXX_STD_LIB_LIBS="c++ c++abi"
    setup_osx_autoconf_env
  else
    ghc_build="${build_triple%%-*}-unknown-linux-gnu"
    ghc_target="${triple%%-*}-unknown-linux-gnu"
    # The target sysroot for stage1/stage2
    target_cflags="--sysroot=${BUILD_PREFIX}/${triple}/sysroot"
    extra_cflags="-Wno-strict-prototypes ${target_cflags}"
    extra_link="${target_cflags} -Wl,-L${PREFIX}/lib -Wl,-rpath,${PREFIX}/lib"
    extra_ld="-L${PREFIX}/lib -rpath ${PREFIX}/lib"
    cross_args+=(--disable-numa)
    # The cross ghc links the target libs (gmp, iconv) from the host prefix; the settings
    # file edits do not reach it reliably, so pass the dir on every hadrian call (S1_LINK)
    S1_LINK+=(
      "stage1.*.ghc.link.opts += -optl-L${PREFIX}/lib -optl-Wl,-rpath-link,${PREFIX}/lib"
      "stage2.*.ghc.link.opts += -optl-L${PREFIX}/lib -optl-Wl,-rpath-link,${PREFIX}/lib"
    )
    if [[ "${tgt_platform}" == "linux-riscv64" ]]; then
      riscv64_gnu_as_opts
    fi

    export_target_tool_cache AR:ar AS:as CC:clang CXX:clang++ LD:ld NM:nm OBJDUMP:objdump RANLIB:ranlib
    # configure (9.6) probes the C++ stdlib via CXX: the target triple's clang++
    export CXX="${ac_cv_path_CXX}"
    # The target glibc 2.17 has no statx
    export ac_cv_func_statx=no
    export ac_cv_have_decl_statx=no
    # The build-arch clang activation runs first and the host one prepends its flags
    # and backs up the previous value in CONDA_BACKUP_<VAR>, so <VAR> is
    # "<host flags> <CONDA_BACKUP_VAR>": drop that suffix to keep host-only flags.
    local flag_var backup_var flag_val backup_val
    for flag_var in CFLAGS CXXFLAGS CPPFLAGS LDFLAGS; do
      backup_var="CONDA_BACKUP_${flag_var}"
      flag_val="${!flag_var:-}"
      backup_val="${!backup_var:-}"
      if [[ -n "${backup_val}" && "${flag_val}" == *" ${backup_val}" ]]; then
        export "${flag_var}=${flag_val%" ${backup_val}"}"
      fi
    done
    # The target rts C sources (StgCRunAsm.S) need the little-endian arch define
    if [[ "${target_platform}" == linux-ppc64le ]]; then
      target_defs="-Dpowerpc64le_HOST_ARCH -Dlinux_HOST_OS"
    fi
    export CFLAGS="${target_cflags} ${target_defs} ${CFLAGS:-}"
    export CXXFLAGS="${target_cflags} ${target_defs} ${CXXFLAGS:-}"
    export LDFLAGS="${target_cflags} ${LDFLAGS:-}"
  fi
}

cross_configure() {
  # configure wrongly detects -no-pie support with clang, see fix-no-pie-detection-configure.patch
  run_and_log configure env CONF_GCC_SUPPORTS_NO_PIE=YES ./configure \
    --build="${ghc_build}" --host="${ghc_build}" --target="${ghc_target}" \
    ${cross_args[@]+"${cross_args[@]}"} "${CONFIGURE_ARGS[@]}"
}

# system.config edits shared by the cross-built lane and the cross compilers. They run
# in this order: base, lane specific (ar), target tools, lane specific, finish.
patch_system_config_base() {
  perl -pi -e "s#${BUILD_PREFIX}/bin/##" "${system_config}"
  # binary-dist runs "sh <autoreconf>" in distrib/; conda's autoreconf is a perl script
  local autoreconf_sh="${SRC_DIR}/autoreconf.sh"
  printf '#!/bin/sh\nexec "%s" "$@"\n' "${BUILD_PREFIX}/bin/autoreconf" > "${autoreconf_sh}"
  chmod +x "${autoreconf_sh}"
  perl -pi -e "s#^(autoreconf[ \\t]*=).*#\$1 ${autoreconf_sh}#" "${system_config}"
}

# Bare tool names become the target's prefixed tools
patch_system_config_target_tools() {
  perl -pi -e "s#(=\\s+)(ar|clang|clang\\+\\+|llc|nm|opt|ranlib)\$#\$1${triple}-\$2#" "${system_config}"
}

patch_system_config_finish() {
  # the source sets touchy.exe on all platforms; force the system gmp
  perl -pi -e 's#\$\$topdir/bin/touchy\.exe#touch#; s#^(intree-gmp[ \t]*=).*#$1 NO#' "${system_config}"
  add_build_warn_flags_to_system_config
}

# 9.14 hadrian configures the target rts with default.target flags; configure writes the
# llvm triple, which breaks the conda cross clang's toolchain lookup (needs ${triple})
patch_default_target_triple() {
  local target_target_file="${SRC_DIR}/hadrian/cfg/default.target"
  if [[ -f "${target_target_file}" ]]; then
    echo "default.target before:"
    cat "${target_target_file}"
    TRIPLE="${triple}" perl -pi -e 's/"--target=[^"]*"/"--target=$ENV{TRIPLE}"/g' "${target_target_file}"
    echo "default.target after:"
    cat "${target_target_file}"
    if grep -o -- '--target=[^" ,]*' "${target_target_file}" | grep -qv -- "--target=${triple}\$"; then
      echo "build.sh: ERROR: non-conda --target= remains in ${target_target_file}" >&2
      return 1
    fi
  else
    echo "default.target MISSING: ${target_target_file}"
  fi
}

# riscv64 NCG prints lui %hi(<const>); clang's integrated assembler leaves it as an
# HI20 reloc that overflows near 2^31, so assemble target code with GNU as
patch_default_target_no_integrated_as() {
  local target_target_file="${SRC_DIR}/hadrian/cfg/default.target"
  [[ -f "${target_target_file}" ]] || return 0
  if ! perl -0ne 'exit(/tgtCCompiler\b(?:(?!tgt)[\s\S])*?prgFlags\s*=\s*\[\s*"-fno-integrated-as"/ ? 0 : 1)' "${target_target_file}"; then
    perl -0pi -e 's/(tgtCCompiler\b(?:(?!tgt)[\s\S])*?prgFlags\s*=\s*\[)/$1"-fno-integrated-as", /' "${target_target_file}"
  fi
  perl -0ne 'exit(/tgtCCompiler\b(?:(?!tgt)[\s\S])*?prgFlags\s*=\s*\[\s*"-fno-integrated-as"/ ? 0 : 1)' "${target_target_file}" || {
    echo "build.sh: ERROR: -fno-integrated-as missing in tgtCCompiler of ${target_target_file}" >&2
    return 1
  }
}

# clang driven with --target=<arch>-unknown-linux would pick the build machine's unprefixed
# ld and its implicit sysroot (CONDA_BUILD_SYSROOT); name the target's ld and sysroot
# (cross compilers only)
patch_default_target_ld_path() {
  local target_target_file="${SRC_DIR}/hadrian/cfg/default.target"
  [[ -f "${target_target_file}" ]] || return 0
  TGT_LD="--ld-path=${BUILD_PREFIX}/bin/${triple}-ld\", \"--sysroot=${BUILD_PREFIX}/${triple}/sysroot" \
    perl -0pi -e 's/((?:tgtCCompiler|tgtCxxCompiler|tgtCCompilerLink)\b(?:(?!tgt)[\s\S])*?prgFlags\s*=\s*\[)(?!\s*"--ld-path=)(\s*)(\]?)/$1 . "\"$ENV{TGT_LD}\"" . ($3 ne "" ? "" : ", ") . $2 . $3/ge' "${target_target_file}"
  grep -n -- '--ld-path=' "${target_target_file}" || {
    echo "build.sh: ERROR: --ld-path not added to ${target_target_file}" >&2
    return 1
  }
}

# hadrian builds the stageBoot/stage0 host programs from default.host.target, where
# configure puts the TARGET triple on a cross build; stage0 must compile for the build triple
patch_default_host_target() {
  local host_target_file="${SRC_DIR}/hadrian/cfg/default.host.target"
  if [[ ! -f "${host_target_file}" ]]; then
    echo "default.host.target is MISSING: ${host_target_file}"
    ls "${SRC_DIR}/hadrian/cfg/" || true
    return 0
  fi
  echo "default.host.target --target= before:"
  grep -n -- '--target=' "${host_target_file}" || true
  if [[ "${target_platform}" == osx-* ]]; then
    perl -pi -e 's#--target=x86_64-apple-darwin[0-9.]*#'"${stage0_cflags}"'#g' "${host_target_file}"
    STAGE0_CC="${CC_STAGE0}" STAGE0_CXX="${BUILD_PREFIX}/bin/${build_triple}-clang++" \
      perl -pi -e 's#[^\s"\x27,]*x86_64-apple-darwin[0-9.]*-clang\+\+#$ENV{STAGE0_CXX}#g; s#[^\s"\x27,]*x86_64-apple-darwin[0-9.]*-clang(?![-+\w])#$ENV{STAGE0_CC}#g' "${host_target_file}"
  else
    perl -pi -e 's/"--target=[^"]*",\s*//g; s/,\s*"--target=[^"]*"//g; s/"--target=[^"]*"//g' "${host_target_file}"
    if grep -q -- '--target=' "${host_target_file}"; then
      echo "build.sh: ERROR: --target= still present in ${host_target_file}" >&2
      return 1
    fi
  fi
  echo "default.host.target --target= after:"
  grep -n -- '--target=' "${host_target_file}" || true
}

cross_patch_system_config() {
  patch_system_config_base
  if [[ "${target_platform}" == osx-* ]]; then
    perl -pi -e 's#(=\s+)(ar)$#$1llvm-$2#' "${system_config}"
    perl -pi -e "s#^(system-ar[ \\t]*=).*#\$1 ${AR_STAGE0}#" "${system_config}"
    perl -pi -e "s#^(conf-cc-args-stage0[ \\t]*=).*#\$1 ${stage0_cflags}#" "${system_config}"
    # Target libraries in PREFIX must not reach the stage0 link
    perl -pi -e 's#^((ffi|iconv)-lib-dir[ \t]*=).*#$1#' "${system_config}"
    patch_default_host_target || return 1
  else
    perl -pi -e "s#^(conf-cc-args-stage0[ \\t]*=)#\$1 ${stage0_cflags}#" "${system_config}"
    patch_default_host_target || return 1
    patch_default_target_triple || return 1
    # hadrian's Hsc2Hs passes gmp-include-dir as a bare -I to every stage, including the
    # x86_64 stage0 hsc2hs, which then sees the riscv64 ffitarget.h in PREFIX; target
    # compiles still get -I${PREFIX}/include from conf-cc-args-stage1/2 below
    if [[ "${tgt_platform}" == "linux-riscv64" ]]; then
      patch_default_target_no_integrated_as || return 1
      set_system_config gmp-include-dir ""
      # ffi-include-dir is single-valued and comes first on every compile, stage0 included;
      # ffi.h/ffitarget.h are arch-specific, so dispatch on __riscv to the right libffi
      local ffi_xinc="${SRC_DIR}/_ffi_xinc" ffi_h
      for ffi_h in ffi.h ffitarget.h; do
        if [[ ! -f "${PREFIX}/include/${ffi_h}" || ! -f "${BUILD_PREFIX}/include/${ffi_h}" ]]; then
          echo "build.sh: missing ${ffi_h} in ${PREFIX}/include or ${BUILD_PREFIX}/include" >&2
          return 1
        fi
      done
      mkdir -p "${ffi_xinc}"
      for ffi_h in ffi.h ffitarget.h; do
        printf '#if defined(__riscv)\n#include "%s/include/%s"\n#else\n#include "%s/include/%s"\n#endif\n' \
          "${PREFIX}" "${ffi_h}" "${BUILD_PREFIX}" "${ffi_h}" > "${ffi_xinc}/${ffi_h}"
      done
      set_system_config ffi-include-dir "${ffi_xinc}"
      # stage0 gets the build-machine libffi headers instead
      perl -pi -e "s#^(conf-cc-args-stage0[ \\t]*=)#\$1 -I${BUILD_PREFIX}/include#" "${system_config}"
    fi
  fi
  patch_system_config_target_tools
  perl -pi -e "s#^(conf-cc-args-stage[12][ \\t]*=)#\$1 -I${PREFIX}/include ${target_cflags} ${target_defs:-}#" "${system_config}"
  perl -pi -e "s#^(conf-gcc-linker-args-stage[12][ \\t]*=)#\$1 ${target_cflags} -Wl,-L${PREFIX}/lib -Wl,-rpath,${PREFIX}/lib#" "${system_config}"
  perl -pi -e "s#^(conf-ld-linker-args-stage[12][ \\t]*=)#\$1 -L${PREFIX}/lib -rpath ${PREFIX}/lib#" "${system_config}"
  perl -pi -e "s#^(conf-gcc-linker-args-stage0[ \\t]*=).*#\$1 ${stage0_cflags} -Wl,-L${BUILD_PREFIX}/lib -Wl,-rpath,${BUILD_PREFIX}/lib#" "${system_config}"
  perl -pi -e "s#^(conf-ld-linker-args-stage0[ \\t]*=).*#\$1 -L${BUILD_PREFIX}/lib -rpath ${BUILD_PREFIX}/lib#" "${system_config}"
  patch_system_config_finish
}

cross_build_hadrian() {
  # Hadrian and stage0 are built for the build machine
  export CFLAGS="${stage0_cflags}"
  export CXXFLAGS="${stage0_cflags}"
  export CPPFLAGS=""
  export LDFLAGS="-L${BUILD_PREFIX}/lib -Wl,-rpath,${BUILD_PREFIX}/lib"
  cabal_build_hadrian -j"${hadrian_jobs}" \
    --with-ghc="${BOOTSTRAP_GHC}" --with-gcc="${CC_STAGE0}" \
    --with-ar="${AR_STAGE0}" --with-ld="${LD_STAGE0}"
  locate_hadrian
}

# boot_lib_version <pkg>: echo the version of a boot lib, or nothing.
# Uses <pkg>.cabal, else a literal (non-@SUBST@) version from <pkg>.cabal.in.
boot_lib_version() {
  local pkg="$1"
  local base="${SRC_DIR}/libraries/${pkg}/${pkg}"
  local ver=""
  if [[ -f "${base}.cabal" ]]; then
    ver=$(grep -i -m1 '^version:' "${base}.cabal" | sed -E 's/^[^:]*:[[:space:]]*//; s/[[:space:]]+$//') || ver=""
  elif [[ -f "${base}.cabal.in" ]]; then
    ver=$(grep -i -m1 '^version:' "${base}.cabal.in" | sed -E 's/^[^:]*:[[:space:]]*//; s/[[:space:]]+$//') || ver=""
    if [[ ! "${ver}" =~ ^[0-9]+(\.[0-9]+)*$ ]]; then
      ver=""
    fi
  fi
  if [[ -n "${ver}" ]]; then
    echo "${ver}"
  fi
  return 0
}

# build_boot_libs_all_ways <stageN> [extra hadrian args...]
# Ask hadrian for the per-way library files of ghc-prim, ghc-bignum, ghc-internal and base up
# front. Non-fatal: the lib:ghc step that follows decides.
build_boot_libs_all_ways() {
  local stage="$1"
  shift
  local pkg ver dir ext
  local targets=()
  local targets2=()
  local deferred=()
  if [[ "${target_platform}" == osx-* ]]; then ext=dylib; else ext=so; fi
  for pkg in ghc-prim ghc-bignum ghc-internal base; do
    ver=$(boot_lib_version "${pkg}")
    if [[ -z "${ver}" ]]; then
      echo "WARNING: no version for ${pkg} in ${SRC_DIR}/libraries/${pkg}; retrying after the first pass" >&2
      deferred+=("${pkg}")
      continue
    fi
    dir="_build/${stage}/libraries/${pkg}/build"
    targets+=("${dir}/libHS${pkg}-${ver}-inplace.a")
    # the win flavour is vanilla only: no profiling, no dynamic
    if is_unix; then
      targets+=(
        "${dir}/libHS${pkg}-${ver}-inplace_p.a"
        "${dir}/libHS${pkg}-${ver}-inplace-ghc${PKG_VERSION}.${ext}"
      )
    fi
  done
  if [[ "${#targets[@]}" -gt 0 ]]; then
    if ! hadrian_run "hadrian-${stage}-boot-libs" "${targets[@]}" "$@"; then
      echo "WARNING: ${stage} boot libs build failed; continuing to lib:ghc" >&2
    fi
  fi
  # Building base needs ghc-prim, so hadrian has generated its .cabal by now
  for pkg in ${deferred[@]+"${deferred[@]}"}; do
    ver=$(boot_lib_version "${pkg}")
    if [[ -z "${ver}" ]]; then
      echo "WARNING: still no version for ${pkg}; not pre-built" >&2
      continue
    fi
    dir="_build/${stage}/libraries/${pkg}/build"
    targets2+=("${dir}/libHS${pkg}-${ver}-inplace.a")
    if is_unix; then
      targets2+=(
        "${dir}/libHS${pkg}-${ver}-inplace_p.a"
        "${dir}/libHS${pkg}-${ver}-inplace-ghc${PKG_VERSION}.${ext}"
      )
    fi
  done
  if [[ "${#targets2[@]}" -gt 0 ]]; then
    if ! hadrian_run "hadrian-${stage}-boot-libs-pass2" "${targets2[@]}" "$@"; then
      echo "WARNING: ${stage} boot libs pass 2 failed; continuing to lib:ghc" >&2
    fi
  fi
}

# dump_boot_lib_state <stageN>: diagnostics for the boot libs, to stderr
dump_boot_lib_state() {
  local stage="$1"
  local root="${SRC_DIR}/_build/${stage}"
  {
    ls "${root}/inplace/package.conf.d" || true
    ls "${root}"/libraries/ghc-prim/build/GHC/Tuple/Prim.* || true
    ls "${root}"/libraries/ghc-bignum/build/GHC/Num/BigNat.* || true
    ls "${root}"/libraries/ghc-prim/build/libHS*.a "${root}"/libraries/ghc-prim/build/libHS*.so \
      "${root}"/libraries/ghc-prim/build/libHS*.dylib || true
    ls "${root}"/libraries/ghc-bignum/build/libHS*.a "${root}"/libraries/ghc-bignum/build/libHS*.so \
      "${root}"/libraries/ghc-bignum/build/libHS*.dylib || true
    ls "${root}"/libraries/ghc-internal/build/libHS*.a "${root}"/libraries/ghc-internal/build/libHS*.so \
      "${root}"/libraries/ghc-internal/build/libHS*.dylib || true
  } >&2 || true
}

# build_lib_ghc_ordered <stageN> [extra hadrian args...]
# Dependency-ordering race: hadrian may compile ghc library modules before ghc-prim,
# ghc-bignum, ghc-internal and base exist in every needed way (-j4); build them first, retry at -j1.
build_lib_ghc_ordered() {
  local stage="$1"
  shift
  local attempt
  if [[ "${is_cross}" == 1 && "${stage}" == stage1 ]]; then
    grep -E 'link flags|ld flags' "${SRC_DIR}/_build/stage0/lib/settings" >&2 || true
  fi
  build_boot_libs_all_ways "${stage}" "$@"
  for attempt in 1 2 3; do
    if [[ ${attempt} -gt 1 ]]; then
      export HADRIAN_JOBS=1
    fi
    if hadrian_run "hadrian-${stage}-lib-ghc-attempt${attempt}" "${stage}:lib:ghc" "$@"; then
      unset HADRIAN_JOBS
      break
    fi
    unset HADRIAN_JOBS
    if [[ "${is_cross}" == 1 && "${stage}" == stage1 ]]; then
      grep -E 'library-dirs|extra-libraries' "${SRC_DIR}"/_build/stage1/lib/package.conf.d/{base,ghc-bignum}-*.conf >&2 || true
    fi
    if [[ ${attempt} -eq 1 ]]; then
      dump_boot_lib_state "${stage}"
    fi
    [[ ${attempt} -lt 3 ]]
  done
}

build_stage1_lib_ghc() {
  build_lib_ghc_ordered stage1
}

cross_build_stages() {
  # hadrian 9.14 runs rts/configure with the inherited env; cross_build_hadrian left the
  # build-host flags exported. osx keeps its setup_osx_flags env.
  if [[ "${target_platform}" != osx-* ]]; then
    export CFLAGS="${target_cflags} ${target_defs:-}"
    export CXXFLAGS="${target_cflags} ${target_defs:-}"
    export CPPFLAGS=""
    export LDFLAGS="${target_cflags}"
  fi
  build_rts_headers
  hadrian_run hadrian-stage1-exe-ghc-bin stage1:exe:ghc-bin
  update_settings "${SRC_DIR}"/_build/stage0/lib/settings
  build_stage1_lib_ghc
  update_settings "${SRC_DIR}"/_build/stage0/lib/settings
  hadrian_run hadrian-stage2-exe-ghc-bin stage2:exe:ghc-bin --freeze1
  build_extra_libs_dyn stage1 --freeze1
  hadrian_run hadrian-binary-dist binary-dist --prefix="${PREFIX}" --freeze1 --freeze2
}

# The bindist configure runs on the build machine
# Usage: cross_install_bindist <install prefix>
cross_install_bindist() {
  local prefix="$1"
  bindist_dir=$(find "${SRC_DIR}"/_build/bindist -maxdepth 1 -type d -name "ghc-${PKG_VERSION}-*" | head -1)
  local build_cc="${CC_STAGE0}" build_cxx="${BUILD_PREFIX}/bin/${build_triple}-clang++"
  # a linux target ld cannot merge the build-host configure test objects when the target differs from the build machine; other lanes keep the activated tools
  local -a tool_env=()
  if [[ "${tgt_platform}" == linux-* && "${tgt_platform}" != "${build_platform:-${target_platform}}" ]]; then
    tool_env=(LD="${BUILD_PREFIX}/bin/${build_triple}-ld" NM="${BUILD_PREFIX}/bin/${build_triple}-nm" MergeObjsCmd="${BUILD_PREFIX}/bin/${build_triple}-ld")
  fi
  pushd "${bindist_dir}" >/dev/null
  # The activated CC/CXX are the target compilers; configure must run its test programs here
  # skip the C++ stdlib probe; the build clang++ has no sysroot here (as on the native path)
  run_and_log bindist-configure env \
    CC="${build_cc}" CXX="${build_cxx}" "${tool_env[@]}" \
    ac_cv_path_CC="${build_cc}" ac_cv_path_CXX="${build_cxx}" \
    ac_cv_prog_CC="${build_cc}" ac_cv_prog_CXX="${build_cxx}" \
    CFLAGS="" CXXFLAGS="" LDFLAGS="" \
    CXX_STD_LIB_LIBS="${CXX_STD_LIB_LIBS:-stdc++}" \
    ./configure --prefix="${prefix}" --target="${ghc_target}"
  # No update_package_db: the target ghc-pkg cannot run here
  local install_targets=(install_bin install_lib)
  # the 9.4 bindist Makefile has no install_includes target
  if grep -qE "^install_includes:" Makefile; then
    install_targets+=(install_includes)
  fi
  run_and_log bindist-make-install make "${install_targets[@]}"
  popd >/dev/null
  if [[ "${target_platform}" == linux-ppc64le ]]; then
    fix_ppc64le_installed_settings "${prefix}"
  elif [[ "${target_platform}" == osx-64 ]]; then
    enable_installed_interpreter_settings "${prefix}"
  fi
}

# Installed settings come from a bindist configure run with x86_64 tools; fix ppc64le values (ELF_V2, target platform string) and log them
# Usage: fix_ppc64le_installed_settings <install prefix>
fix_ppc64le_installed_settings() {
  local prefix="$1" f ghc
  local -a tfiles=()
  while IFS= read -r f; do
    tfiles+=("${f}")
  done < <(find "${prefix}/lib" \( -path '*targets/default.target' -o -path '*/lib/settings' \) -type f)
  if [[ ${#tfiles[@]} -eq 0 ]]; then
    echo "build.sh: ERROR: no installed target/settings files under ${prefix}/lib" >&2
    exit 1
  fi
  for f in "${tfiles[@]}"; do
    echo "=== ppc64le installed settings: ${f} ===" >&2
    cat "${f}" >&2 || true
    echo "=== end ppc64le installed settings: ${f} ===" >&2
  done
  for f in "${tfiles[@]}"; do
    echo "build.sh: ppc64le ABI lines in ${f} (before):" >&2
    grep -n -E 'ArchPPC|ELF_V|target arch' "${f}" >&2 || true
    perl -pi -e 's/ELF_V1/ELF_V2/g' "${f}"
    perl -pi -e 's/"powerpc64-unknown-linux/"powerpc64le-unknown-linux/g' "${f}"
  done
  for f in "${tfiles[@]}"; do
    if grep -q 'ELF_V1' "${f}" || grep -q '"powerpc64-unknown-linux' "${f}" || { [[ "${f}" == */default.target ]] && ! grep -q 'ELF_V2' "${f}"; }; then
      echo "build.sh: ERROR: ${f} is not ELF_V2 / powerpc64le" >&2
      grep -n -E 'ArchPPC|ELF_V|target arch' "${f}" >&2 || true
      exit 1
    fi
  done
  enable_installed_interpreter_settings "${prefix}"
}

# The bindist configure marks the interpreter unavailable for cross targets; hadrian built it,
# so flip the installed settings to YES. The flip is a safety net (hadrian already writes YES
# with the interpreter patch). Logs the interpreter lines before and after, then
# tries ghc --info (non-fatal: qemu on ppc64le, Rosetta on osx-arm64 runners).
# Usage: enable_installed_interpreter_settings <install prefix>
enable_installed_interpreter_settings() {
  local prefix="$1" f key ghc cand
  local -a tfiles=()
  while IFS= read -r f; do
    tfiles+=("${f}")
  done < <(find "${prefix}/lib" \( -path '*targets/default.target' -o -path '*/lib/settings' \) -type f)
  if [[ ${#tfiles[@]} -eq 0 ]]; then
    echo "build.sh: ERROR: no installed target/settings files under ${prefix}/lib" >&2
    exit 1
  fi
  for f in "${tfiles[@]}"; do
    echo "build.sh: interpreter lines in ${f} (before):" >&2
    grep -n -i 'interpreter' "${f}" >&2 || true
    for key in "Have interpreter" "Use interpreter"; do
      if grep -q "(\"${key}\", \"NO\")" "${f}"; then
        perl -pi -e 's/\("'"${key}"'",\s*"NO"\)/("'"${key}"'", "YES")/' "${f}"
        echo "build.sh: rewrote (\"${key}\", \"NO\") to YES in ${f}" >&2
      fi
    done
    echo "build.sh: interpreter lines in ${f} (after):" >&2
    grep -n -i 'interpreter' "${f}" >&2 || true
  done
  ghc=""
  for cand in \
    "$(find "${prefix}/lib" -name 'ghc-9.12.5' -type f -perm -u+x 2>/dev/null | head -1 || true)" \
    "$(find "${prefix}/lib" -name 'ghc-9.12*' -type f -perm -u+x 2>/dev/null | head -1 || true)" \
    "${prefix}/bin/ghc" \
    "$(find "${prefix}/bin" \( -name '*-ghc-9.12*' -o -name '*-ghc' -o -name 'ghc-9.12*' \) -not -name '*pkg*' 2>/dev/null | head -1 || true)" \
    "$(find "${prefix}/lib" -path '*/bin/*ghc-9.12*' -type f -perm -u+x 2>/dev/null | head -1 || true)"; do
    if [[ -n "${cand}" && -x "${cand}" ]]; then
      ghc="${cand}"
      break
    fi
  done
  if [[ -n "${ghc}" ]]; then
    echo "build.sh: ghc --info (non-fatal) for ${ghc}" >&2
    "${ghc}" --info 2>&1 | grep -i -E 'interpreter|RTS linker|next to code|cross|target arch|Stage' >&2 || echo "build.sh: WARNING: ghc --info failed" >&2
  else
    echo "build.sh: WARNING: no ghc executable found under ${prefix}/lib or ${prefix}/bin" >&2
  fi
  echo "build.sh: interpreter-related files in installed ghc lib dirs:" >&2
  ls "${prefix}"/lib/*ghc-9.12.5*/lib/*/ 2>/dev/null | grep -i -E 'ghci|interp' >&2 || true
  true
}

# The bindist "make install_bin" versions program names by splitting at the first dot, which
# mangles dotted triples: <t1>.<t2>-ghc-pkg-V is installed as <t1>-V.<t2>-ghc-pkg while the
# bin/ wrappers exec <t1>.<t2>-ghc-pkg-V. Rename each real file to the name its wrapper execs.
# Wrappers may exec unprefixed names that only exist after the later ${cross_prefix}* symlink
# loop, so the prefixed file is the target when the unprefixed one is absent.
# Sets the caller's exedir, exeprog, prog, want and expected from a bin/ wrapper script
# Usage: parse_wrapper_target <wrapper> <default exedir> <cross prefix>
parse_wrapper_target() {
  local wrapper="$1" libbin="$2" cross_prefix="$3" line
  exedir="" exeprog=""
  while IFS= read -r line || [[ -n "${line}" ]]; do
    case "${line}" in
      exedir=*) exedir="${line#exedir=}"; exedir="${exedir#\"}"; exedir="${exedir%\"}" ;;
      exeprog=*) exeprog="${line#exeprog=}"; exeprog="${exeprog#\"}"; exeprog="${exeprog%\"}" ;;
    esac
  done < "${wrapper}"
  case "${exedir}" in
    /*) case "${exedir}" in *'$'*) exedir="${libbin}" ;; esac ;;
    *) exedir="${libbin}" ;;
  esac
  prog="${exeprog#./}"
  want="${prog}"
  if [[ ! -e "${exedir}/${prog}" && -n "${cross_prefix}" && "${prog}" != "${cross_prefix}"* ]]; then
    want="${cross_prefix}${prog}"
  fi
  expected="${exedir}/${want}"
}

# Usage: fix_bindist_wrapper_targets <install prefix> [<cross prefix, e.g. triple->]
fix_bindist_wrapper_targets() {
  local prefix="$1"
  local cross_prefix="${2:-}"
  local libbin="${prefix}/lib/ghc-${PKG_VERSION}/bin"
  local wrapper exedir exeprog prog want strip expected base tag cand found n link old
  for wrapper in "${prefix}"/bin/*; do
    [[ -f "${wrapper}" && ! -L "${wrapper}" ]] || continue
    parse_wrapper_target "${wrapper}" "${libbin}" "${cross_prefix}"
    [[ -n "${exeprog}" ]] || continue
    [[ -e "${expected}" ]] && continue

    # The tag "-ghc-V" or "-V" is inserted at the first dot of the intended name:
    # installed = <name up to 1st dot><tag>.<rest>. The intended name either ends with the
    # tag (ghc-pkg-V) or carries no tag at all (hsc2hs), so try both readings.
    found="" n=0
    for tag in "-ghc-${PKG_VERSION}" "-${PKG_VERSION}"; do
      for strip in 1 0; do
        base="${want}"
        if [[ "${strip}" == 1 ]]; then
          [[ "${want}" == *"${tag}" ]] || continue
          base="${want%"${tag}"}"
        fi
        [[ "${base}" == *.* ]] || continue
        cand="${exedir}/${base%%.*}${tag}.${base#*.}"
        if [[ -e "${cand}" ]]; then
          found="${cand}"
          n=$((n + 1))
        fi
      done
    done
    # The cross bindist installs no ghci at all; ghci-V is normally a symlink to ghc-V
    if [[ "${n}" -eq 0 && "${want}" == "${cross_prefix}ghci-${PKG_VERSION}" \
          && -e "${exedir}/${cross_prefix}ghc-${PKG_VERSION}" ]]; then
      echo "fix_bindist_wrapper_targets: linking ${want} -> ${cross_prefix}ghc-${PKG_VERSION}"
      ( cd "${exedir}" && ln -sf "${cross_prefix}ghc-${PKG_VERSION}" "${want}" )
      continue
    fi
    if [[ "${n}" -ne 1 ]]; then
      echo "fix_bindist_wrapper_targets: ${n} candidates for ${expected} (wrapper ${wrapper})" >&2
      ls -la "${exedir}" >&2
      ls -la "${PREFIX}/lib" "${PREFIX}/lib/ghc-${PKG_VERSION}" >&2 || true
      exit 1
    fi
    mv "${found}" "${expected}"
    # Repoint relative symlinks that still name the mangled file
    old="${found##*/}"
    for link in "${exedir}"/* "${exedir%/bin}/lib/bin"/*; do
      if [[ -L "${link}" && "$(readlink "${link}")" == "${old}" ]]; then
        rm -f "${link}"
        ln -s "${expected##*/}" "${link}"
      fi
    done
  done

  for wrapper in "${prefix}"/bin/*; do
    [[ -f "${wrapper}" && ! -L "${wrapper}" ]] || continue
    grep -q '^exeprog=' "${wrapper}" || continue
    parse_wrapper_target "${wrapper}" "${libbin}" "${cross_prefix}"
    if [[ ! -x "${expected}" ]]; then
      echo "fix_bindist_wrapper_targets: wrapper ${wrapper##*/} execs missing/non-executable ${expected}" >&2
      ls -la "${exedir}" >&2
      exit 1
    fi
  done
}

# Drop the <target>- prefix hadrian puts on the cross programs (and maybe the lib dir);
# the ghc/ghci wrappers and the settings "unlit command" use the unprefixed names
cross_fix_install_layout() {
  local cross_prefix="${bindist_dir##*/ghc-${PKG_VERSION}-}-"
  ls -la "${PREFIX}/lib" >&2
  if [[ -d "${PREFIX}/lib/${cross_prefix}ghc-${PKG_VERSION}" ]]; then
    # The iconv shim build already created lib/ghc-V (libiconv_compat.*): merge it into
    # the installed tree, or the mv below would nest the tree inside it
    if [[ -d "${PREFIX}/lib/ghc-${PKG_VERSION}" ]]; then
      cp -a "${PREFIX}/lib/ghc-${PKG_VERSION}/." "${PREFIX}/lib/${cross_prefix}ghc-${PKG_VERSION}/"
      rm -rf "${PREFIX}/lib/ghc-${PKG_VERSION}"
    fi
    mv "${PREFIX}/lib/${cross_prefix}ghc-${PKG_VERSION}" "${PREFIX}/lib/ghc-${PKG_VERSION}"
    ln -s "ghc-${PKG_VERSION}" "${PREFIX}/lib/${cross_prefix}ghc-${PKG_VERSION}"
  fi
  # The bindist Makefile writes "./" into the wrapper paths
  local wrapper dir prog
  for wrapper in "${PREFIX}"/bin/*; do
    if grep -q '^exeprog=' "${wrapper}"; then
      perl -pi -e 's#^(exeprog=")\./#$1#; s#(/bin/)\./#$1#' "${wrapper}"
    fi
  done
  fix_bindist_wrapper_targets "${PREFIX}" "${cross_prefix}"
  for dir in "${PREFIX}/bin" "${PREFIX}/lib/ghc-${PKG_VERSION}/bin" "${PREFIX}/lib/ghc-${PKG_VERSION}/lib/bin"; do
    for prog in "${dir}/${cross_prefix}"*; do
      [[ -e "${prog}" ]] || continue
      [[ -e "${dir}/${prog##*/${cross_prefix}}" ]] || ln -s "${prog##*/}" "${dir}/${prog##*/${cross_prefix}}"
    done
  done

  # The installed settings name the build-machine tools; point them at the target ones
  perl -pi -e "s#${build_triple}-#${triple}-#g" "${PREFIX}/lib/ghc-${PKG_VERSION}/lib/settings"
  if [[ "${target_platform}" != osx-* ]]; then
    find_installed_arch_dir >/dev/null
  fi
}

# Print the installed <arch>-<os>-ghc-<version>[-inplace] dir name under lib/ghc-V/lib
find_installed_arch_dir() {
  local arch_dir
  arch_dir=$(find "${PREFIX}/lib/ghc-${PKG_VERSION}/lib" -maxdepth 1 -type d -name "*-ghc-${PKG_VERSION}*" | head -1)
  if [[ -z "${arch_dir}" ]]; then
    echo "build.sh: no *-ghc-${PKG_VERSION}* arch dir under ${PREFIX}/lib/ghc-${PKG_VERSION}/lib" >&2
    ls -la "${PREFIX}/lib/ghc-${PKG_VERSION}/lib" >&2 || true
    exit 1
  fi
  basename "${arch_dir}"
}

# ---------------------------------------------------------------------------
# Install and activation of the native (or cross-built) ghc
# ---------------------------------------------------------------------------

# Make the installed settings relocatable and drop build-time paths
finalize_settings() {
  if ! is_unix; then
    mingw_installed_settings "$(find "${PREFIX}"/lib/ -name settings | head -1)"
    return 0
  fi
  local settings_file="${PREFIX}/lib/ghc-${PKG_VERSION}/lib/settings" p topdir_arch
  [[ -f "${settings_file}" ]] || { echo "build.sh: missing ${settings_file}"; exit 1; }
  if [[ "${target_platform}" == osx-* ]]; then
    append_setting "C compiler flags" "-fno-lto" "${settings_file}"
    append_setting "C++ compiler flags" "-fno-lto" "${settings_file}"
    append_setting "C compiler link flags" '-v -fuse-ld=lld -fno-lto -fno-use-linker-plugin -Wl,-L$topdir/../../../lib -Wl,-rpath,$topdir/../../../lib -liconv -Wl,-L$topdir/../lib -Wl,-rpath,$topdir/../lib $topdir/../lib/libiconv_compat.a' "${settings_file}"
    perl -pi -e 's#-undefined\s+dynamic_lookup##g; s#-dead_strip(_dylibs)?##g' "${settings_file}"
  else
    topdir_arch='$topdir'/$(find_installed_arch_dir)
    append_setting "C compiler link flags" "-Wl,-L${topdir_arch} -Wl,-rpath,${topdir_arch} -Wl,-L"'$topdir'"/../../../lib -Wl,-rpath,"'$topdir'"/../../../lib" "${settings_file}"
    # riscv64: ghc drives clang with --target=riscv64-unknown-linux, so clang looks for
    # <triple>-ld / ld and falls back to the host /usr/bin/ld; name the linker directly
    if [[ "${target_platform}" == "linux-riscv64" ]]; then
      append_setting "C compiler link flags" '--ld-path=$topdir/../../../bin/riscv64-conda-linux-gnu-ld' "${settings_file}"
      # clang finds the gcc install (crtbegin.o) only for the conda triple
      perl -pi -e 's#--target=riscv64-unknown-linux(-gnu)?\b#--target=riscv64-conda-linux-gnu#g' "${settings_file}"
    fi
    append_setting "ld flags" "-L${topdir_arch} -rpath ${topdir_arch} -L"'$topdir'"/../../../lib -rpath "'$topdir'"/../../../lib" "${settings_file}"
    perl -pi -e 's#("C compiler supports -no-pie", ")[^"]*#$1YES#' "${settings_file}"
  fi
  for p in "${BUILD_PREFIX}" "${PREFIX}"; do
    perl -pi -e "s#(-Wl,-L|-Wl,-rpath,|-L|-rpath )${p}/lib(\\s|\"|\\))#\$2#g" "${settings_file}"
  done
  use_conda_tools "${settings_file}"
  perl -pi -e "s#(${BUILD_PREFIX}|${PREFIX})/(bin|lib)/##g" "${settings_file}"
  if [[ "${target_platform}" == "linux-riscv64" ]]; then
    grep -E '"(C compiler command|C compiler flags|C\+\+ compiler flags|C compiler link flags|Haskell CPP flags|ld command|Merge objects command)"' "${settings_file}" || true
  fi
  # Build-time-only warning silencer must not ship to users
  perl -pi -e 's#\s?-Wno-unused-command-line-argument##g' "${settings_file}"
}

# GHCi loads a package's extra-libraries through the C compiler, which
# returns sysroot files (libc.so ld script, glibc 2.17 librt.so) that
# cannot be loaded into the running ghc. c, m, rt, dl and pthread are
# already in the ghc process, so give ghci a harmless list instead.
finalize_package_db() {
  if ! is_unix; then
    mingw_build_ghcshim
    mingw_finalize_package_db
    return 0
  fi
  if [[ "${target_platform}" != linux-* ]]; then
    return 0
  fi
  local pkgdb="${PREFIX}/lib/ghc-${PKG_VERSION}/lib/package.conf.d" conf
  # Fails if either package is missing
  ls "${pkgdb}"/ghc-prim-*.conf "${pkgdb}"/ghc-internal-*.conf "${pkgdb}"/unix-*.conf
  for conf in "${pkgdb}"/ghc-prim-*.conf "${pkgdb}"/ghc-internal-*.conf "${pkgdb}"/unix-*.conf; do
    grep -q '^extra-ghci-libraries:' "${conf}" || echo 'extra-ghci-libraries: util' >> "${conf}"
  done
  if [[ "${target_platform}" == "linux-riscv64" ]]; then
    # riscv64 ffi-include-dir is the build-time wrapper dir _ffi_xinc; point installed confs
    # at the real headers, then fail if any build path survives
    while IFS= read -r conf; do
      perl -pi -e "s#\\Q${SRC_DIR}/_ffi_xinc\\E#${PREFIX}/include#g" "${conf}"
    done < <(find "${PREFIX}/lib" -name '*.conf' -type f)
    # stale binary cache (no recache on cross); install_extras removes it anyway
    rm -f "${PREFIX}/lib/ghc-${PKG_VERSION}/lib/package.conf.d/package.cache" \
          "${PREFIX}/lib/ghc-${PKG_VERSION}/lib/package.conf.d/package.cache.lock"
    if grep -rl _ffi_xinc "${PREFIX}/lib"; then
      echo "build.sh: _ffi_xinc build path left under ${PREFIX}/lib" >&2
      exit 1
    fi
  fi
  # A cross-built ghc-pkg cannot run on the build machine
  if [[ "${is_cross}" == 0 ]]; then
    "${PREFIX}/bin/ghc-pkg" recache
  fi
}

install_extras() {
  mkdir -p "${PREFIX}"/etc/bash_completion.d
  cp utils/completion/ghc.bash "${PREFIX}"/etc/bash_completion.d/ghc

  # Package cache is invalid on installation, regenerated on activation
  if is_unix; then
    rm -f "${PREFIX}/lib/ghc-${PKG_VERSION}/lib/package.conf.d/package.cache"
    rm -f "${PREFIX}/lib/ghc-${PKG_VERSION}/lib/package.conf.d/package.cache.lock"
  else
    rm -f "${PREFIX}/lib/package.conf.d/package.cache" "${PREFIX}/lib/package.conf.d/package.cache.lock"
  fi
}

# Link dynamic libraries with the -ghc<version> suffix to their unsuffixed names
link_dynamic_libs() {
  local lib base_lib
  find "${PREFIX}/lib" -path "${PREFIX}/lib/ghc-cross-compilers" -prune -o \
    \( -name "*-ghc${PKG_VERSION}.dylib" -o -name "*-ghc${PKG_VERSION}.so" \) -print | while read -r lib; do
    base_lib="${lib//-ghc${PKG_VERSION}./.}"
    if [[ ! -e "${base_lib}" ]]; then
      ln -s "$(basename "${lib}")" "${base_lib}"
    fi
  done
}

# Native activation (CONDA_GHC_BUILD) and the native compiler under its conda host
# triplet: bin/<host-triplet>-{ghc,ghc-pkg,hsc2hs} -> ghc, ghc-pkg, hsc2hs
install_activation() {
  if ! is_unix; then
    mkdir -p "${PREFIX}/etc/conda/activate.d"
    cp "${RECIPE_DIR}/activate.bat" "${PREFIX}/etc/conda/activate.d/ghc_activate.bat"
    mkdir -p "${PREFIX}/etc/conda/deactivate.d"
    cp "${RECIPE_DIR}/deactivate.bat" "${PREFIX}/etc/conda/deactivate.d/ghc_deactivate.bat"
    # Triplet-prefixed entry points as small shims, like the unix symlinks
    local name
    for name in ghc ghc-pkg hsc2hs; do
      printf '@"%%~dp0%s.exe" %%*\n' "${name}" > "${PREFIX}/bin/x86_64-w64-mingw32-${name}.bat"
    done
    return 0
  fi
  local host_triplet="${CONDA_TOOLCHAIN_HOST:?}" d name link
  for d in activate deactivate; do
    mkdir -p "${PREFIX}/etc/conda/${d}.d"
    sed -e "s#@HOST_TRIPLET@#${host_triplet}#g" "${RECIPE_DIR}/${d}.sh" \
      > "${PREFIX}/etc/conda/${d}.d/ghc_${d}.sh"
  done
  for name in ghc ghc-pkg hsc2hs; do
    link="${PREFIX}/bin/${host_triplet}-${name}"
    # The cross-built lane already installs the triplet-prefixed programs
    if [[ ! -e "${link}" && ! -L "${link}" ]]; then
      ln -s "${name}" "${link}"
    fi
  done
}

# ---------------------------------------------------------------------------
# CROSS-COMPILER loop: stage1 compilers in lib/ghc-cross-compilers/<triplet>/
# ---------------------------------------------------------------------------

# Before the native build touches the source tree, keep a pristine copy of it, of the
# bootstrap settings file and of the exported environment for the cross compilers
save_pristine_tree() {
  [[ ${#cc_targets[@]} -gt 0 ]] || return 0
  cc_work_root="${SRC_DIR}"
  pristine_dir="${cc_work_root}/_cc_pristine_src"
  pristine_env_file="${cc_work_root}/_cc_pristine_env.sh"
  pristine_env_names="${cc_work_root}/_cc_pristine_env_names"
  bootstrap_settings="${BOOTSTRAP_SETTINGS}"
  pristine_bootstrap_settings="${cc_work_root}/_cc_pristine_bootstrap_settings"

  mkdir -p "${pristine_dir}"
  (
    shopt -s dotglob nullglob
    for entry in "${cc_work_root}"/*; do
      [[ "${entry}" == "${pristine_dir}" ]] && continue
      cp -a "${entry}" "${pristine_dir}/"
    done
  )
  cp -p "${bootstrap_settings}" "${pristine_bootstrap_settings}"
  # Read-only variables cannot be re-declared
  export -p | grep -v '^declare -[[:alpha:]]*r' > "${pristine_env_file}"
  compgen -e > "${pristine_env_names}"
}

# Drop the variables exported since save_pristine_tree and restore the saved values
restore_pristine_env() {
  { set +x; } 2>/dev/null
  local name
  while IFS= read -r name; do
    grep -qxF "${name}" "${pristine_env_names}" || unset "${name}" 2>/dev/null || true
  done < <(compgen -e)
  # declare inside a function makes the variables local: make them global
  # shellcheck disable=SC1090
  source <(sed -E 's/^declare -([[:alpha:]-]*)/declare -g\1/' "${pristine_env_file}")
  set -x
}

build_cross_compilers() {
  local cc_platform
  for cc_platform in "${cc_targets[@]}"; do
    ( build_cross_compiler "${cc_platform}" )
    rm -rf "${cc_work_root}/_cc_${cc_platform}"
  done
  if [[ ${#cc_targets[@]} -gt 0 ]]; then
    rm -rf "${pristine_dir}"
  fi
}

# Runs in a subshell: touches only its own root, its bin/<triplet>-* links and its own
# activate.d/deactivate.d fragments
build_cross_compiler() {
  local cc_platform="$1"
  restore_pristine_env
  cp -p "${pristine_bootstrap_settings}" "${bootstrap_settings}"
  local cc_src="${cc_work_root}/_cc_${cc_platform}"
  rm -rf "${cc_src}"
  cp -a "${pristine_dir}" "${cc_src}"
  export SRC_DIR="${cc_src}"
  cd "${SRC_DIR}"

  init_config
  # Reuse the package index and store of the native build
  export CABAL_DIR="${cc_work_root}/.cabal"

  cc_setup_toolchain "${cc_platform}"
  cross_configure
  cc_dump_target_tools
  cc_patch_system_config
  # Exported target tools leak into stage0 package configures (time), and the configure
  # caches win over the CC Cabal passes; stage1 takes its tools from default.target
  unset ac_cv_prog_CC ac_cv_prog_LD ac_cv_prog_AR
  CC="${CC_STAGE0}" LD="${LD_STAGE0}" AR="${AR_STAGE0}" cross_build_hadrian
  # stage0 gets its flags from system.config/default.host.target; keep the build sysroot out of the target configures
  # (LD: the target libffi configure needs the target ld on linux, else libtool sees the wrong emulation)
  local cc_stage1_ld="${LD_STAGE0}"
  if [[ "${tgt_platform}" == linux-* ]]; then
    cc_stage1_ld="${BUILD_PREFIX}/bin/${triple}-ld"
  fi
  CC="${CC_STAGE0}" LD="${cc_stage1_ld}" AR="${AR_STAGE0}" CFLAGS="" CXXFLAGS="" CPPFLAGS="" LDFLAGS="" cc_build_stage1
  cc_install_bindist
  cc_finalize_layout
  cc_install_activation "${cc_platform}"
}

# Conda triple (tool prefix) of a cross target platform
cc_target_triple() {
  case "$1" in
    linux-aarch64) echo "aarch64-conda-linux-gnu" ;;
    linux-ppc64le) echo "powerpc64le-conda-linux-gnu" ;;
    linux-riscv64) echo "riscv64-conda-linux-gnu" ;;
    linux-64) echo "x86_64-conda-linux-gnu" ;;
    osx-64) echo "x86_64-apple-darwin13.4.0" ;;
    *) echo "build.sh: unsupported cross target platform: $1" >&2; return 1 ;;
  esac
}

# Host (build == host) compiler and stage0, target toolchain from BUILD_PREFIX.
# Sets triple (target conda triple), cc_root, ghc_build, ghc_target, the target flags
# and the host flags that stage0 (shipped, runs here) keeps.
cc_setup_toolchain() {
  triple="$(cc_target_triple "$1")"
  tgt_platform="$1"
  cc_root="${PREFIX}/lib/ghc-cross-compilers/${triple}"
  settings_tc="${triple}"
  unset build_alias
  unset host_alias

  cross_setup_stage0_tools

  # No target libraries: native bignum, bundled libffi, no curses/iconv/gmp paths
  HADRIAN_FLAGS+=(--bignum=native)
  CONFIGURE_ARGS=(--prefix="${cc_root}")
  # The merge-objects tool is the target's
  export MergeObjsCmd="${BUILD_PREFIX}/bin/${triple}-ld"

  # The activated flags are the host's: stage0 keeps them, the target must not see them
  host_cflags="${CFLAGS:-}"
  host_ldflags="${LDFLAGS:-}"
  host_link_extra=""
  host_ld_extra=""
  cross_args=()

  local tools tool name cache
  if [[ "${target_platform}" == osx-* ]]; then
    ghc_build="${build_triple}"
    # Dotless: hadrian/bindist derive file names from the triple (see cc_install_bindist)
    ghc_target="x86_64-apple-darwin"
    # The shipped (host arch) stage0 needs the iconv shim; keep it in this root's libdir
    iconv_compat_dir="${cc_root}/lib/ghc-${PKG_VERSION}/lib"
    setup_osx_dyld_env
    setup_osx_flags
    host_link_extra="${extra_link}"
    host_ld_extra="${extra_ld}"

    # stage0 (host arch) must not use lto either
    host_cflags="${host_cflags} -fno-lto"
    # osx-64 deployment target; the SDK is the one conda-build points CONDA_BUILD_SYSROOT at
    target_cflags="-mmacosx-version-min=10.13${CONDA_BUILD_SYSROOT:+ --sysroot=${CONDA_BUILD_SYSROOT}}"
    extra_cflags="-fno-lto -Wno-strict-prototypes ${target_cflags}"
    extra_link="-fno-lto"
    extra_ld=""
    export CXX_STD_LIB_LIBS="c++ c++abi"
    export DEVELOPER_DIR=""
    export ac_cv_path_ac_pt_CC=""
    export ac_cv_path_ac_pt_CXX=""
    tools="CC:clang CXX:clang++ LD:ld NM:nm RANLIB:ranlib"
    # Only archiver that avoids mismatched arch errors when linking
    export ac_cv_path_AR="${BUILD_PREFIX}/bin/llvm-ar"
    export AR=llvm-ar
  else
    ghc_build="${build_triple%%-*}-unknown-linux-gnu"
    ghc_target="${triple%%-*}-unknown-linux-gnu"
    target_cflags="--sysroot=${BUILD_PREFIX}/${triple}/sysroot"
    extra_cflags="-Wno-strict-prototypes ${target_cflags}"
    extra_link="${target_cflags}"
    extra_ld=""
    cross_args+=(--disable-numa)
    # The target glibc 2.17 has no statx
    export ac_cv_func_statx=no
    export ac_cv_have_decl_statx=no
    if [[ "${tgt_platform}" == "linux-riscv64" ]]; then
      # as the riscv64 lane: static libraries only, GNU as for the target code
      if [[ "${FLAVOUR}" != *no_dynamic_libs* ]]; then
        FLAVOUR="${FLAVOUR}+no_dynamic_libs"
        HADRIAN_FLAGS=("${HADRIAN_FLAGS[@]/--flavour=*/--flavour=${FLAVOUR}}")
      fi
      riscv64_gnu_as_opts
    fi
    tools="AR:ar AS:as CC:clang CXX:clang++ LD:ld NM:nm OBJDUMP:objdump RANLIB:ranlib"
  fi

  # configure's CC, LD, ... are the target's, not the activated host ones
  # shellcheck disable=SC2086
  export_target_tool_cache ${tools}
  for tool in ${tools}; do
    name="${tool%%:*}"
    cache="ac_cv_path_${name}"
    export "${name}=${!cache}"
    export "ac_cv_prog_${name}=${!cache}"
  done

  export CFLAGS="${target_cflags}"
  export CXXFLAGS="${target_cflags}"
  export CPPFLAGS=""
  export LDFLAGS="${target_cflags}"
}

# Which tools configure picked for stage0 (host) and stage1 (target)
cc_dump_target_tools() {
  local f
  for f in default.host.target default.target; do
    echo "build.sh: ${f} tools:"
    grep -E 'prgPath|arMkArchive|mergeObjsProgram' "${SRC_DIR}/hadrian/cfg/${f}" || true
  done
}

cc_patch_system_config() {
  patch_system_config_base
  if [[ "${target_platform}" == osx-* ]]; then
    perl -pi -e 's#(=\s+)(ar)$#$1llvm-$2#' "${system_config}"
    set_system_config system-ar "${AR_STAGE0}"
  fi
  patch_system_config_target_tools
  patch_default_host_target || return 1
  if [[ "${tgt_platform}" == linux-* ]]; then
    patch_default_target_ld_path || return 1
  fi
  if [[ "${tgt_platform}" == "linux-riscv64" ]]; then
    patch_default_target_triple
    patch_default_target_no_integrated_as
  fi
  # stage0 is the shipped host compiler: host flags and host libraries in PREFIX
  set_system_config conf-cc-args-stage0 "${stage0_cflags} ${host_cflags}"
  set_system_config conf-gcc-linker-args-stage0 "${stage0_cflags} ${host_ldflags}${host_link_extra:+ ${host_link_extra}}"
  set_system_config conf-ld-linker-args-stage0 "-L${PREFIX}/lib -rpath ${PREFIX}/lib${host_ld_extra:+ ${host_ld_extra}}"
  patch_system_config_finish
}

# The stage0 programs (host arch) are copied to stage1; only the target libraries are built
cc_build_stage1() {
  build_rts_headers
  hadrian_run hadrian-stage1-programs \
    stage1:exe:ghc-bin stage1:exe:ghc-pkg stage1:exe:hsc2hs stage1:exe:hp2ps stage1:exe:unlit
  update_settings "${SRC_DIR}"/_build/stage0/lib/settings
  build_stage1_lib_ghc
  update_settings "${SRC_DIR}"/_build/stage0/lib/settings
  build_extra_libs_dyn stage1 --freeze1
  hadrian_run hadrian-binary-dist binary-dist --freeze1
}

# ghc_target is dotless here, so the installed names are not mangled and
# fix_bindist_wrapper_targets is not needed
cc_install_bindist() {
  cross_install_bindist "${cc_root}"
}

# Root layout: <root>/bin/ (bindist wrappers), <root>/lib/ghc-<version>/ (libdir)
cc_finalize_layout() {
  cc_libdir="${cc_root}/lib/ghc-${PKG_VERSION}"
  # The bindist installs its libdir as lib/<target>-ghc-V; move it to lib/ghc-V as for the
  # standalone cross lanes. The osx iconv shim already created lib/ghc-V: merge it in first,
  # and leave a symlink under the bindist name for the wrappers' hardcoded exedir.
  local bd_libdir="${cc_root}/lib/${ghc_target}-ghc-${PKG_VERSION}"
  if [[ -d "${bd_libdir}" && ! -L "${bd_libdir}" ]]; then
    if [[ -d "${cc_libdir}" ]]; then
      cp -a "${cc_libdir}/." "${bd_libdir}/"
      rm -rf "${cc_libdir}"
    fi
    mv "${bd_libdir}" "${cc_libdir}"
    ln -s "ghc-${PKG_VERSION}" "${bd_libdir}"
  fi
  if [[ ! -d "${cc_libdir}/bin"|| ! -d "${cc_libdir}/lib" ]]; then
    echo "build.sh: missing ${cc_libdir}"
    ls -la "${cc_root}" "${cc_root}/lib" "${cc_root}/bin" || true
    find "${cc_root}" -maxdepth 4 -name settings -path '*lib*' 2>/dev/null || true
    return 1
  fi

  # The unprefixed wrapper and settings names (ghc, unlit) resolve inside the libdir only
  local dir prog name
  for dir in "${cc_libdir}/bin" "${cc_libdir}/lib/bin"; do
    [[ -d "${dir}" ]] || continue
    for prog in "${dir}/${ghc_target}-"*; do
      [[ -e "${prog}" ]] || continue
      name="${prog##*/}"
      [[ -e "${dir}/${name#"${ghc_target}"-}" ]] || ln -s "${name}" "${dir}/${name#"${ghc_target}"-}"
    done
  done

  cc_link_wrappers
  cc_finalize_settings
  if [[ "${target_platform}" == osx-* ]]; then
    cc_fix_iconv_compat_refs
  fi
  cc_finalize_package_db
}

# The shipped host-arch binaries were linked by the bootstrap ghc, whose load commands
# name its own libiconv_compat shim by absolute path: repoint them at the shim in
# <root>/lib/ghc-<version>/lib through an @loader_path-relative rpath, then re-sign ad hoc
cc_fix_iconv_compat_refs() {
  local otool="" int="" cand
  for cand in "${build_triple}-otool" otool; do
    if command -v "${cand}" >/dev/null 2>&1; then otool="${cand}"; break; fi
  done
  for cand in "${build_triple}-install_name_tool" install_name_tool; do
    if command -v "${cand}" >/dev/null 2>&1; then int="${cand}"; break; fi
  done
  if [[ -z "${otool}" ]]; then
    echo "build.sh: otool not found (tried ${build_triple}-otool, otool)"
    return 1
  fi
  if [[ -z "${int}" ]]; then
    echo "build.sh: install_name_tool not found (tried ${build_triple}-install_name_tool, install_name_tool)"
    return 1
  fi
  local shimdir="${cc_libdir#"${PREFIX}"/}/lib"
  local main_ghc="${cc_libdir}/bin/${ghc_target}-ghc-${PKG_VERSION}"
  local file dir rel ups old ref count=0 remaining=0

  echo "build.sh: iconv_compat refs before:"
  "${otool}" -L "${main_ghc}" || true
  "${otool}" -l "${main_ghc}" | grep -A2 LC_RPATH || true

  while IFS= read -r file; do
    case "${file##*/}" in libiconv_compat.dylib | *.a) continue ;; esac
    "${otool}" -L "${file}" >/dev/null 2>&1 || continue
    old=$("${otool}" -L "${file}" | awk 'NR>1 && /libiconv_compat/ &&$1 !~ /^@rpath\// {print $1}')
    [[ -n "${old}" ]] || continue
    dir="${file%/*}"
    rel="${dir#"${PREFIX}"/}"
    ups=$(printf '%s' "${rel}" | awk -F/ '{s=""; for (i = 1; i <= NF; i++) s = s "../"; printf "%s", s}')
    while IFS= read -r ref; do
      "${int}" -change "${ref}" "@rpath/libiconv_compat.dylib" "${file}"
    done <<< "${old}"
    if ! "${otool}" -l "${file}" | grep -qF "@loader_path/${ups}${shimdir}"; then
      if ! "${int}" -add_rpath "@loader_path/${ups}${shimdir}" "${file}"; then
        echo "build.sh: add_rpath failed for ${file}"
        return 1
      fi
    fi
    if command -v codesign >/dev/null 2>&1; then
      codesign -f -s - "${file}"
    fi
    count=$((count + 1))
  done < <(find "${cc_root}/bin" "${cc_libdir}" -type f)

  echo "build.sh: iconv_compat refs after:"
  "${otool}" -L "${main_ghc}" || true
  "${otool}" -l "${main_ghc}" | grep -A2 LC_RPATH || true
  echo "build.sh: rewrote ${count} files"

  if [[ "${count}" -eq 0 ]]; then
    while IFS= read -r file; do
      case "${file##*/}" in libiconv_compat.dylib | *.a) continue ;; esac
      if "${otool}" -L "${file}" 2>/dev/null | tail -n +2 | grep 'libiconv_compat' | grep -qv '@rpath/'; then
        echo "build.sh: still has absolute libiconv_compat ref: ${file}"
        remaining=$((remaining + 1))
      fi
    done < <(find "${cc_root}/bin" "${cc_libdir}" -type f)
    if [[ "${remaining}" -ne 0 ]]; then
      return 1
    fi
  fi
}

# Expose the compiler as bin/<triplet>-<name> -> ../lib/ghc-cross-compilers/<triplet>/bin/<real>.
# Stage1 has no interpreter: no ghci/runghc names, and never a plain ghc on PATH.
cc_link_wrappers() {
  local bindir="${cc_root}/bin" wrapper name real cand
  # The bindist Makefile writes "./" into the wrapper paths
  for wrapper in "${bindir}"/*; do
    if [[ ! -L "${wrapper}" ]] && grep -q '^exeprog=' "${wrapper}"; then
      perl -pi -e 's#^(exeprog=")\./#$1#; s#(/bin/)\./#$1#' "${wrapper}"
    fi
  done
  rm -f "${bindir}/ghci" "${bindir}/ghci-${PKG_VERSION}" \
    "${bindir}/${ghc_target}-ghci" "${bindir}/${ghc_target}-ghci-${PKG_VERSION}"

  mkdir -p "${PREFIX}/bin"
  for name in ghc ghc-pkg hsc2hs hp2ps "ghc-${PKG_VERSION}" "ghc-pkg-${PKG_VERSION}"; do
    real=""
    # Versioned names fall back to the unversioned program
    for cand in "${ghc_target}-${name}" "${name}" \
        "${ghc_target}-${name%-"${PKG_VERSION}"}" "${name%-"${PKG_VERSION}"}"; do
      if [[ -e "${bindir}/${cand}" ]]; then
        real="${cand}"
        break
      fi
    done
    cc_require_file "${bindir}/${real:-${ghc_target}-${name}}"
    ln -sfn "../lib/ghc-cross-compilers/${triple}/bin/${real}" "${PREFIX}/bin/${triple}-${name}"
  done
}

# Fail with a listing of the install bin dirs when an expected file (or symlink) is missing
cc_require_file() {
  [[ -e "$1" || -L "$1" ]] && return 0
  echo "build.sh: expected file missing: $1"
  ls -la "${cc_root}/bin" "${cc_libdir}/bin" || true
  exit 1
}

# The bindist settings name the build machine's tools; point them at the target ones and
# drop every build-time path (the compiler and sysroot come from the target packages)
cc_finalize_settings() {
  local settings_file="${cc_libdir}/lib/settings"
  perl -pi -e "s#${build_triple}-#${triple}-#g" "${settings_file}"
  if [[ "${tgt_platform}" == "linux-riscv64" ]]; then
    # clang drives the link with --target=riscv64-unknown-linux: name the prefixed ld
    # (<root>/lib/ghc-V/lib -> PREFIX is six levels up) and the conda triple, as the lane
    append_setting "C compiler link flags" "--ld-path="'$topdir'"/../../../../../../bin/${triple}-ld" "${settings_file}"
    perl -pi -e 's#--target=riscv64-unknown-linux(-gnu)?\b#--target=riscv64-conda-linux-gnu#g' "${settings_file}"
  fi
  use_conda_tools "${settings_file}"
  if [[ "${target_platform}" == osx-* ]]; then
    use_osx_settings_tools "${settings_file}"
  fi
  perl -pi -e "s#(${BUILD_PREFIX}|${PREFIX})/(bin|lib)/##g" "${settings_file}"
  perl -pi -e 's#\s?-Wno-unused-command-line-argument##g' "${settings_file}"
  if grep -qF -e "${BUILD_PREFIX}" -e "${PREFIX}" "${settings_file}"; then
    echo "build.sh: build-time path left in ${settings_file}"
    return 1
  fi
}

# The stage1 ghc-pkg is a host binary, so it recaches at build time; the db uses
# ${pkgroot}-relative paths, so the cache stays valid after relocation
cc_finalize_package_db() {
  "${PREFIX}/bin/${triple}-ghc-pkg" recache
}

# activate.d/deactivate.d/ghc-cross-<triplet>.sh: recache, and CONDA_GHC_HOST when a
# cross build targets this compiler's platform
# Usage: cc_install_activation <cross target platform>
cc_install_activation() {
  local d
  for d in activate deactivate; do
    mkdir -p "${PREFIX}/etc/conda/${d}.d"
    sed -e "s#@CC_TRIPLET@#${triple}#g" -e "s#@CC_TARGET_PLATFORM@#$1#g" \
      "${RECIPE_DIR}/cross-${d}.sh" > "${PREFIX}/etc/conda/${d}.d/ghc-cross-${triple}.sh"
  done
}

# ---------------------------------------------------------------------------
# WIN-64 (MinGW-w64 UCRT under MSYS2 bash): only these functions and the
# `! is_unix` branches above are specific to the win-64 lane.
# Under rattler-build, PREFIX/BUILD_PREFIX/SRC_DIR/RECIPE_DIR arrive as
# drive-letter paths. After mingw_env, the plain names hold the MSYS form (/c/...,
# for bash only) and the *_M names the mixed form (C:/..., for every native tool,
# since MSYS2_ARG_CONV_EXCL=* disables argument path conversion).
# ---------------------------------------------------------------------------

mingw_env() {
  export MSYSTEM=MINGW64
  export MSYS2_PATH_TYPE=inherit
  export MSYS2_ARG_CONV_EXCL='*'
  export CHERE_INVOKING=1

  # The real environment values must be drive-letter paths, never %VAR% placeholders
  local v
  for v in PREFIX BUILD_PREFIX SRC_DIR RECIPE_DIR; do
    case "${!v}" in
      *%*) echo "ERROR: ${v}='${!v}' holds an unexpanded placeholder" >&2; exit 1 ;;
    esac
  done

  PREFIX_M="$(cygpath -m "${PREFIX}")"
  BUILD_PREFIX_M="$(cygpath -m "${BUILD_PREFIX}")"
  SRC_DIR_M="$(cygpath -m "${SRC_DIR}")"
  RECIPE_DIR_M="$(cygpath -m "${RECIPE_DIR}")"
  PREFIX="$(cygpath -u "${PREFIX}")"
  BUILD_PREFIX="$(cygpath -u "${BUILD_PREFIX}")"
  SRC_DIR="$(cygpath -u "${SRC_DIR}")"
  RECIPE_DIR="$(cygpath -u "${RECIPE_DIR}")"

  TOOLBIN="${BUILD_PREFIX_M}/Library/bin"
  TOOLBIN_U="${BUILD_PREFIX}/Library/bin"
  STUBS_LIB_DIR="${BUILD_PREFIX_M}/Library/lib"
  MINGW_SYSROOT="${BUILD_PREFIX_M}/Library/x86_64-w64-mingw32/sysroot/usr/lib"

  cd "${SRC_DIR}"

  # Clean PATH: conda's PATH may carry unexpanded %BUILD_PREFIX% placeholders.
  # Library/usr/bin holds the MSYS2 tools (m2-coreutils, m2-bash, ...).
  export PATH="${BOOTSTRAP_BINDIR:+$(cygpath -u "${BOOTSTRAP_BINDIR}"):}${BUILD_PREFIX}/Library/bin:${BUILD_PREFIX}/Library/usr/bin:${BUILD_PREFIX}/bin:/c/Windows/System32:/c/Windows"

  export CABAL="${BUILD_PREFIX_M}/bin/cabal"
  export CABAL_DIR
  CABAL_DIR="$(cygpath -w "${SRC_DIR}/.cabal")"
  PYTHON_M="${BUILD_PREFIX_M}/python.exe"
  export LIBRARY_PATH="${BUILD_PREFIX_M}/Library/lib${LIBRARY_PATH:+;}${LIBRARY_PATH:-}"

  # GCC toolchain matches the bootstrap GHC
  export CC="x86_64-w64-mingw32-gcc"
  export CXX="x86_64-w64-mingw32-g++"
  export CPP="x86_64-w64-mingw32-cpp"
  export LD="${TOOLBIN}/x86_64-w64-mingw32-ld.exe"
  export AR="${TOOLBIN}/x86_64-w64-mingw32-ar.exe"
  export RANLIB="${TOOLBIN}/x86_64-w64-mingw32-ranlib.exe"

  # Expand conda variables in the flags (a backslash path would turn \b into a backspace)
  for v in CFLAGS CXXFLAGS LDFLAGS; do
    export "${v}=$(printf '%s' "${!v:-}" | perl -pe "s|%BUILD_PREFIX%|${BUILD_PREFIX_M}|g; s|%PREFIX%|${PREFIX_M}|g; s|%SRC_DIR%|${SRC_DIR_M}|g")"
  done

  # Drop flags that do not work with MinGW (lld is MSVC mode here, use bfd)
  for v in CFLAGS CXXFLAGS LDFLAGS; do
    export "${v}=$(printf '%s' "${!v}" | perl -pe 's/-nostdlib//g; s/-fuse-ld=lld/-fuse-ld=bfd/g; s/-Wl,-defaultlib:[^ ]*//g; s/-fstack-protector-strong//g; s/-fms-runtime-lib=dll//g; s/-fdebug-prefix-map=[^ ]*//g; s/-isystem [^ ]*//g')"
  done

  export CFLAGS="-I${BUILD_PREFIX_M}/Library/include ${CFLAGS}"
  export CXXFLAGS="-I${BUILD_PREFIX_M}/Library/include ${CXXFLAGS}"
  export LDFLAGS="-L${BUILD_PREFIX_M}/Library/lib ${LDFLAGS}"

  # Windows shell-folder variables: cabal.exe (getAppUserDataDirectory) needs real
  # Windows-form values. Keep what the runner provides, default otherwise.
  export LC_ALL=C LANG=C
  HOME_U="${SRC_DIR}/.home"
  mkdir -p "${HOME_U}/AppData/Roaming" "${HOME_U}/AppData/Local/Temp"
  export HOME="${HOME_U}"
  export USERPROFILE
  USERPROFILE="$(cygpath -w "${HOME_U}")"
  export APPDATA
  APPDATA="$(cygpath -w "${APPDATA:-${HOME_U}/AppData/Roaming}")"
  export LOCALAPPDATA
  LOCALAPPDATA="$(cygpath -w "${LOCALAPPDATA:-${HOME_U}/AppData/Local}")"
  export SYSTEMROOT="${SYSTEMROOT:-C:\\Windows}"
  export WINDIR="${WINDIR:-${SYSTEMROOT}}"
  export TEMP
  TEMP="$(cygpath -w "${TEMP:-${HOME_U}/AppData/Local/Temp}")"
  export TMP="${TEMP}"
  export TMPDIR="${TEMP}"
  mkdir -p "$(cygpath -u "${APPDATA}")" "$(cygpath -u "${LOCALAPPDATA}")" "$(cygpath -u "${TEMP}")"

  # autoconf looks for m4 in bin
  mkdir -p "${BUILD_PREFIX}/bin"
  cp "${BUILD_PREFIX}/Library/usr/bin/m4.exe" "${BUILD_PREFIX}/bin/" 2>/dev/null || true

  rm -rf "${SRC_DIR}/.cabal" "${HOME}/.cabal"
}

# Stub libraries (chkstk_ms, mingw32_stubs, iob_compat) and the windres wrapper
mingw_build_stub_libs() {
  # ___chkstk_ms stub library
  ${CC} -c "${RECIPE_DIR_M}/support/chkstk_ms.c" -o "${SRC_DIR_M}/chkstk_ms.o"
  ${AR} rcs "${STUBS_LIB_DIR}/libchkstk_ms.a" "${SRC_DIR_M}/chkstk_ms.o"

  # UCRT timezone symbols (__imp__timezone/__imp__tzname) needed by the bootstrap time package
  ${CC} -c "${RECIPE_DIR_M}/support/mingw32_stubs.c" -o "${SRC_DIR_M}/mingw32_stubs.o"
  ${AR} rcs "${STUBS_LIB_DIR}/libmingw32_stubs.a" "${SRC_DIR_M}/mingw32_stubs.o"

  # __iob_func for the ghc link (separate lib: bootstrap libcrt_compat defines it too)
  ${CC} -c "${RECIPE_DIR_M}/support/iob_compat.c" -o "${SRC_DIR_M}/iob_compat.o"
  ${AR} rcs "${STUBS_LIB_DIR}/libiob_compat.a" "${SRC_DIR_M}/iob_compat.o"
  export LDFLAGS="${LDFLAGS} -lchkstk_ms"

  # windres wrapper
  cp "${RECIPE_DIR}/support/windres.bat" "${TOOLBIN_U}/"
}

# Point the bootstrap ghc's tool commands at absolute mixed-form conda MinGW paths:
# hadrian resolves them with LookupInPath and the conda ghc settings carry bare names.
mingw_bootstrap_settings() {
  if [[ ! -f "${BOOTSTRAP_SETTINGS}" ]]; then
    echo "build.sh: ERROR: bootstrap settings file not found: ${BOOTSTRAP_SETTINGS}" >&2
    exit 1
  fi
  # native Windows perl cannot open MSYS paths (/c/...); pass a mixed path
  local settings_file_m
  settings_file_m="$(cygpath -m "${BOOTSTRAP_SETTINGS}")"
  perl -pi -e "s#(C compiler command\", \")[^\"]*#\$1${TOOLBIN}/x86_64-w64-mingw32-gcc.exe#" "${settings_file_m}"
  perl -pi -e "s#(Haskell CPP command\", \")[^\"]*#\$1${TOOLBIN}/x86_64-w64-mingw32-gcc.exe#" "${settings_file_m}"
  perl -pi -e "s#(C\+\+ compiler command\", \")[^\"]*#\$1${TOOLBIN}/x86_64-w64-mingw32-g++.exe#" "${settings_file_m}"
  perl -pi -e "s#(ld command\", \")[^\"]*#\$1${TOOLBIN}/x86_64-w64-mingw32-ld.exe#" "${settings_file_m}"
  perl -pi -e "s#(Merge objects command\", \")[^\"]*#\$1${TOOLBIN}/x86_64-w64-mingw32-ld.exe#" "${settings_file_m}"
  perl -pi -e "s#(ar command\", \")[^\"]*#\$1${TOOLBIN}/x86_64-w64-mingw32-ar.exe#" "${settings_file_m}"
  perl -pi -e "s#(ranlib command\", \")[^\"]*#\$1${TOOLBIN}/x86_64-w64-mingw32-ranlib.exe#" "${settings_file_m}"
  perl -pi -e "s#(dllwrap command\", \")[^\"]*#\$1false#" "${settings_file_m}"
  perl -pi -e "s#(windres command\", \")[^\"]*#\$1${TOOLBIN}/windres.bat#" "${settings_file_m}"
  # the 9.10 settings also carry stale absolute build paths in the CPP commands
  perl -pi -e "s#(\"CPP command\", \")[^\"]*#\$1${TOOLBIN}/x86_64-w64-mingw32-gcc.exe#" "${settings_file_m}"
  perl -pi -e "s#(\"JavaScript CPP command\", \")[^\"]*#\$1${TOOLBIN}/x86_64-w64-mingw32-gcc.exe#" "${settings_file_m}"
  perl -pi -e "s#(\"C-- CPP command\", \")[^\"]*#\$1${TOOLBIN}/x86_64-w64-mingw32-gcc.exe#" "${settings_file_m}"
  grep -E 'command' "${BOOTSTRAP_SETTINGS}" >&2
  if ! grep -qF "\"C compiler command\", \"${TOOLBIN}/x86_64-w64-mingw32-gcc.exe\"" "${BOOTSTRAP_SETTINGS}"; then
    echo "build.sh: ERROR: failed to rewrite the tool commands in ${BOOTSTRAP_SETTINGS}" >&2
    exit 1
  fi
  # safety sweep: no value may keep a foreign build path
  local stale cur_id=""
  if [[ "${BUILD_PREFIX:-${PREFIX:-${SRC_DIR:-}}}" =~ rattler-build_ghc_([0-9]+) ]]; then
    cur_id="${BASH_REMATCH[1]}"
  fi
  if [[ -z "${cur_id}" ]]; then
    echo "build.sh: WARNING: cannot derive current build id, skipping stale path sweep" >&2
    return 0
  fi
  stale="$(grep -n -o -E 'rattler-build_ghc_[0-9]+' "${BOOTSTRAP_SETTINGS}" | grep -v -F "rattler-build_ghc_${cur_id}" || true)"
  if [[ -n "${stale}" ]]; then
    grep -n -E 'rattler-build_ghc_[0-9]+' "${BOOTSTRAP_SETTINGS}" | grep -v -F "rattler-build_ghc_${cur_id}" >&2 || true
    echo "build.sh: ERROR: stale build paths remain in ${BOOTSTRAP_SETTINGS}" >&2
    exit 1
  fi
  true
}

# Hadrian is linked against the bootstrap time package: pass the stubs explicitly.
# -j1: parallel ghc-pkg updates race on package.cache.
mingw_hadrian() {
  local attempt hadrian_bin
  for attempt in 1 2 3; do
    (cd "${SRC_DIR}/hadrian" && "${CABAL}" v2-build -j1 \
      --ghc-options="-optl-L${STUBS_LIB_DIR} -optl-lmingw32_stubs" hadrian) && break
    if [ "${attempt}" -lt 3 ]; then
      echo "cabal v2-build hadrian failed (attempt ${attempt}), retrying in 10s"
      rm -rf "${SRC_DIR}/hadrian/dist-newstyle/tmp" || true
      sleep 10
    else
      exit 1
    fi
  done
  hadrian_bin=$(find "${SRC_DIR}/hadrian/dist-newstyle" -name hadrian.exe -type f | head -1)
  test -f "${hadrian_bin}"
  hadrian=("${hadrian_bin}" "-j${hadrian_jobs}" --directory "${SRC_DIR_M}")
}

# Runs under run_and_log: a failure shows the config.log tail in the logged output
mingw_configure() {
  export ac_cv_lib_ffi_ffi_call=yes
  export ac_cv_use_system_libffi=yes
  export UseSystemMingw=YES
  export WindowsToolchainAutoconf=NO
  export WINDOWS_TOOLCHAIN_AUTOCONF=no
  export UseSystemFfi=YES
  export CXX_STD_LIB_LIBS="stdc++"

  # configure reads these from the environment, not from the bootstrap settings
  local t
  for t in ADDR2LINE:addr2line AS:as CXXFILT:c++filt ELFEDIT:elfedit GPROF:gprof NM:nm OBJCOPY:objcopy OBJDUMP:objdump READELF:readelf SIZE:size STRINGS:strings STRIP:strip; do
    export "${t%%:*}=${TOOLBIN}/x86_64-w64-mingw32-${t##*:}.exe"
  done
  export ac_cv_prog_CC="${TOOLBIN}/x86_64-w64-mingw32-gcc.exe"
  export ac_cv_prog_CXX="${CXX}"
  export ac_cv_prog_CPP="${CPP}"
  export ac_cv_prog_AR="${AR}"
  export ac_cv_prog_LD="${LD}"
  export ac_cv_prog_NM="${NM}"
  export ac_cv_prog_RANLIB="${RANLIB}"
  export ac_cv_prog_STRIP="${STRIP}"
  export ac_cv_prog_OBJDUMP="${OBJDUMP}"
  export ac_cv_path_CC="${TOOLBIN}/x86_64-w64-mingw32-gcc.exe"
  export ac_cv_path_CXX="${TOOLBIN}/x86_64-w64-mingw32-g++.exe"
  export CC="${ac_cv_path_CC}" CXX="${ac_cv_path_CXX}"

  # Giving --with-js-cpp-flags skips FP_JSCPP_CMD_WITH_ARGS's probe, which fails on CRLF output
  ./configure \
    --prefix="${PREFIX_M}" \
    --enable-distro-toolchain \
    --with-js-cpp-flags="-E -CC -Wno-unicode -nostdinc" \
    --with-intree-gmp=no \
    --with-system-libffi=yes \
    --with-curses-includes="${PREFIX_M}/Library/include" \
    --with-curses-libraries="${PREFIX_M}/Library/lib" \
    --with-ffi-includes="${FFI_INC_M}" \
    --with-ffi-libraries="${FFI_LIB_M}" \
    --with-gmp-includes="${PREFIX_M}/Library/include" \
    --with-gmp-libraries="${PREFIX_M}/Library/lib" \
    --with-iconv-includes="${PREFIX_M}/Library/include" \
    --with-iconv-libraries="${PREFIX_M}/Library/lib" \
    || {
      echo "configure failed; config.log tail:" >&2
      tail -40 config.log >&2
      echo "config.log conftest.js context:" >&2
      grep -n -B2 -A25 'conftest.js' config.log >&2 || true
      echo "conftest.pp.js bytes:" >&2
      od -c conftest.pp.js 2>/dev/null | head -20 >&2 || true
      return 1
    }
}

# Hadrian system.config, and the per-target stage1 link opts (S1_LINK, passed to
# every hadrian call by hadrian_run)
mingw_system_config() {
  local config_file="${SRC_DIR_M}/hadrian/cfg/system.config" d s1_optl
  perl -pi -e "s#(^python\\s*=).*#\$1 ${PYTHON_M}#" "${config_file}"
  perl -pi -e "s#%PREFIX%#${PREFIX_M}#g; s#%BUILD_PREFIX%#${BUILD_PREFIX_M}#g; s#%SRC_DIR%#${SRC_DIR_M}#g" "${config_file}"
  # Cabal mangles absolute /c/... paths into relative ones; use C:/...
  perl -pi -e 's#^([a-z-]+dir)\s*=\s*/c/#$1 = C:/#g' "${config_file}"
  perl -pi -e 's#^use-system-mingw\s*=\s*.*$#use-system-mingw = YES#' "${config_file}"
  # hadrian copies inplace/mingw into _build on this platform; conda supplies the real toolchain
  for d in include lib bin share; do
    mkdir -p "${SRC_DIR}/inplace/mingw/${d}"
    : > "${SRC_DIR}/inplace/mingw/${d}/__placeholder__"
  done
  perl -pi -e 's#^windows-toolchain-autoconf\s*=\s*.*$#windows-toolchain-autoconf = NO#' "${config_file}"
  perl -pi -e 's#^use-system-ffi\s*=\s*.*$#use-system-ffi = YES#' "${config_file}"
  perl -pi -e 's#^intree-gmp\s*=\s*.*#intree-gmp = NO#' "${config_file}"
  # Hadrian regenerates every settings file from this input: set windres here
  if grep -q -i -E '^(settings-windres-command|windres)[[:space:]]*=' "${config_file}"; then
    perl -pi -e "s#^((?:settings-windres-command|windres)\\s*=\\s*).*#\${1}${TOOLBIN}/windres.bat#" "${config_file}"
  else
    echo "WARNING: no windres key found in ${config_file}"
  fi
  # GHC 9.10: windres lives in tgtWindres of the generated target files, not system.config
  local tgt_file tgt_windres="${TOOLBIN}/windres.bat"
  for tgt_file in "${SRC_DIR_M}/hadrian/cfg/default.target" "${SRC_DIR_M}/hadrian/cfg/default.host.target"; do
    [[ -f "${tgt_file}" ]] || continue
    echo "tgtWindres before (${tgt_file}):"
    grep -n 'tgtWindres' "${tgt_file}" || true
    TGT_WINDRES="${tgt_windres}" perl -0pi -e 's/(tgtWindres\s*=\s*Just\s*\(\s*Program\s*\{\s*prgPath\s*=\s*")[^"]*(")/$1$ENV{TGT_WINDRES}$2/g; s/(tgtWindres\s*=\s*)Nothing/$1Just (Program {prgPath = "$ENV{TGT_WINDRES}", prgFlags = []})/g' "${tgt_file}" || true
    echo "tgtWindres after (${tgt_file}):"
    grep -n 'tgtWindres' "${tgt_file}" || true
  done

  s1_optl="-optl-Wl,--enable-auto-import -optl-Wl,--disable-dynamicbase -optl-Wl,--disable-high-entropy-va -optl-Wl,--image-base=0x10000 -optl-L${STUBS_LIB_DIR} -optl-lmingw32_stubs -optl-liob_compat"
  S1_LINK=(
    "stage1.ghc-bin.ghc.link.opts += ${s1_optl}"
    "stage1.ghc-pkg.ghc.link.opts += ${s1_optl}"
    "stage1.hsc2hs.ghc.link.opts += ${s1_optl}"
    # binary-dist-dir links the remaining stage1 programs; they need the same image-base/iob_compat flags
    "stage1.runghc.ghc.link.opts += ${s1_optl}"
    "stage1.hpc-bin.ghc.link.opts += ${s1_optl}"
    "stage1.hp2ps.ghc.link.opts += ${s1_optl}"
    "stage1.ghci-wrapper.ghc.link.opts += ${s1_optl}"
    "stage1.haddock.ghc.link.opts += ${s1_optl}"
    "stage1.iserv.ghc.link.opts += ${s1_optl}"
    "stage1.*.ghc.link.opts += ${s1_optl}"
  )
  mingw_ffi_static_setup "${config_file}"
}

# Static libffi from the in-tree tarball (runs under run_and_log)
mingw_ffi_tarball_build() {
  local bdir="$1" inst_m="$2"
  # subshell: the cd must not leak, GHC's ./configure runs from SRC_DIR afterwards
  (
    cd "${bdir}" || exit 1
    ./configure --host=x86_64-w64-mingw32 --disable-shared --enable-static \
      --prefix="${inst_m}" CC="${TOOLBIN}/x86_64-w64-mingw32-gcc.exe" CFLAGS=-O2 LDFLAGS= \
      || { echo "libffi configure failed; config.log tail:"; tail -40 config.log; exit 1; }
    make -j4 && make install
  )
}

# With the conda ffi DLL (loaded above 4GB), perf code holds 32-bit references to ffi_type_*
# and ghc.exe dies with "32 bit pseudo relocation out of range". Build a static libffi from
# the in-tree tarball instead. Sets FFI_INC_M (include dir) and FFI_LIB_M (a dir holding only
# libffi.a), both read by mingw_configure; must run before it. Copies the libffi LICENSE to
# LICENSE.libffi (listed in about.license_file).
mingw_ffi_static_build() {
  local tb="" d bdir inst sdir
  for d in "${SRC_DIR}"/libffi-tarballs/libffi-*.tar.gz; do
    if [[ -f "${d}" ]]; then tb="${d}"; break; fi
  done
  [[ -n "${tb}" ]] || { echo "build.sh: ERROR: no libffi tarball in ${SRC_DIR}/libffi-tarballs" >&2; exit 1; }
  bdir="${SRC_DIR}/_ffi_build"
  inst="${SRC_DIR}/_ffi_inst"
  sdir="${SRC_DIR}/_static_ffi"
  rm -rf "${bdir}" "${inst}" "${sdir}"
  mkdir -p "${bdir}" "${inst}" "${sdir}"
  # no gzip in the build env
  "${PYTHON_M}" -c "import sys,tarfile; tarfile.open(sys.argv[1]).extractall(sys.argv[2])" \
    "$(cygpath -m "${tb}")" "$(cygpath -m "${bdir}")" || exit 1
  d=$(find "${bdir}" -maxdepth 1 -type d -name 'libffi-*' | head -1)
  [[ -n "${d}" ]] || { echo "build.sh: ERROR: libffi tarball has no libffi-* dir" >&2; exit 1; }
  cp "${d}/LICENSE" "${SRC_DIR}/LICENSE.libffi" || exit 1
  run_and_log ffi-static mingw_ffi_tarball_build "${d}" "$(cygpath -m "${inst}")" || exit 1
  [[ -f "${inst}/lib/libffi.a" && -f "${inst}/include/ffi.h" ]] || { echo "build.sh: ERROR: libffi build produced no libffi.a/ffi.h" >&2; exit 1; }
  cp -f "${inst}/lib/libffi.a" "${sdir}/libffi.a"
  FFI_INC_M="$(cygpath -m "${inst}/include")"
  FFI_LIB_M="$(cygpath -m "${sdir}")"
}

# The static libffi.a dir goes first on every link and into ffi-lib-dir, and the headers must
# not say dllimport. Runs after ./configure created system.config.
# Usage: mingw_ffi_static_setup <system.config, mixed form>
mingw_ffi_static_setup() {
  local config_file="$1"
  [ -f "${config_file}" ] || { echo "build.sh: ERROR: ${config_file} missing" >&2; exit 1; }
  perl -pi -e "s#^(ffi-lib-dir[ \\t]*=[ \\t]*).*\$#\${1}${FFI_LIB_M}#" "${config_file}"
  perl -pi -e "s#^(ffi-include-dir[ \\t]*=[ \\t]*).*\$#\${1}${FFI_INC_M}#" "${config_file}"
  mingw_ffi_implibs_hide
  S1_LINK+=(
    "stage0.*.ghc.link.opts += -optl-L${FFI_LIB_M}"
    "stage1.*.ghc.link.opts += -optl-L${FFI_LIB_M}"
    "stage2.*.ghc.link.opts += -optl-L${FFI_LIB_M}"
  )
  export CFLAGS="${CFLAGS:-} -DFFI_STATIC_BUILD"
  export CPPFLAGS="${CPPFLAGS:-} -DFFI_STATIC_BUILD"
}

# The conda ffi import libs sit in -L dirs searched before _static_ffi, so GNU ld resolves
# -lffi to ffi-8.dll. Move them aside until the last hadrian link is done and put the static
# libffi.a in their place: bootstrap ghc links (stageBoot) get no -L for _static_ffi.
mingw_ffi_implibs_hide() {
  local d f
  FFI_STATIC_COPIES=()
  for d in "${BUILD_PREFIX}/Library/lib" "${PREFIX}/Library/lib"; do
    for f in ffi.lib libffi.lib ffi.dll.a libffi.dll.a libffi.a; do
      [[ -f "${d}/${f}" ]] || continue
      mv -f "${d}/${f}" "${d}/${f}.bak"
    done
    cp -f "${SRC_DIR}/_static_ffi/libffi.a" "${d}/libffi.a"
    FFI_STATIC_COPIES+=("${d}/libffi.a")
  done
}

# Remove our libffi.a copies (never packaged), then put the original libs back
mingw_ffi_implibs_restore() {
  local d f
  rm -f "${FFI_STATIC_COPIES[@]}"
  for d in "${BUILD_PREFIX}/Library/lib" "${PREFIX}/Library/lib"; do
    for f in ffi.lib libffi.lib ffi.dll.a libffi.dll.a libffi.a; do
      [[ -f "${d}/${f}.bak" ]] || continue
      mv -f "${d}/${f}.bak" "${d}/${f}"
    done
  done
}

# Fail early: the stage2 ghc must run and must not import an ffi DLL. Usage: <ghc.exe>
mingw_check_static_ffi() {
  local exe="$1"
  "${exe}" --version
  if "${TOOLBIN}/x86_64-w64-mingw32-objdump.exe" -p "$(cygpath -m "${exe}")" | grep 'DLL Name:' | grep -i -q ffi; then
    echo "build.sh: ERROR: ${exe} imports an ffi DLL" >&2
    exit 1
  fi
}

# stage0 settings now exist: add include paths for ffi.h, gmp.h, ... before building libraries
mingw_stage0_settings() {
  local stage0_settings="${SRC_DIR_M}/_build/stage0/lib/settings"
  perl -pi -e "s#(C compiler flags\", \")([^\"]*)(\")#\$1\$2 -I${PREFIX_M}/Library/include -I${BUILD_PREFIX_M}/Library/include\$3#" "${stage0_settings}"
  perl -pi -e "s#(C\+\+ compiler flags\", \")([^\"]*)(\")#\$1\$2 -I${PREFIX_M}/Library/include -I${BUILD_PREFIX_M}/Library/include\$3#" "${stage0_settings}"
  perl -pi -e "s#(windres command\", \")[^\"]*#\$1${TOOLBIN}/windres.bat#" "${stage0_settings}"
  mingw_diag_stage0_ghc "after stage0 settings edit"
}

# Diagnostics: can the stage0 ghc.exe start, and which DLLs does it import? Never fails the build.
# Usage: mingw_diag_stage0_ghc <label>
mingw_diag_stage0_ghc() {
  local exe="${SRC_DIR}/_build/stage0/bin/ghc.exe" rc=0 objdump_exe="${TOOLBIN}/x86_64-w64-mingw32-objdump.exe"
  echo "==== stage0 ghc.exe diagnostics (${1}): ${exe}"
  if [[ ! -f "${exe}" ]]; then
    echo "stage0 ghc.exe not found"
    return 0
  fi
  "${exe}" --version || rc=$?
  echo "stage0 ghc.exe --version rc=${rc}"
  if [[ -x "${objdump_exe}" ]]; then
    "${objdump_exe}" -p "$(cygpath -m "${exe}")" | grep 'DLL Name' || true
  elif command -v objdump > /dev/null 2>&1; then
    objdump -p "$(cygpath -m "${exe}")" | grep 'DLL Name' || true
  else
    echo "objdump not available"
  fi
  true
}

# Parallel package registration can race; hadrian is incremental, so retry.
# Native ghc-pkg.exe needs a Windows-form path (not /d/...).
mingw_build_stage1_lib() {
  local ghcpkg="${SRC_DIR}/_build/stage0/bin/ghc-pkg.exe" s1db attempt pkg
  s1db="$(cygpath -m "${SRC_DIR}/_build/stage1/lib/package.conf.d")"
  mingw_recache_stage1 "${ghcpkg}" "${s1db}"
  build_boot_libs_all_ways stage1
  for attempt in 1 2 3; do
    if [[ ${attempt} -gt 1 ]]; then export HADRIAN_JOBS=1; fi
    if hadrian_run "hadrian-stage1-lib-ghc-attempt${attempt}" stage1:lib:ghc; then
      unset HADRIAN_JOBS
      break
    fi
    unset HADRIAN_JOBS
    [[ ${attempt} -lt 3 ]] || exit 1
    echo "stage1:lib:ghc failed (attempt ${attempt}), recache and retry"
    if [[ ${attempt} -eq 1 ]]; then dump_boot_lib_state stage1; fi
    for pkg in exceptions process; do
      "${ghcpkg}" --package-db="${s1db}" list --simple-output "${pkg}" || true
    done
    mingw_recache_stage1 "${ghcpkg}" "${s1db}"
    sleep 5
  done
}

# Usage: mingw_recache_stage1 <ghc-pkg.exe> <stage1 package db, mixed form>
mingw_recache_stage1() {
  if [[ -x "$1" ]]; then
    "$1" recache --package-db="$2" || true
  fi
}

# Staggered stage2 libs (as in the 9.4.8 recipe), recaching the stage2 package db after
# each one: cabal-configure of stage2/compiler otherwise misses just-registered
# exceptions/process. The final stage2:lib:ghc call is retried with a recache.
mingw_build_stage2_lib() {
  local ghcpkg="${SRC_DIR}/_build/stage1/bin/ghc-pkg.exe" s2db lib attempt pkg gi_ver
  local -a final_confs
  [[ -x "${ghcpkg}" ]] || ghcpkg="${SRC_DIR}/_build/stage0/bin/ghc-pkg.exe"
  s2db="$(cygpath -m "${SRC_DIR}/_build/stage2/lib/package.conf.d")"
  hadrian_run hadrian-stage2-lib-rts stage2:lib:rts --freeze1 || echo "stage2:lib:rts failed (non-fatal)"
  mingw_recache_stage2 "${ghcpkg}" "${s2db}"
  for lib in ghc-prim ghc-bignum ghc-internal base template-haskell exceptions process ghci; do
    if ! hadrian_run "hadrian-stage2-lib-${lib}" "stage2:lib:${lib}" --freeze1; then
      echo "stage2:lib:${lib} failed; db state follows, recaching and retrying once"
      ls -la "${SRC_DIR}/_build/stage2/lib/package.conf.d" || true
      if [[ -d "${SRC_DIR}/_build/stage2/inplace/package.conf.d" ]]; then
        ls -la "${SRC_DIR}/_build/stage2/inplace/package.conf.d" || true
      fi
      "${ghcpkg}" --package-db="${s2db}" list --simple-output || true
      { "${ghcpkg}" --package-db="${s2db}" describe ghc-internal | head -n 40; } || true
      mingw_recache_stage2 "${ghcpkg}" "${s2db}"
      hadrian_run "hadrian-stage2-lib-${lib}-retry" "stage2:lib:${lib}" --freeze1
    fi
    mingw_recache_stage2 "${ghcpkg}" "${s2db}"
    if [[ "${lib}" == "ghc-internal" ]]; then
      # base resolves ghc-internal in the INPLACE db, which stage2:lib:ghc-internal
      # does not populate (it only writes the final conf); build that conf explicitly.
      final_confs=("${SRC_DIR}/_build/stage2/lib/package.conf.d/ghc-internal-"*"-inplace.conf")
      if [[ -f "${final_confs[0]}" ]]; then
        gi_ver="${final_confs[0]##*/ghc-internal-}"
        gi_ver="${gi_ver%-inplace.conf}"
        hadrian_run hadrian-stage2-conf-ghc-internal-inplace \
          "_build/stage2/inplace/package.conf.d/ghc-internal-${gi_ver}-inplace.conf" --freeze1 \
          || echo "WARNING: building the stage2 inplace ghc-internal conf failed (non-fatal)"
        mingw_recache_stage2 "${ghcpkg}" "${s2db}"
        ls "${SRC_DIR}/_build/stage2/inplace/package.conf.d" || true
      else
        echo "WARNING: no final ghc-internal conf found in stage2/lib/package.conf.d"
      fi
    fi
  done
  build_boot_libs_all_ways stage2 --freeze1
  for attempt in 1 2 3; do
    if [[ ${attempt} -gt 1 ]]; then export HADRIAN_JOBS=1; fi
    if hadrian_run "hadrian-stage2-lib-ghc-attempt${attempt}" stage2:lib:ghc --freeze1; then
      unset HADRIAN_JOBS
      break
    fi
    unset HADRIAN_JOBS
    [[ ${attempt} -lt 3 ]] || exit 1
    echo "stage2:lib:ghc failed (attempt ${attempt}), recache and retry"
    if [[ ${attempt} -eq 1 ]]; then dump_boot_lib_state stage2; fi
    for pkg in exceptions process; do
      "${ghcpkg}" --package-db="${s2db}" list --simple-output "${pkg}" || true
    done
    mingw_recache_stage2 "${ghcpkg}" "${s2db}"
    sleep 5
  done
}

# Usage: mingw_recache_stage2 <ghc-pkg.exe> <stage2 package db, mixed form>
mingw_recache_stage2() {
  mingw_recache_stage1 "$@"
}

# Link flags shared by the stage1 settings and the installed settings. Sets
# MINGW_LINK_FLAGS ("C compiler link flags" form) and MINGW_LD_FLAGS ("ld flags" form).
# Usage: mingw_link_flags "<-L dirs, space separated>" "<extra stub libs, e.g. iob_compat>"
mingw_link_flags() {
  local lib_dirs="$1" stub_libs="$2" lib dir gcc_l="" ld_l="" gcc_L="" ld_L=""
  for lib in ${stub_libs} moldname mingwex mingw32 chkstk_ms gcc ucrt kernel32 advapi32; do
    gcc_l="${gcc_l} -Xlinker -l${lib}"
    ld_l="${ld_l} -l${lib}"
  done
  for dir in ${lib_dirs}; do
    gcc_L="${gcc_L} -Xlinker -L${dir}"
    ld_L="${ld_L} -L${dir}"
  done
  MINGW_LINK_FLAGS="-Wl,--subsystem,console -Wl,--enable-auto-import -Wl,--disable-dynamicbase -Wl,--disable-high-entropy-va -Wl,--image-base=0x10000${gcc_L}${gcc_l}"
  MINGW_LD_FLAGS="--subsystem,console --enable-auto-import --disable-dynamicbase --disable-high-entropy-va --image-base=0x10000${ld_L}${ld_l}"
}

# stage1 settings (created by stage2:exe:ghc-bin) drive the installed GHC and stage2 libs
mingw_stage1_settings() {
  local stage1_settings="${SRC_DIR_M}/_build/stage1/lib/settings" touchy_out
  "${SRC_DIR}/_build/stage1/bin/ghc.exe" --version || echo "WARNING: stage1 ghc.exe --version failed (exit $?)"

  mingw_link_flags "${STUBS_LIB_DIR} ${MINGW_SYSROOT}" ""
  perl -pi -e "s#(C compiler link flags\", \")#\$1${MINGW_LINK_FLAGS} #" "${stage1_settings}"
  perl -pi -e "s#(ld flags\", \")#\$1${MINGW_LD_FLAGS} #" "${stage1_settings}"
  perl -pi -e "s#(windres command\", \")[^\"]*#\$1${TOOLBIN}/windres.bat#" "${stage1_settings}"

  # touchy was built with stage0 settings (no --enable-auto-import); stage1 ghc needs a working one
  # 9.10 dropped utils/touchy, so only rebuild it when the source exists.
  if [[ -f "${SRC_DIR}/utils/touchy/touchy.c" ]]; then
    touchy_out="${SRC_DIR}/_build/stage1/lib/bin/touchy.exe"
    rm -f "${touchy_out}"
    mkdir -p "$(dirname "${touchy_out}")"
    "${CC}" "${SRC_DIR_M}/utils/touchy/touchy.c" -o "$(cygpath -m "${touchy_out}")" \
      -Wl,--enable-auto-import -Wl,--disable-dynamicbase -Wl,--disable-high-entropy-va \
      -Wl,--image-base=0x10000 -lucrt -lkernel32
    test -f "${touchy_out}"
  fi
  echo "touch entries in stage1 settings:"
  grep -n -i 'touch' "${SRC_DIR}/_build/stage1/lib/settings" || true
  ls "${SRC_DIR}/_build/stage1/lib/bin" 2>/dev/null | grep -i touch || true
}

# Binary distribution + install (replaces `hadrian install` on this platform)
mingw_install() {
  local d bindist_dir
  # Fake mingw tree for the bindist rules; created only now so it cannot shadow stage builds
  mkdir -p "${SRC_DIR}/_build/mingw"/{include,lib,bin,share}
  for d in include lib bin share; do
    echo "conda-forge provides the MinGW toolchain" > "${SRC_DIR}/_build/mingw/${d}/__placeholder__"
  done

  hadrian_run hadrian-binary-dist-dir binary-dist-dir --prefix="${PREFIX_M}" --freeze1 --freeze2
  mingw_ffi_implibs_restore
  bindist_dir=$(find "${SRC_DIR}/_build/bindist" -maxdepth 1 -name "ghc-${PKG_VERSION}-*" -type d | head -1)
  test -n "${bindist_dir}"
  cp -r "${bindist_dir}"/* "${PREFIX}"/

  # Use the conda-forge toolchain instead of the bundled mingw
  rm -rf "${PREFIX}/lib/mingw"
  mkdir -p "${PREFIX}/lib/mingw"/{include,lib,bin,share}
  for d in include lib bin share; do
    echo "conda-forge provides the MinGW toolchain" > "${PREFIX}/lib/mingw/${d}/__unused__"
  done
}

# Installed settings: conda MinGW tool names, relocatable lib dir
# Usage: mingw_installed_settings <settings file>
mingw_installed_settings() {
  local settings_file_m lib
  settings_file_m="$(cygpath -m "$1")"
  perl -pi -e 's#((?:C compiler|C\+\+ compiler|Haskell CPP|ld|Merge objects|ar|ranlib) command",\s*")[^"]*-(gcc|g\+\+|ld|ar|ranlib)(?:.exe)?#$1x86_64-w64-mingw32-$2.exe#' "${settings_file_m}"
  perl -pi -e 's#("CPP command",\s*")[^"]*-(gcc|g\+\+|ld|ar|ranlib)(?:.exe)?#$1x86_64-w64-mingw32-$2.exe#' "${settings_file_m}"
  perl -pi -e 's#("JavaScript CPP command",\s*")[^"]*-(gcc|g\+\+|ld|ar|ranlib)(?:.exe)?#$1x86_64-w64-mingw32-$2.exe#' "${settings_file_m}"
  perl -pi -e 's#("C-- CPP command",\s*")[^"]*-(gcc|g\+\+|ld|ar|ranlib)(?:.exe)?#$1x86_64-w64-mingw32-$2.exe#' "${settings_file_m}"
  # windres wrapper installed next to ghc.exe, referenced relative to the lib dir
  cp "${RECIPE_DIR}/support/windres.bat" "${PREFIX}/bin/ghc_windres.bat"
  perl -pi -e 's#(windres command",\s*")[^"]*#$1\$topdir/../bin/ghc_windres.bat#' "${settings_file_m}"
  perl -pi -e 's#(compiler link flags",\s*"[^"]*)#$1 -Wl,-L\$topdir/../Library/lib#' "${settings_file_m}"
  perl -pi -e 's#(ld flags",\s*"[^"]*)#$1 -L\$topdir/../Library/lib#' "${settings_file_m}"

  # binary-dist-dir regenerates lib/settings from the template, so the stage1 link flags
  # are repeated here; the stub libs they need ship in $PREFIX/lib/stubs (= $topdir/stubs)
  mkdir -p "${PREFIX}/lib/stubs"
  for lib in chkstk_ms mingw32_stubs iob_compat; do
    cp "${STUBS_LIB_DIR}/lib${lib}.a" "${PREFIX}/lib/stubs/"
  done
  # the rts was built for a static libffi: user programs must link it too. Renamed so that
  # -lffi_static cannot resolve to the conda ffi import libs (ffi.lib, libffi.dll.a) in Library/lib
  [[ -f "${SRC_DIR}/_ffi_inst/lib/libffi.a" ]] || { echo "build.sh: ERROR: ${SRC_DIR}/_ffi_inst/lib/libffi.a missing" >&2; exit 1; }
  cp "${SRC_DIR}/_ffi_inst/lib/libffi.a" "${PREFIX}/lib/stubs/libffi_static.a" || exit 1
  mingw_link_flags '$topdir/stubs' "iob_compat mingw32_stubs"
  # The installed GHC links through the real mingw gcc, which supplies the runtime libs itself;
  # flags precede the objects, so -lmingw32 here would pull crtexewin.o before main is known.
  # Only keep the non-library flags and force the iob stub in regardless of position.
  MINGW_LINK_FLAGS="-Wl,--subsystem,console -Wl,--enable-auto-import -Wl,--disable-dynamicbase -Wl,--disable-high-entropy-va -Wl,--image-base=0x10000 -Xlinker -L\$topdir/stubs -Wl,--whole-archive,\$topdir/stubs/libiob_compat.a,--no-whole-archive"
  MINGW_LINK_FLAGS="${MINGW_LINK_FLAGS}" perl -pi -e 's#(compiler link flags",\s*")#$1$ENV{MINGW_LINK_FLAGS} #' "${settings_file_m}"
  MINGW_LD_FLAGS="${MINGW_LD_FLAGS}" perl -pi -e 's#(ld flags",\s*")#$1$ENV{MINGW_LD_FLAGS} #' "${settings_file_m}"

  # Installed settings must not reference the build env
  if grep -q 'rattler-build_ghc_' "${settings_file_m}"; then
    grep -n 'rattler-build_ghc_' "${settings_file_m}" >&2 || true
    echo "build.sh: ERROR: absolute build paths in installed settings" >&2
    exit 1
  fi
  true
}

# GHCi's RTS linker cannot load the static libmingwex.a, so the C symbols that
# GHC-built code needs from it come from a small DLL linked from libmingwex.
# It lives in Library/bin, which is on PATH in every activated env (GHCi DLL lookup).
#
# The static libmingwex.a / libucrt.a code, and the POSIX import aliases in libucrt.a
# (write, open, close, read, lseek, ... : 'T write' plus 'I __imp_write' importing _write
# from api-ms-win-crt-*), cannot be used by the RTS linker. In this CRT libmoldname.a is
# empty and nm cannot tell those aliases from real exports, so the real export tables
# of the System32 DLLs (objdump -p; ucrtbase.dll is the System32 copy, the one the OS
# loads at run time) are the reference. The shim DLL exports the libmingwex names GHC
# needs plus the POSIX aliases of libucrt.a (write, open, strdup, ...: 'T X' where X
# is not a real export but _X is one in System32 ucrtbase/msvcrt). Other libucrt.a
# stubs are not exported: they import through api-ms-win-crt-* apisets, which can fail
# at load time (Win32 error 127). Data symbols are never exported.
# The linked DLL's own import table is then checked: exports whose import stubs name
# something no ghci_libs DLL exports are dropped and it is relinked. Finally the DLL
# is load-tested at build time (LoadLibrary plus GetProcAddress of write/gettimeofday).
# It lives in Library/bin, which is on PATH in every activated env (GHCi DLL lookup).
mingw_build_ghcshim() {
  local shim_dir="${SRC_DIR}/ghcshim_build" sym lib f ucrt_lib nm_tool objdump_tool shim_m sysdir n c
  local n_exports n_ucrt n_skipped n_shim
  local syms="gettimeofday sincos wcsnlen fesetenv strnlen __mingw_strtod __mingw_vfprintf __mingw_vsnprintf __mingw_vsnwprintf __mingw_vsprintf __mingw_vsscanf"
  local nm_cands=("${NM:-}" "${BUILD_PREFIX:-}/Library/mingw-w64/bin/x86_64-w64-mingw32-nm.exe" "${BUILD_PREFIX:-}/Library/bin/x86_64-w64-mingw32-nm.exe")
  local od_cands=("${OBJDUMP:-}" "${TOOLBIN:-}/x86_64-w64-mingw32-objdump.exe" "${BUILD_PREFIX:-}/Library/mingw-w64/bin/x86_64-w64-mingw32-objdump.exe" "${BUILD_PREFIX:-}/Library/bin/x86_64-w64-mingw32-objdump.exe")
  rm -rf "${shim_dir}"
  mkdir -p "${shim_dir}"
  shim_m="$(cygpath -m "${shim_dir}")"

  nm_tool=""
  for c in "${nm_cands[@]}"; do
    if [[ -n "${c}" ]] && { [[ -x "${c}" ]] || command -v "${c}" >/dev/null 2>&1; }; then nm_tool="${c}"; break; fi
  done
  if [[ -z "${nm_tool}" ]]; then nm_tool="$(command -v x86_64-w64-mingw32-nm 2>/dev/null || command -v x86_64-w64-mingw32-nm.exe 2>/dev/null || true)"; fi
  if [[ -z "${nm_tool}" ]]; then
    echo "build.sh: ERROR: ghcshim: no nm found (NM or x86_64-w64-mingw32-nm)" >&2
    exit 1
  fi
  echo "ghcshim: using nm ${nm_tool}"

  objdump_tool=""
  for c in "${od_cands[@]}"; do
    if [[ -n "${c}" ]] && { [[ -x "${c}" ]] || command -v "${c}" >/dev/null 2>&1; }; then objdump_tool="${c}"; break; fi
  done
  if [[ -z "${objdump_tool}" ]]; then objdump_tool="$(command -v x86_64-w64-mingw32-objdump 2>/dev/null || command -v x86_64-w64-mingw32-objdump.exe 2>/dev/null || true)"; fi
  if [[ -z "${objdump_tool}" ]]; then
    echo "build.sh: ERROR: ghcshim: no objdump found (OBJDUMP or x86_64-w64-mingw32-objdump)" >&2
    exit 1
  fi
  echo "ghcshim: using objdump ${objdump_tool}"

  # real exports of the ghci_libs DLLs (PE export name tables)
  sysdir="$(cygpath -u "${SYSTEMROOT:-C:/Windows}")/System32"
  : > "${shim_dir}/exports_raw.txt"
  for lib in wsock32 user32 shell32 kernel32 advapi32 ws2_32 shlwapi ole32 rpcrt4 ntdll msvcrt ucrtbase; do
    f="${sysdir}/${lib}.dll"
    if [[ "${lib}" == "ucrtbase" ]]; then
      # System32 holds the copy the OS loads at run time (apisets resolve to it)
      echo "ghcshim: ucrtbase.dll used: ${f}"
    fi
    if [[ ! -f "${f}" ]]; then
      echo "ghcshim: WARNING: ${f} not found, not used for the skip set"
      n=0
    else
      "${objdump_tool}" -p "$(cygpath -m "${f}")" | tr -d '\r' \
        | awk '/\[Ordinal\/Name Pointer\] Table/ { sec = 1; seen = 0; next }
               sec && /^[ \t]*\[ *[0-9]+\]/ { print $NF; seen = 1; next }
               sec && seen { sec = 0 }' > "${shim_dir}/exp_${lib}.txt" || true
      n="$(wc -l < "${shim_dir}/exp_${lib}.txt" | tr -d ' \r')"
      cat "${shim_dir}/exp_${lib}.txt" >> "${shim_dir}/exports_raw.txt"
    fi
    if [[ "${n}" -eq 0 && ( "${lib}" == "ucrtbase" || "${lib}" == "msvcrt" ) ]]; then
      echo "build.sh: ERROR: ghcshim: no export names read from ${lib}.dll" >&2
      exit 1
    fi
  done
  LC_ALL=C sort -u "${shim_dir}/exports_raw.txt" > "${shim_dir}/exports.txt"
  if ! grep -qx '_write' "${shim_dir}/exports.txt"; then
    echo "build.sh: ERROR: ghcshim: _write missing from the DLL exports (objdump parsing failed)" >&2
    exit 1
  fi
  n_exports="$(wc -l < "${shim_dir}/exports.txt" | tr -d ' \r')"

  # candidates: code symbols (type T) of libucrt.a, minus import thunks/heads/refptrs/_iname objects
  ucrt_lib="$(${CC} -print-file-name=libucrt.a | tr -d '\r')"
  if [[ ! -f "${ucrt_lib}" ]]; then
    echo "build.sh: ERROR: ghcshim: libucrt.a not found (${ucrt_lib})" >&2
    exit 1
  fi
  "${nm_tool}" -g --defined-only "${ucrt_lib}" | tr -d '\r' \
    | awk 'NF == 3 && $2 == "T" { print $3 }' \
    | grep -v -e '^__imp_' -e '^_head_' -e '^\.' -e '_iname' \
    | LC_ALL=C sort -u > "${shim_dir}/ucrt_code.txt" || true
  n_ucrt="$(wc -l < "${shim_dir}/ucrt_code.txt" | tr -d ' \r')"

  # shim set = the mingwex names + the POSIX aliases: libucrt.a code names X that do not
  # start with '_', are not real exports, and whose underscore form _X is a real export
  for sym in ${syms}; do echo "${sym}"; done | LC_ALL=C sort -u > "${shim_dir}/mingwex.txt"
  LC_ALL=C comm -12 "${shim_dir}/ucrt_code.txt" "${shim_dir}/exports.txt" > "${shim_dir}/skipped.txt"
  n_skipped="$(wc -l < "${shim_dir}/skipped.txt" | tr -d ' \r')"
  awk 'NR == FNR { ex[$1] = 1; next }
       substr($1, 1, 1) != "_" && !($1 in ex) && (("_" $1) in ex) { print $1 }' \
    "${shim_dir}/exports.txt" "${shim_dir}/ucrt_code.txt" \
    | LC_ALL=C sort -u > "${shim_dir}/ucrt_part.txt" || true
  n="$(wc -l < "${shim_dir}/ucrt_part.txt" | tr -d ' \r')"
  LC_ALL=C sort -u "${shim_dir}/mingwex.txt" "${shim_dir}/ucrt_part.txt" > "${shim_dir}/shim.txt"
  n_shim="$(wc -l < "${shim_dir}/shim.txt" | tr -d ' \r')"
  echo "ghcshim: real exports read: ${n_exports}"
  echo "ghcshim: libucrt code symbols: ${n_ucrt}"
  echo "ghcshim: skipped (exported by a ghci_libs DLL): ${n_skipped}"
  echo "ghcshim: POSIX aliases exported: ${n} (shim total ${n_shim})"
  echo "ghcshim: first 40 exported: $(head -n 40 "${shim_dir}/shim.txt" | tr '\n' ' ')"
  if ! grep -qx 'write' "${shim_dir}/shim.txt"; then
    echo "build.sh: ERROR: ghcshim: 'write' is not in the shim export set" >&2
    exit 1
  fi

  local pass n_bad n_before n_after
  for pass in 1 2 3; do
    {
      echo "EXPORTS"
      cat "${shim_dir}/shim.txt"
    } > "${shim_dir}/ghcshim.def"
    while IFS= read -r sym; do echo "-Wl,-u,${sym}"; done < "${shim_dir}/shim.txt" > "${shim_dir}/keep.rsp"
    rm -f "${shim_dir}/ghcshim.dll"
    ${CC} -shared -o "${shim_m}/ghcshim.dll" "${shim_m}/ghcshim.def" \
      "@${shim_m}/keep.rsp" -lmingwex -lucrt
    if [[ ! -f "${shim_dir}/ghcshim.dll" ]]; then
      echo "build.sh: ERROR: ghcshim.dll was not produced" >&2
      exit 1
    fi

    # the DLL's own import table: every imported name must be a real ghci_libs export
    "${objdump_tool}" -p "${shim_m}/ghcshim.dll" | tr -d '\r' \
      | awk '/\[Ordinal\/Name Pointer\] Table/ || /The Export Tables/ { inimp = 0; next }
             /DLL Name:/ { dll = $NF; inimp = 1; next }
             /^[ \t]*$/ { next }
             inimp && NF == 3 && $1 ~ /^[0-9a-fA-F]+$/ && $2 ~ /^[0-9]+$/ { print dll " " $NF }' \
      > "${shim_dir}/imports.txt" || true
    awk '{ print $2 }' "${shim_dir}/imports.txt" | LC_ALL=C sort -u > "${shim_dir}/imported.txt" || true
    LC_ALL=C comm -23 "${shim_dir}/imported.txt" "${shim_dir}/exports.txt" > "${shim_dir}/bad.txt" || true
    n_bad="$(wc -l < "${shim_dir}/bad.txt" | tr -d ' \r')"
    echo "ghcshim: pass ${pass}: ${n_bad} unresolved imports"
    if [[ "${n_bad}" -eq 0 ]]; then break; fi
    awk 'NR == FNR { bad[$1] = 1; next } ($2 in bad) { print $2 " (" $1 ")" }' \
      "${shim_dir}/bad.txt" "${shim_dir}/imports.txt" | head -n 40 | sed 's/^/ghcshim:   /' || true
    if [[ "${pass}" -eq 3 ]]; then
      echo "build.sh: ERROR: ghcshim: unresolved imports remain after 3 passes:" >&2
      head -n 40 "${shim_dir}/bad.txt" >&2
      exit 1
    fi
    n_before="$(wc -l < "${shim_dir}/shim.txt" | tr -d ' \r')"
    { cat "${shim_dir}/bad.txt"; sed -n 's/^_\(.\)/\1/p' "${shim_dir}/bad.txt"; } \
      | LC_ALL=C sort -u > "${shim_dir}/remove.txt" || true
    grep -vxF -f "${shim_dir}/remove.txt" "${shim_dir}/shim.txt" > "${shim_dir}/shim_next.txt" || true
    LC_ALL=C comm -12 "${shim_dir}/remove.txt" "${shim_dir}/shim.txt" | head -n 40 | sed 's/^/ghcshim:   dropped /' || true
    n_after="$(wc -l < "${shim_dir}/shim_next.txt" | tr -d ' \r')"
    if [[ "${n_after}" -ge "${n_before}" ]]; then
      echo "build.sh: ERROR: ghcshim: unresolved imports not tied to an export:" >&2
      head -n 40 "${shim_dir}/bad.txt" >&2
      exit 1
    fi
    mv "${shim_dir}/shim_next.txt" "${shim_dir}/shim.txt"
  done
  if ! grep -qx 'write' "${shim_dir}/shim.txt"; then
    echo "build.sh: ERROR: ghcshim: 'write' is not in the shim export set" >&2
    exit 1
  fi
  echo "ghcshim: final exports: $(wc -l < "${shim_dir}/shim.txt" | tr -d ' \r')"

  # load test: the DLL must load and export the names GHCi needs (error 127 otherwise)
  cat > "${shim_dir}/loadtest.c" <<'EOF'
#include <windows.h>
#include <stdio.h>
int main(int argc, char **argv) {
  HMODULE h = LoadLibraryA(argv[1]);
  if (!h) { printf("LoadLibrary failed: %lu\n", (unsigned long) GetLastError()); return 1; }
  if (!GetProcAddress(h, "write")) { printf("GetProcAddress(write) failed: %lu\n", (unsigned long) GetLastError()); return 2; }
  if (!GetProcAddress(h, "gettimeofday")) { printf("GetProcAddress(gettimeofday) failed\n"); return 3; }
  printf("ok\n");
  return 0;
}
EOF
  ${CC} -o "${shim_m}/loadtest.exe" "${shim_m}/loadtest.c"
  local lt_rc=0 lt_out
  lt_out="$("${shim_dir}/loadtest.exe" "$(cygpath -w "${shim_dir}/ghcshim.dll")" 2>&1 | tr -d '\r'; exit "${PIPESTATUS[0]}")" || lt_rc=$?
  echo "${lt_out}" | sed 's/^/ghcshim: load test: /'
  if [[ "${lt_rc}" -ne 0 ]]; then
    echo "build.sh: ERROR: ghcshim.dll does not load" >&2
    exit 1
  fi
  mkdir -p "${PREFIX}/Library/bin"
  cp "${shim_dir}/ghcshim.dll" "${PREFIX}/Library/bin/ghcshim.dll"
  test -f "${PREFIX}/Library/bin/ghcshim.dll"
}

# GHCi loads a package's extra-libraries with the RTS linker, which cannot load the
# static mingw32/ucrt sysroot archives (unknown __DTOR_LIST__, __main, __stack_chk_guard,
# fprintf in ghc-prim). A non-empty extra-ghci-libraries replaces extra-libraries for
# the loader only, so list the system DLLs instead. Static linking is unchanged.
mingw_finalize_package_db() {
  local pkgdb="${PREFIX}/lib/package.conf.d" conf
  local ghci_libs="wsock32 user32 shell32 kernel32 advapi32 ws2_32 shlwapi ole32 rpcrt4 ntdll msvcrt ucrtbase ghcshim"
  # Fails if any package is missing
  ls "${pkgdb}"/ghc-internal-*.conf "${pkgdb}"/base-*.conf "${pkgdb}"/ghc-prim-*.conf "${pkgdb}"/ghc-bignum-*.conf
  for conf in "${pkgdb}"/ghc-internal-*.conf "${pkgdb}"/base-*.conf "${pkgdb}"/ghc-prim-*.conf; do
    GHCI_LIBS="${ghci_libs}" perl -0777 -pi -e '
      my $nl = /\r\n/ ? "\r\n" : "\n";
      s/^extra-ghci-libraries:[^\n]*\n//m;
      $_ .= $nl unless /\n\z/;
      $_ .= "extra-ghci-libraries: $ENV{GHCI_LIBS}" . $nl;' "$(cygpath -m "${conf}")"
  done
  # GHCi must load libgmp-10.dll directly; the import-lib path crashes Integer ops on perf
  for conf in "${pkgdb}"/ghc-bignum-*.conf; do
    GHCI_LIBS="gmp-10" perl -0777 -pi -e '
      my $nl = /\r\n/ ? "\r\n" : "\n";
      s/^extra-ghci-libraries:[^\n]*\n//m;
      $_ .= $nl unless /\n\z/;
      $_ .= "extra-ghci-libraries: $ENV{GHCI_LIBS}" . $nl;' "$(cygpath -m "${conf}")"
  done
  # drop build-time ffi dirs (_static_ffi / _ffi_inst) from every field of every conf
  for conf in "${pkgdb}"/*.conf; do
    perl -0777 -pi -e '
      s{(?<=[ \t])"?[^\s"]*[/\\]_(?:static_ffi|ffi_inst)(?:[/\\][^\s"]*)?"?(?=[ \t]|\r?\n|\z)}{}g;
      s{^[ \t]+\r?\n}{}mg;' "$(cygpath -m "${conf}")"
  done
  # rts asks for -lffi, which ld resolves to the conda import lib: point it at the
  # renamed static lib in $topdir/stubs (= ${pkgroot}/stubs, the db lives in lib/package.conf.d)
  for conf in "${pkgdb}"/rts-*.conf; do
    [[ -f "${conf}" ]] || { echo "build.sh: ERROR: no rts conf in ${pkgdb}" >&2; exit 1; }
    STUBS_ENTRY='${pkgroot}/stubs' perl -0777 -pi -e '
      my $nl = /\r\n/ ? "\r\n" : "\n";
      s{^(extra-libraries:)(.*?)(?=^\S|\z)}{
        my ($h, $b) = ($1, $2);
        $b =~ s/(?<![\w.-])ffi(?![\w.-])/ffi_static/g;
        $h . $b;
      }mesg;
      if (/^library-dirs:/m) {
        s{^(library-dirs:)(.*?)(?=^\S|\z)}{
          my ($h, $b) = ($1, $2);
          $b =~ s/(?<=\s)\S*[\/\\]_static_ffi(?=\s|\z)//g;
          $b =~ s/(\r?\n)[ \t]+(?=\r?\n|\z)//g;
          if (index($b, $ENV{STUBS_ENTRY}) < 0) {
            $b =~ s/(\s*)\z//;
            $b .= $nl . "    " . $ENV{STUBS_ENTRY} . $1;
          }
          $h . $b;
        }mse;
      } else {
        $_ .= $nl unless /\n\z/;
        $_ .= "library-dirs: " . $ENV{STUBS_ENTRY} . $nl;
      }' "$(cygpath -m "${conf}")"
    perl -0777 -ne '
      my ($el) = /^extra-libraries:(.*?)(?=^\S|\z)/ms;
      exit 1 unless defined $el && $el =~ /(?<![\w.-])ffi_static(?![\w.-])/ && $el !~ /(?<![\w.-])ffi(?![\w.-])/;
      exit 1 if /_static_ffi/;
      exit 1 unless /^library-dirs:.*?\$\{pkgroot\}\/stubs/ms;' "$(cygpath -m "${conf}")" \
      || { grep -n -E '_static_ffi|_ffi_inst|^extra-libraries|^library-dirs|^dynamic-library-dirs' "${conf}" >&2 || true
           echo "build.sh: ERROR: ${conf} lacks ffi_static in extra-libraries or stubs in library-dirs, or still references _static_ffi" >&2; exit 1; }
  done
  if grep -l -E '_static_ffi|_ffi_inst' "${pkgdb}"/*.conf; then
    grep -n -E '_static_ffi|_ffi_inst|^extra-libraries|^library-dirs|^dynamic-library-dirs' $(grep -l -E '_static_ffi|_ffi_inst' "${pkgdb}"/*.conf) >&2 || true
    echo "build.sh: ERROR: build-time _static_ffi/_ffi_inst path left in the package db confs listed above" >&2
    exit 1
  fi
  "${PREFIX}/bin/ghc-pkg" recache
  "${PREFIX}/bin/ghc-pkg" field ghc-prim extra-ghci-libraries
  "${PREFIX}/bin/ghc-pkg" field ghc-bignum extra-ghci-libraries
}

main "$@"
