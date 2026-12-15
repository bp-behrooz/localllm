#!/usr/bin/env bats
load helpers

# --------------------------------------------------------------- box-proxy ----
@test "box-proxy: security and parser regressions" {
  run python3 "$BATS_TEST_DIRNAME/box_proxy_unit.py"
  [[ $status -eq 0 ]] || { echo "$output"; false; }
}

# The proxy itself, end to end over TLS. Needs mitmproxy on PATH; the rest of
# the suite runs without it.
@test "box-proxy: rewrites, refuses, answers and journals" {
  command -v mitmdump >/dev/null || skip "mitmdump is not on PATH"
  run python3 "$BATS_TEST_DIRNAME/box_proxy_e2e.py"
  [[ $status -eq 0 ]] || {
    echo "$output"
    false
  }
}

@test "fence: the box sits on an internal network and the proxy is its only way out" {
  export CL_BOX_RUNTIME=crun
  proxy_stub
  echo '{"allow":"none"}' >"$BATS_TEST_TMPDIR/proxy.json"
  run_box --proxy="$BATS_TEST_TMPDIR/proxy.json" --fence --shell -c true
  [[ $status -eq 0 ]]
  local net
  call_has "network create --internal --disable-dns cl-net-"
  net=$(sed -n 's/^podman network create --internal --disable-dns \(.*\)$/\1/p' "$FAKE_DIR/calls")
  [[ -n $net ]]
  # the box is on it, and the proxy is the only container on both it and the
  # default network
  run_has --network "$net"
  grep -qx -- "$net" "$FAKE_DIR/proxy.args"
  grep -qx -- podman "$FAKE_DIR/proxy.args"
  [[ $(awk '$0 == "--network" { getline; print }' "$FAKE_DIR/proxy.args") == "podman"$'\n'"$net" ]]
  [[ $(awk '$0 == "--network" { getline; print }' "$FAKE_DIR/run.args") == "$net" ]]
  ! grep -q '^127\.0\.0\.1:' "$FAKE_DIR/proxy.args"
  grep -q "^HTTPS_PROXY=http://127.0.0.2:8080$" "$FAKE_DIR/run.args"
}

@test "fence: --fence brings the proxy, and uses the profile's config" {
  export CL_BOX_RUNTIME=crun
  proxy_stub
  run_box --fence --shell -c true
  [[ $status -ne 0 && $output == *"no config at"*".box.default.proxy.json"* ]]
  echo '{"allow":"none"}' >"$HOME/.box.default.proxy.json"
  run_box --fence --shell -c true
  [[ $status -eq 0 ]]
  call_has "network create --internal --disable-dns cl-net-"
  grep -q "^HTTPS_PROXY=http://127.0.0.2:8080$" "$FAKE_DIR/run.args"
}

@test "fence: explicit proxy opt-outs are refused in either flag order" {
  export CL_BOX_RUNTIME=crun
  proxy_stub
  run_box --no-proxy --fence --shell -c true
  [[ $status -ne 0 && $output == *"--fence needs a proxy"* ]]
  run_box --fence --no-proxy --shell -c true
  [[ $status -ne 0 && $output == *"--fence needs a proxy"* ]]
  CL_BOX_PROXY=no run_box --fence --shell -c true
  [[ $status -ne 0 && $output == *"--fence needs a proxy"* ]]
}

@test "fence: podman inspect only reports attached networks" {
  printf '%s\n' --network right-net >"$FAKE_DIR/proxy.args"
  run podman inspect --format '{{(index .NetworkSettings.Networks "wrong-net").IPAddress}}' proxy
  [[ $status -eq 0 && -z $output ]]
  run podman inspect --format '{{(index .NetworkSettings.Networks "right-net").IPAddress}}' proxy
  [[ $status -eq 0 && $output == 127.0.0.2 ]]
}

@test "fence: another way out is refused" {
  export CL_BOX_RUNTIME=crun
  proxy_stub
  echo '{"allow":"none"}' >"$BATS_TEST_TMPDIR/proxy.json"
  CL_BOX_SSH=1 run_box --proxy="$BATS_TEST_TMPDIR/proxy.json" --fence --shell -c true
  [[ $status -ne 0 && $output == *"leaves no way out; drop --ssh"* ]]
}

