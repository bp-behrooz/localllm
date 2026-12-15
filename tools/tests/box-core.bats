#!/usr/bin/env bats
load helpers

# ---------------------------------------------------------------- runtime -----
@test "runtime: krun on Linux" {
  load_lib
  [[ $(box_runtime) == krun ]]
}

@test "runtime: crun on WSL2" {
  as_wsl
  load_lib
  [[ $(box_runtime) == crun ]]
}

@test "runtime: the knob wins on WSL2" {
  as_wsl
  load_lib
  CL_BOX_RUNTIME=krun
  [[ $(box_runtime) == krun ]]
}

@test "runtime: none on a Mac" {
  as_mac
  load_lib
  [[ -z $(box_runtime) ]]
}

@test "runtime: krun sizes its VM from annotations" {
  load_lib
  BOX_RUN_ARGS=()
  CL_BOX_MEMORY=2G CL_BOX_CPUS=2
  _box_runtime_args
  [[ " ${BOX_RUN_ARGS[*]} " == *" --runtime krun "* ]]
  [[ " ${BOX_RUN_ARGS[*]} " == *" krun.ram_mib=2048 "* ]]
  [[ " ${BOX_RUN_ARGS[*]} " == *" krun.cpus=2 "* ]]
}

@test "runtime: krun preloads the port-0 fix, or says to rebuild for it" {
  load_lib
  BOX_CTR=(podman) BOX_RUN_ARGS=()
  _box_runtime_args 2>/dev/null
  [[ " ${BOX_RUN_ARGS[*]} " == *" --env LD_PRELOAD=/usr/local/lib/box-bind0.so "* ]]
  BOX_RUN_ARGS=()
  CL_BOX_RUNTIME=crun
  _box_runtime_args 2>/dev/null
  [[ ${BOX_RUN_ARGS[*]} != *LD_PRELOAD* ]]
  BOX_RUN_ARGS=()
  CL_BOX_RUNTIME=krun
  FAKE_BIND0= run _box_runtime_args
  [[ $output == *"predates the port-0 fix"* ]]
}

@test "image: every image builds the port-0 fix, labeled with its checksum" {
  load_lib
  run box_dockerfile_base
  [[ $output == *"cc -shared -fPIC -O2 -o /usr/local/lib/box-bind0.so"* ]]
  [[ $output == *"LABEL agent-box.bind0=$(_box_bind0_stamp)"* ]]
}

@test "labels: a failed image inspect is retried, not cached as none" {
  load_lib
  BOX_CTR=(podman)
  export FAKE_IMAGE_INSPECT_FAIL=1
  _box_image_labels || :   # a failed read must not end the launch
  [[ $_BOX_IMAGE_LABELS_SET == 0 ]]
  unset FAKE_IMAGE_INSPECT_FAIL
  _box_image_labels
  [[ $_BOX_IMAGE_LABELS_SET == 1 && $BOX_IMAGE_LABELS == *"agent-box.entry=7"* ]]
}

@test "labels: the Mac's existence check warms the cache, looking past empty labels" {
  as_mac
  load_lib
  box_have_image
  [[ $_BOX_IMAGE_LABELS_SET == 1 && $BOX_IMAGE_LABELS == *"agent-box.entry=7"* ]]
  # An empty labels object in front of the real one is not the answer.
  local out
  out="$(printf '[{"labels":{},"variants":[{"config":{"config":{"Labels":{"agent-box.ca":"stamp"}}}}]}]' |
    _box_container_labels)"
  [[ $out == *'"agent-box.ca": "stamp"'* ]]
}

# Run _box_dockerfile_node_pin's RUN body against a stub launcher on PATH.
node_pin_run() {
  local body
  body="$(_box_dockerfile_node_pin "$1" | sed -e 's/^RUN //' -e 's/ \\$//' | tr '\n' ' ')"
  PATH="$BATS_TEST_TMPDIR/bin:$PATH" run sh -c "$body"
}

