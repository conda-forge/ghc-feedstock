#!/usr/bin/env bash
# Native Windows x86_64 GHC build (MinGW-w64 UCRT + GCC + GNU ld).
#
# Linear and flat on purpose: one file, no sourced modules. It is started by
# build.bat inside MSYS2 bash with these variables already exported:
#   _PREFIX, _BUILD_PREFIX, _SRC_DIR, _RECIPE_DIR   (/c/... MSYS form, for bash only)
# MSYS2_ARG_CONV_EXCL=* disables argument path conversion, so every path handed to a
# native tool (gcc, ar, ghc, cabal, hadrian, settings files) uses the mixed form
# (C:/...) in the *_M variables derived below with cygpath -m.
# Everything is derived from PREFIX/BUILD_PREFIX/SRC_DIR/RECIPE_DIR (via
# build.bat) and PKG_VERSION; nothing depends on the output name.
#
# Optional escape hatch: GHC_FIRST_PASS_TARGET=<hadrian target> stops the
# build after configure + that single target (for early CI iterations).

set -eux

# quick overflows PE/COFF relocations on 9.2, quickest is the working flavour
FLAVOUR="quickest"
hadrian_jobs=$(( ${CPU_COUNT:-1} > 4 ? 4 : ${CPU_COUNT:-1} ))
HADRIAN_FLAGS=(--flavour="${FLAVOUR}" --docs=none --progress-info=none)

PREFIX_M="$(cygpath -m "${_PREFIX}")"
BUILD_PREFIX_M="$(cygpath -m "${_BUILD_PREFIX}")"
SRC_DIR_M="$(cygpath -m "${_SRC_DIR}")"
RECIPE_DIR_M="$(cygpath -m "${_RECIPE_DIR}")"

TOOLBIN="${BUILD_PREFIX_M}/Library/bin"
TOOLBIN_U="${_BUILD_PREFIX}/Library/bin"
STUBS_LIB_DIR="${BUILD_PREFIX_M}/Library/lib"
MINGW_SYSROOT="${BUILD_PREFIX_M}/Library/x86_64-w64-mingw32/sysroot/usr/lib"

cd "${_SRC_DIR}"

echo "=== [phase 1/10] environment ==="

# Clean PATH: conda's PATH may carry unexpanded %BUILD_PREFIX% placeholders.
# Library/usr/bin holds the MSYS2 tools (m2-coreutils, m2-bash, ...).
export PATH="${_BUILD_PREFIX}/Library/bin:${_BUILD_PREFIX}/Library/usr/bin:${_BUILD_PREFIX}/ghc-bootstrap/bin:${_BUILD_PREFIX}/bin:/c/Windows/System32:/c/Windows"

export CABAL="${BUILD_PREFIX_M}/bin/cabal"
export CABAL_DIR="${SRC_DIR_M}/.cabal"
export _PYTHON="${BUILD_PREFIX_M}/python.exe"
export GHC="${BUILD_PREFIX_M}/ghc-bootstrap/bin/ghc.exe"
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

# Drop flags that do not work with MinGW (lld is MSVC mode on Windows, use bfd)
for v in CFLAGS CXXFLAGS LDFLAGS; do
  export "${v}=$(printf '%s' "${!v}" | perl -pe 's/-nostdlib//g; s/-fuse-ld=lld/-fuse-ld=bfd/g; s/-Wl,-defaultlib:[^ ]*//g; s/-fstack-protector-strong//g; s/-fms-runtime-lib=dll//g; s/-fdebug-prefix-map=[^ ]*//g; s/-isystem [^ ]*//g')"
done

export CFLAGS="-I${BUILD_PREFIX_M}/Library/include ${CFLAGS}"
export CXXFLAGS="-I${BUILD_PREFIX_M}/Library/include ${CXXFLAGS}"
export LDFLAGS="-L${BUILD_PREFIX_M}/Library/lib ${LDFLAGS}"

export TMP="$(cygpath -w "${TEMP}")"
export TMPDIR="$(cygpath -w "${TEMP}")"

