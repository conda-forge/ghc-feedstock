#!/bin/bash

# The package cache ships with the package; recache only when it is missing or stale
if command -v ghc >/dev/null 2>&1; then
  _ghc_libdir="$(ghc --print-libdir 2>/dev/null || true)"
  if [ -n "${_ghc_libdir}" ]; then
    _ghc_db="${_ghc_libdir}/package.conf.d"
    if [ ! -f "${_ghc_db}/package.cache" ] || [ -n "$(find "${_ghc_db}" -name '*.conf' -newer "${_ghc_db}/package.cache" 2>/dev/null || true)" ]; then
      ghc-pkg recache >/dev/null 2>&1 || true
    fi
  fi
fi
unset _ghc_libdir _ghc_db

# The native compiler under its conda host triplet (build.sh fills it in).
# Cross compilers set CONDA_GHC_HOST from their ghc-cross-<triplet> fragment.
export CONDA_GHC_BUILD="@HOST_TRIPLET@-ghc"
