#!/usr/bin/env sh
# Checks that the result of `sam build` runs in AWS Lambda's environment.

set -e
cd $(dirname "$0")/..
container=$(docker run --detach --rm --platform linux/arm64 --publish 127.0.0.1:9000:8080 \
  --mount type=bind,source=$(pwd)/.aws-sam/build/ApiFunction,target=/var/task,readonly \
  public.ecr.aws/lambda/provided:al2023 api)
trap 'docker logs $container; docker stop $container > /dev/null' EXIT
response=$(curl --silent --retry 10 --retry-all-errors --data '{"httpMethod": "GET", "path": "/"}' \
  http://127.0.0.1:9000/2015-03-31/functions/function/invocations)
echo "$response"
echo "$response" | grep --quiet '"statusCode": 200'
