#!/bin/bash

# rattler-build sources this in the build env of the ghc-libs output, whose prefix has
# the staged ghc-pkg but not always the libraries it links (gmp, iconv); a failed recache
# must not abort that build (cross-activate.sh does the same)
if [ "$(uname -s)" = "Darwin" ]; then
  # the ghc-pkg rpath only covers the inplace lib dir, not @rpath/libgmp.10.dylib
  DYLD_FALLBACK_LIBRARY_PATH="${CONDA_PREFIX:-${PREFIX:-}}/lib${DYLD_FALLBACK_LIBRARY_PATH:+:$DYLD_FALLBACK_LIBRARY_PATH}" ghc-pkg recache || true
else
  ghc-pkg recache || true
fi

# The native compiler under its conda host triplet (build.sh fills it in).
# Cross compilers set CONDA_GHC_HOST from their ghc-cross-<triplet> fragment.
export CONDA_GHC_BUILD="@HOST_TRIPLET@-ghc"
