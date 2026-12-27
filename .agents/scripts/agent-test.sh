#!/usr/bin/env bash
# Usage: agent-test.sh start | stop <id> | run -- <command> (the id is in $AGENT_TEST_ID)
# Label test containers, volumes and networks agent-test=<id>; name a kind cluster <id>.
set -euo pipefail

state=${XDG_STATE_HOME:-$HOME/.local/state}/agent-test
mkdir -p "$state"

images() { docker image ls -q --no-trunc | sort -u; }

start() (
  exec 9>"$state/.lock"
  flock 9
  id=agent-test-$$-$RANDOM
  images >"$state/.$id"
  mv "$state/.$id" "$state/$id"
  echo "$id"
)

stop() (
  set +e
  id=$1 rc=0
  [[ $id =~ ^agent-test-[0-9]+-[0-9]+$ ]] || { echo "not a test id: $id" >&2; exit 2; }
  exec 9>"$state/.lock"
  flock 9 || exit 1
  docker version >/dev/null || exit 1
  filter=label=agent-test=$id

  if command -v kind >/dev/null && kind get clusters 2>/dev/null | grep -qxF "$id"; then
    kind delete cluster --name "$id" || rc=1
  fi
  while read -r c; do
    docker stop "$c" >/dev/null
    docker rm -v "$c" >/dev/null || rc=1
  done < <(docker ps -aq --filter "$filter")
  while read -r v; do
    docker volume rm "$v" >/dev/null || rc=1
  done < <(docker volume ls -q --filter "$filter")
  while read -r n; do
    docker network rm "$n" >/dev/null || rc=1
  done < <(docker network ls -q --filter "$filter")

  if [[ -f $state/$id ]]; then
    new=$(images | grep -vxF -f "$state/$id")
    while read -r other; do
      [[ $other == "$state/$id" ]] && continue
      held=$(grep -vxF -f "$other" <<<"$new")
      [[ -n $held ]] && echo "left for test ${other##*/}: $(wc -l <<<"$held") image(s)" >&2
      new=$(grep -xF -f "$other" <<<"$new")
    done < <(find "$state" -name 'agent-test-*' -mmin -1440)

    used=$(docker ps -aq | xargs -r docker inspect -f '{{.Image}}')
    while read -r image; do
      [[ -n $image ]] || continue
      if grep -qxF "$image" <<<"$used"; then
        echo "kept, a container uses it: $image" >&2
        continue
      fi
      while read -r ref; do
        [[ -n $ref ]] && docker image rm "$ref" >/dev/null 2>&1
      done < <(docker image inspect -f '{{range .RepoTags}}{{println .}}{{end}}{{range .RepoDigests}}{{println .}}{{end}}' "$image" 2>/dev/null)
      if docker image inspect "$image" >/dev/null 2>&1; then
        docker image rm "$image" >/dev/null || echo "kept, docker refused: $image" >&2
      fi
    done <<<"$new"
  fi

  if ((rc == 0)); then
    rm -f "$state/$id"
  else
    echo "cleanup incomplete, run again: $0 stop $id" >&2
  fi
  exit "$rc"
)

case ${1-} in
  start) start ;;
  stop) stop "${2:?usage: $0 stop <id>}" ;;
  run)
    shift
    [[ ${1-} == -- ]] && shift
    (($#)) || { echo "usage: $0 run -- <command>" >&2; exit 2; }
    AGENT_TEST_ID=$(start)
    export AGENT_TEST_ID
    trap 'trap "" INT TERM HUP; stop "$AGENT_TEST_ID" || true' EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    "$@"
    ;;
  *) echo "usage: $0 start | stop <id> | run -- <command>" >&2; exit 2 ;;
esac
