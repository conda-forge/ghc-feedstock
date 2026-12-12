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
# GHC 9.2.8 build. The whole flow is in main(); helpers are defined below it
# and main is invoked on the last line of the file.
#
# Cross-built lanes (build_platform != target_platform): a ${target_platform}
# ghc compiled on a ${build_platform} machine. stage0 = build-machine ghc,
# stage1 = build->target cross compiler, stage2 = target ghc (built by stage1),
# installed from the hadrian bindist. Native lanes use `hadrian install`.
#
# Cross-compiler lanes (GHC_TARGET_PLATFORM != target_platform, build == host):
# the package ghc_<GHC_TARGET_PLATFORM> ships a host-arch compiler emitting
# code for another platform. hadrian treats this as CrossCompiling: the stage0
# programs (host arch) are copied to stage1 and the stage1 libraries are built
# for the target, so only stage1 is built and no target libraries are needed
# (bignum=native, bundled libffi, terminfo off). Installed with the
# <ghc-target>- prefix layout, renamed to the conda triple.
# ===========================================================================
main() {
  init_config
  setup_cabal

  if [[ "${is_cross_compiler}" == 1 ]]; then
    cross_compiler_setup_toolchain
    configure_cross
    cross_compiler_patch_system_config
    build_hadrian_cross
    cross_compiler_build_stage1
    install_bindist_cross
    cross_compiler_finalize_layout
    # Nothing below applies: the layout, settings and package db are final
    return 0
  elif [[ "${is_cross_target}" == 1 ]]; then
    cross_target_setup_toolchain
    configure_cross
    cross_target_patch_system_config
    build_hadrian_cross
    cross_target_build_stages
    install_bindist_cross
    cross_target_fix_install_layout
  else
    native_setup_toolchain
    native_build_hadrian
    native_configure
    native_build_stages
    hadrian_run hadrian-install install --prefix="${PREFIX}" --freeze1 --freeze2
  fi

  finalize_settings
  finalize_package_db
  install_extras
  link_dynamic_libs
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
    echo "---- tail -n 200 ----"
    tail -n 200 "${log}" || true
    set -x
    return "${rc}"
  fi
  echo "==== [${nn}] ${phase}: done in $(( el / 60 ))m$(( el % 60 ))s"
  set -x
}

# hadrian_run <phase> hadrian-args...   (the common hadrian flags are appended)
hadrian_run() {
  local phase="$1"
  shift
  run_and_log "${phase}" "${hadrian[@]}" "$@" "${HADRIAN_FLAGS[@]}"
}

# Generate RTS headers first; hadrian 9.2 does not order them before rts C compiles
# (cross: genapply also force-includes the stage1 target headers, see
# fix-genapply-cross-target-regs.patch)
build_rts_headers() {
  hadrian_run hadrian-rts-headers \
    _build/stage1/lib/DerivedConstants.h _build/stage1/lib/ghcautoconf.h _build/stage1/lib/ghcplatform.h
}

# ---------------------------------------------------------------------------
# Common setup
# ---------------------------------------------------------------------------

# Detect the bootstrap ghc in the build env: the conda ghc package first, ghc-bootstrap
# as fallback. Exports BOOTSTRAP_{GHC,GHC_PKG,BINDIR,LIBDIR,SETTINGS}.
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
  elif [[ -f "${BOOTSTRAP_BINDIR}/ghc-pkg-${PKG_VERSION:-9.2.8}${ext}" ]]; then
    export BOOTSTRAP_GHC_PKG="${BOOTSTRAP_BINDIR}/ghc-pkg-${PKG_VERSION:-9.2.8}${ext}"
  else
    echo "build.sh: ERROR: no ghc-pkg next to ${exe}"
    exit 1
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

