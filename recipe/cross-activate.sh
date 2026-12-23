#!/bin/bash

# Stage1 ghc cross compiler for @CC_TARGET_PLATFORM@, on PATH as @CC_TRIPLET@-ghc
# (build.sh fills in the placeholders). Never aliased to a plain ghc.
@CC_TRIPLET@-ghc-pkg recache || true

# A cross build for @CC_TARGET_PLATFORM@ compiles its host code with this compiler
if [ "${CONDA_BUILD_CROSS_COMPILATION:-}" = "1" ] && [ "${target_platform:-}" = "@CC_TARGET_PLATFORM@" ]; then
  export CONDA_GHC_HOST="@CC_TRIPLET@-ghc"
fi