@test "fence: under podman a host port goes through the proxy, over a private socket" {
  command -v socat >/dev/null || skip "socat is not on PATH"
  export CL_BOX_RUNTIME=crun
  proxy_stub
  echo '{"allow":"none"}' >"$BATS_TEST_TMPDIR/proxy.json"
  run_box --proxy="$BATS_TEST_TMPDIR/proxy.json" --fence --host-port=5432,6379 --shell -c true
  [[ $status -eq 0 ]]
  [[ $output == *"127.0.0.1:5432,6379 forwarded to the host through the proxy"* ]]
  # the box dials the proxy's fence address, on the relay's own ports
  run_has --env BOX_HOST_GATEWAY=127.0.0.2
  run_has --env "BOX_HOST_PORTS=5432:24100 6379:24101"
  awk -v r="BOX_RELAY=192.0.2.1 24100=unix:/run/box-relay/5432.sock 24101=unix:/run/box-relay/6379.sock" \
    'p == "-e" && $0 == r { f = 1 } { p = $0 } END { exit !f }' "$FAKE_DIR/proxy.args"
  local socks
  socks="$(awk -F: 'p == "-v" && $2 == "/run/box-relay" { print $1 } { p = $0 }' "$FAKE_DIR/proxy.args")"
  [[ $socks == "$XDG_RUNTIME_DIR"/agent-box-relay.* ]]
  # no pasta forwards: the fence network is the box's only one, and the
  # sockets and their socat are gone with the launch
  [[ $(awk '$0 == "--network" { getline; print }' "$FAKE_DIR/run.args") == cl-net-* ]]
  [[ ! -e $socks ]]
  run pgrep -f "UNIX-LISTEN:$socks"
  [[ $status -ne 0 ]]
  ! grep -qx -- 'label=disable' "$FAKE_DIR/proxy.args"

  # SELinux: the proxy alone drops its label, to reach the host's socket
  FAKE_SELINUX=true run_box --proxy="$BATS_TEST_TMPDIR/proxy.json" --fence --host-port=5432 --shell -c true
  [[ $status -eq 0 ]]
  grep -qx -- 'label=disable' "$FAKE_DIR/proxy.args"
  ! grep -qx -- 'label=disable' "$FAKE_DIR/run.args"
}

@test "fence: on a Mac a launch port goes through the proxy, to the proxy alone" {
  as_mac
  fake_mac_tools
  proxy_stub
  echo '{"allow":"none"}' >"$BATS_TEST_TMPDIR/proxy.json"
  printf 'BOX_LAUNCH_PORT=PGPORT\n' >"$HOME/.box.db.env"
  FAKE_RUN_SLEEP=3 run_box --profile db --proxy="$BATS_TEST_TMPDIR/proxy.json" --fence --shell -c true
  [[ $status -eq 0 ]]
  [[ $output == *"forwarded to the host through the proxy"* ]]
  [[ $output != *"nothing listens"* ]]
  local pg gw
  pg="$(sed -n 's/.*PGPORT=\([0-9]*\), for this launch.*/\1/p' <<<"$output")"
  gw="$(sed -n "s#^BOX_HOST_PORTS=$pg:\([0-9]*\)\$#\1#p" "$FAKE_DIR/run.args")"
  [[ -n $pg && -n $gw ]]
  # the box dials the proxy's fence address; the proxy relays to the gateway
  run_has --env BOX_HOST_GATEWAY=127.0.0.2
  awk -v r="BOX_RELAY=192.168.64.1 $gw" 'p == "-e" && $0 == r { f = 1 } { p = $0 } END { exit !f }' \
    "$FAKE_DIR/proxy.args"
  # and the gateway serves it to the proxy's outbound (default-network) address
  # only, not its fence one
  grep -qxF "TCP-LISTEN:$gw,bind=192.168.64.1,reuseaddr,fork,range=127.0.0.3/32 TCP:127.0.0.1:$pg" \
    "$FAKE_DIR/socat.calls"
  [[ $(awk '$0 == "--network" { getline; print }' "$FAKE_DIR/run.args" | wc -l) -eq 1 ]]
}

