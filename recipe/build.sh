#!/bin/bash

set -exu

# Hadrian 9.2 races on DerivedConstants.h with many jobs
hadrian_jobs=$(( ${CPU_COUNT:-1} > 4 ? 4 : ${CPU_COUNT:-1} ))

export MergeObjsCmd=${LD_GOLD:-${LD}}
export M4=${BUILD_PREFIX}/bin/m4
export PYTHON=${BUILD_PREFIX}/bin/python
export PATH=${BUILD_PREFIX}/ghc-bootstrap/bin${PATH:+:}${PATH:-}

export CABAL="${BUILD_PREFIX}/bin/cabal"
export CABAL_DIR="${SRC_DIR}/.cabal"

# Append $2 to the value of settings key $1 in file $3 (once)
append_setting() {
  KEY="$1" VAL="$2" perl -pi -e 's#("\Q$ENV{KEY}\E", ")([^"]*)#$1.$2.(index($2,$ENV{VAL})<0 ? " $ENV{VAL}" : "")#e' "$3"
}

# Use the prefixed conda tools in a GHC settings file
use_conda_tools() {
  TC="${CONDA_TOOLCHAIN_HOST}" perl -pi -e 's#"[/\w]*?(ar|clang|clang\+\+|ld|ranlib|llc|objdump|opt)"#"$ENV{TC}-$1"#' "$1"
}

update_settings() {
  append_setting "C compiler flags" "${extra_cflags}" "$1"
  append_setting "C++ compiler flags" "${extra_cflags}" "$1"
  append_setting "C compiler link flags" "${extra_link}" "$1"
  append_setting "ld flags" "${extra_ld}" "$1"
  use_conda_tools "$1"
  if [[ "${target_platform}" == osx-* ]]; then
    perl -pi -e 's#("ar command", ")[^"]*#$1llvm-ar#; s#("ar flags", ")[^"]*#$1qcs#' "$1"
    TC="${CONDA_TOOLCHAIN_HOST}" perl -pi -e 's#("(clang|llc|opt|ranlib) command", ")[^"]*#$1$ENV{TC}-$2#' "$1"
  fi
}

# Shim so that linking against conda-forge libiconv resolves _iconv_open
build_iconv_compat() {
  mkdir -p "${PREFIX}/lib/ghc-${PKG_VERSION}/lib"
  ${CC} -dynamiclib -o "${PREFIX}/lib/ghc-${PKG_VERSION}/lib/libiconv_compat.dylib" "${RECIPE_DIR}/osx_iconv_compat.c" \
    -L"${PREFIX}/lib" -liconv \
    -Wl,-rpath,"${PREFIX}/lib" \
    -install_name "${PREFIX}/lib/ghc-${PKG_VERSION}/lib/libiconv_compat.dylib"
}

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

mkdir -p "${CABAL_DIR}" && "${CABAL}" user-config init
"${CABAL}" v2-update

# Cross-built lanes: a ${target_platform} ghc compiled on a ${build_platform} machine
if [[ "${build_platform:-${target_platform}}" != "${target_platform}" ]]; then
  is_cross=1
else
  is_cross=0
fi

