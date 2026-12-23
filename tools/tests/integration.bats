#!/usr/bin/env bats
# A real box under rootless podman, with crun (CI runners have no krun).
# Building the image takes minutes, so it only runs when asked:
#
#   BOX_IT=1 bats tools/tests/integration.bats
#
# Uses your own podman storage; the box's home is a throwaway.

TOOLS="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"

setup_file() {
  [[ ${BOX_IT:-} == 1 ]] || skip "set BOX_IT=1 to build and run a real box"
  # These tests are about the build path; the pull path has the stubbed tests
  # (and this commit's images aren't published yet anyway).
  export BOX_NO_PULL=1
  export CL_BOX_RUNTIME=crun CL_BOX_CPUS=2 CL_BOX_MEMORY=2G
  export CL_BOX_HOME="$BATS_FILE_TMPDIR/box-home"
  export CL_BOX_PROXY="$BATS_FILE_TMPDIR/proxy.json"
  printf '%s\n' '{"allow":"none"}' >"$CL_BOX_PROXY"
  bash "$TOOLS/claude-box" --build-only
}

setup() {
  export GIT_CONFIG_GLOBAL="$BATS_TEST_TMPDIR/gitconfig"
  git config --global user.name "Box Test"
  git config --global user.email box@example.com
  cd "$BATS_TEST_TMPDIR" || return
}

# box CMD: bash -c CMD in a fresh box at $PWD.
box() {
  run bash "$TOOLS/claude-box" --shell -c "$1" </dev/null
  echo "$output"
}

make_repo() {
  git init -q "$1"
  git -C "$1" commit -q --allow-empty -m init
}

@test "the agent is installed" {
  box 'claude --version'
  [[ $status -eq 0 && $output == *"Claude Code"* ]]
}

@test "the proxy CA is installed at launch, not baked into the image" {
  # The mounted certificate is in the system bundle update-ca-certificates
  # rebuilt (its first base64 line is unique enough to stand for the whole).
  box 'grep -qF "$(sed -n 2p /usr/local/share/ca-certificates/box-proxy.crt)" /etc/ssl/certs/ca-certificates.crt'
  [[ $status -eq 0 ]]
  [[ $output != *"rehash: warning:"* && $output != *"W: /usr/share/ca-certificates/"* ]]
  box 'test "$REQUESTS_CA_BUNDLE" = /etc/ssl/certs/ca-certificates.crt && test "$NODE_EXTRA_CA_CERTS" = /etc/ssl/certs/ca-certificates.crt'
  [[ $status -eq 0 ]]
  # And the image itself carries no CA: without the launch's mount there is
  # no box-proxy certificate in the trust store's source directory.
  run podman run --rm --entrypoint bash claude-box -c 'test ! -e /usr/local/share/ca-certificates/box-proxy.crt'
  [[ $status -eq 0 ]]
}

@test "the project is at its own path" {
  box 'pwd'
  [[ $status -eq 0 && $output == *"$PWD"* ]]
}

@test "git works in a plain repo" {
  make_repo main
  cd main
  box 'git log -1 --format=%s'
  [[ $status -eq 0 && $output == *init* ]]
}

@test "git works in a worktree, and its commits land in the main repo" {
  make_repo main
  git -C main worktree add -q -b foo ../agents/foo
  cd agents/foo
  box 'echo hi >f && git add f && git commit -qm "from the box" && git log -1 --format="%an: %s"'
  [[ $status -eq 0 && $output == *"Box Test: from the box"* ]]
  [[ $(git -C ../../main log -1 --format=%s foo) == "from the box" ]]
}

@test "git works in a multi-repo workspace, and commits land in each main repo" {
  make_repo alpha
  make_repo beta
  git -C alpha worktree add -q -b foo ../ws/alpha
  git -C beta worktree add -q -b foo ../ws/beta
  cd ws
  box 'for r in alpha beta; do (cd $r && echo hi >f && git add f && git commit -qm "from $r"); done'
  [[ $status -eq 0 ]]
  [[ $(git -C ../alpha log -1 --format=%s foo) == "from alpha" ]]
  [[ $(git -C ../beta log -1 --format=%s foo) == "from beta" ]]
}
