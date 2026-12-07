#!/usr/bin/env bash

if [[ -z ${CONTAINER_ENGINE:-} ]]; then
    if command -v docker >/dev/null; then
        CONTAINER_ENGINE=docker
    elif command -v podman >/dev/null; then
        CONTAINER_ENGINE=podman
    else
        echo "Docker or Podman is required; install one or set CONTAINER_ENGINE." >&2
        exit 1
    fi
fi

case "$CONTAINER_ENGINE" in
    docker|podman) ;;
    *)
        echo "CONTAINER_ENGINE must be docker or podman, got: $CONTAINER_ENGINE" >&2
        exit 1
        ;;
esac
if ! command -v "$CONTAINER_ENGINE" >/dev/null; then
    echo "Required container engine not found: $CONTAINER_ENGINE" >&2
    exit 1
fi
if ! "$CONTAINER_ENGINE" info >/dev/null; then
    echo "Cannot access $CONTAINER_ENGINE; start it or select another CONTAINER_ENGINE." >&2
    exit 1
fi
export CONTAINER_ENGINE