# autoconf looks for m4 in bin
mkdir -p "${_BUILD_PREFIX}/bin"
cp "${_BUILD_PREFIX}/Library/usr/bin/m4.exe" "${_BUILD_PREFIX}/bin/" 2>/dev/null || true

echo "=== [phase 2/10] bootstrap GHC tweaks ==="

# windres.bat shipped with ghc-bootstrap calls findstr without a path
if [[ -f "${_BUILD_PREFIX}/ghc-bootstrap/bin/windres.bat" ]]; then
  perl -pi -e 's/findstr/C:\\Windows\\System32\\findstr/g' "${_BUILD_PREFIX}/ghc-bootstrap/bin/windres.bat"
fi

# ___chkstk_ms stub library
${CC} -c "${RECIPE_DIR_M}/support/chkstk_ms.c" -o "${SRC_DIR_M}/chkstk_ms.o"
${AR} rcs "${STUBS_LIB_DIR}/libchkstk_ms.a" "${SRC_DIR_M}/chkstk_ms.o"

# UCRT timezone symbols (__imp__timezone/__imp__tzname) needed by the bootstrap time package
${CC} -c "${RECIPE_DIR_M}/support/mingw32_stubs.c" -o "${SRC_DIR_M}/mingw32_stubs.o"
${AR} rcs "${STUBS_LIB_DIR}/libmingw32_stubs.a" "${SRC_DIR_M}/mingw32_stubs.o"
export LDFLAGS="${LDFLAGS} -lchkstk_ms"

# windres wrapper
cp "${_RECIPE_DIR}/support/windres.bat" "${TOOLBIN_U}/"

# Bootstrap settings: conda MinGW toolchain with C:/ paths (GHC cannot exec /c/... paths)
settings_file="${_BUILD_PREFIX}/ghc-bootstrap/lib/settings"
perl -pi -e "s#(C compiler command\", \")[^\"]*#\$1${TOOLBIN}/x86_64-w64-mingw32-gcc.exe#" "${settings_file}"
perl -pi -e "s#(Haskell CPP command\", \")[^\"]*#\$1${TOOLBIN}/x86_64-w64-mingw32-gcc.exe#" "${settings_file}"
perl -pi -e "s#(C\+\+ compiler command\", \")[^\"]*#\$1${TOOLBIN}/x86_64-w64-mingw32-g++.exe#" "${settings_file}"
perl -pi -e "s#(ld command\", \")[^\"]*#\$1${TOOLBIN}/x86_64-w64-mingw32-ld.exe#" "${settings_file}"
perl -pi -e "s#(Merge objects command\", \")[^\"]*#\$1${TOOLBIN}/x86_64-w64-mingw32-ld.exe#" "${settings_file}"
perl -pi -e "s#(ar command\", \")[^\"]*#\$1${TOOLBIN}/x86_64-w64-mingw32-ar.exe#" "${settings_file}"
perl -pi -e "s#(ranlib command\", \")[^\"]*#\$1${TOOLBIN}/x86_64-w64-mingw32-ranlib.exe#" "${settings_file}"
perl -pi -e "s#(dllwrap command\", \")[^\"]*#\$1false#" "${settings_file}"
perl -pi -e "s#(windres command\", \")[^\"]*#\$1${TOOLBIN}/windres.bat#" "${settings_file}"
perl -pi -e "s#-I\\\$tooldir/mingw/include#-I${BUILD_PREFIX_M}/Library/include#g" "${settings_file}"
perl -pi -e "s#(C compiler flags\", \")([^\"]*)#\$1\$2 -I${BUILD_PREFIX_M}/Library/include -I${PREFIX_M}/Library/include#" "${settings_file}"
perl -pi -e "s#(C\+\+ compiler flags\", \")([^\"]*)#\$1\$2 -I${BUILD_PREFIX_M}/Library/include -I${PREFIX_M}/Library/include#" "${settings_file}"
perl -pi -e "s#(Haskell CPP flags\", \")[^\"]*#\$1-E -undef -traditional-cpp -I${BUILD_PREFIX_M}/Library/include -I${PREFIX_M}/Library/include#" "${settings_file}"
perl -pi -e "s#(C compiler link flags\", \")([^\"]*)#\$1\$2 -L${STUBS_LIB_DIR} -lmingw32_stubs#" "${settings_file}"
perl -pi -e "s#(ld flags\", \")([^\"]*)#\$1\$2 -L${STUBS_LIB_DIR} -lmingw32_stubs#" "${settings_file}"
# GNU ld (bfd), never lld, on MinGW
perl -pi -e 's/-fuse-ld=lld/-fuse-ld=bfd/g' "${settings_file}"
cat "${settings_file}"

