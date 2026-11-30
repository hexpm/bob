#!/bin/bash

set -euox pipefail

elixir=$1
erlang=$2
os=$3
os_version=$4
arch=$5

tag=${elixir}-erlang-${erlang}-${os}-${os_version}
erlang_major=$(echo "${erlang}" | awk 'match($0, /^[0-9][0-9]/) { print substr( $0, RSTART, RLENGTH )}')

# Only build and push when Docker Hub says the tag doesn't exist, so a requeued
# job doesn't push a new digest over a tag that was already pushed. Any other
# inspect failure, such as a registry or network error, fails the job.
if ! inspect_error=$(docker buildx imagetools inspect docker.io/hexpm/elixir-${arch}:${tag} 2>&1 > /dev/null); then
  if [ "${inspect_error}" != "ERROR: docker.io/hexpm/elixir-${arch}:${tag}: not found" ]; then
    echo "${inspect_error}" >&2
    exit 1
  fi

  docker build --ulimit nofile=1024:1024 --provenance=mode=max -t hexpm/elixir-${arch}:${tag} --build-arg ELIXIR=${elixir} --build-arg ERLANG=${erlang} --build-arg ERLANG_MAJOR=${erlang_major} --build-arg OS_VERSION=${os_version} --build-arg ARCH=${arch} -f ${SCRIPT_DIR}/docker/elixir-${os}.dockerfile ${SCRIPT_DIR}/docker

  # Smoke test
  docker run --rm hexpm/elixir-${arch}:${tag} elixir -v

  # This command have a tendancy to intermittently fail
  docker push docker.io/hexpm/elixir-${arch}:${tag} ||
    (sleep $((20 + $RANDOM % 40)) && docker push docker.io/hexpm/elixir-${arch}:${tag}) ||
    (sleep $((20 + $RANDOM % 40)) && docker push docker.io/hexpm/elixir-${arch}:${tag}) ||
    (sleep $((20 + $RANDOM % 40)) && docker push docker.io/hexpm/elixir-${arch}:${tag}) ||
    (sleep $((20 + $RANDOM % 40)) && docker push docker.io/hexpm/elixir-${arch}:${tag}) ||
    (exit 1)
fi

${SCRIPT_DIR}/docker/sign.sh hexpm/elixir-${arch} ${tag}