init_config() {
  detect_bootstrap_ghc

  # Hadrian 9.2 races on DerivedConstants.h with many jobs
  hadrian_jobs=$(( ${CPU_COUNT:-1} > 4 ? 4 : ${CPU_COUNT:-1} ))

  export MergeObjsCmd="${LD_GOLD:-${LD}}"
  export M4="${BUILD_PREFIX}/bin/m4"
  export PYTHON="${BUILD_PREFIX}/bin/python"
  export PATH="${BOOTSTRAP_BINDIR}${PATH:+:}${PATH:-}"

  export CABAL="${BUILD_PREFIX}/bin/cabal"
  export CABAL_DIR="${SRC_DIR}/.cabal"

  CONFIGURE_ARGS=(
    --prefix="${PREFIX}"
    --with-system-libffi=yes
    --with-curses-includes="${PREFIX}"/include
    --with-curses-libraries="${PREFIX}"/lib
    --with-ffi-includes="${PREFIX}"/include
    --with-ffi-libraries="${PREFIX}"/lib
    --with-gmp-includes="${PREFIX}"/include
    --with-gmp-libraries="${PREFIX}"/lib
    --with-iconv-includes="${PREFIX}"/include
    --with-iconv-libraries="${PREFIX}"/lib
  )
  HADRIAN_FLAGS=(--flavour=quick --docs=none --progress-info=none)

  # Warning noise silencers for the C compiler (clang). -Wno-strict-prototypes also
  # ships in the installed settings (via extra_cflags, as before); the unused-argument
  # one is build-time only and is stripped in finalize_settings
  unused_arg_flag="-Wno-unused-command-line-argument"
  build_warn_flags="-Wno-strict-prototypes ${unused_arg_flag}"

  system_config="${SRC_DIR}/hadrian/cfg/system.config"

  # Triple prefix of the tools written into GHC settings files (the target's tools in
  # cross-compiler lanes, where it is overridden by cross_compiler_setup_toolchain)
  settings_tc="${CONDA_TOOLCHAIN_HOST}"
  # Where the osx iconv shim lives (cross-compiler lanes keep it out of lib/ghc-<version>)
  iconv_compat_dir="${PREFIX}/lib/ghc-${PKG_VERSION}/lib"

  # Exactly one mode applies:
  #   cross compiler: runs on the build machine, emits code for GHC_TARGET_PLATFORM
  #   cross target:   ghc for target_platform, built on another build machine
  #   native:         built and run on target_platform
  is_cross_compiler=0
  is_cross_target=0
  if [[ "${GHC_TARGET_PLATFORM}" != "${target_platform}" ]]; then
    is_cross_compiler=1
  elif [[ "${build_platform:-${target_platform}}" != "${target_platform}" ]]; then
    is_cross_target=1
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
  hadrian=("$(find "${SRC_DIR}"/hadrian/dist-newstyle/build -name hadrian -type f | head -1)" "-j${hadrian_jobs}" --directory "${SRC_DIR}")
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
# CROSS lane
# ---------------------------------------------------------------------------

# Stage0 tools run on the build machine (shared by the cross-built and cross-compiler
# lanes). Sets build_triple, stage0_cflags and CC/LD/AR_STAGE0.
setup_stage0_tools() {
  build_triple="${CONDA_TOOLCHAIN_BUILD}"
  export CC_STAGE0="${CC_FOR_BUILD:-${BUILD_PREFIX}/bin/${build_triple}-clang}"
  export LD_STAGE0="${BUILD_PREFIX}/bin/${build_triple}-ld"
  export AR_STAGE0="${BUILD_PREFIX}/bin/${build_triple}-ar"

  if [[ "${target_platform}" == osx-* ]]; then
    stage0_cflags="--target=${build_triple}"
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

# Linux cross-target settings shared by the cross-built and cross-compiler lanes.
# Usage: setup_cross_target_flags <target conda triplet>. Sets ghc_build, ghc_target,
# target_cflags (the target sysroot for stage1/stage2) and extra_cflags, adds
# --disable-numa to cross_args and disables statx (the target glibc 2.17 has none).
setup_cross_target_flags() {
  local target="$1"
  ghc_build="${build_triple%%-*}-unknown-linux-gnu"
  ghc_target="${target%%-*}-unknown-linux-gnu"
  target_cflags="--sysroot=${BUILD_PREFIX}/${target}/sysroot"
  extra_cflags="-Wno-strict-prototypes ${target_cflags}"
  cross_args+=(--disable-numa)
  export ac_cv_func_statx=no
  export ac_cv_have_decl_statx=no
}

cross_target_setup_toolchain() {
  triple="${CONDA_TOOLCHAIN_HOST}"
  unset build_alias
  unset host_alias

  setup_stage0_tools

  cross_args=()
  if [[ "${target_platform}" == osx-* ]]; then
    ghc_build="${build_triple}"
    ghc_target="${triple}"
    target_cflags=""
    setup_osx_flags

    export CXX_STD_LIB_LIBS="c++ c++abi"
    setup_osx_autoconf_env
  else
    setup_cross_target_flags "${triple}"
    extra_link="${target_cflags} -Wl,-L${PREFIX}/lib -Wl,-rpath,${PREFIX}/lib"
    extra_ld="-L${PREFIX}/lib -rpath ${PREFIX}/lib"

    export_target_tool_cache AR:ar AS:as CC:clang CXX:clang++ LD:ld NM:nm OBJDUMP:objdump RANLIB:ranlib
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
    export CFLAGS="${target_cflags} ${CFLAGS:-}"
    export CXXFLAGS="${target_cflags} ${CXXFLAGS:-}"
    export LDFLAGS="${target_cflags} ${LDFLAGS:-}"
  fi
}

configure_cross() {
  # configure wrongly detects -no-pie support with clang, see fix-no-pie-detection-configure.patch
  run_and_log configure env CONF_GCC_SUPPORTS_NO_PIE=YES ./configure \
    --build="${ghc_build}" --host="${ghc_build}" --target="${ghc_target}" \
    ${cross_args[@]+"${cross_args[@]}"} "${CONFIGURE_ARGS[@]}"
}

# system.config edits shared by the cross-built and cross-compiler lanes. They run in
# this order: base, lane specific (ar), target tools, lane specific, finish.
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
  # 9.2.8 sets touchy.exe on all platforms; force the system gmp
  perl -pi -e 's#\$\$topdir/bin/touchy\.exe#touch#; s#^(intree-gmp[ \t]*=).*#$1 NO#' "${system_config}"
  add_build_warn_flags_to_system_config
}

cross_target_patch_system_config() {
  patch_system_config_base
  if [[ "${target_platform}" == osx-* ]]; then
    perl -pi -e 's#(=\s+)(ar)$#$1llvm-$2#' "${system_config}"
    perl -pi -e "s#^(system-ar[ \\t]*=).*#\$1 ${AR_STAGE0}#" "${system_config}"
    perl -pi -e "s#^(conf-cc-args-stage0[ \\t]*=).*#\$1 ${stage0_cflags}#" "${system_config}"
    # Target libraries in PREFIX must not reach the stage0 link
    perl -pi -e 's#^((ffi|iconv)-lib-dir[ \t]*=).*#$1#' "${system_config}"
  else
    perl -pi -e "s#^(conf-cc-args-stage0[ \\t]*=)#\$1 ${stage0_cflags}#" "${system_config}"
  fi
  patch_system_config_target_tools
  perl -pi -e "s#^(conf-cc-args-stage[12][ \\t]*=)#\$1 ${target_cflags}#" "${system_config}"
  perl -pi -e "s#^(conf-gcc-linker-args-stage[12][ \\t]*=)#\$1 ${target_cflags} -Wl,-L${PREFIX}/lib -Wl,-rpath,${PREFIX}/lib#" "${system_config}"
  perl -pi -e "s#^(conf-ld-linker-args-stage[12][ \\t]*=)#\$1 -L${PREFIX}/lib -rpath ${PREFIX}/lib#" "${system_config}"
  perl -pi -e "s#^(conf-gcc-linker-args-stage0[ \\t]*=).*#\$1 ${stage0_cflags} -Wl,-L${BUILD_PREFIX}/lib -Wl,-rpath,${BUILD_PREFIX}/lib#" "${system_config}"
  perl -pi -e "s#^(conf-ld-linker-args-stage0[ \\t]*=).*#\$1 -L${BUILD_PREFIX}/lib -rpath ${BUILD_PREFIX}/lib#" "${system_config}"
  patch_system_config_finish
}

build_hadrian_cross() {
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

# The osx stage1 -dynamic-too build races on .dyn_hi files; retry
build_stage1_lib_ghc() {
  local attempt
  for attempt in 1 2 3; do
    hadrian_run "hadrian-stage1-lib-ghc-attempt${attempt}" stage1:lib:ghc && break
    [[ ${attempt} -lt 3 ]]
  done
}

cross_target_build_stages() {
  build_rts_headers
  hadrian_run hadrian-stage1-exe-ghc-bin stage1:exe:ghc-bin
  update_settings "${SRC_DIR}"/_build/stage0/lib/settings
  build_stage1_lib_ghc
  update_settings "${SRC_DIR}"/_build/stage0/lib/settings
  hadrian_run hadrian-stage2-exe-ghc-bin stage2:exe:ghc-bin --freeze1
  hadrian_run hadrian-binary-dist binary-dist --prefix="${PREFIX}" --freeze1 --freeze2
}

# The bindist configure runs on the build machine
install_bindist_cross() {
  bindist_dir=$(find "${SRC_DIR}"/_build/bindist -maxdepth 1 -type d -name "ghc-${PKG_VERSION}-*" | head -1)
  local build_cxx="${BUILD_PREFIX}/bin/${build_triple}-clang++"
  pushd "${bindist_dir}" >/dev/null
  # The activated CC/CXX are the target compilers; configure must run its test programs here
  run_and_log bindist-configure env \
    CC="${CC_STAGE0}" CXX="${build_cxx}" \
    ac_cv_path_CC="${CC_STAGE0}" ac_cv_path_CXX="${build_cxx}" \
    ac_cv_prog_CC="${CC_STAGE0}" ac_cv_prog_CXX="${build_cxx}" \
    CFLAGS="" CXXFLAGS="" LDFLAGS="" \
    ./configure --prefix="${PREFIX}" --target="${ghc_target}"
  # No update_package_db: the target ghc-pkg cannot run here
  run_and_log bindist-make-install make install_bin install_lib install_includes
  popd >/dev/null
}

# The bindist "make install_bin" versions program names by splitting at the first dot, which
# mangles dotted triples: <t1>.<t2>-ghc-pkg-V is installed as <t1>-V.<t2>-ghc-pkg while the
# bin/ wrappers exec <t1>.<t2>-ghc-pkg-V. Rename each real file to the name its wrapper execs.
# Wrappers may exec unprefixed names that only exist after the later ${cross_prefix}* symlink
# loop, so the prefixed file is the target when the unprefixed one is absent.
# Usage: fix_bindist_wrapper_targets <install prefix> [<cross prefix, e.g. triple->]
fix_bindist_wrapper_targets() {
  local prefix="$1"
  local cross_prefix="${2:-}"
  local libbin="${prefix}/lib/ghc-${PKG_VERSION}/bin"
  local wrapper line exedir exeprog prog want strip expected base tag cand found n link old
  for wrapper in "${prefix}"/bin/*; do
    [[ -f "${wrapper}" && ! -L "${wrapper}" ]] || continue
    exedir="" exeprog=""
    while IFS= read -r line || [[ -n "${line}" ]]; do
      case "${line}" in
        exedir=*) exedir="${line#exedir=}"; exedir="${exedir#\"}"; exedir="${exedir%\"}" ;;
        exeprog=*) exeprog="${line#exeprog=}"; exeprog="${exeprog#\"}"; exeprog="${exeprog%\"}" ;;
      esac
    done < "${wrapper}"
    [[ -n "${exeprog}" ]] || continue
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
    if [[ ! -x "${expected}" ]]; then
      echo "fix_bindist_wrapper_targets: wrapper ${wrapper##*/} execs missing/non-executable ${expected}" >&2
      ls -la "${exedir}" >&2
      exit 1
    fi
  done
}

# Drop the <target>- prefix hadrian puts on the cross programs (and maybe the lib dir);
# the ghc/ghci wrappers and the settings "unlit command" use the unprefixed names
cross_target_fix_install_layout() {
  local cross_prefix="${bindist_dir##*/ghc-${PKG_VERSION}-}-"
  if [[ -d "${PREFIX}/lib/${cross_prefix}ghc-${PKG_VERSION}" ]]; then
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
    local arch_dir
    arch_dir=$(find "${PREFIX}/lib/ghc-${PKG_VERSION}/lib" -maxdepth 1 -type d -name "*-ghc-${PKG_VERSION}" | head -1)
    arch=$(basename "${arch_dir}")
    arch=${arch%%-*}
  fi
}

# ---------------------------------------------------------------------------
# CROSS-COMPILER lane
# ---------------------------------------------------------------------------

# Host (build == host) compiler and stage0, target toolchain from BUILD_PREFIX.
# Sets triple (target conda triple), ghc_build, ghc_target, the target flags and
# the host flags that stage0 (shipped, runs here) keeps.
cross_compiler_setup_toolchain() {
  triple="${GHC_TARGET_TRIPLET}"
  settings_tc="${triple}"
  unset build_alias
  unset host_alias

  setup_stage0_tools

  # No target libraries: native bignum, bundled libffi, no curses/iconv/gmp paths
  HADRIAN_FLAGS+=(--bignum=native)
  CONFIGURE_ARGS=(--prefix="${PREFIX}")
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
    # Dotless: hadrian/bindist derive file names from the triple (see install_bindist_cross)
    ghc_target="x86_64-apple-darwin"
    # The shipped (host arch) stage0 needs the iconv shim; keep it in the cross libdir
    iconv_compat_dir="${PREFIX}/lib/${ghc_target}-ghc-${PKG_VERSION}/lib"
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
    setup_cross_target_flags "${triple}"
    extra_link="${target_cflags}"
    extra_ld=""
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

cross_compiler_patch_system_config() {
  patch_system_config_base
  if [[ "${target_platform}" == osx-* ]]; then
    perl -pi -e 's#(=\s+)(ar)$#$1llvm-$2#' "${system_config}"
    set_system_config system-ar "${AR_STAGE0}"
  fi
  patch_system_config_target_tools
  # stage0 is the shipped host compiler: host flags and host libraries in PREFIX
  set_system_config conf-cc-args-stage0 "${stage0_cflags} ${host_cflags}"
  set_system_config conf-gcc-linker-args-stage0 "${stage0_cflags} ${host_ldflags}${host_link_extra:+ ${host_link_extra}}"
  set_system_config conf-ld-linker-args-stage0 "-L${PREFIX}/lib -rpath ${PREFIX}/lib${host_ld_extra:+ ${host_ld_extra}}"
  patch_system_config_finish
}

# The stage0 programs (host arch) are copied to stage1; only the target libraries are built
cross_compiler_build_stage1() {
  build_rts_headers
  hadrian_run hadrian-stage1-programs \
    stage1:exe:ghc-bin stage1:exe:ghc-pkg stage1:exe:hsc2hs stage1:exe:hp2ps stage1:exe:unlit
  update_settings "${SRC_DIR}"/_build/stage0/lib/settings
  build_stage1_lib_ghc
  update_settings "${SRC_DIR}"/_build/stage0/lib/settings
  hadrian_run hadrian-binary-dist binary-dist --freeze1
}

# Prefix layout: bin/<conda-triple>-{ghc,ghc-pkg,hsc2hs,hp2ps}[-version] wrappers,
# lib/<ghc-target>-ghc-<version>/ for the libdir (the name the bindist uses)
cross_compiler_finalize_layout() {
  cross_compiler_libdir="${PREFIX}/lib/${ghc_target}-ghc-${PKG_VERSION}"
  local plain_libdir="${PREFIX}/lib/ghc-${PKG_VERSION}"
  if [[ ! -d "${cross_compiler_libdir}/bin" && -d "${plain_libdir}/bin" && ! -L "${cross_compiler_libdir}" ]]; then
    echo "build.sh: note: merging ${cross_compiler_libdir} into ${plain_libdir} and linking it back"
    if [[ -d "${cross_compiler_libdir}" ]]; then
      local rel collisions=0
      while IFS= read -r rel; do
        if [[ -e "${plain_libdir}/${rel}" || -L "${plain_libdir}/${rel}" ]]; then
          echo "build.sh: collision: ${plain_libdir}/${rel} already exists"
          collisions=1
        fi
      done < <(cd "${cross_compiler_libdir}" && find . ! -type d)
      if [[ "${collisions}" -ne 0 ]]; then
        return 1
      fi
      cp -a "${cross_compiler_libdir}/." "${plain_libdir}/"
      rm -rf "${cross_compiler_libdir}"
    fi
    ( cd "${PREFIX}/lib" && ln -s "ghc-${PKG_VERSION}" "${cross_compiler_libdir##*/}" )
    ls -la "${cross_compiler_libdir}" "${cross_compiler_libdir}/bin" || true
  fi
  if [[ ! -d "${cross_compiler_libdir}/bin" || ! -d "${cross_compiler_libdir}/lib" ]]; then
    echo "build.sh: missing ${cross_compiler_libdir}"
    ls -la "${PREFIX}/lib" "${PREFIX}/bin" || true
    find "${PREFIX}" -maxdepth 4 -name settings -path '*lib*' 2>/dev/null || true
    return 1
  fi

  # The unprefixed wrapper and settings names (ghc, unlit) resolve inside the libdir only
  local dir prog name
  for dir in "${cross_compiler_libdir}/bin" "${cross_compiler_libdir}/lib/bin"; do
    [[ -d "${dir}" ]] || continue
    for prog in "${dir}/${ghc_target}-"*; do
      [[ -e "${prog}" ]] || continue
      name="${prog##*/}"
      [[ -e "${dir}/${name#"${ghc_target}"-}" ]] || ln -s "${name}" "${dir}/${name#"${ghc_target}"-}"
    done
  done

  cross_compiler_rename_wrappers
  cross_compiler_finalize_settings
  if [[ "${target_platform}" == osx-* ]]; then
    cross_compiler_fix_iconv_compat_refs
  fi
  # The stage1 ghc-pkg is a host binary, so it recaches at build time; the db uses
  # ${pkgroot}-relative paths, so the cache stays valid after relocation
  "${PREFIX}/bin/${triple}-ghc-pkg" recache
}

# The shipped host-arch binaries were linked by the bootstrap ghc, whose load commands
# name its own libiconv_compat shim by absolute path: repoint them at the shim in
# lib/ghc-<version>/lib through an @loader_path-relative rpath, then re-sign ad hoc
cross_compiler_fix_iconv_compat_refs() {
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
  local shimdir="lib/ghc-${PKG_VERSION}/lib"
  local main_ghc="${PREFIX}/lib/ghc-${PKG_VERSION}/bin/${ghc_target}-ghc-${PKG_VERSION}"
  local file dir rel ups old ref count=0 remaining=0

  echo "build.sh: iconv_compat refs before:"
  "${otool}" -L "${main_ghc}" || true
  "${otool}" -l "${main_ghc}" | grep -A2 LC_RPATH || true

  while IFS= read -r file; do
    [[ "${file##*/}" == "libiconv_compat.dylib" ]] && continue
    "${otool}" -L "${file}" >/dev/null 2>&1 || continue
    old=$("${otool}" -L "${file}" | awk 'NR>1 && /libiconv_compat/ && $1 !~ /^@rpath\// {print $1}')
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
  done < <(find "${PREFIX}/bin" "${PREFIX}/lib/ghc-${PKG_VERSION}" -type f)

  echo "build.sh: iconv_compat refs after:"
  "${otool}" -L "${main_ghc}" || true
  "${otool}" -l "${main_ghc}" | grep -A2 LC_RPATH || true
  echo "build.sh: rewrote ${count} files"

  if [[ "${count}" -eq 0 ]]; then
    while IFS= read -r file; do
      [[ "${file##*/}" == "libiconv_compat.dylib" ]] && continue
      if "${otool}" -L "${file}" 2>/dev/null | tail -n +2 | grep 'libiconv_compat' | grep -qv '@rpath/'; then
        echo "build.sh: still has absolute libiconv_compat ref: ${file}"
        remaining=$((remaining + 1))
      fi
    done < <(find "${PREFIX}/bin" "${PREFIX}/lib/ghc-${PKG_VERSION}" -type f)
    if [[ "${remaining}" -ne 0 ]]; then
      return 1
    fi
  fi
}

# The bindist's unprefixed ghc/ghci wrappers would collide with the native ghc: drop
# ghci, and give everything the conda triple prefix
cross_compiler_rename_wrappers() {
  local bindir="${PREFIX}/bin" wrapper name link
  # The bindist Makefile writes "./" into the wrapper paths
  for wrapper in "${bindir}"/*; do
    if [[ ! -L "${wrapper}" ]] && grep -q '^exeprog=' "${wrapper}"; then
      perl -pi -e 's#^(exeprog=")\./#$1#; s#(/bin/)\./#$1#' "${wrapper}"
    fi
  done
  rm -f "${bindir}/ghci" "${bindir}/ghci-${PKG_VERSION}"
  cross_compiler_require_file "${bindir}/ghc-${PKG_VERSION}"
  mv "${bindir}/ghc-${PKG_VERSION}" "${bindir}/${ghc_target}-ghc-${PKG_VERSION}"
  rm -f "${bindir}/ghc"
  ln -s "${ghc_target}-ghc-${PKG_VERSION}" "${bindir}/${ghc_target}-ghc"

  for wrapper in "${bindir}/${ghc_target}-"*; do
    cross_compiler_require_file "${wrapper}"
    name="${wrapper##*/}"
    if [[ -L "${wrapper}" ]]; then
      link=$(readlink "${wrapper}")
      ln -s "${triple}-${link#"${ghc_target}"-}" "${bindir}/${triple}-${name#"${ghc_target}"-}"
      rm "${wrapper}"
    else
      mv "${wrapper}" "${bindir}/${triple}-${name#"${ghc_target}"-}"
    fi
  done
  local prog
  for prog in ghc ghc-pkg hsc2hs hp2ps; do
    cross_compiler_require_file "${bindir}/${triple}-${prog}"
  done
}

# Fail with a listing of the install bin dirs when an expected file (or symlink) is missing
cross_compiler_require_file() {
  [[ -e "$1" || -L "$1" ]] && return 0
  echo "build.sh: expected file missing: $1"
  ls -la "${PREFIX}/bin" "${cross_compiler_libdir}/bin" || true
  exit 1
}

# The bindist settings name the build machine's tools; point them at the target ones and
# drop every build-time path (the compiler and sysroot come from the target packages)
cross_compiler_finalize_settings() {
  local settings_file="${cross_compiler_libdir}/lib/settings"
  perl -pi -e "s#${build_triple}-#${triple}-#g" "${settings_file}"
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

    setup_osx_autoconf_env
    update_settings "${BOOTSTRAP_SETTINGS}"
  else
    arch=$(uname -m)
    triple="${arch}-unknown-linux"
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
  else
    cabal_build_hadrian -j
    locate_hadrian
  fi
}

native_configure() {
  # configure wrongly detects -no-pie support with clang, see fix-no-pie-detection-configure.patch
  run_and_log configure env CONF_GCC_SUPPORTS_NO_PIE=YES ./configure \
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
  update_settings "${SRC_DIR}"/_build/stage0/lib/settings
  build_rts_headers
  hadrian_run hadrian-stage1-lib-ghc stage1:lib:ghc
  update_settings "${SRC_DIR}"/_build/stage0/lib/settings
  hadrian_run hadrian-stage2-exe-ghc-bin stage2:exe:ghc-bin --freeze1
  update_settings "${SRC_DIR}"/_build/stage1/lib/settings
  hadrian_run hadrian-stage2-lib-ghc stage2:lib:ghc --freeze1
}

# ---------------------------------------------------------------------------
# Finalisation (all lanes)
# ---------------------------------------------------------------------------

# Make the installed settings relocatable and drop build-time paths
finalize_settings() {
  local settings_file p topdir_arch
  settings_file=$(find "${PREFIX}"/lib/ -name settings | head -1)
  if [[ "${target_platform}" == osx-* ]]; then
    append_setting "C compiler flags" "-fno-lto" "${settings_file}"
    append_setting "C++ compiler flags" "-fno-lto" "${settings_file}"
    append_setting "C compiler link flags" '-v -fuse-ld=lld -fno-lto -fno-use-linker-plugin -Wl,-L$topdir/../../../lib -Wl,-rpath,$topdir/../../../lib -liconv -Wl,-L$topdir/../lib -Wl,-rpath,$topdir/../lib -liconv_compat' "${settings_file}"
    perl -pi -e 's#-undefined\s+dynamic_lookup##g; s#-dead_strip(_dylibs)?##g' "${settings_file}"
  else
    topdir_arch='$topdir'/${arch}-linux-ghc-${PKG_VERSION}
    append_setting "C compiler link flags" "-Wl,-L${topdir_arch} -Wl,-rpath,${topdir_arch} -Wl,-L"'$topdir'"/../../../lib -Wl,-rpath,"'$topdir'"/../../../lib" "${settings_file}"
    append_setting "ld flags" "-L${topdir_arch} -rpath ${topdir_arch} -L"'$topdir'"/../../../lib -rpath "'$topdir'"/../../../lib" "${settings_file}"
    perl -pi -e 's#("C compiler supports -no-pie", ")[^"]*#$1YES#' "${settings_file}"
  fi
  for p in "${BUILD_PREFIX}" "${PREFIX}"; do
    perl -pi -e "s#(-Wl,-L|-Wl,-rpath,|-L|-rpath )${p}/lib(\\s|\"|\\))#\$2#g" "${settings_file}"
  done
  use_conda_tools "${settings_file}"
  perl -pi -e "s#(${BUILD_PREFIX}|${PREFIX})/(bin|lib)/##g" "${settings_file}"
  # Build-time-only warning silencer must not ship to users
  perl -pi -e 's#\s?-Wno-unused-command-line-argument##g' "${settings_file}"
}

# GHCi loads a package's extra-libraries through the C compiler, which
# returns sysroot files (libc.so ld script, glibc 2.17 librt.so) that
# cannot be loaded into the running ghc. c, m, rt, dl and pthread are
# already in the ghc process, so give ghci a harmless list instead.
finalize_package_db() {
  if [[ "${target_platform}" != linux-* ]]; then
    return 0
  fi
  local pkgdb="${PREFIX}/lib/ghc-${PKG_VERSION}/lib/package.conf.d" conf
  # Fails if either package is missing
  ls "${pkgdb}"/ghc-prim-*.conf "${pkgdb}"/unix-*.conf
  for conf in "${pkgdb}"/ghc-prim-*.conf "${pkgdb}"/unix-*.conf; do
    grep -q '^extra-ghci-libraries:' "${conf}" || echo 'extra-ghci-libraries: util' >> "${conf}"
  done
  # A cross-built ghc-pkg cannot run on the build machine
  if [[ "${is_cross_target}" == 0 ]]; then
    "${PREFIX}/bin/ghc-pkg" recache
  fi
}

install_extras() {
  mkdir -p "${PREFIX}"/etc/bash_completion.d
  cp utils/completion/ghc.bash "${PREFIX}"/etc/bash_completion.d/ghc

  # Package cache is invalid on installation, regenerated on activation
  rm -f "${PREFIX}"/lib/*ghc-"${PKG_VERSION}"/lib/package.conf.d/package.cache
  rm -f "${PREFIX}"/lib/*ghc-"${PKG_VERSION}"/lib/package.conf.d/package.cache.lock

  mkdir -p "${PREFIX}/etc/conda/activate.d"
  cp "${RECIPE_DIR}/activate.sh" "${PREFIX}/etc/conda/activate.d/${PKG_NAME}_activate.sh"
}

# Link dynamic libraries with the -ghc<version> suffix to their unsuffixed names
link_dynamic_libs() {
  local lib base_lib
  find "${PREFIX}/lib" -name "*-ghc${PKG_VERSION}.dylib" -o -name "*-ghc${PKG_VERSION}.so" | while read -r lib; do
    base_lib="${lib//-ghc${PKG_VERSION}./.}"
    if [[ ! -e "${base_lib}" ]]; then
      ln -s "$(basename "${lib}")" "${base_lib}"
    fi
  done
}

main "$@"
