#!/bin/bash

if [ "${CONDA_GHC_HOST:-}" = "@CC_TRIPLET@-ghc" ]; then
  unset CONDA_GHC_HOST
fi