# bootstrap time package references the UCRT-less timezone symbols; link the stubs
time_conf=$(find "${_BUILD_PREFIX}/ghc-bootstrap/lib/package.conf.d" -name "time-*.conf" | head -1)
if grep -q "extra-lib-dirs:" "${time_conf}"; then
  perl -pi -e "s#(extra-lib-dirs:.*)#\$1 ${STUBS_LIB_DIR}#" "${time_conf}"
else
  echo "extra-lib-dirs: ${STUBS_LIB_DIR}" >> "${time_conf}"
fi
if grep -q "extra-libraries:" "${time_conf}"; then
  perl -pi -e "s#(extra-libraries:.*)#\$1 mingw32_stubs#" "${time_conf}"
else
  echo "extra-libraries: mingw32_stubs" >> "${time_conf}"
fi
"${BUILD_PREFIX_M}/ghc-bootstrap/bin/ghc-pkg" recache
cat "${time_conf}"

"${GHC}" --version

echo "=== [phase 3/10] cabal + hadrian ==="

rm -rf "${_SRC_DIR}/.cabal" "${HOME}/.cabal"
mkdir -p "${_SRC_DIR}/.cabal"
"${CABAL}" user-config init
"${CABAL}" v2-update

# Hadrian is linked against the bootstrap time package: pass the stubs explicitly.
# -j1: parallel ghc-pkg updates race on package.cache.
(cd "${_SRC_DIR}/hadrian" && "${CABAL}" v2-build -j1 \
  --ghc-options="-optl-L${STUBS_LIB_DIR} -optl-lmingw32_stubs" hadrian)
hadrian_bin=$(find "${_SRC_DIR}/hadrian/dist-newstyle" -name hadrian.exe -type f | head -1)
test -f "${hadrian_bin}"
# Hadrian 9.2 races on DerivedConstants.h with many jobs
hadrian=("${hadrian_bin}" "-j${hadrian_jobs}" --directory "${SRC_DIR_M}")

echo "=== [phase 4/10] configure ==="

export ac_cv_lib_ffi_ffi_call=yes
export ac_cv_use_system_libffi=yes
export UseSystemMingw=YES
export WindowsToolchainAutoconf=NO
export WINDOWS_TOOLCHAIN_AUTOCONF=no
export UseSystemFfi=YES
export CXX_STD_LIB_LIBS="stdc++"

# configure reads these from the environment, not from the bootstrap settings
for t in ADDR2LINE:addr2line AS:as CXXFILT:c++filt ELFEDIT:elfedit GPROF:gprof NM:nm OBJCOPY:objcopy OBJDUMP:objdump READELF:readelf SIZE:size STRINGS:strings STRIP:strip; do
  export "${t%%:*}=${TOOLBIN}/x86_64-w64-mingw32-${t##*:}.exe"
done
export ac_cv_prog_CC="${CC}"
export ac_cv_prog_CXX="${CXX}"
export ac_cv_prog_CPP="${CPP}"
export ac_cv_prog_AR="${AR}"
export ac_cv_prog_LD="${LD}"
export ac_cv_prog_NM="${NM}"
export ac_cv_prog_RANLIB="${RANLIB}"
export ac_cv_prog_STRIP="${STRIP}"
export ac_cv_prog_OBJDUMP="${OBJDUMP}"

./configure \
  --prefix="${PREFIX_M}" \
  --enable-distro-toolchain \
  --with-intree-gmp=no \
  --with-system-libffi=yes \
  --with-curses-includes="${PREFIX_M}/Library/include" \
  --with-curses-libraries="${PREFIX_M}/Library/lib" \
  --with-ffi-includes="${PREFIX_M}/Library/include" \
  --with-ffi-libraries="${PREFIX_M}/Library/lib" \
  --with-gmp-includes="${PREFIX_M}/Library/include" \
  --with-gmp-libraries="${PREFIX_M}/Library/lib" \
  --with-iconv-includes="${PREFIX_M}/Library/include" \
  --with-iconv-libraries="${PREFIX_M}/Library/lib"

