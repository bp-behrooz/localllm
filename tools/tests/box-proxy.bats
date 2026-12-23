#!/usr/bin/env bats
load helpers

# ------------------------------------------------------------------ proxy -----
@test "proxy: --no-fence publishes the proxy without enforcing egress" {
  export CL_BOX_RUNTIME=crun
  proxy_stub
  echo '{"allow":["api.github.com"],"rules":[{"host":"api.github.com","header":"authorization","with":"Bearer {cmd:printf tok}","fake_env":[]}]}' >"$BATS_TEST_TMPDIR/proxy.json"
  run_box --no-fence --proxy="$BATS_TEST_TMPDIR/proxy.json" --shell -c true
  [[ $status -eq 0 ]]
  grep -q -- ':/etc/box-proxy:ro$' "$FAKE_DIR/proxy.args"
  grep -qx -- 'BOX_PROXY_CONFIG=/etc/box-proxy/proxy.json' "$FAKE_DIR/proxy.args"
  grep -q -- 'regular@0.0.0.0:8080' "$FAKE_DIR/proxy.args"
  local port
  port=$(sed -n 's|^127\.0\.0\.1:\([0-9]*\):8080$|\1|p' "$FAKE_DIR/proxy.args")
  [[ -n $port ]]
  grep -q "^HTTPS_PROXY=http://127.0.0.1:$port$" "$FAKE_DIR/run.args"
  grep -q '^BOX_SESSION=' "$FAKE_DIR/run.args"
  run_has --network "pasta:-T,$port"
  # the proxy's port is forwarded, but it isn't one of yours
  [[ $output != *"==> host:"* ]]
}

@test "proxy: the watcher waits out a slow proxy instead of tearing the box down" {
  export CL_BOX_RUNTIME=crun
  proxy_stub
  echo '{"allow":"all"}' >"$BATS_TEST_TMPDIR/proxy.json"
  # The port answers a moment late, and podman says "created" meanwhile (a VM
  # still booting): that is a proxy on its way, not a dead one. The box stays
  # up (FAKE_RUN_SLEEP) so the watcher lives to see the port answer; the exit
  # trap's own `rm -f` of the proxy container is normal, so the check is on
  # the box's name alone.
  FAKE_PROXY_LISTEN_DELAY=1 FAKE_STATE=created FAKE_RUN_SLEEP=3 \
    run_box --no-fence --proxy="$BATS_TEST_TMPDIR/proxy.json" --shell -c true
  [[ $status -eq 0 ]]
  call_has "State.Status"
  local box
  box=$(awk 'p { print; exit } $0 == "--name" { p = 1 }' "$FAKE_DIR/run.args")
  [[ -n $box ]]
  call_lacks "rm -f $box"
  # An inspect that fails outright is the same: keep waiting.
  FAKE_PROXY_LISTEN_DELAY=1 FAKE_INSPECT_FAIL=1 FAKE_RUN_SLEEP=3 \
    run_box --no-fence --proxy="$BATS_TEST_TMPDIR/proxy.json" --shell -c true
  [[ $status -eq 0 ]]
  box=$(awk 'p { print; exit } $0 == "--name" { p = 1 }' "$FAKE_DIR/run.args")
  [[ -n $box ]]
  call_lacks "rm -f $box"
}

@test "proxy: an SELinux host gets relabelled mounts, and a Mac does not" {
  export CL_BOX_RUNTIME=crun
  proxy_stub
  echo '{"allow":"none"}' >"$BATS_TEST_TMPDIR/proxy.json"
  run_box --no-fence --proxy="$BATS_TEST_TMPDIR/proxy.json" --shell -c true
  [[ $status -eq 0 ]]
  grep -q -- ':/etc/box-proxy:ro$' "$FAKE_DIR/proxy.args"
  grep -q -- ':/ca:ro$' "$FAKE_DIR/proxy.args"
  run_has "$PWD:$PWD"
  run_has "$HOME/.claude-box:/root"

  # Enforcing: every host path needs a label, :Z for the launch's own dir.
  FAKE_SELINUX=true run_box --no-fence --proxy="$BATS_TEST_TMPDIR/proxy.json" --shell -c true
  [[ $status -eq 0 ]]
  grep -q -- ':/etc/box-proxy:ro,Z$' "$FAKE_DIR/proxy.args"
  grep -q -- ':/ca:ro,Z$' "$FAKE_DIR/proxy.args"
  grep -q -- ':/run/box-ca:ro,Z$' "$FAKE_DIR/run.args"
  run_has "$PWD:$PWD:z"
  run_has "$HOME/.claude-box:/root:z"

  # Apple's container takes neither option, whatever the host reports.
  as_mac
  FAKE_SELINUX=true run_box --no-fence --proxy="$BATS_TEST_TMPDIR/proxy.json" --shell -c true
  [[ $status -eq 0 ]]
  grep -q -- ':/etc/box-proxy:ro$' "$FAKE_DIR/proxy.args"
  grep -q -- ':/run/box-ca:ro$' "$FAKE_DIR/run.args"
  run_has "$PWD:$PWD"
}

