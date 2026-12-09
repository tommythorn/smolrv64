#!/usr/bin/env bash
# Build tracemodel against Simmerv's cosim library (SIMMERV_DIR, default ~/simmerv; built here if stale).
set -eu
cd "$(dirname "$0")"
S=${SIMMERV_DIR:-$HOME/simmerv}
(cd "$S" && cargo build -q --release -p simmerv-cosim)
X=""; [ "$(uname -s)" = Darwin ] && X="-framework vmnet"
${CXX:-c++} -O2 -std=c++17 -I"$S/cosim" tracemodel.cpp "$S/target/release/libsimmerv_cosim.a" -lpthread -ldl -lm $X -o tracemodel
