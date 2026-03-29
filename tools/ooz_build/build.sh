#!/bin/bash
# Build ooz shared library for current platform
# Based on powzix/ooz (GPL-3.0) — Kraken/Mermaid/Selkie/Leviathan decompressor

set -e
cd "$(dirname "$0")"

case "$(uname -s)" in
    Darwin)
        echo "Building for macOS (universal)..."
        clang++ -std=c++17 -O2 -Wno-everything -arch arm64 \
            -DNDEBUG -shared -fPIC -o libooz_arm64.dylib \
            kraken_lib.cpp lzna.cpp bitknit.cpp
        clang++ -std=c++17 -O2 -Wno-everything -msse4.2 -arch x86_64 \
            -DNDEBUG -shared -fPIC -DWINAPI= -o libooz_x86.dylib \
            kraken_lib.cpp lzna.cpp bitknit.cpp
        lipo -create libooz_arm64.dylib libooz_x86.dylib -o ../libooz.dylib
        rm libooz_arm64.dylib libooz_x86.dylib
        echo "Built: ../libooz.dylib"
        ;;
    Linux)
        echo "Building for Linux..."
        g++ -std=c++17 -O2 -Wno-all -DNDEBUG -shared -fPIC \
            -o ../libooz.so kraken_lib.cpp lzna.cpp bitknit.cpp
        echo "Built: ../libooz.so"
        ;;
    MINGW*|MSYS*|CYGWIN*)
        echo "Building for Windows..."
        g++ -std=c++17 -O2 -Wno-all -DNDEBUG -shared \
            -o ../ooz.dll kraken_lib.cpp lzna.cpp bitknit.cpp
        echo "Built: ../ooz.dll"
        ;;
esac
