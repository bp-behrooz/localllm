# Shared by the tests: the stubs in stubs/ stand in for podman, Apple's
# container and uname, so the boxes run on any host and in CI without a VM.
TOOLS="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"

setup() {
  BATS_TEST_TMPDIR="$(cd -P "$BATS_TEST_TMPDIR" && pwd)"
  export HOME="$BATS_TEST_TMPDIR/home"
  export XDG_STATE_HOME="$HOME/.local/state" XDG_RUNTIME_DIR="$BATS_TEST_TMPDIR/run"
  export FAKE_DIR="$BATS_TEST_TMPDIR/fake"
  mkdir -p "$HOME" "$XDG_RUNTIME_DIR" "$FAKE_DIR"
  export PATH="$BATS_TEST_DIRNAME/stubs:$PATH"
  as_linux
  # Nothing from the host's own setup: no git identity, no box knobs.
  export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
  unset GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL
  local v
  for v in $(compgen -v | grep '_BOX_'); do unset "$v"; done
  unset BOX_FWD_TRIES BOX_IP_TRIES BOX_NO_PULL BOX_REGISTRY BOX_TAG_SUFFIX SSH_AUTH_SOCK GH_TOKEN QWEN_TOKEN_PLAN_INDIVIDUAL_API_KEY QWENCLOUD_BASE_URL
  # A project of its own, beside $HOME: a launch from above $HOME stops to ask.
  mkdir -p "$BATS_TEST_TMPDIR/work"
  cd "$BATS_TEST_TMPDIR/work" || return
}

as_linux() { export FAKE_UNAME_S=Linux FAKE_UNAME_R=6.12.0-arch1-1; }
as_wsl() { export FAKE_UNAME_S=Linux FAKE_UNAME_R=6.6.87.2-microsoft-standard-WSL2; }
as_mac() { export FAKE_UNAME_S=Darwin FAKE_UNAME_R=25.0.0; }

# Source the lib as claude-box does, for testing its functions one by one.
load_lib() {
  BOX_IMAGE=claude-box
  BOX_NAME_PREFIX=cl
  BOX_ENV_PREFIX=CL_BOX
  BOX_HOME="$HOME/.claude-box"
  BOX_KEEP=(.claude)
  # shellcheck source=../agent-box-lib.bash
  source "$TOOLS/agent-box-lib.bash"
  # The proxy is on by default now; a test that calls box_run_args or
  # box_run_args' helpers directly says so here, and one that wants it sets
  # CL_BOX_PROXY=1 (or passes --proxy through the CLI).
  : "${CL_BOX_PROXY:=0}"
  # The lib queues cleanups behind its own EXIT trap, which would replace
  # bats' and make a failing test vanish from the report ("Executed 0 instead
  # of expected 1 tests") instead of failing. Queue them only; teardown runs
  # them.
  _box_at_exit() { BOX_AT_EXIT+=("$1"); }
}

teardown() {
  if [[ -f $FAKE_DIR/proxy.pids ]]; then
    while read -r pid; do kill "$pid" 2>/dev/null || :; done <"$FAKE_DIR/proxy.pids"
  fi
  # in an if: _box_run_at_exit returns the status it was called with
  if declare -F _box_run_at_exit >/dev/null; then
    _box_run_at_exit
  fi
}

# claude-box against the stubs; what it passed to `run` is in run.args.
# The proxy is on by default, so a test that isn't about it says --no-proxy
# first; fence tests omit that default so an explicit --no-proxy stays an error.
# BOX_TEST_BASH picks the bash it runs under, e.g. macOS's own /bin/bash 3.2.
run_box() {
  local a proxy=(--no-proxy)
  for a in "$@"; do [[ $a != --fence ]] || proxy=(); done
  run "${BOX_TEST_BASH:-bash}" "$TOOLS/claude-box" ${proxy[@]+"${proxy[@]}"} "$@"
}

