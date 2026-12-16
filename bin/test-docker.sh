#!/usr/bin/env sh

cd $(dirname "$0")/..

[ "$1" = --no-build ] && shift || docker build --target test --tag tagbot:test . || exit
docker run --rm --env TAGBOT_RECORD \
  --mount type=bind,source=$(pwd)/test/conformance/expected,target=/repo/test/conformance/expected \
  tagbot:test julia --project=/repo/test/conformance /repo/test/conformance/runtests.jl "$@"
