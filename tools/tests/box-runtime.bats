#!/usr/bin/env bats
load helpers

# ------------------------------------------------------------------- dind -----
# krun launches go through box_run_args: a whole one stops at /dev/kvm here.
# dind_args prints the args one per line.
dind_args() {
  load_lib
  BOX_CTR=(podman)
  CL_BOX_DOCKER=1
  box_run_args 2>/dev/null
  printf '%s\n' "${BOX_RUN_ARGS[@]}"
}

@test "dind: krun gets every capability, its own engine and an images volume" {
  export FAKE_ENTRY=9
  local args
  args="$(dind_args)"
  grep -qx -- 'krun' <<<"$args"
  grep -qx -- 'ALL' <<<"$args"
  grep -qx -- 'BOX_DIND=tsi' <<<"$args"
  grep -qx -- 'DOCKER_CONFIG=/tmp/docker-dind' <<<"$args"
  grep -qx -- 'agentbox-default-.*-var-lib-docker:/var/lib/docker' <<<"$args"
  # the script itself, as box-entry will unpack it
  [[ "$(sed -n 's/^BOX_DIND_SH=//p' <<<"$args" | base64 -d | gzip -d)" == "$(cat "$TOOLS/box-dind.sh")" ]]
}

@test "dind: a Mac uses Docker's bridge, and checks its volume exists" {
  as_mac
  FAKE_ENTRY=9 run_box --docker --shell -c true
  [[ $status -eq 0 ]]
  run_has --cap-add ALL
  run_has --env BOX_DIND=nat
  call_has "container volume inspect agentbox-default-"
  ! grep -q '^DOCKER_HOST' "$FAKE_DIR/run.args"
}

@test "dind: off by default, and not for --docker=host" {
  as_mac
  fake_mac_tools
  FAKE_ENTRY=9 run_box --shell -c true
  [[ $status -eq 0 ]]
  run_lacks --cap-add
  ! grep -q '^BOX_DIND' "$FAKE_DIR/run.args"
  make_sock "$BATS_TEST_TMPDIR/docker.sock"
  CL_BOX_DOCKER_SOCK="$BATS_TEST_TMPDIR/docker.sock" FAKE_ENTRY=9 FAKE_RUN_SLEEP=3 \
    run_box --docker=host --shell -c true
  [[ $status -eq 0 ]]
  run_lacks --cap-add
  ! grep -q '^BOX_DIND' "$FAKE_DIR/run.args"
  grep -q '^DOCKER_HOST=tcp://' "$FAKE_DIR/run.args"
}

@test "dind: refused without a VM, pointing at --docker=host, and on an older image" {
  export FAKE_ENTRY=9
  CL_BOX_RUNTIME=crun run_box --docker --shell -c true
  [[ $status -ne 0 && $output == *"under crun there is none"* && $output == *"--docker=host uses"* ]]
  as_wsl
  run_box --docker --shell -c true
  [[ $status -ne 0 && $output == *"there is none"* ]]
  as_mac
  FAKE_ENTRY=8 run_box --docker --shell -c true
  [[ $status -ne 0 && $output == *"predates the box's own Docker engine"* ]]
}

@test "dind: a DOCKER knob that isn't 0, 1 or host is refused" {
  as_mac
  CL_BOX_DOCKER=yes run_box --shell -c true
  [[ $status -ne 0 && $output == *"CL_BOX_DOCKER 'yes'"* ]]
  [[ ! -e $FAKE_DIR/run.args ]]
}

@test "dind: fencing allows the box's own engine, not the host's" {
  load_lib
  BOX_CTR=(podman)
  CL_BOX_PROXY=1 CL_BOX_RUNTIME=crun CL_BOX_FENCE=1
  podman() { :; }
  CL_BOX_DOCKER=host
  run _box_fence_start
  [[ $status -ne 0 && $output == *"drop --docker=host"* ]]
  CL_BOX_DOCKER=1
  run _box_fence_start
  [[ $status -eq 0 ]]
}

