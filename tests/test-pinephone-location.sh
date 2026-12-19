#!/bin/sh
set -eu
repo=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
docker run --rm --network none --user 0 \
    --mount "type=bind,src=$repo/deploy/pinephone/openrc-location,dst=/source/openrc-location,readonly" \
    --mount "type=bind,src=$repo/tests/test-pinephone-location.py,dst=/test.py,readonly" \
    python:3.13-alpine sh -ec 'addgroup -S emacsos-lab; adduser -S -D -H -G emacsos-lab emacsos-lab; python3 /test.py -v'
