#!/bin/bash
set -e

# Ensure we're in the project root
cd "$(dirname "$0")/.."

# Build Docker image if not present
if [[ "$(docker images -q zyncbase-repro 2> /dev/null)" == "" ]]; then
    echo "📦 Building Docker image..."
    docker build -f docker/Dockerfile.dev -t zyncbase-repro .
fi

PLATFORMS=("x86_64-linux-gnu.2.28" "aarch64-linux-gnu.2.28")
OPTIMIZE="ReleaseFast"

echo "🏗️ Starting structured build for platforms: ${PLATFORMS[*]}"

for TARGET in "${PLATFORMS[@]}"; do
    echo "----------------------------------------------------------------"
    echo "👉 Building for $TARGET..."

    CPU_FLAG="-Dcpu=x86_64_v2"
    if [[ $TARGET == aarch64* ]]; then
        CPU_FLAG="-Dcpu=baseline"
    fi

    # Use Docker for Linux builds
    if [[ $TARGET == *"-linux"* ]]; then
        docker run --rm -v "$(pwd):/app" zyncbase-repro build \
            -Dtarget="$TARGET" \
            "$CPU_FLAG" \
            -Doptimize="$OPTIMIZE" \
            --prefix "zig-out/$TARGET" \
            --summary all
    else
        # Local build for macOS
        zig build -Dtarget="$TARGET" "$CPU_FLAG" -Doptimize="$OPTIMIZE" --prefix "zig-out/$TARGET" --summary all
    fi
done

echo "✅ Build complete! Binaries are in zig-out/<target>/bin/"