@test "runtime: a podman too old for the SELinux field asks the kernel instead" {
  export CL_BOX_RUNTIME=crun
  # The combined info ask fails; the launch still gets its rootless answer,
  # and the kernel's own tool decides whether the mounts get relabelled.
  FAKE_NO_SELINUX_FIELD=1 FAKE_GETENFORCE=Enforcing run_box --shell -c true
  [[ $status -eq 0 ]]
  run_has "$PWD:$PWD:z"
  # The same fallback with nothing enforcing: no relabelling.
  FAKE_NO_SELINUX_FIELD=1 run_box --shell -c true
  [[ $status -eq 0 ]]
  run_lacks "$PWD:$PWD:z"
}

@test "proxy: a failed render leaves no rendered secrets behind" {
  export CL_BOX_RUNTIME=crun
  proxy_stub
  export SECRET_TOKEN=s3cr3t
  echo '{"allow":"all","rules":[{"host":"a.example.com","with":"Bearer {env:SECRET_TOKEN}","fake_env":[]},{"host":"b.example.com","with":"Bearer {cmd:exit 3}","fake_env":[]}]}' \
    >"$BATS_TEST_TMPDIR/proxy.json"
  run_box --no-fence --proxy="$BATS_TEST_TMPDIR/proxy.json" --shell -c true
  [[ $status -ne 0 && $output == *"could not render"* ]]
  run grep -rl s3cr3t "$XDG_STATE_HOME/agent-box/proxy"
  [[ $status -ne 0 ]]
}

@test "proxy: a config the box could rewrite stops the launch unless you say yes" {
  export CL_BOX_RUNTIME=crun
  proxy_stub
  echo '{"allow":"all"}' >"$PWD/proxy.json"
  BOX_TTY=/nonexistent/tty run_box --no-fence --proxy="$PWD/proxy.json" --shell -c true
  [[ $status -ne 0 && $output == *"could rewrite its proxy config"* ]]
  [[ $output == *"inside $PWD, which the box can write"* && $output == *"nothing was started"* ]]
  [[ ! -f $FAKE_DIR/proxy.args ]]
  BOX_TTY=<(echo n) run_box --no-fence --proxy="$PWD/proxy.json" --shell -c true
  [[ $status -ne 0 ]]
  # Through a link from outside, too: the file is what the box can reach.
  ln -s "$PWD/proxy.json" "$HOME/.box.default.proxy.json"
  BOX_TTY=/nonexistent/tty run_box --no-fence --proxy --shell -c true
  [[ $status -ne 0 && $output == *"could rewrite its proxy config"* ]]
  BOX_TTY=<(echo y) run_box --no-fence --proxy="$PWD/proxy.json" --shell -c true
  [[ $status -eq 0 ]]
  [[ -f $FAKE_DIR/proxy.args ]]
  # Outside every writable mount: no question asked.
  rm "$HOME/.box.default.proxy.json"
  echo '{"allow":"all"}' >"$HOME/.box.default.proxy.json"
  BOX_TTY=/nonexistent/tty run_box --no-fence --proxy --shell -c true
  [[ $status -eq 0 && $output != *"could rewrite"* ]]
}