if [[ "${is_cross}" == 1 ]]; then
  # ===========================================================================
  # CROSS: stage0 = build-machine ghc, stage1 = build->target cross compiler,
  # stage2 = target ghc (built by stage1), installed from the hadrian bindist
  # ===========================================================================
  build_triple="${CONDA_TOOLCHAIN_BUILD}"
  triple="${CONDA_TOOLCHAIN_HOST}"
  unset build_alias
  unset host_alias

  # Stage0 tools run on the build machine
  export CC_STAGE0="${CC_FOR_BUILD:-${BUILD_PREFIX}/bin/${build_triple}-clang}"
  export LD_STAGE0="${BUILD_PREFIX}/bin/${build_triple}-ld"
  export AR_STAGE0="${BUILD_PREFIX}/bin/${build_triple}-ar"

  cross_args=()
  if [[ "${target_platform}" == osx-* ]]; then
    ghc_build="${build_triple}"
    ghc_target="${triple}"
    stage0_cflags="--target=${build_triple}"
    target_cflags=""
    extra_cflags="-fno-lto -Wno-strict-prototypes"
    extra_link="-fno-lto -Wl,-L${PREFIX}/lib -Wl,-liconv -Wl,-L${PREFIX}/lib/ghc-${PKG_VERSION}/lib -Wl,-liconv_compat"
    extra_ld="-L${PREFIX}/lib -liconv -L${PREFIX}/lib/ghc-${PKG_VERSION}/lib -liconv_compat"

    build_iconv_compat

    export AR_STAGE0="${BUILD_PREFIX}/bin/llvm-ar"
    export CXX_STD_LIB_LIBS="c++ c++abi"
    export AR=llvm-ar
    export ac_cv_path_ac_pt_CC=""
    export ac_cv_path_ac_pt_CXX=""
    export DEVELOPER_DIR=""
    for tool in AR CC CXX LD RANLIB; do
      export ac_cv_prog_${tool}="${!tool}"
      export ac_cv_path_${tool}="${!tool}"
    done
  else
    ghc_build="${build_triple%%-*}-unknown-linux-gnu"
    ghc_target="${triple%%-*}-unknown-linux-gnu"
    # Two sysroots: build machine for stage0, target for stage1/stage2
    stage0_cflags="--sysroot=${BUILD_PREFIX}/${build_triple}/sysroot"
    target_cflags="--sysroot=${BUILD_PREFIX}/${triple}/sysroot"
    extra_cflags="-Wno-strict-prototypes ${target_cflags}"
    extra_link="${target_cflags} -Wl,-L${PREFIX}/lib -Wl,-rpath,${PREFIX}/lib"
    extra_ld="-L${PREFIX}/lib -rpath ${PREFIX}/lib"
    cross_args+=(--disable-numa)

    for tool in AR:ar AS:as CC:clang CXX:clang++ LD:ld NM:nm OBJDUMP:objdump RANLIB:ranlib; do
      export "ac_cv_path_${tool%%:*}=${BUILD_PREFIX}/bin/${triple}-${tool#*:}"
    done
    # The target glibc 2.17 has no statx
    export ac_cv_func_statx=no
    export ac_cv_have_decl_statx=no
    # The build-arch clang activation runs first and the host one prepends its flags
    # and backs up the previous value in CONDA_BACKUP_<VAR>, so <VAR> is
    # "<host flags> <CONDA_BACKUP_VAR>": drop that suffix to keep host-only flags.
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

    stage0_settings=$(find "${BUILD_PREFIX}/ghc-bootstrap" -name settings | head -n 1)
    append_setting "C compiler flags" "${stage0_cflags}" "${stage0_settings}"
    append_setting "C compiler link flags" "${stage0_cflags}" "${stage0_settings}"
  fi

  # configure wrongly detects -no-pie support with clang, see fix-no-pie-detection-configure.patch
  CONF_GCC_SUPPORTS_NO_PIE=YES ./configure \
    --build="${ghc_build}" --host="${ghc_build}" --target="${ghc_target}" \
    "${cross_args[@]}" "${CONFIGURE_ARGS[@]}"

  system_config="${SRC_DIR}"/hadrian/cfg/system.config
  perl -pi -e "s#${BUILD_PREFIX}/bin/##" "${system_config}"
  # binary-dist runs "sh <autoreconf>" in distrib/; conda's autoreconf is a perl script
  autoreconf_sh="${SRC_DIR}/autoreconf.sh"
  printf '#!/bin/sh\nexec "%s" "$@"\n' "${BUILD_PREFIX}/bin/autoreconf" > "${autoreconf_sh}"
  chmod +x "${autoreconf_sh}"
  perl -pi -e "s#^(autoreconf[ \\t]*=).*#\$1 ${autoreconf_sh}#" "${system_config}"
  if [[ "${target_platform}" == osx-* ]]; then
    perl -pi -e 's#(=\s+)(ar)$#$1llvm-$2#' "${system_config}"
    perl -pi -e "s#^(system-ar[ \\t]*=).*#\$1 ${AR_STAGE0}#" "${system_config}"
    perl -pi -e "s#^(conf-cc-args-stage0[ \\t]*=).*#\$1 ${stage0_cflags}#" "${system_config}"
    # Target libraries in PREFIX must not reach the stage0 link
    perl -pi -e 's#^((ffi|iconv)-lib-dir[ \t]*=).*#$1#' "${system_config}"
  else
    perl -pi -e "s#^(conf-cc-args-stage0[ \\t]*=)#\$1 ${stage0_cflags}#" "${system_config}"
  fi
  perl -pi -e "s#(=\\s+)(ar|clang|clang\\+\\+|llc|nm|opt|ranlib)\$#\$1${triple}-\$2#" "${system_config}"
  perl -pi -e "s#^(conf-cc-args-stage[12][ \\t]*=)#\$1 ${target_cflags}#" "${system_config}"
  perl -pi -e "s#^(conf-gcc-linker-args-stage[12][ \\t]*=)#\$1 ${target_cflags} -Wl,-L${PREFIX}/lib -Wl,-rpath,${PREFIX}/lib#" "${system_config}"
  perl -pi -e "s#^(conf-ld-linker-args-stage[12][ \\t]*=)#\$1 -L${PREFIX}/lib -rpath ${PREFIX}/lib#" "${system_config}"
  perl -pi -e "s#^(conf-gcc-linker-args-stage0[ \\t]*=).*#\$1 ${stage0_cflags} -Wl,-L${BUILD_PREFIX}/lib -Wl,-rpath,${BUILD_PREFIX}/lib#" "${system_config}"
  perl -pi -e "s#^(conf-ld-linker-args-stage0[ \\t]*=).*#\$1 -L${BUILD_PREFIX}/lib -rpath ${BUILD_PREFIX}/lib#" "${system_config}"
  # 9.2.8 sets touchy.exe on all platforms; force the system gmp
  perl -pi -e 's#\$\$topdir/bin/touchy\.exe#touch#; s#^(intree-gmp[ \t]*=).*#$1 NO#' "${system_config}"
  cat "${system_config}"

  # Hadrian and stage0 are built for the build machine
  export CFLAGS="${stage0_cflags}"
  export CXXFLAGS="${stage0_cflags}"
  export CPPFLAGS=""
  export LDFLAGS="-L${BUILD_PREFIX}/lib -Wl,-rpath,${BUILD_PREFIX}/lib"
  (cd "${SRC_DIR}"/hadrian/ && ${CABAL} v2-build -j"${hadrian_jobs}" \
    --with-ghc="${BUILD_PREFIX}/ghc-bootstrap/bin/ghc" --with-gcc="${CC_STAGE0}" --with-ar="${AR_STAGE0}" --with-ld="${LD_STAGE0}" hadrian)
  hadrian_bin=$(find "${SRC_DIR}"/hadrian/dist-newstyle/build -name hadrian -type f | head -1)
  hadrian=("${hadrian_bin}" "-j${hadrian_jobs}" --directory "${SRC_DIR}")

  # Generate RTS headers first; hadrian 9.2 does not order them before rts C compiles,
  # and genapply force-includes the stage1 (target) headers, see fix-genapply-cross-target-regs.patch
  "${hadrian[@]}" _build/stage1/lib/DerivedConstants.h _build/stage1/lib/ghcautoconf.h _build/stage1/lib/ghcplatform.h "${HADRIAN_FLAGS[@]}"
  "${hadrian[@]}" stage1:exe:ghc-bin "${HADRIAN_FLAGS[@]}"
  update_settings "${SRC_DIR}"/_build/stage0/lib/settings
  # The osx stage1 -dynamic-too build races on .dyn_hi files; retry
  for attempt in 1 2 3; do
    "${hadrian[@]}" stage1:lib:ghc "${HADRIAN_FLAGS[@]}" && break
    [[ ${attempt} -lt 3 ]]
  done
  update_settings "${SRC_DIR}"/_build/stage0/lib/settings
  "${hadrian[@]}" stage2:exe:ghc-bin "${HADRIAN_FLAGS[@]}" --freeze1
  "${hadrian[@]}" binary-dist --prefix="${PREFIX}" "${HADRIAN_FLAGS[@]}" --freeze1 --freeze2

  # The bindist configure runs on the build machine
  bindist_dir=$(find "${SRC_DIR}"/_build/bindist -maxdepth 1 -type d -name "ghc-${PKG_VERSION}-*" | head -1)
  (
    cd "${bindist_dir}"
    # The activated CC/CXX are the target compilers; configure must run its test programs here
    CC="${CC_STAGE0}" CXX="${BUILD_PREFIX}/bin/${build_triple}-clang++" \
      ac_cv_path_CC="${CC_STAGE0}" ac_cv_path_CXX="${BUILD_PREFIX}/bin/${build_triple}-clang++" \
      ac_cv_prog_CC="${CC_STAGE0}" ac_cv_prog_CXX="${BUILD_PREFIX}/bin/${build_triple}-clang++" \
      CFLAGS="" CXXFLAGS="" LDFLAGS="" \
      ./configure --prefix="${PREFIX}" --target="${ghc_target}"
    # No update_package_db: the target ghc-pkg cannot run here
    make install_bin install_lib install_includes
  )

  # Drop the <target>- prefix hadrian puts on the cross programs (and maybe the lib dir);
  # the ghc/ghci wrappers and the settings "unlit command" use the unprefixed names
  cross_prefix="${bindist_dir##*/ghc-${PKG_VERSION}-}-"
  if [[ -d "${PREFIX}/lib/${cross_prefix}ghc-${PKG_VERSION}" ]]; then
    mv "${PREFIX}/lib/${cross_prefix}ghc-${PKG_VERSION}" "${PREFIX}/lib/ghc-${PKG_VERSION}"
    ln -s "ghc-${PKG_VERSION}" "${PREFIX}/lib/${cross_prefix}ghc-${PKG_VERSION}"
  fi
  # The bindist Makefile writes "./" into the wrapper paths
  for wrapper in "${PREFIX}"/bin/*; do
    if grep -q '^exeprog=' "${wrapper}"; then
      perl -pi -e 's#^(exeprog=")\./#$1#; s#(/bin/)\./#$1#' "${wrapper}"
    fi
  done
  for dir in "${PREFIX}/bin" "${PREFIX}/lib/ghc-${PKG_VERSION}/bin" "${PREFIX}/lib/ghc-${PKG_VERSION}/lib/bin"; do
    for prog in "${dir}/${cross_prefix}"*; do
      [[ -e "${prog}" ]] || continue
      [[ -e "${dir}/${prog##*/${cross_prefix}}" ]] || ln -s "${prog##*/}" "${dir}/${prog##*/${cross_prefix}}"
    done
  done

  # The installed settings name the build-machine tools; point them at the target ones
  perl -pi -e "s#${build_triple}-#${triple}-#g" "${PREFIX}/lib/ghc-${PKG_VERSION}/lib/settings"
  arch_dir=$(find "${PREFIX}/lib/ghc-${PKG_VERSION}/lib" -maxdepth 1 -type d -name "*-ghc-${PKG_VERSION}" | head -1)
  arch=$(basename "${arch_dir}")
  arch=${arch%%-*}
else
  if [[ "${target_platform}" == osx-* ]]; then
    # build_alias/host_alias interfere with configure scripts
    unset build_alias
    unset host_alias

    triple="${CONDA_TOOLCHAIN_HOST}"
    extra_cflags="-fno-lto -Wno-strict-prototypes"
    extra_link="-fno-lto -Wl,-L${PREFIX}/lib -Wl,-liconv -Wl,-L${PREFIX}/lib/ghc-${PKG_VERSION}/lib -Wl,-liconv_compat"
    extra_ld="-L${PREFIX}/lib -liconv -L${PREFIX}/lib/ghc-${PKG_VERSION}/lib -liconv_compat"

    build_iconv_compat

    # osx-arm64: DYLD_INSERT_LIBRARIES aborts arm64e system binaries; use the
    # fallback path so stage1 tools find conda dylibs (libtinfow) without
    # shadowing system libraries
    if [[ "${target_platform}" != "osx-arm64" ]]; then
      export DYLD_INSERT_LIBRARIES="${PREFIX}/lib/libiconv.dylib:${PREFIX}/lib/ghc-${PKG_VERSION}/lib/libiconv_compat.dylib"
      export DYLD_LIBRARY_PATH="${BUILD_PREFIX}/lib:${PREFIX}/lib:${DYLD_LIBRARY_PATH:-}"
    else
      export DYLD_FALLBACK_LIBRARY_PATH="${PREFIX}/lib:${BUILD_PREFIX}/lib:/usr/local/lib:/usr/lib"
    fi

    # Only archiver that avoids mismatched arch errors when linking
    export AR=llvm-ar
    export ac_cv_path_ac_pt_CC=""
    export ac_cv_path_ac_pt_CXX=""
    export DEVELOPER_DIR=""
    for tool in AR CC CXX LD RANLIB; do
      export ac_cv_prog_${tool}="${!tool}"
      export ac_cv_path_${tool}="${!tool}"
    done

    update_settings "$(find "${BUILD_PREFIX}"/ghc-bootstrap -name settings | head -n 1)"
    hadrian=("${SRC_DIR}"/hadrian/build "-j${hadrian_jobs}")
  else
    arch=$(uname -m)
    triple="${arch}-unknown-linux"
    extra_cflags="-Wno-strict-prototypes"
    extra_link="-Wl,-L${BUILD_PREFIX}/lib -Wl,-L${PREFIX}/lib -Wl,-rpath,${BUILD_PREFIX}/lib -Wl,-rpath,${PREFIX}/lib"
    extra_ld="-L${BUILD_PREFIX}/lib -L${PREFIX}/lib -rpath ${BUILD_PREFIX}/lib -rpath ${PREFIX}/lib"

    export LIBRARY_PATH="${BUILD_PREFIX}/lib:${PREFIX}/lib${LIBRARY_PATH:+:}${LIBRARY_PATH:-}"
    export LD_LIBRARY_PATH="${BUILD_PREFIX}/lib:${PREFIX}/lib${LD_LIBRARY_PATH:+:}${LD_LIBRARY_PATH:-}"

    (cd "${SRC_DIR}"/hadrian/ && ${CABAL} v2-build -j hadrian)
    hadrian_bin=$(find "${SRC_DIR}"/hadrian/dist-newstyle/build -name hadrian -type f | head -1)
    hadrian=("${hadrian_bin}" "-j${hadrian_jobs}" --directory "${SRC_DIR}")
  fi

  # configure wrongly detects -no-pie support with clang, see fix-no-pie-detection-configure.patch
  CONF_GCC_SUPPORTS_NO_PIE=YES ./configure --build="${triple}" --host="${triple}" "${CONFIGURE_ARGS[@]}"

  if [[ "${target_platform}" == osx-* ]]; then
    system_config="${SRC_DIR}"/hadrian/cfg/system.config
    perl -pi -e "s#${BUILD_PREFIX}/bin/##" "${system_config}"
    perl -pi -e 's#(=\s+)(ar)$#$1llvm-$2#' "${system_config}"
    perl -pi -e "s#(=\\s+)(clang|clang\\+\\+|llc|nm|opt|ranlib)\$#\$1${triple}-\$2#" "${system_config}"
    perl -pi -e "s#(conf-gcc-linker-args-stage[12].*?= )#\$1-Wl,-L${PREFIX}/lib -Wl,-rpath,${PREFIX}/lib #" "${system_config}"
    perl -pi -e "s#(conf-ld-linker-args-stage[12].*?= )#\$1-L${PREFIX}/lib -rpath ${PREFIX}/lib #" "${system_config}"
  fi

  "${hadrian[@]}" stage1:exe:ghc-bin "${HADRIAN_FLAGS[@]}"
  update_settings "${SRC_DIR}"/_build/stage0/lib/settings
  # Generate RTS headers first; hadrian 9.2 does not order them before rts C compiles
  "${hadrian[@]}" _build/stage1/lib/DerivedConstants.h _build/stage1/lib/ghcautoconf.h _build/stage1/lib/ghcplatform.h "${HADRIAN_FLAGS[@]}"
  "${hadrian[@]}" stage1:lib:ghc "${HADRIAN_FLAGS[@]}"
  update_settings "${SRC_DIR}"/_build/stage0/lib/settings
  "${hadrian[@]}" stage2:exe:ghc-bin "${HADRIAN_FLAGS[@]}" --freeze1
  update_settings "${SRC_DIR}"/_build/stage1/lib/settings
  "${hadrian[@]}" stage2:lib:ghc "${HADRIAN_FLAGS[@]}" --freeze1
  "${hadrian[@]}" install --prefix="${PREFIX}" "${HADRIAN_FLAGS[@]}" --freeze1 --freeze2
fi

# Make the installed settings relocatable and drop build-time paths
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

# GHCi loads a package's extra-libraries through the C compiler, which
# returns sysroot files (libc.so ld script, glibc 2.17 librt.so) that
# cannot be loaded into the running ghc. c, m, rt, dl and pthread are
# already in the ghc process, so give ghci a harmless list instead.
if [[ "${target_platform}" == linux-* ]]; then
  _pkgdb="${PREFIX}/lib/ghc-${PKG_VERSION}/lib/package.conf.d"
  ls "${_pkgdb}"/ghc-prim-*.conf "${_pkgdb}"/unix-*.conf
  for conf in "${_pkgdb}"/ghc-prim-*.conf "${_pkgdb}"/unix-*.conf; do
    grep -q '^extra-ghci-libraries:' "${conf}" || echo 'extra-ghci-libraries: util' >> "${conf}"
  done
  # A cross-built ghc-pkg cannot run on the build machine
  if [[ "${is_cross}" == 0 ]]; then
    "${PREFIX}/bin/ghc-pkg" recache
  fi
fi

mkdir -p "${PREFIX}"/etc/bash_completion.d
cp utils/completion/ghc.bash "${PREFIX}"/etc/bash_completion.d/ghc

# Package cache is invalid on installation, regenerated on activation
rm -f "${PREFIX}"/lib/*ghc-"${PKG_VERSION}"/lib/package.conf.d/package.cache
rm -f "${PREFIX}"/lib/*ghc-"${PKG_VERSION}"/lib/package.conf.d/package.cache.lock

mkdir -p "${PREFIX}/etc/conda/activate.d"
cp "${RECIPE_DIR}/activate.sh" "${PREFIX}/etc/conda/activate.d/${PKG_NAME}_activate.sh"

# Link dynamic libraries with the -ghc<version> suffix to their unsuffixed names
find "${PREFIX}/lib" -name "*-ghc${PKG_VERSION}.dylib" -o -name "*-ghc${PKG_VERSION}.so" | while read -r lib; do
  base_lib="${lib//-ghc${PKG_VERSION}./.}"
  if [[ ! -e "${base_lib}" ]]; then
    ln -s "$(basename "${lib}")" "${base_lib}"
  fi
done
