#!/usr/bin/env bash
set -euo pipefail

usage() {
    echo "Usage: bash $0 {ubuntu|ubuntu-insiders|almalinux}"
}

if [[ $# == 1 && $1 == --help ]]; then
    usage
    exit 0
fi
if [[ $# != 1 ]]; then
    usage >&2
    exit 2
fi

variant=$1
case "$variant" in
    ubuntu) dockerfile=Dockerfile.ubuntu ;;
    ubuntu-insiders) dockerfile=Dockerfile.ubuntu.insiders ;;
    almalinux) dockerfile=Dockerfile ;;
    *)
        echo "Unknown container variant: $variant" >&2
        usage >&2
        exit 2
        ;;
esac

for tool in docker openssl; do
    if ! command -v "$tool" >/dev/null; then
        echo "Required tool not found: $tool" >&2
        exit 1
    fi
done

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
context="$script_dir/cyclecloud8"
image="cyclecloud-build-test:$variant"

echo "Building $image using $dockerfile..."
docker build --file "$context/$dockerfile" --tag "$image" "$context"

echo "Running mount regressions for $image..."
bash "$context/tests/mounts.sh" "$image"

echo "Running smoke tests for $image..."
bash "$context/tests/smoke.sh" "$image"

echo "PASS: build and both test suites completed for $image."