@test "launch: from \$HOME or above it, the box asks before taking the whole home" {
  export CL_BOX_RUNTIME=crun
  cd "$HOME"
  BOX_TTY=/nonexistent/tty run_box --shell -c true
  [[ $status -ne 0 && $output == *"holds your home"* && $output == *"nothing was started"* ]]
  cd "$BATS_TEST_TMPDIR"
  BOX_TTY=/nonexistent/tty run_box --shell -c true
  [[ $status -ne 0 && $output == *"holds your home"* ]]
  BOX_TTY=<(echo y) run_box --shell -c true
  [[ $status -eq 0 ]]
  # With the proxy config in that home, one question covers both.
  proxy_stub
  echo '{"allow":"all"}' >"$HOME/.box.default.proxy.json"
  cd "$HOME"
  BOX_TTY=<(echo y) run_box --no-fence --proxy --shell -c true
  [[ $status -eq 0 && $output == *"could rewrite its proxy config"* ]]
  [[ $(grep -c 'Continue anyway' <<<"$output") -eq 1 ]]
  # A project inside home is the normal case.
  mkdir -p "$HOME/src/app" && cd "$HOME/src/app"
  BOX_TTY=/nonexistent/tty run_box --shell -c true
  [[ $status -eq 0 && $output != *"holds your home"* ]]
}

@test "proxy: a CA missing its key, or an image that can't install one, is named as such" {
  export CL_BOX_RUNTIME=crun
  proxy_stub
  echo '{"allow":"all"}' >"$BATS_TEST_TMPDIR/proxy.json"
  FAKE_CA_STAMP= run_box --no-fence --proxy="$BATS_TEST_TMPDIR/proxy.json" --shell -c true
  [[ $status -ne 0 && $output == *"predates the proxy CA"* ]]
  rm "$BOX_PROXY_CONFDIR/mitmproxy-ca-key.pem"
  run_box --no-fence --proxy="$BATS_TEST_TMPDIR/proxy.json" --shell -c true
  [[ $status -ne 0 && $output == *"certificate but no key"* ]]
  # and the proxy container itself won't start on a CA of its own
  load_lib
  [[ $BOX_PROXY_SH == *'[ -f /tmp/mitm/mitmproxy-ca.pem ] || {'*'exit 1; }'* ]]
}

@test "proxy: --proxy without a config stops before anything runs" {
  export CL_BOX_RUNTIME=crun
  proxy_stub
  run_box --proxy="$BATS_TEST_TMPDIR/nope.json" --shell -c true
  [[ $status -ne 0 && $output == *"no config at"* ]]
  [[ ! -f $FAKE_DIR/run.args ]]
}

@test "proxy: proxy and fence default on, and --no-proxy opts out of both" {
  export CL_BOX_RUNTIME=crun
  proxy_stub
  echo '{"allow":"none"}' >"$HOME/.box.default.proxy.json"
  local platform
  for platform in as_linux as_mac; do
    "$platform"
    : >"$FAKE_DIR/calls"
    run bash "$TOOLS/claude-box" --shell -c true
    [[ $status -eq 0 ]]
    call_has 'network create --internal'
    grep -qx 'HTTPS_PROXY=http://127.0.0.2:8080' "$FAKE_DIR/run.args"
    : >"$FAKE_DIR/calls"
    run bash "$TOOLS/claude-box" --no-proxy --shell -c true
    [[ $status -eq 0 ]]
    ! grep -q '^HTTPS_PROXY=' "$FAKE_DIR/run.args"
    call_lacks 'network create'
    # nor the CA: none is mounted, and a launch doesn't need one to exist
    ! grep -q '/run/box-ca' "$FAKE_DIR/run.args"
  done
  rm -f "${BOX_PROXY_CONFDIR:-$HOME/.config/agent-box/mitm}"/mitmproxy-ca-key.pem
  run bash "$TOOLS/claude-box" --no-proxy --shell -c true
  [[ $status -eq 0 ]]
}

@test "proxy: an explicit proxy path enables fencing unless the knob opts out" {
  export CL_BOX_RUNTIME=crun
  proxy_stub
  echo '{"allow":"none"}' >"$BATS_TEST_TMPDIR/proxy.json"
  run_box --proxy="$BATS_TEST_TMPDIR/proxy.json" --shell -c true
  [[ $status -eq 0 ]]
  call_has 'network create --internal'
  : >"$FAKE_DIR/calls"
  CL_BOX_FENCE=0 run_box --proxy="$BATS_TEST_TMPDIR/proxy.json" --shell -c true
  [[ $status -eq 0 ]]
  call_lacks 'network create --internal'
  grep -q '^HTTPS_PROXY=http://127.0.0.1:' "$FAKE_DIR/run.args"
}

