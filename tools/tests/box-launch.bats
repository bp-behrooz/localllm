#!/usr/bin/env bats
load helpers

# ------------------------------------------------------- the whole script -----
@test "box: Linux runs podman with the project at its own path" {
  export CL_BOX_RUNTIME=crun
  run_box --shell -c true
  [[ $status -eq 0 ]]
  run_has --volume "$PWD:$PWD"
  run_has --workdir "$PWD"
  run_has --volume "$HOME/.claude-box:/root"
  run_has --runtime crun
  run_has --entrypoint /usr/local/bin/box-entry
  run_has --env ANTHROPIC_CUSTOM_HEADERS
  run_has --env CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1
  run_has --env ENABLE_CLAUDEAI_MCP_SERVERS=false
  run_has --env GH_NO_UPDATE_NOTIFIER=1
  run_has --env GH_NO_EXTENSION_UPDATE_NOTIFIER=1
  run_has --env NPM_CONFIG_UPDATE_NOTIFIER=false
  run_has --env DO_NOT_TRACK=1
  run_has claude-box bash
  run_has -c true
  run_lacks -t
}

@test "box: WSL2 runs crun and says what's reachable" {
  as_wsl
  run_box --shell -c true
  [[ $status -eq 0 ]]
  run_has --runtime crun
  [[ $output == *"WSL2:"* ]]
}

@test "box: a Mac runs container, without --runtime" {
  as_mac
  run_box --shell -c true
  [[ $status -eq 0 ]]
  grep -q '^container run' "$FAKE_DIR/calls"
  run_has --volume "$PWD:$PWD"
  run_lacks --runtime
}

@test "box: a worktree gets the main repo's .git" {
  as_mac
  make_repo main
  git_q -C main worktree add -b foo ../agents/foo
  cd agents/foo
  run_box --shell -c true
  [[ $status -eq 0 ]]
  local git_dir
  git_dir="$(cd ../../main/.git && pwd -P)"
  run_has --volume "$git_dir:$git_dir"
}

@test "box: --ro mounts \$PWD read-only (and :ro,z under SELinux)" {
  export CL_BOX_RUNTIME=crun
  run_box --ro --shell -c true
  [[ $status -eq 0 ]]
  run_has --volume "$PWD:$PWD:ro"
  FAKE_SELINUX=true run_box --ro --shell -c true
  [[ $status -eq 0 ]]
  run_has --volume "$PWD:$PWD:ro,z"
}

@test "box: *_BOX_RO=1 mounts \$PWD read-only and rejects invalid values" {
  export CL_BOX_RUNTIME=crun
  CL_BOX_RO=1 run_box --shell -c true
  [[ $status -eq 0 ]]
  run_has --volume "$PWD:$PWD:ro"
  rm -f "$FAKE_DIR/calls"
  CL_BOX_RO=yes run_box --shell -c true
  [[ $status -ne 0 && $output == *"CL_BOX_RO 'yes'"* ]]
  [[ ! -e $FAKE_DIR/calls ]] || call_lacks "podman run"
}

@test "box: --ro mounts a worktree's external .git read-only and keeps \$PWD out of writable paths" {
  export CL_BOX_RUNTIME=crun
  make_repo main
  git_q -C main worktree add -b foo ../agents/foo
  cd agents/foo
  run_box --ro --shell -c true
  [[ $status -eq 0 ]]
  local git_dir
  git_dir="$(cd ../../main/.git && pwd -P)"
  run_has --volume "$git_dir:$git_dir:ro"
  load_lib
  CL_BOX_RO=1
  box_run_args
  _box_writable_paths
  [[ " ${BOX_WRITABLE[*]} " != *" $PWD "* ]]
  [[ " ${BOX_WRITABLE[*]} " == *" $BOX_HOME "* ]]
}

@test "box: a profile's variables go in by name only" {
  as_mac
  printf 'export SECRET_TOKEN=s3cret\nFOO=bar\n' >"$HOME/.box.work.env"
  run_box --profile work --shell -c true
  [[ $status -eq 0 ]]
  run_has --env SECRET_TOKEN
  run_has --env FOO
  run grep -q s3cret "$FAKE_DIR/run.args"
  [[ $status -ne 0 ]]
}