# Hadrian system.config
config_file="${_SRC_DIR}/hadrian/cfg/system.config"
perl -pi -e "s#(^python\\s*=).*#\$1 ${_PYTHON}#" "${config_file}"
perl -pi -e "s#%PREFIX%#${PREFIX_M}#g; s#%BUILD_PREFIX%#${BUILD_PREFIX_M}#g; s#%SRC_DIR%#${SRC_DIR_M}#g" "${config_file}"
# Cabal mangles absolute /c/... paths into relative ones; use C:/...
perl -pi -e 's#^([a-z-]+dir)\s*=\s*/c/#$1 = C:/#g' "${config_file}"
perl -pi -e 's#^use-system-mingw\s*=\s*.*$#use-system-mingw = YES#' "${config_file}"
perl -pi -e 's#^windows-toolchain-autoconf\s*=\s*.*$#windows-toolchain-autoconf = NO#' "${config_file}"
perl -pi -e 's#^use-system-ffi\s*=\s*.*$#use-system-ffi = YES#' "${config_file}"
perl -pi -e 's#^intree-gmp\s*=\s*.*#intree-gmp = NO#' "${config_file}"

if [[ -n "${GHC_FIRST_PASS_TARGET:-}" ]]; then
  echo "=== [first pass] building only ${GHC_FIRST_PASS_TARGET} ==="
  "${hadrian[@]}" "${HADRIAN_FLAGS[@]}" "${GHC_FIRST_PASS_TARGET}"
  echo "GHC_FIRST_PASS_TARGET=${GHC_FIRST_PASS_TARGET} built; stopping on purpose (exit 1) so no package is produced." >&2
  exit 1
fi

echo "=== [phase 5/10] stage1 exe ==="

"${hadrian[@]}" "${HADRIAN_FLAGS[@]}" stage1:exe:ghc-bin

# stage0 settings now exist: add include paths for ffi.h, gmp.h, ... before building libraries
stage0_settings="${_SRC_DIR}/_build/stage0/lib/settings"
perl -pi -e "s#(C compiler flags\", \")([^\"]*)(\")#\$1\$2 -I${PREFIX_M}/Library/include -I${BUILD_PREFIX_M}/Library/include\$3#" "${stage0_settings}"
perl -pi -e "s#(C\+\+ compiler flags\", \")([^\"]*)(\")#\$1\$2 -I${PREFIX_M}/Library/include -I${BUILD_PREFIX_M}/Library/include\$3#" "${stage0_settings}"
grep "C compiler flags\|C++ compiler flags" "${stage0_settings}"

echo "=== [phase 6/10] stage1 lib ==="

# Generate RTS headers first; hadrian 9.2 does not order them before rts C compiles
"${hadrian[@]}" "${HADRIAN_FLAGS[@]}" _build/stage1/lib/DerivedConstants.h _build/stage1/lib/ghcautoconf.h _build/stage1/lib/ghcplatform.h
"${hadrian[@]}" "${HADRIAN_FLAGS[@]}" stage1:lib:ghc

echo "=== [phase 7/10] stage2 exe ==="

"${hadrian[@]}" "${HADRIAN_FLAGS[@]}" stage2:exe:ghc-bin --freeze1
"${_SRC_DIR}/_build/stage1/bin/ghc.exe" --version || echo "WARNING: stage1 ghc.exe --version failed (exit $?)"