@test "fence: krun's VM goes on the fence network like a container" {
  load_lib
  BOX_CTR=(podman) BOX_RUN_ARGS=()
  CL_BOX_PROXY=1 CL_BOX_RUNTIME=krun
  _box_fence_start 2>/dev/null
  [[ $BOX_FENCE_NET == cl-net-* ]]
  [[ " ${BOX_RUN_ARGS[*]} " == *" --network $BOX_FENCE_NET "* ]]
  call_has "network create --internal --disable-dns $BOX_FENCE_NET"
}

@test "fence: a knob value that isn't 0 or 1 is refused, not read as off" {
  load_lib
  BOX_CTR=(podman)
  CL_BOX_PROXY=1 CL_BOX_RUNTIME=crun
  local v
  for v in yes true on 2 off; do
    CL_BOX_FENCE=$v
    run _box_fence_start
    [[ $status -ne 0 && $output == *"CL_BOX_FENCE='$v'"* ]]
  done
  CL_BOX_FENCE=0
  run _box_fence_start
  [[ $status -eq 0 && -z $output ]]
}

@test "fence: WSL2 fails closed unless explicitly opted out" {
  load_lib
  BOX_CTR=(podman)
  as_wsl
  CL_BOX_PROXY=1 CL_BOX_FENCE=1 CL_BOX_RUNTIME=crun
  run _box_fence_start
  [[ $status -ne 0 && $output == *"WSL2"* && $output == *"--no-fence"* ]]
  CL_BOX_FENCE=0
  run _box_fence_start
  [[ $status -eq 0 ]]
}

# -------------------------------------------------------------------- gpu -----
@test "gpu: --gpu runs crun with kfd and all of /dev/dri" {
  export CL_BOX_RUNTIME=crun
  run_box --gpu --shell -c true
  [[ $status -eq 0 ]]
  run_has --runtime crun
  run_has --device /dev/kfd
  run_has --device /dev/dri
  run_has --group-add keep-groups
}

@test "gpu: --gpu=NODES passes only those render nodes" {
  export CL_BOX_RUNTIME=crun BOX_DRI_DIR="$BATS_TEST_TMPDIR/dri"
  mkdir -p "$BOX_DRI_DIR" && touch "$BOX_DRI_DIR/renderD128" "$BOX_DRI_DIR/renderD129"
  run_box --gpu=renderD129 --shell -c true
  [[ $status -eq 0 ]]
  run_has --device /dev/dri/renderD129
  run_lacks /dev/dri
  run_box --gpu=renderD130 --shell -c true
  [[ $status -ne 0 && $output == *"isn't a render node"* ]]
}

@test "gpu: refused under krun, on WSL2 and on a Mac" {
  load_lib
  CL_BOX_GPU=all CL_BOX_RUNTIME=krun BOX_RUN_ARGS=()
  run _box_gpu_args
  [[ $status -ne 0 && $output == *"no /dev/kfd"* ]]
  as_wsl
  run_box --gpu --shell -c true
  [[ $status -ne 0 && $output == *"--gpu needs Linux"* ]]
  as_mac
  run_box --gpu --shell -c true
  [[ $status -ne 0 && $output == *"--gpu needs Linux"* ]]
}

@test "gpu: --gpu and --proxy together, and only the box gets the devices" {
  export CL_BOX_RUNTIME=crun BOX_DRI_DIR="$BATS_TEST_TMPDIR/dri"
  proxy_stub
  mkdir -p "$BOX_DRI_DIR" && touch "$BOX_DRI_DIR/renderD128"
  echo '{"allow":"none"}' >"$BATS_TEST_TMPDIR/proxy.json"
  run_box --gpu --proxy="$BATS_TEST_TMPDIR/proxy.json" --shell -c true
  [[ $status -eq 0 ]]
  run_has --device /dev/kfd
  ! grep -qx -- /dev/kfd "$FAKE_DIR/proxy.args"
}

