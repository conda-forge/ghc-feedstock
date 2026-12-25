#!/bin/bash

ghc-pkg recache

# The native compiler under its conda host triplet (build.sh fills it in).
# Cross compilers set CONDA_GHC_HOST from their ghc-cross-<triplet> fragment.
export CONDA_GHC_BUILD="@HOST_TRIPLET@-ghc"