# stage1 settings (created by stage2:exe:ghc-bin) drive the installed GHC and stage2 libs
stage1_settings="${_SRC_DIR}/_build/stage1/lib/settings"
link_flags="-Wl,--subsystem,console -Wl,--enable-auto-import -Wl,--disable-dynamicbase -Wl,--disable-high-entropy-va -Wl,--image-base=0x10000 -Xlinker -L${STUBS_LIB_DIR} -Xlinker -L${MINGW_SYSROOT}"
link_flags="${link_flags} -Xlinker -lmoldname -Xlinker -lmingwex -Xlinker -lmingw32 -Xlinker -lchkstk_ms -Xlinker -lgcc -Xlinker -lucrt -Xlinker -lkernel32 -Xlinker -ladvapi32"
ld_flags="--subsystem,console --enable-auto-import --disable-dynamicbase --disable-high-entropy-va --image-base=0x10000 -L${STUBS_LIB_DIR} -L${MINGW_SYSROOT} -lmoldname -lmingwex -lmingw32 -lchkstk_ms -lgcc -lucrt -lkernel32 -ladvapi32"
perl -pi -e "s#(C compiler link flags\", \")#\$1${link_flags} #" "${stage1_settings}"
perl -pi -e "s#(ld flags\", \")#\$1${ld_flags} #" "${stage1_settings}"

# touchy was built with stage0 settings (no --enable-auto-import); stage1 ghc needs a working one
touchy_out="${_SRC_DIR}/_build/stage1/lib/bin/touchy.exe"
rm -f "${touchy_out}"
mkdir -p "$(dirname "${touchy_out}")"
"${CC}" "${SRC_DIR_M}/utils/touchy/touchy.c" -o "$(cygpath -m "${touchy_out}")" \
  -Wl,--enable-auto-import -Wl,--disable-dynamicbase -Wl,--disable-high-entropy-va \
  -Wl,--image-base=0x10000 -lucrt -lkernel32
test -f "${touchy_out}"

echo "=== [phase 8/10] stage2 lib ==="

"${hadrian[@]}" "${HADRIAN_FLAGS[@]}" stage2:lib:ghc --freeze1

# Fake mingw tree for the bindist rules; created only now so it cannot shadow stage builds
mkdir -p "${_SRC_DIR}/_build/mingw"/{include,lib,bin,share}
for d in include lib bin share; do
  echo "conda-forge provides the MinGW toolchain" > "${_SRC_DIR}/_build/mingw/${d}/__placeholder__"
done

echo "=== [phase 9/10] binary distribution + install ==="

"${hadrian[@]}" "${HADRIAN_FLAGS[@]}" binary-dist-dir --prefix="${PREFIX_M}"--freeze1 --freeze2
bindist_dir=$(find "${_SRC_DIR}/_build/bindist" -maxdepth 1 -name "ghc-${PKG_VERSION}-*" -type d | head -1)
test -n "${bindist_dir}"
cp -r "${bindist_dir}"/* "${_PREFIX}"/

# Use the conda-forge toolchain instead of the bundled mingw
rm -rf "${_PREFIX}/lib/mingw"
mkdir -p "${_PREFIX}/lib/mingw"/{include,lib,bin,share}
for d in include lib bin share; do
  echo "conda-forge provides the MinGW toolchain" > "${_PREFIX}/lib/mingw/${d}/__unused__"
done

installed_settings=$(find "${_PREFIX}/lib" -name settings | head -1)
perl -pi -e 's#((?:C compiler|C\+\+ compiler|Haskell CPP|ld|Merge objects|ar|ranlib) command",\s*")[^"]*-(gcc|g\+\+|ld|ar|ranlib)(?:.exe)?#$1x86_64-w64-mingw32-$2.exe#' "${installed_settings}"
perl -pi -e 's#(compiler link flags",\s*"[^"]*)#$1 -Wl,-L\$topdir/../../lib#' "${installed_settings}"
perl -pi -e 's#(ld flags",\s*"[^"]*)#$1 -L\$topdir/../../lib#' "${installed_settings}"

echo "=== [phase 10/10] activation script ==="

# Package cache is invalid after installation; regenerated on activation
rm -f "${_PREFIX}"/lib/package.conf.d/package.cache "${_PREFIX}"/lib/package.conf.d/package.cache.lock
mkdir -p "${_PREFIX}/etc/conda/activate.d"
cp "${_RECIPE_DIR}/activate.bat" "${_PREFIX}/etc/conda/activate.d/ghc_activate.bat"

ls -la "${_PREFIX}/bin"
echo "=== done ==="