@test "image: the agent's node launcher is pinned to the image's node" {
  cd "$BATS_TEST_TMPDIR"
  load_lib
  mkdir bin real
  printf '#!/usr/bin/env node\nconsole.log(1)\n' >real/cli.js
  chmod +x real/cli.js
  ln -s "$BATS_TEST_TMPDIR/real/cli.js" bin/pi
  node_pin_run pi
  [[ $status -eq 0 ]]
  # the wrapper execs the image's node on the resolved script, and the
  # symlink's target (the package's cli.js) is untouched
  [[ ! -L bin/pi && -x bin/pi ]]
  grep -q "exec /usr/bin/node \"$BATS_TEST_TMPDIR/real/cli.js\"" bin/pi
  [[ $(head -n 1 real/cli.js) == '#!/usr/bin/env node' ]]
}

@test "image: a native agent launcher is left alone" {
  cd "$BATS_TEST_TMPDIR"
  load_lib
  mkdir bin
  printf '\177ELF\002\001\001' >bin/agy
  chmod +x bin/agy
  node_pin_run agy
  [[ $status -eq 0 ]]
  [[ $(head -c 4 bin/agy) == $'\177ELF' ]]
}

@test "runtime: krun refuses memory it can't size" {
  load_lib
  BOX_RUN_ARGS=()
  CL_BOX_MEMORY=2T
  run _box_runtime_args
  [[ $status -ne 0 && $output == *"krun wants it in M or G"* ]]
}

# --------------------------------------------------------------- WSL2 note -----
wsl_note() {
  as_wsl
  load_lib
  BOX_WSL_CONF="$BATS_TEST_TMPDIR/wsl.conf"
  printf '%s\n' "$@" >"$BOX_WSL_CONF"
  run _box_wsl_note
}

@test "wsl note: both open without a wsl.conf" {
  as_wsl
  load_lib
  BOX_WSL_CONF="$BATS_TEST_TMPDIR/missing"
  run _box_wsl_note
  [[ $output == *"/mnt/c"*"interop"*"docs/WSL2.md"* ]]
}

@test "wsl note: names only what's still open" {
  wsl_note '[automount]' 'enabled = false'
  [[ $output != *"/mnt/c"* && $output == *"interop"* ]]
}

@test "wsl note: silent when both are off" {
  wsl_note '[boot]' 'systemd=true' '' '[automount]' 'enabled=false  # no C:' \
    '[Interop]' 'Enabled = False' 'appendWindowsPath=false'
  [[ -z $output ]]
}

@test "wsl note: a key in another section doesn't count" {
  wsl_note '[network]' 'enabled=false' '[automount]' 'root=/win/'
  [[ $output == *"/mnt/c"*"interop"* ]]
}

@test "wsl note: silent under krun" {
  as_wsl
  load_lib
  BOX_WSL_CONF="$BATS_TEST_TMPDIR/missing"
  CL_BOX_RUNTIME=krun
  run _box_wsl_note
  [[ -z $output ]]
}

@test "wsl note: silent off WSL" {
  load_lib
  BOX_WSL_CONF="$BATS_TEST_TMPDIR/missing"
  CL_BOX_RUNTIME=crun
  run _box_wsl_note
  [[ -z $output ]]
}