@test "profile hooks: a launch port is this launch's own, forwarded and passed in" {
  export CL_BOX_RUNTIME=crun
  printf 'BOX_LAUNCH_PORT=PGPORT,REDIS_PORT\nexport URL=pg://127.0.0.1:$PGPORT\n' >"$HOME/.box.db.env"
  printf 'echo "$PGPORT $REDIS_PORT $URL" >"%s/up.saw"\n' "$FAKE_DIR" >"$HOME/.box.db.up"
  run_box --profile db --shell -c true
  [[ $status -eq 0 ]]
  local pg redis url
  read -r pg redis url <"$FAKE_DIR/up.saw"
  [[ $pg != "$redis" && $url == "pg://127.0.0.1:$pg" ]]
  ((pg >= 24100 && pg < 24200 && redis >= 24100 && redis < 24200))
  run_has --network "pasta:-T,$pg,-T,$redis"
  run_has --env PGPORT
  run_has --env REDIS_PORT
  run_has --env URL
  run grep -q BOX_LAUNCH_PORT "$FAKE_DIR/run.args"
  [[ $status -ne 0 ]]
}

@test "profile hooks: a launch port names a variable" {
  as_mac
  printf 'BOX_LAUNCH_PORT=6432\n' >"$HOME/.box.db.env"
  run_box --profile db --shell -c true
  [[ $status -ne 0 && $output == *"BOX_LAUNCH_PORT '6432': not a variable name"* ]]
}

@test "profile hooks: up before the box, down after, sharing a private dir" {
  as_mac
  printf 'export DB_NAME=bestplay\n' >"$HOME/.box.db.env"
  cat >"$HOME/.box.db.up" <<EOF
[ -e "$FAKE_DIR/run.args" ] && echo late >"$FAKE_DIR/up.late"
echo "\$DB_NAME" >"\$BOX_HOOK_DIR/state"
echo "\$BOX_HOOK_DIR" >"$FAKE_DIR/hook.dir"
echo up-to-stdout
EOF
  cat >"$HOME/.box.db.down" <<EOF
[ -e "$FAKE_DIR/run.args" ] && cat "\$BOX_HOOK_DIR/state" >"$FAKE_DIR/down.saw"
EOF
  run_box --profile db --shell -c true
  [[ $status -eq 0 && $output == *up-to-stdout* ]]
  [[ ! -e $FAKE_DIR/up.late ]]
  [[ $(cat "$FAKE_DIR/down.saw") == bestplay ]]
  [[ ! -e "$(cat "$FAKE_DIR/hook.dir")" ]]
}

@test "profile hooks: a failing up stops the launch, and down still runs" {
  as_mac
  printf 'exit 3\n' >"$HOME/.box.db.up"
  printf 'touch "%s/down.ran"\n' "$FAKE_DIR" >"$HOME/.box.db.down"
  run_box --profile db --shell -c true
  [[ $status -ne 0 && $output == *"profile db: "*".box.db.up failed"* ]]
  [[ ! -e $FAKE_DIR/run.args && -e $FAKE_DIR/down.ran ]]
}

@test "profile hooks: a failing down warns, and keeps the launch's status" {
  as_mac
  printf 'exit 3\n' >"$HOME/.box.db.down"
  run_box --profile db --shell -c true
  [[ $status -eq 0 && $output == *"warning: profile db: "*".box.db.down failed"* ]]
}

@test "profile hooks: an empty launch port is refused, not ignored" {
  as_mac
  printf 'BOX_LAUNCH_PORT=\n' >"$HOME/.box.db.env"
  BOX_TEST_BASH=/bin/bash run_box --profile db --shell -c true
  [[ $status -ne 0 && $output == *"BOX_LAUNCH_PORT is empty"* ]]
}

@test "profile hooks: the named profile's down runs before default's" {
  as_mac
  local p
  for p in default db; do
    printf 'echo %s >>"%s/downs"\n' "$p" "$FAKE_DIR" >"$HOME/.box.$p.down"
  done
  run_box --profile db --shell -c true
  [[ $status -eq 0 && $(paste -sd, "$FAKE_DIR/downs") == db,default ]]
}

@test "box: refuses rootful podman" {
  export CL_BOX_RUNTIME=crun FAKE_ROOTLESS=false
  run_box --shell -c true
  [[ $status -ne 0 && $output == *"not rootless"* ]]
}