@test "dind: shares the data lock with the VOLUME paths" {
  printf 'VOLUME /var/lib/postgresql\n' >"$HOME/.box.default.dockerfile"
  export FAKE_ENTRY=9
  local args
  args="$(dind_args)"
  grep -qx -- 'agentbox-default-.*-var-lib-docker:/var/lib/docker' <<<"$args"
  grep -qx -- 'agentbox-default-.*-var-lib-postgresql:/var/lib/postgresql' <<<"$args"
}

@test "dind: under SELinux the named volumes get the shared label" {
  printf 'VOLUME /var/lib/postgresql\n' >"$HOME/.box.default.dockerfile"
  export FAKE_ENTRY=9 FAKE_SELINUX=true
  local args
  args="$(dind_args)"
  grep -qx -- 'agentbox-default-.*-var-lib-docker:/var/lib/docker:z' <<<"$args"
  grep -qx -- 'agentbox-default-.*-var-lib-postgresql:/var/lib/postgresql:z' <<<"$args"
}

@test "dind: box-dind.sh points containers at the proxy, and drops it when off" {
  local f="$BATS_TEST_TMPDIR/f.sh"
  sed -n '/^proxies() {/,/^}/p' "$TOOLS/box-dind.sh" >"$f"
  export DOCKER_CONFIG="$BATS_TEST_TMPDIR/dc"
  mkdir -p "$DOCKER_CONFIG"
  echo '{"auths":{"r.example":{}}}' >"$DOCKER_CONFIG/config.json"
  HTTPS_PROXY=http://10.0.0.2:8080 HTTP_PROXY=http://10.0.0.2:8080 NO_PROXY=127.0.0.1 \
    sh -c ". '$f'; proxies"
  [[ $(jq -r .proxies.default.httpsProxy "$DOCKER_CONFIG/config.json") == http://10.0.0.2:8080 ]]
  [[ $(jq -r .proxies.default.noProxy "$DOCKER_CONFIG/config.json") == 127.0.0.1 ]]
  [[ $(jq -c .auths "$DOCKER_CONFIG/config.json") == '{"r.example":{}}' ]]
  env -u HTTPS_PROXY sh -c ". '$f'; proxies"
  [[ $(jq -c .proxies "$DOCKER_CONFIG/config.json") == '{}' ]]
}

# --------------------------------------------------------------- registry -----
# The published image: CI pushes the generic recipe under its stamp; a launch
# pulls it and layers only the local additions. The stubs' pull answers with
# digest sha256:fakepull (podman) / sha256:fake (Apple's CLI).

@test "box-image: the recipe is the generic Dockerfile's checksum, label aside" {
  local df recipe
  df=$(bash "$TOOLS/box-image" dockerfile claude-box)
  recipe=$(bash "$TOOLS/box-image" recipe claude-box)
  [[ $(grep -v '^LABEL agent-box.recipe=' <<<"$df" | cksum | cut -d' ' -f1) == "$recipe" ]]
  grep -qx "LABEL agent-box.recipe=$recipe" <<<"$df"
  # no machine state in the publishable half
  [[ $df != *"LABEL agent-box.ca"* && $df != *mitmproxy* ]]
}

@test "registry: a missing image is pulled and layered, not built" {
  export CL_BOX_RUNTIME=crun
  local recipe
  recipe=$(bash "$TOOLS/box-image" recipe claude-box)
  FAKE_NO_IMAGE=1 run_box --shell -c true
  [[ $status -eq 0 ]]
  grep -qx "ghcr.io/bp-behrooz/agent-box/claude-box:$recipe" "$FAKE_DIR/pulls"
  head -1 "$FAKE_DIR/Dockerfile" | grep -qx 'FROM ghcr.io/bp-behrooz/agent-box/claude-box@sha256:fakepull'
  [[ $(cat "$XDG_STATE_HOME/agent-box/claude-box.source") == ghcr.io/bp-behrooz/agent-box/claude-box@sha256:fakepull ]]
}

@test "registry: a failed pull falls back to a local build" {
  export CL_BOX_RUNTIME=crun
  FAKE_NO_IMAGE=1 FAKE_PULL_FAIL=1 run_box --shell -c true
  [[ $status -eq 0 ]]
  grep -q '^FROM docker.io/library/ubuntu:26.04' "$FAKE_DIR/Dockerfile"
  grep -qx "LABEL agent-box.recipe=$(bash "$TOOLS/box-image" recipe claude-box)" "$FAKE_DIR/Dockerfile"
  [[ $(cat "$XDG_STATE_HOME/agent-box/claude-box.source") == local ]]
}

@test "registry: BOX_NO_PULL builds locally, BOX_REGISTRY names another path" {
  export CL_BOX_RUNTIME=crun
  FAKE_NO_IMAGE=1 BOX_NO_PULL=1 run_box --shell -c true
  [[ $status -eq 0 ]]
  [[ ! -f $FAKE_DIR/pulls ]]
  grep -q '^FROM docker.io/library/ubuntu:26.04' "$FAKE_DIR/Dockerfile"
  rm "$FAKE_DIR/image-built"
  FAKE_NO_IMAGE=1 BOX_REGISTRY=registry.example.com/boxes run_box --shell -c true
  [[ $status -eq 0 ]]
  grep -q '^registry.example.com/boxes/claude-box:' "$FAKE_DIR/pulls"
}

@test "registry: --rebuild pulls fresh and layers" {
  export CL_BOX_RUNTIME=crun
  run_box --rebuild --shell -c true
  [[ $status -eq 0 ]]
  grep -q '^ghcr.io/bp-behrooz/agent-box/claude-box:' "$FAKE_DIR/pulls"
  head -1 "$FAKE_DIR/Dockerfile" | grep -qx 'FROM ghcr.io/bp-behrooz/agent-box/claude-box@sha256:fakepull'
}

@test "registry: changed additions layer on the pulled image again, without a pull" {
  export CL_BOX_RUNTIME=crun
  FAKE_NO_IMAGE=1 run_box --shell -c true
  [[ $status -eq 0 ]]
  echo 'ENV FOO=bar' >"$HOME/.box.default.dockerfile"
  run_box --shell -c true
  [[ $status -eq 0 ]]
  head -1 "$FAKE_DIR/Dockerfile" | grep -qx 'FROM ghcr.io/bp-behrooz/agent-box/claude-box@sha256:fakepull'
  grep -q 'ENV FOO=bar' "$FAKE_DIR/Dockerfile"
  [[ $(wc -l <"$FAKE_DIR/pulls") -eq 1 ]]
}

@test "registry: a profile layers on its base box's published image" {
  export PI_BOX_RUNTIME=crun PI_BOX_HOME="$BATS_TEST_TMPDIR/pi-home" \
    LOCAL_LLM_URL="file://$BATS_TEST_TMPDIR/llm/v1" LOCAL_LLM_API_KEY=sk-test
  llm_serve qwen3-coder
  : >"$HOME/.box.work.env"
  echo 'ENV FOO=bar' >"$HOME/.box.work.dockerfile"
  FAKE_NO_IMAGE=1 run bash "$TOOLS/pi-box" --no-proxy --profile work --shell -c true
  [[ $status -eq 0 ]]
  grep -q '^ghcr.io/bp-behrooz/agent-box/pi-box:' "$FAKE_DIR/pulls"
  head -1 "$FAKE_DIR/Dockerfile" | grep -qx 'FROM ghcr.io/bp-behrooz/agent-box/pi-box@sha256:fakepull'
}

@test "registry: a Mac pulls through Apple's CLI" {
  as_mac
  FAKE_NO_IMAGE=1 run_box --shell -c true
  [[ $status -eq 0 ]]
  grep -q '^ghcr.io/bp-behrooz/agent-box/claude-box:' "$FAKE_DIR/pulls"
  head -1 "$FAKE_DIR/Dockerfile" | grep -qx 'FROM ghcr.io/bp-behrooz/agent-box/claude-box@sha256:fake'
}

@test "registry: Apple's CLI printing a lone object still pins the digest" {
  as_mac
  FAKE_NO_IMAGE=1 FAKE_INSPECT_OBJECT=1 run_box --shell -c true
  [[ $status -eq 0 ]]
  head -1 "$FAKE_DIR/Dockerfile" | grep -qx 'FROM ghcr.io/bp-behrooz/agent-box/claude-box@sha256:fake'
}

@test "registry: an image whose recipe label doesn't match is not used" {
  local platform
  for platform in as_linux as_mac; do
    "$platform"
    export CL_BOX_RUNTIME=crun
    rm -f "$FAKE_DIR/image-built"
    FAKE_NO_IMAGE=1 FAKE_PULL_RECIPE=123 run_box --shell -c true
    [[ $status -eq 0 && $output == *"carries recipe '123'"* ]]
    grep -q '^FROM docker.io/library/ubuntu:26.04' "$FAKE_DIR/Dockerfile"
    [[ $(cat "$XDG_STATE_HOME/agent-box/claude-box.source") == local ]]
  done
}

@test "registry: a new pull untags the superseded recipes" {
  export CL_BOX_RUNTIME=crun
  local repo=ghcr.io/bp-behrooz/agent-box/claude-box recipe
  recipe=$(bash "$TOOLS/box-image" recipe claude-box)
  FAKE_NO_IMAGE=1 FAKE_REPO_TAGS="$repo:111"$'\n'"$repo:$recipe"$'\n'"$repo:<none>" run_box --shell -c true
  [[ $status -eq 0 ]]
  call_has "image untag $repo:111 $repo:111"
  call_lacks "image untag $repo:$recipe"
  call_lacks '<none>'
}

@test "registry: BOX_TAG_SUFFIX pulls suffixed tags and keeps them on prune" {
  local recipe repo=ghcr.io/bp-behrooz/agent-box/claude-box platform
  recipe=$(bash "$TOOLS/box-image" recipe claude-box)
  for platform in as_linux as_mac; do
    "$platform"
    export CL_BOX_RUNTIME=crun
    rm -f "$FAKE_DIR/image-built" "$FAKE_DIR/pulls" "$FAKE_DIR/calls"
    FAKE_NO_IMAGE=1 BOX_TAG_SUFFIX=-dev FAKE_REPO_TAGS="$repo:$recipe"$'\n'"$repo:111-dev"$'\n'"$repo:$recipe-dev" run_box --shell -c true
    [[ $status -eq 0 ]]
    grep -qx "$repo:$recipe-dev" "$FAKE_DIR/pulls"
    if [[ $platform == as_linux ]]; then
      head -1 "$FAKE_DIR/Dockerfile" | grep -qx "FROM $repo@sha256:fakepull"
      call_has "image untag $repo:$recipe $repo:$recipe"
      call_has "image untag $repo:111-dev $repo:111-dev"
      call_lacks "image untag $repo:$recipe-dev"
    else
      head -1 "$FAKE_DIR/Dockerfile" | grep -qx "FROM $repo@sha256:fake"
    fi
  done
}

@test "box-image: only a *-box is a box" {
  run bash "$TOOLS/box-image" dockerfile box-proxy
  [[ $status -eq 1 && $output == "unknown box: box-proxy" ]]
}

# ------------------------------------------------------------------- size -----
@test "size: max leaves the limit off, and the box goes first on OOM" {
  export CL_BOX_RUNTIME=crun
  CL_BOX_CPUS=max CL_BOX_MEMORY=max run_box --shell -c true
  [[ $status -eq 0 ]]
  run_lacks --cpus
  run_lacks --memory
  run_has --oom-score-adj 1000
  CL_BOX_MEMORY=max run_box --shell -c true
  run_has --cpus 4
  CL_BOX_CPUS=max run_box --shell -c true
  run_has --memory 4G
  run_lacks --oom-score-adj
}

@test "size: max is refused for a VM" {
  load_lib
  CL_BOX_MEMORY=max BOX_RUN_ARGS=()
  run _box_size_args
  [[ $status -ne 0 && $output == *"a VM needs a size"* ]]
}