@test "proxy: only declared fake envs are supplied, without inferring host names" {
  llm_serve qwen3-coder
  proxy_stub
  echo '{"allow":["llm.example.com"],"rules":[{"host":"llm.example.com","path":"/a","with":"Bearer {env:LOCAL_LLM_API_KEY}","fake_env":["ALT_CLIENT_TOKEN"]},{"host":"llm.example.com","path":"/b","with":"Bearer {env:LOCAL_LLM_API_KEY}","fake_env":["ALT_CLIENT_TOKEN"]}]}' >"$BATS_TEST_TMPDIR/proxy.json"
  oc_run --proxy="$BATS_TEST_TMPDIR/proxy.json" --shell -c true
  [[ $status -eq 0 ]]
  run_has --env ALT_CLIENT_TOKEN=box-proxy-placeholder
  [[ $(grep -cx ALT_CLIENT_TOKEN=box-proxy-placeholder "$FAKE_DIR/run.args") -eq 1 ]]
  run_has --env LOCAL_LLM_API_KEY
  run_has --env OPENCODE_API_KEY
  run_lacks LOCAL_LLM_API_KEY=box-proxy-placeholder
  run_lacks OPENCODE_API_KEY=box-proxy-placeholder
  run_lacks BQ_TOKEN=box-proxy-placeholder
  run_lacks CLOUDSDK_AUTH_ACCESS_TOKEN=box-proxy-placeholder
}