# run_has ARG [NEXT]: `run` got ARG (followed by NEXT).
run_has() {
  if [[ $# -eq 1 ]]; then
    grep -qxF -- "$1" "$FAKE_DIR/run.args"
  else
    awk -v a="$1" -v b="$2" 'p == a && $0 == b { f = 1 } { p = $0 } END { exit !f }' \
      "$FAKE_DIR/run.args"
  fi
}

# run_lacks ARG: `run` didn't get ARG. (A bare `! run_has` can't fail a test:
# set -e ignores negated commands.)
run_lacks() {
  ! grep -qxF -- "$1" "$FAKE_DIR/run.args"
}

# call_has TEXT / call_lacks TEXT: did the stubbed runtime see this command at
# all? Matched as a substring, because build arguments carry a temp dir.
call_has() { grep -qF -- "$1" "$FAKE_DIR/calls"; }
call_lacks() { ! grep -qF -- "$1" "$FAKE_DIR/calls"; }

# wait_for_file PATH: until a background job has written PATH (up to 5s).
wait_for_file() {
  local i
  for ((i = 0; i < 50; i++)); do
    [[ -s $1 ]] && return 0
    sleep 0.1
  done
  return 1
}

git_q() { git -c user.name=t -c user.email=t@example.com "$@" -q; }

# A repo at $1 with one commit.
make_repo() {
  git init -q "$1"
  git_q -C "$1" commit --allow-empty -m init
}

# this host's socat/netstat stand-ins. socat says what it would serve, warns on
# stderr as the real one does, and stays up a moment; unless FAKE_SOCAT_DEAD is
# set, it notes the port it listens on. netstat lists those, and $FAKE_LISTEN
# ("addr.port" words), the way macOS does.
fake_mac_tools() {
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  cat >"$BATS_TEST_TMPDIR/bin/socat" <<'EOF'
#!/bin/sh
echo "$*" >>"$FAKE_DIR/socat.calls"
case $1 in TCP-LISTEN:*)
  l=${1#TCP-LISTEN:}
  [ -n "${FAKE_SOCAT_DEAD-}" ] || echo "192.168.64.1.${l%%,*}" >>"$FAKE_DIR/listening" ;;
esac
echo "socat W refusing connection due to range option" >&2
[ -n "${FAKE_SOCAT_DEAD-}" ] || sleep 3
EOF
  cat >"$BATS_TEST_TMPDIR/bin/netstat" <<'EOF'
#!/bin/sh
for a in $FAKE_LISTEN $(cat "$FAKE_DIR/listening" 2>/dev/null); do
  echo "tcp4       0      0  $a      *.*      LISTEN"
done
EOF
  chmod +x "$BATS_TEST_TMPDIR/bin/"*
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
}

# a Unix socket at $1, as an ssh-agent or Docker would leave
make_sock() {
  python3 -c 'import socket, sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$1"
}

# --sync-only stops before the runtime, so a plain file answers the server:
# sync_models fetches <root>/model/info, and urllib reads file:// URLs.
# Shared by every box that syncs models.
llm_serve() {
  local json m
  for m in "$@"; do
    json+="{\"model_name\":\"$m\",\"model_info\":{\"max_input_tokens\":32768}},"
  done
  mkdir -p "$BATS_TEST_TMPDIR/llm/model"
  printf '{"data":[%s]}' "${json%,}" >"$BATS_TEST_TMPDIR/llm/model/info"
}

# A full launch against the stubs: ensure_settings writes the config, box_run
# records what the box would be started with.
oc_run() {
  export OC_BOX_HOME="$BATS_TEST_TMPDIR/oc-home" OC_BOX_RUNTIME=crun \
    LOCAL_LLM_URL="file://$BATS_TEST_TMPDIR/llm/v1" LOCAL_LLM_API_KEY=sk-test
  run bash "$TOOLS/opencode-box" --no-proxy "$@"
}

# A stub that takes the port box-proxy was given and listens on it, so the
# launch's readiness check passes without mitmproxy installed.
proxy_stub() {
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  cat >"$BATS_TEST_TMPDIR/bin/proxy-stub" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$FAKE_DIR/proxy.calls"
addr=${5:?}
exec python3 -c 'import socket,sys,time
a, _, p = sys.argv[1].rpartition(":")
s=socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind((a or "127.0.0.1", int(p))); s.listen(); time.sleep(30)' "$addr"
EOF
  chmod +x "$BATS_TEST_TMPDIR/bin/proxy-stub"
  export BOX_PROXY_CMD="$BATS_TEST_TMPDIR/bin/proxy-stub"
  # A CA of this launch's own, and the label a matching image would carry.
  export BOX_PROXY_CONFDIR="$BATS_TEST_TMPDIR/mitm"
  mkdir -p "$BOX_PROXY_CONFDIR"
  printf -- '-----BEGIN CERTIFICATE-----\nfake\n-----END CERTIFICATE-----\n' \
    >"$BOX_PROXY_CONFDIR/mitmproxy-ca-cert.pem"
  printf -- 'fake key\n' >"$BOX_PROXY_CONFDIR/mitmproxy-ca-key.pem"
  cat "$BOX_PROXY_CONFDIR"/mitmproxy-ca-{key,cert}.pem >"$BOX_PROXY_CONFDIR/mitmproxy-ca.pem"
  if command -v sha256sum >/dev/null 2>&1; then
    export FAKE_CA_STAMP="$(sha256sum "$BOX_PROXY_CONFDIR/mitmproxy-ca-cert.pem" | cut -c1-16)"
  else
    export FAKE_CA_STAMP="$(shasum -a 256 "$BOX_PROXY_CONFDIR/mitmproxy-ca-cert.pem" | cut -c1-16)"
  fi
}

# a secret-tool that keeps each secret in a file named after its account
fake_secret_tool() {
  mkdir -p "$BATS_TEST_TMPDIR/bin" "$FAKE_DIR/secrets"
  cat >"$BATS_TEST_TMPDIR/bin/secret-tool" <<'EOF'
#!/bin/bash
f="$FAKE_DIR/secrets/$(printf %s "${!#}" | tr / _)"
case $1 in
  store) cat >"$f" ;;
  lookup) [ -f "$f" ] && cat "$f" ;;
  clear) rm "$f" ;;
esac
EOF
  chmod +x "$BATS_TEST_TMPDIR/bin/secret-tool"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
}

pi_sync() {
  export PI_BOX_HOME="$BATS_TEST_TMPDIR/pi-home" \
    LOCAL_LLM_URL="file://$BATS_TEST_TMPDIR/llm/v1" LOCAL_LLM_API_KEY=sk-test
  run bash "$TOOLS/pi-box" --sync-only
}

pi_run() {
  export PI_BOX_HOME="$BATS_TEST_TMPDIR/pi-home" PI_BOX_RUNTIME=crun \
    LOCAL_LLM_URL="file://$BATS_TEST_TMPDIR/llm/v1" LOCAL_LLM_API_KEY=sk-test
  run bash "$TOOLS/pi-box" --no-proxy "$@"
}

oc_sync() {
  export OC_BOX_HOME="$BATS_TEST_TMPDIR/oc-home" \
    LOCAL_LLM_URL="file://$BATS_TEST_TMPDIR/llm/v1" LOCAL_LLM_API_KEY=sk-test
  run bash "$TOOLS/opencode-box" --sync-only
}
