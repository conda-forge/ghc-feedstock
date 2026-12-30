#!/bin/bash

# The package cache ships with the package; recache only when it is missing or stale.
# rattler-build sources this in the build env of the ghc-libs output, whose prefix has
# the staged ghc-pkg but not always the libraries it links (gmp, iconv); a failed recache
# must not abort that build (cross-activate.sh does the same)
if command -v ghc >/dev/null 2>&1; then
  _ghc_libdir="$(ghc --print-libdir 2>/dev/null || true)"
  if [ -n "${_ghc_libdir}" ]; then
    _ghc_db="${_ghc_libdir}/package.conf.d"
    if [ ! -f "${_ghc_db}/package.cache" ] || [ -n "$(find "${_ghc_db}" -name '*.conf' -newer "${_ghc_db}/package.cache" 2>/dev/null || true)" ]; then
      if [ "$(uname -s)" = "Darwin" ]; then
        # the ghc-pkg rpath only covers the inplace lib dir, not @rpath/libgmp.10.dylib
        DYLD_FALLBACK_LIBRARY_PATH="${CONDA_PREFIX:-${PREFIX:-}}/lib${DYLD_FALLBACK_LIBRARY_PATH:+:$DYLD_FALLBACK_LIBRARY_PATH}" ghc-pkg recache >/dev/null 2>&1 || true
      else
        ghc-pkg recache >/dev/null 2>&1 || true
      fi
    fi
  fi
fi
unset _ghc_libdir _ghc_db

# The native compiler under its conda host triplet (build.sh fills it in).
# Cross compilers set CONDA_GHC_HOST from their ghc-cross-<triplet> fragment.
export CONDA_GHC_BUILD="@HOST_TRIPLET@-ghc"
