#!/usr/bin/env bash
# Really converges one entry recipe twice in a fresh systemd container and
# fails when either run fails or the second run changes anything. The other
# fleet checks are dry runs, which never execute a command string.
#
#   test/fleet/converge-real.sh <pve/entry.rb>...
#
# `aws` and `ssh` are the role-equivalence stubs; files under
# test/fleet/converge-values/ answer the SSM parameters a role parses.
# Needs docker and network. KEEP=1 leaves the container for inspection.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
tree=$(cd "$here/../.." && pwd)
image=setup-converge-real

docker build -q -t "$image" - <<'DOCKERFILE' >/dev/null
FROM debian:13@sha256:3cda3ca472ce45507a5109c6a3907093e24d9ae67d55954c9a07a45665dafba2
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y systemd systemd-sysv sudo curl ca-certificates git procps iproute2 && useradd -m -u 1000 -s /bin/bash shin1ohno
CMD ["/sbin/init"]
DOCKERFILE

[[ -x "$tree/bin/mitamae" ]] || (cd "$tree" && ./bin/setup)

converge() { # container entry log
  timeout 900 docker exec -e HOME=/root -e USER=root -e LOGNAME=root -e AWS_PROFILE=pve-bootstrap-ssm \
    -e FLEET_FAKE_AWS_VALUES=/values -e PATH=/stub:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    -w /src "$1" ./bin/mitamae local "$2" </dev/null >"$3" 2>&1
}

status=0
for entry in "$@"; do
  name=${entry##*/lxc-}
  name=${name%.rb}
  out=$(mktemp -d)
  # A public resolver: roles route 100.64.0.0/10 away, which would cut a
  # host resolver inside that range.
  cid=$(docker run -d --privileged --dns 1.1.1.1 --hostname "$name" --tmpfs /run --tmpfs /run/lock "$image")
  docker exec "$cid" mkdir -p /src /stub /values
  # The .git directory is left out: nothing a role applies reads it.
  tar -C "$tree" --exclude=.git --exclude=.claude -cf - . | docker exec -i "$cid" tar -C /src -xf -
  docker cp "$here/fake-aws" "$cid:/stub/aws" >/dev/null
  docker cp "$here/fake-ssh" "$cid:/stub/ssh" >/dev/null
  docker cp "$here/converge-values/." "$cid:/values" >/dev/null 2>&1 || true
  docker exec "$cid" chmod 755 /stub/aws /stub/ssh
  # sudo resets the environment; the stubs and their values must survive it.
  docker exec "$cid" sh -c 'printf "%s\n" "Defaults secure_path=/stub:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" "Defaults env_keep += FLEET_FAKE_AWS_VALUES" >/etc/sudoers.d/stub'
  docker exec "$cid" sh -c 'timeout 60 systemctl is-system-running --wait >/dev/null 2>&1 || true'
  # vpc-route.service routes through the subnet router, which must be on-link.
  # A /32 inside the container's own network namespace, so nothing else moves.
  docker exec "$cid" sh -c 'ip link add lan0 type dummy && ip link set lan0 up && ip route add 192.168.1.60/32 dev lan0'

  if ! converge "$cid" "$entry" "$out/first.log"; then
    echo "FAIL $entry: first converge"; tail -40 "$out/first.log"; status=1
  elif ! converge "$cid" "$entry" "$out/second.log"; then
    echo "FAIL $entry: second converge"; tail -40 "$out/second.log"; status=1
  else
    changes=$(grep -E "will change from" "$out/second.log" |
      grep -vF -f <(grep -v '^#' "$here/converge-every-run.txt") || true)
    if [[ -n "$changes" ]]; then
      echo "FAIL $entry: the second converge changes state"; echo "$changes" | head -40; status=1
    else
      echo "ok   $entry: converged, and a second run changes nothing"
    fi
  fi
  if [[ "${KEEP:-0}" == 1 ]]; then echo "kept $cid, logs $out"; else docker rm -f "$cid" >/dev/null; fi
done
exit "$status"