@test "proxy: final env filtering covers wrappers and preserves client arguments" {
  load_lib
  BOX_CTR=(podman)
  BOX_FAKE_ENV=(CUSTOM_TOKEN GH_TOKEN UNSET_TOKEN)
  export CUSTOM_TOKEN=host-secret GH_TOKEN=gh-secret
  local mode
  for mode in 0 1; do
    BOX_SHELL=$mode
    box_run --env CUSTOM_TOKEN --env CUSTOM_TOKEN=inline-secret \
      --env=CUSTOM_TOKEN=equals-secret -e GH_TOKEN -eGH_TOKEN=short-secret \
      --env UNLISTED=keep "$BOX_IMAGE" --env CUSTOM_TOKEN=client-argument
    run_has --env CUSTOM_TOKEN=box-proxy-placeholder
    run_has --env=CUSTOM_TOKEN=box-proxy-placeholder
    run_has -e GH_TOKEN=box-proxy-placeholder
    run_has -eGH_TOKEN=box-proxy-placeholder
    run_has --env UNSET_TOKEN=box-proxy-placeholder
    run_has --env UNLISTED=keep
    run_has --env CUSTOM_TOKEN=client-argument
    run_lacks CUSTOM_TOKEN
    run_lacks GH_TOKEN
    ! grep -Eq 'host-secret|gh-secret|inline-secret|equals-secret|short-secret' "$FAKE_DIR/run.args"
    [[ $CUSTOM_TOKEN == host-secret && $GH_TOKEN == gh-secret ]]
  done
  CL_BOX_PROXY=0 _box_proxy_start
  [[ ${#BOX_FAKE_ENV[@]} -eq 0 ]]
  box_run --env CUSTOM_TOKEN "$BOX_IMAGE"
  run_has --env CUSTOM_TOKEN
  run_lacks CUSTOM_TOKEN=box-proxy-placeholder
}

@test "proxy: declarations mask tokens selected by either gh passthrough flag" {
  export CL_BOX_RUNTIME=crun
  proxy_stub
  fake_secret_tool
  "$TOOLS/box-gh-token" set <<<"repo-real"
  printf '#!/bin/sh\nprintf host-real\n' >"$BATS_TEST_TMPDIR/bin/gh"
  chmod +x "$BATS_TEST_TMPDIR/bin/gh"
  echo '{"allow":["api.github.com"],"rules":[{"host":"api.github.com","with":"Bearer {env:GH_TOKEN}","fake_env":["GH_TOKEN"]}]}' >"$BATS_TEST_TMPDIR/proxy.json"
  local flag
  for flag in --gh --gh=host; do
    run_box "$flag" --proxy="$BATS_TEST_TMPDIR/proxy.json" --shell -c true
    [[ $status -eq 0 ]]
    run_has --env GH_TOKEN=box-proxy-placeholder
    run_lacks GH_TOKEN
    run_box "$flag" --no-proxy --shell -c true
    [[ $status -eq 0 ]]
    run_has --env GH_TOKEN
    run_lacks GH_TOKEN=box-proxy-placeholder
  done
}

@test "proxy: profile credentials stay on the host and bq gets a fake token" {
  export CL_BOX_RUNTIME=crun
  proxy_stub
  cat >"$HOME/.box.default.env" <<'EOF'
export LOCAL_LLM_API_KEY=local-real
export OPENCODE_API_KEY=go-real
export BQ_TOKEN=bq-real
export CLOUDSDK_AUTH_ACCESS_TOKEN=cloud-real
export CUSTOM_TOKEN=custom-real
export UNRELATED=keep-me
EOF
  cat >"$HOME/.box.default.down" <<'EOF'
printf '%s\n' "$LOCAL_LLM_API_KEY" "$OPENCODE_API_KEY" "$BQ_TOKEN" "$CLOUDSDK_AUTH_ACCESS_TOKEN" >"$FAKE_DIR/host-keys"
EOF
  echo '{"allow":["llm.example.com"],"rules":[{"host":"llm.example.com","with":"Bearer {env:LOCAL_LLM_API_KEY}","fake_env":["LOCAL_LLM_API_KEY","OPENCODE_API_KEY","BQ_TOKEN","CLOUDSDK_AUTH_ACCESS_TOKEN","CUSTOM_TOKEN","UNSET_TOKEN"]}]}' >"$BATS_TEST_TMPDIR/proxy.json"
  run_box --proxy="$BATS_TEST_TMPDIR/proxy.json" --shell -c true
  [[ $status -eq 0 ]]
  local var
  for var in LOCAL_LLM_API_KEY OPENCODE_API_KEY BQ_TOKEN CLOUDSDK_AUTH_ACCESS_TOKEN CUSTOM_TOKEN UNSET_TOKEN; do
    run_has --env "$var=box-proxy-placeholder"
    run_lacks "$var"
  done
  run_has --env UNRELATED
  ! grep -Eq 'local-real|go-real|bq-real|cloud-real|custom-real' "$FAKE_DIR/run.args"
  [[ $(<"$FAKE_DIR/host-keys") == $'local-real\ngo-real\nbq-real\ncloud-real' ]]
  run_box --no-proxy --shell -c true
  [[ $status -eq 0 ]]
  for var in LOCAL_LLM_API_KEY OPENCODE_API_KEY BQ_TOKEN CLOUDSDK_AUTH_ACCESS_TOKEN CUSTOM_TOKEN; do
    run_has --env "$var"
    run_lacks "$var=box-proxy-placeholder"
  done
  run_lacks UNSET_TOKEN=box-proxy-placeholder
}

@test "proxy: LLM clients get fake envs and migrate managed literal keys" {
  llm_serve qwen3-coder
  proxy_stub
  export OPENCODE_API_KEY=go-real
  echo '{"allow":["llm.example.com","opencode.ai"],"rules":[{"host":"llm.example.com","with":"Bearer {env:LOCAL_LLM_API_KEY}","fake_env":["LOCAL_LLM_API_KEY"]},{"host":"opencode.ai","with":"Bearer {env:OPENCODE_API_KEY}","fake_env":["OPENCODE_API_KEY"]}]}' >"$BATS_TEST_TMPDIR/proxy.json"
  local agent
  # Seed through the real sync commands, then simulate older inline-key configs.
  pi_sync
  [[ $status -eq 0 ]]
  oc_sync
  [[ $status -eq 0 ]]
  python3 - "$PI_BOX_HOME/.pi/agent/models.json" "$OC_BOX_HOME/.config/opencode/opencode.json" <<'PY'
import json, sys
for path, root, provider, key in ((sys.argv[1], "providers", "local", "apiKey"),
                                  (sys.argv[2], "provider", "localllm", "options")):
    cfg = json.load(open(path))
    p = cfg[root][provider]
    if key == "options":
        p["options"]["apiKey"] = "legacy-local-key"
    else:
        p[key] = "legacy-local-key"
    with open(path, "w") as f:
        json.dump(cfg, f)
PY
  for agent in pi oc; do
    "${agent}_run" --proxy="$BATS_TEST_TMPDIR/proxy.json" --shell -c true
    [[ $status -eq 0 ]]
    run_has --env LOCAL_LLM_API_KEY=box-proxy-placeholder
    run_has --env OPENCODE_API_KEY=box-proxy-placeholder
    run_lacks LOCAL_LLM_API_KEY
    run_lacks OPENCODE_API_KEY
    "${agent}_run" --shell -c true
    [[ $status -eq 0 ]]
    run_has --env LOCAL_LLM_API_KEY
    run_has --env OPENCODE_API_KEY
  done
  ! grep -q legacy-local-key "$PI_BOX_HOME/.pi/agent/models.json"
  ! grep -q legacy-local-key "$OC_BOX_HOME/.config/opencode/opencode.json"
}

@test "proxy: OCR's managed config follows the declared fake env" {
  llm_serve qwen3-coder
  proxy_stub
  export OCR_BOX_HOME="$BATS_TEST_TMPDIR/ocr-home" OCR_BOX_RUNTIME=crun \
    LOCAL_LLM_URL="file://$BATS_TEST_TMPDIR/llm/v1" LOCAL_LLM_API_KEY=local-real
  echo '{"allow":["llm.example.com"],"rules":[{"host":"llm.example.com","with":"Bearer {env:LOCAL_LLM_API_KEY}","fake_env":[]}]}' >"$BATS_TEST_TMPDIR/proxy.json"
  run bash "$TOOLS/ocr-box" --sync-only
  [[ $status -eq 0 ]]
  local config="$OCR_BOX_HOME/.opencodereview/config.json"
  ! grep -q '"api_key"' "$config"
  ! grep -q local-real "$config"
  run bash "$TOOLS/ocr-box" --no-proxy --shell -c true
  [[ $status -eq 0 ]]
  grep -q local-real "$config"
  run bash "$TOOLS/ocr-box" --proxy="$BATS_TEST_TMPDIR/proxy.json" --shell -c true
  [[ $status -eq 0 ]]
  grep -q local-real "$config"
  echo '{"allow":["llm.example.com"],"rules":[{"host":"llm.example.com","with":"Bearer {env:LOCAL_LLM_API_KEY}","fake_env":["LOCAL_LLM_API_KEY"]}]}' >"$BATS_TEST_TMPDIR/proxy.json"
  run bash "$TOOLS/ocr-box" --proxy="$BATS_TEST_TMPDIR/proxy.json" --shell -c true
  [[ $status -eq 0 ]]
  grep -q box-proxy-placeholder "$config"
  ! grep -q local-real "$config"
  run env -u LOCAL_LLM_API_KEY bash "$TOOLS/ocr-box" --no-proxy --shell -c true
  [[ $status -ne 0 && $output == *"LOCAL_LLM_API_KEY is unset and no active fake_env"* ]]
  # a home older than the scrub: with no key to manage it with, its literal key
  # has to go, not be launched with
  python3 -c 'import json,sys;p=sys.argv[1];c=json.load(open(p));
c["custom_providers"]["localllm"]["api_key"]="legacy-local-key";json.dump(c,open(p,"w"))' "$config"
  run env -u LOCAL_LLM_API_KEY bash "$TOOLS/ocr-box" --no-proxy --shell -c true
  [[ $status -eq 0 ]] || { echo "$output"; false; }
  ! grep -q legacy-local-key "$config"
}

@test "proxy: quoted tilde config paths expand on the host" {
  export CL_BOX_RUNTIME=crun
  proxy_stub
  echo '{"allow":"none"}' >"$HOME/custom.proxy.json"
  run_box '--proxy=~/custom.proxy.json' --shell -c true
  [[ $status -eq 0 ]]
}

@test "proxy: journal directories are resolved and created, but not broad mounts" {
  export CL_BOX_RUNTIME=crun
  proxy_stub
  mkdir -p "$BATS_TEST_TMPDIR/project"
  cd "$BATS_TEST_TMPDIR/project"
  # The config outside the project (inside, the launch would stop to ask);
  # a relative journal path still resolves against the project.
  local cfg="$BATS_TEST_TMPDIR/proxy.json"
  echo '{"allow":"none","journal":{"path":"logs/calls.jsonl"}}' >"$cfg"
  run_box --proxy="$cfg" --shell -c true
  [[ $status -eq 0 && -d $PWD/logs ]]
  grep -qx -- "$PWD/logs:/var/journal" "$FAKE_DIR/proxy.args"
  echo '{"allow":"none","journal":{"path":"calls.jsonl"}}' >"$cfg"
  run_box --proxy="$cfg" --shell -c true
  [[ $status -eq 0 ]]
  grep -qx -- "$PWD:/var/journal" "$FAKE_DIR/proxy.args"
  local path
  for path in '~/calls.jsonl' /calls.jsonl; do
    printf '{"allow":"none","journal":{"path":"%s"}}' "$path" >"$cfg"
    run_box --proxy="$cfg" --shell -c true
    [[ $status -ne 0 && $output == *"dedicated directory"* ]]
  done
}


@test "proxy: an image built with another CA is refused" {
  export CL_BOX_RUNTIME=crun
  proxy_stub
  echo '{"allow":[]}' >"$BATS_TEST_TMPDIR/proxy.json"
  FAKE_CA_STAMP=deadbeefdeadbeef run_box --proxy="$BATS_TEST_TMPDIR/proxy.json" --shell -c true
  [[ $status -ne 0 && $output == *"built with another CA"* ]]
  [[ ! -f $FAKE_DIR/proxy.args ]]
}

@test "image: the CA is mounted at launch, not baked in" {
  export CL_BOX_RUNTIME=crun
  run_box --build-only
  [[ $status -eq 0 ]]
  grep -qx 'LABEL agent-box.entry=10' "$FAKE_DIR/Dockerfile"
  grep -q 'update-ca-certificates 2>&1' "$FAKE_DIR/Dockerfile"
  grep -qF 'printf "%s\n" "$ca_out" >&2' "$FAKE_DIR/Dockerfile"
  [[ $(grep -c 'LABEL agent-box.ca' "$FAKE_DIR/Dockerfile") -eq 0 ]]
  # A proxied launch mounts it: a directory holding the certificate alone,
  # never the key. --no-proxy (run_box's default) gets none.
  run_box --shell -c true
  [[ $status -eq 0 ]]
  ! grep -q '/run/box-ca' "$FAKE_DIR/run.args"
  run_lacks REQUESTS_CA_BUNDLE=/etc/ssl/certs/ca-certificates.crt
  proxy_stub
  echo '{"allow":"none"}' >"$BATS_TEST_TMPDIR/proxy.json"
  run_box --no-fence --proxy="$BATS_TEST_TMPDIR/proxy.json" --shell -c true
  [[ $status -eq 0 ]]
  run_has --env REQUESTS_CA_BUNDLE=/etc/ssl/certs/ca-certificates.crt
  run_has --env NODE_EXTRA_CA_CERTS=/etc/ssl/certs/ca-certificates.crt
  grep -q -- ':/run/box-ca:ro$' "$FAKE_DIR/run.args"
  # The mounted directory holds the certificate alone, never the key. A real
  # launch's exit trap takes it away, so look at one still being built.
  export CL_BOX_PROXY="$BATS_TEST_TMPDIR/proxy.json" CL_BOX_FENCE=0
  load_lib
  box_run_args 2>/dev/null
  local arg src=
  for arg in "${BOX_RUN_ARGS[@]}"; do
    if [[ $arg == *:/run/box-ca:ro* ]]; then src=${arg%%:*}; fi
  done
  [[ -n $src && $(ls -A "$src") == box-proxy.crt ]]
}

@test "proxy: an image without a baked CA installs the mounted one" {
  export CL_BOX_RUNTIME=crun
  proxy_stub
  echo '{"allow":"none"}' >"$BATS_TEST_TMPDIR/proxy.json"
  FAKE_ENTRY=10 FAKE_CA_STAMP= run_box --no-fence --proxy="$BATS_TEST_TMPDIR/proxy.json" --shell -c true
  [[ $status -eq 0 ]]
  run_has --env BOX_CA_REQUIRED=1
  grep -q -- ':/run/box-ca:ro$' "$FAKE_DIR/run.args"
}

@test "proxy: an image too old to install the CA at launch is refused" {
  export CL_BOX_RUNTIME=crun
  proxy_stub
  echo '{"allow":"none"}' >"$BATS_TEST_TMPDIR/proxy.json"
  FAKE_ENTRY=9 FAKE_CA_STAMP= run_box --no-fence --proxy="$BATS_TEST_TMPDIR/proxy.json" --shell -c true
  [[ $status -ne 0 && $output == *"predates the proxy CA"* ]]
  [[ ! -f $FAKE_DIR/proxy.args ]]
}

@test "fence: on a Mac the box gets a host-only network and the proxy's address" {
  as_mac
  proxy_stub
  echo '{"allow":"none"}' >"$BATS_TEST_TMPDIR/proxy.json"
  run_box --proxy="$BATS_TEST_TMPDIR/proxy.json" --fence --shell -c true
  [[ $status -eq 0 ]]
  call_has "network create --internal cl-net-"
  local net
  net=$(sed -n 's/^container network create --internal \(.*\)$/\1/p' "$FAKE_DIR/calls")
  [[ -n $net ]]
  run_has --network "$net"
  # the proxy is on the fence network and on the default one, the box only on
  # the fence
  grep -qx -- "$net" "$FAKE_DIR/proxy.args"
  grep -qx -- default "$FAKE_DIR/proxy.args"
  [[ $(awk '$0 == "--network" { getline; print }' "$FAKE_DIR/proxy.args") == "default"$'\n'"$net" ]]
  [[ $(awk '$0 == "--network" { getline; print }' "$FAKE_DIR/run.args") == "$net" ]]
  grep -q "^HTTPS_PROXY=http://127.0.0.2:8080$" "$FAKE_DIR/run.args"
}

@test "proxy: an address that never appears stops the launch with its log" {
  export CL_BOX_RUNTIME=crun
  proxy_stub
  echo '{"allow":"none"}' >"$BATS_TEST_TMPDIR/proxy.json"
  export FAKE_PROXY_LOG='box-proxy: no CA bundle in /ca; not starting with a CA of its own'
  local platform
  for platform in as_linux as_mac; do
    "$platform"
    BOX_IP_TRIES=2 FAKE_NO_IP=1 run_box --proxy="$BATS_TEST_TMPDIR/proxy.json" --fence --shell -c true
    [[ $status -ne 0 ]]
    [[ $output == *"has no address"* ]]
    # the container's own line, before the exit trap takes it away
    [[ $output == *"| box-proxy: no CA bundle in /ca"* ]]
    [[ $output == *"_PROXY_PRINT=1"* ]]
  done
}


@test "proxy: --no-fence on a Mac uses a plain shared network" {
  as_mac
  proxy_stub
  echo '{"allow":"all"}' >"$BATS_TEST_TMPDIR/proxy.json"
  run_box --no-fence --proxy="$BATS_TEST_TMPDIR/proxy.json" --shell -c true
  [[ $status -eq 0 ]]
  call_has "network create cl-net-"
  local net
  net=$(sed -n 's/^container network create \(cl-net-.*\)$/\1/p' "$FAKE_DIR/calls")
  [[ -n $net ]]
  # one network is both the way to the proxy and the way out
  run_has --network "$net"
  run_lacks default
  grep -qx -- "$net" "$FAKE_DIR/proxy.args"
  grep -q "^HTTPS_PROXY=http://127.0.0.2:8080$" "$FAKE_DIR/run.args"
}

@test "proxy: malformed config names the file instead of a traceback" {
  export CL_BOX_RUNTIME=crun
  proxy_stub
  printf '{\n  "allow": "none"\n  "rules": []\n}\n' >"$BATS_TEST_TMPDIR/proxy.json"
  run_box --proxy="$BATS_TEST_TMPDIR/proxy.json" --shell -c true
  [[ $status -ne 0 ]]
  [[ $output == *"error: --proxy: $BATS_TEST_TMPDIR/proxy.json is not valid JSON"* ]]
  [[ $output != *"Traceback"* ]]
  echo '[]' >"$BATS_TEST_TMPDIR/proxy.json"
  run_box --proxy="$BATS_TEST_TMPDIR/proxy.json" --shell -c true
  [[ $status -ne 0 ]]
  [[ $output == *"error: --proxy: $BATS_TEST_TMPDIR/proxy.json must be a JSON object"* ]]
  [[ $output != *"Traceback"* ]]
}