# ---------------------------------------------------------------- version ----
# The registry lookup runs in the background and feeds the next launch, so
# each test launches twice.
@test "version: warns when a profile's image is behind, naming the profile" {
  export CL_BOX_RUNTIME=crun FAKE_AGENT_VERSION=2.1.0 FAKE_NPM_VERSION=2.1.5
  echo 'RUN true' >"$HOME/.box.data.dockerfile"
  touch "$HOME/.box.data.env"
  run_box --profile=data --shell -c true
  wait_for_file "$XDG_STATE_HOME/agent-box/npm-@anthropic-ai_claude-code@latest"
  run_box --profile=data --shell -c true
  [[ $status -eq 0 ]]
  [[ $output == *"claude-box-data has @anthropic-ai/claude-code 2.1.0, latest is 2.1.5"* ]]
  [[ $output == *"claude-box --profile=data --rebuild"* ]]
}

@test "version: quiet when the image is ahead of the cached tag" {
  export CL_BOX_RUNTIME=crun FAKE_AGENT_VERSION=2.1.10 FAKE_NPM_VERSION=2.1.5
  run_box --shell -c true
  wait_for_file "$XDG_STATE_HOME/agent-box/npm-@anthropic-ai_claude-code@latest"
  run_box --shell -c true
  [[ $status -eq 0 && $output != *"--rebuild"* ]]
}

@test "version: quiet when current, offline, or right after --rebuild" {
  export CL_BOX_RUNTIME=crun FAKE_AGENT_VERSION=2.1.5 FAKE_NPM_VERSION=2.1.5
  run_box --shell -c true
  wait_for_file "$XDG_STATE_HOME/agent-box/npm-@anthropic-ai_claude-code@latest"
  run_box --shell -c true
  [[ $status -eq 0 && $output != *"--rebuild"* ]]
  rm -rf "$XDG_STATE_HOME/agent-box"
  unset FAKE_NPM_VERSION
  run_box --shell -c true
  run_box --shell -c true
  [[ $status -eq 0 && $output != *"--rebuild"* ]]
  FAKE_AGENT_VERSION=2.1.0 FAKE_NPM_VERSION=2.1.5 run_box --rebuild --build-only
  [[ $status -eq 0 && $output != *"has @anthropic-ai"* ]]
}

# ------------------------------------------------------------------ clean ----
# --clean-all and --clean-data ask on the tty, so these use --clean: same code
# path, no answer needed.
@test "clean: a bare clean stops there" {
  export CL_BOX_RUNTIME=crun
  mkdir -p "$HOME/.claude-box/runtimes"
  touch "$HOME/.claude-box/runtimes/node"
  run_box --clean
  [[ $status -eq 0 && ! -e "$HOME/.claude-box/runtimes" ]]
  call_lacks "podman build"
}

@test "clean: --rebuild --clean cleans, then rebuilds and runs" {
  export CL_BOX_RUNTIME=crun
  mkdir -p "$HOME/.claude-box/runtimes"
  touch "$HOME/.claude-box/runtimes/node"
  run_box --rebuild --clean
  [[ $status -eq 0 && ! -e "$HOME/.claude-box/runtimes" ]]
  call_has "podman image rm"
  call_has "podman build"
  call_has "podman run"
}

@test "box: refuses non-absolute BOX_HOME and strips trailing slashes" {
  export CL_BOX_RUNTIME=crun
  CL_BOX_HOME='~/.claude-box-alt/' run_box --shell -c true
  [[ $status -ne 0 && $output == *"CL_BOX_HOME '~/.claude-box-alt/' must be an absolute path"* && ! -e "$PWD/~" ]]
  call_lacks "podman run"
  CL_BOX_HOME="$HOME/.claude-box-alt/" run_box --shell -c true
  [[ $status -eq 0 ]]
  run_has --volume "$HOME/.claude-box-alt:/root"
  CL_BOX_HOME="$HOME/.claude-box-alt/" run_box --clean
  [[ $status -eq 0 ]]
  CL_BOX_HOME="$HOME/" run_box --clean
  [[ $status -ne 0 && $output == *"refusing to clean"* ]]
}