# -------------------------------------------------------------------- git -----
@test "git: a plain repo needs no extra mount" {
  make_repo main
  cd main
  load_lib
  BOX_RUN_ARGS=()
  _box_git_dir_volume
  [[ ${#BOX_RUN_ARGS[@]} -eq 0 ]]
}

@test "git: a worktree mounts the main repo's .git" {
  make_repo main
  git_q -C main worktree add -b foo ../agents/foo
  cd agents/foo
  load_lib
  BOX_RUN_ARGS=()
  _box_git_dir_volume 2>/dev/null
  local git_dir
  git_dir="$(cd ../../main/.git && pwd -P)"
  [[ ${BOX_RUN_ARGS[*]} == "--volume $git_dir:$git_dir" ]]
}

@test "git: outside a repo, nothing" {
  mkdir plain
  cd plain
  load_lib
  BOX_RUN_ARGS=()
  _box_git_dir_volume
  [[ ${#BOX_RUN_ARGS[@]} -eq 0 ]]
}

@test "git: a multi-repo workspace mounts each repo's .git" {
  make_repo main1
  make_repo main2
  git_q -C main1 worktree add -b foo ../ws/main1
  git_q -C main2 worktree add -b foo ../ws/main2
  cd ws
  load_lib
  BOX_RUN_ARGS=()
  _box_git_dir_volume 2>/dev/null
  local g1 g2
  g1="$(cd ../main1/.git && pwd -P)"
  g2="$(cd ../main2/.git && pwd -P)"
  [[ ${BOX_RUN_ARGS[*]} == "--volume $g1:$g1 --volume $g2:$g2" ]]
}

# ------------------------------------------------------------------ flags -----
@test "flags: --profile NAME and --profile=NAME" {
  load_lib
  box_parse_args --profile work --shell -c x
  [[ $CL_BOX_PROFILE == work && $BOX_SHELL -eq 1 && ${BOX_ARGS[*]} == "-c x" ]]
  box_parse_args --profile=home
  [[ $CL_BOX_PROFILE == home ]]
}

@test "flags: a profile name has to be a plain word" {
  load_lib
  run box_parse_args --profile '../x'
  [[ $status -ne 0 && $output == *"use letters, digits"* ]]
}

@test "flags: -- ends the box's own flags" {
  load_lib
  box_parse_args --ssh -- --shell
  [[ $CL_BOX_SSH -eq 1 && $BOX_SHELL -eq 0 && ${BOX_ARGS[*]} == --shell ]]
}

@test "flags: --host-port PORT and --host-port=PORT" {
  load_lib
  box_parse_args --host-port 1234
  [[ ${BOX_ARGS[*]} == "" && ${BOX_HOST_PORTS[*]} == 1234 ]]
  box_parse_args --host-port=1234
  [[ ${BOX_HOST_PORTS[*]} == 1234 ]]
}

@test "flags: bad --host-port ports are refused" {
  load_lib
  local bad
  for bad in nope 0 99999 5432,x ""; do
    run box_parse_args --host-port "$bad"
    [[ $status -ne 0 && $output == *"--host-port"* ]]
  done
  run box_parse_args --host-port
  [[ $status -ne 0 && $output == *"requires a port"* ]]
}

@test "flags: repeated and comma-separated --host-port, without repeats" {
  load_lib
  box_parse_args --host-port=5432 --host-port=6379,05432
  [[ ${BOX_HOST_PORTS[*]} == "5432 6379" ]]
}

@test "flags: the HOST_PORT knob, and the flag over it" {
  load_lib
  CL_BOX_HOST_PORT=5432,6379
  box_parse_args
  [[ ${BOX_HOST_PORTS[*]} == "5432 6379" ]]
  box_parse_args --host-port 7000
  [[ ${BOX_HOST_PORTS[*]} == 7000 ]]
  CL_BOX_HOST_PORT=nope
  run box_parse_args
  [[ $status -ne 0 && $output == *"CL_BOX_HOST_PORT 'nope'"* ]]
}

# ------------------------------------------------------------------- data -----
@test "data: each worktree gets its own volumes" {
  make_repo main
  git_q -C main worktree add -b foo ../agents/foo
  load_lib
  local a b
  a="$(cd main && _box_data_prefix)"
  b="$(cd agents/foo && _box_data_prefix)"
  [[ $a == agentbox-default-main-* && $b == agentbox-default-foo-* && $a != "$b" ]]
}

@test "data: the project knob names it" {
  load_lib
  CL_BOX_PROJECT=shop CL_BOX_PROFILE=work
  [[ $(_box_data_prefix) == agentbox-work-shop- ]]
}

