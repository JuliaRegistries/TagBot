#!/usr/bin/env sh

cd $(dirname "$0")/..

[ "$1" = --no-build ] && shift || docker build --tag tagbot:test . || exit
docker run --rm --mount type=bind,source=$(pwd),target=/repo \
  --env TAGBOT_RECORD --env CI tagbot:test sh -c '
    apt-get update -qq
    apt-get install -qq openssl python3 python3-pytest python3-pytest-xdist python3-yaml
    cd /repo
    /usr/bin/python3 -m pytest --numprocesses auto test/conformance "$@"' sh "$@"
