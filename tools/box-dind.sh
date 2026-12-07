#!/bin/sh
# box-dind.sh: the box's own Docker engine, for --docker. Runs in the box, not
# on the host: a --docker launch hands it over in BOX_DIND_SH, and box-entry
# runs `start` before the agent and `stop` after it.
#
# The box is a VM (Apple's container, or krun), so dockerd runs in it as the
# VM's root, the way Docker's own sbx sandboxes do it: the agent drives an
# engine of its own, and nothing it starts touches the host's. The host gives
# the box every capability for that (they stop at the VM's kernel) and mounts
# a volume at /var/lib/docker, so images survive the box.
#
# BOX_DIND says how inner containers reach the network:
#   nat  a Mac: Docker's usual bridge, NATed out of the VM's interface.
#   tsi  krun: the guest has no real interface (libkrun opens its sockets on
#        the host side), and its kernel lacks the iptables match Docker's NAT
#        rules need, so dockerd leaves iptables alone.
#
# DOCKER_CONFIG (set by the host to a dir in the box's own /tmp) gets the
# box's proxy as Docker's per-container default, so `docker run` and builds go
# out the way the agent does.
set -u

log=/tmp/box-dockerd.log
sock=/var/run/docker.sock

# Same cap as box-entry's relays: /tmp is RAM.
cap() {
  awk -v max=4194304 '{ n += length($0) + 1 } n <= max { print; fflush(); next }
    !c { print "(log capped at 4 MiB; the rest dropped)"; fflush(); c = 1 }' >>"$log"
}

# The box's proxy as the default for every container the CLI starts or builds.
proxies() {
  [ -n "${DOCKER_CONFIG:-}" ] || return 0
  cfg=$DOCKER_CONFIG/config.json
  mkdir -p "$DOCKER_CONFIG"
  [ -s "$cfg" ] || echo '{}' >"$cfg"
  # shellcheck disable=SC2016 # $h, $s and $n are jq's
  f='.proxies.default = {httpProxy: $h, httpsProxy: $s, noProxy: $n}'
  [ -n "${HTTPS_PROXY:-}" ] || f='del(.proxies.default)'
  if ! { jq --arg h "${HTTP_PROXY:-}" --arg s "${HTTPS_PROXY:-}" --arg n "${NO_PROXY:-}" \
    "$f" "$cfg" >"$cfg.tmp" && mv "$cfg.tmp" "$cfg"; }; then
    rm -f "$cfg.tmp"
    echo "box-dind: could not update $cfg; containers get no proxy settings" >&2
  fi
}

start() {
  # Apple's container mounts /proc/sys read-only, and dockerd sets ip_forward.
  [ -w /proc/sys/net/ipv4/ip_forward ] ||
    mount -o remount,rw /proc/sys 2>/dev/null || mount -o remount,rw /proc 2>/dev/null || :

  # cgroup v2 hands controllers only to cgroups without processes of their
  # own: move ours into a child, as Docker's own dind script does. A kernel
  # thread can't move; that is fine.
  if [ -f /sys/fs/cgroup/cgroup.controllers ]; then
    [ -w /sys/fs/cgroup/cgroup.procs ] || mount -o remount,rw /sys/fs/cgroup 2>/dev/null || :
    mkdir -p /sys/fs/cgroup/init 2>/dev/null
    while read -r p; do
      echo "$p" >/sys/fs/cgroup/init/cgroup.procs 2>/dev/null || :
    done </sys/fs/cgroup/cgroup.procs
    sed -e 's/ / +/g' -e 's/^/+/' </sys/fs/cgroup/cgroup.controllers \
      >/sys/fs/cgroup/cgroup.subtree_control 2>/dev/null || :
  fi

  # overlayfs wants a real filesystem under it: the Mac's volume is ext4, but
  # krun's may be virtiofs. Without it, the slow but universal vfs driver.
  opts=
  d=/var/lib/docker/.box-probe
  mkdir -p "$d/l" "$d/u" "$d/w" "$d/m"
  if mount -t overlay overlay -o "lowerdir=$d/l,upperdir=$d/u,workdir=$d/w" "$d/m" 2>/dev/null; then
    umount "$d/m"
  else
    echo "box-dind: no overlayfs on /var/lib/docker; using the slower vfs driver" >&2
    opts="--storage-driver vfs"
  fi
  rm -rf "$d"

  [ "${BOX_DIND:-}" != tsi ] || opts="$opts --iptables=false --ip6tables=false"

  proxies

  # dockerd takes the box's HTTPS_PROXY for its pulls, and trusts the proxy's
  # CA from the system store. awk exits when dockerd does, so it doubles as
  # the liveness check. Each probe gets a timeout, so a daemon that takes the
  # connection but never answers can't hold the box up past the 30s.
  # shellcheck disable=SC2086 # opts is a list of flags
  dockerd --host "unix://$sock" $opts </dev/null 2>&1 | cap &
  end=$(($(date +%s) + 30))
  until timeout 2 docker --host "unix://$sock" version >/dev/null 2>&1; do
    if [ "$(date +%s)" -ge $end ] || ! kill -0 $! 2>/dev/null; then
      echo "box-dind: dockerd did not come up; the end of $log:" >&2
      tail -n 20 "$log" >&2
      return 1
    fi
    sleep 0.2
  done
}

# Let dockerd stop its containers (it gives them 15s) so the volume is left
# clean for the next box.
stop() {
  [ -f /var/run/docker.pid ] || return 0
  pid=$(cat /var/run/docker.pid)
  kill "$pid" 2>/dev/null || return 0
  i=0
  while kill -0 "$pid" 2>/dev/null && [ $i -lt 100 ]; do
    sleep 0.2
    i=$((i + 1))
  done
}

case ${1-} in
start) start ;;
stop) stop ;;
*)
  echo "usage: box-dind.sh start|stop" >&2
  exit 2
  ;;
esac
