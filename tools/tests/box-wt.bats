#!/usr/bin/env bats
load helpers

# -------------------------------------------------------------------- wt -----
@test "wt: add, merge and rm under <parent>/<WT_DIR>/<project>/<slug>" {
  cd "$BATS_TEST_TMPDIR"
  make_repo myproj
  echo "SECRET=1" >myproj/.env
  cd myproj
  local dir
  dir="$("${BOX_TEST_BASH:-bash}" "$TOOLS/wt" add feat/one)"
  [[ $dir == "$BATS_TEST_TMPDIR/worktrees/myproj/feat-one" ]]
  [[ -f "$dir/.env" && ! -L "$dir/.env" ]]
  # Running from inside the linked worktree resolves main_root and merges/removes cleanly.
  cd "$dir"
  [[ "$("${BOX_TEST_BASH:-bash}" "$TOOLS/wt" path -m)" == "$BATS_TEST_TMPDIR/myproj" ]]
  git_q commit --allow-empty -m "feat commit"
  GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com \
    GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com \
    "${BOX_TEST_BASH:-bash}" "$TOOLS/wt" merge --rebase
  cd "$BATS_TEST_TMPDIR/myproj"
  [[ ! -d "$dir" && ! -d "$BATS_TEST_TMPDIR/worktrees/myproj" ]]
  [[ "$(git log -1 --format=%s)" == "feat commit" ]]
  # WT_DIR overrides the sibling folder (e.g. agents).
  dir="$(WT_DIR=agents "${BOX_TEST_BASH:-bash}" "$TOOLS/wt" add fix-two)"
  [[ $dir == "$BATS_TEST_TMPDIR/agents/myproj/fix-two" ]]
  WT_DIR=agents "${BOX_TEST_BASH:-bash}" "$TOOLS/wt" rm fix-two
  [[ ! -d "$dir" ]]
}

@test "wt: -w moves uncommitted changes, ls shows status, rm prunes box data" {
  make_repo myproj
  cd myproj
  echo "wip" >untracked.txt
  local dir proj lock db
  dir="$("${BOX_TEST_BASH:-bash}" "$TOOLS/wt" add -w wip-branch)"
  [[ ! -e "$BATS_TEST_TMPDIR/myproj/untracked.txt" && -f "$dir/untracked.txt" ]]
  proj="$(basename "$dir")-$(printf '%s' "$dir" | cksum | cut -d' ' -f1)"
  lock="$XDG_RUNTIME_DIR/agentbox-locks/opencode-agentbox-default-$proj"
  db="$HOME/.opencode-box/.local/share/opencode/agentbox-default-$proj.db"
  mkdir -p "$lock" "$(dirname "$db")"
  echo $$ >"$lock/pid"
  touch "$db"
  local ls_out
  ls_out="$("${BOX_TEST_BASH:-bash}" "$TOOLS/wt" ls)"
  [[ $ls_out == *"(dirty,running)"* ]]
  "${BOX_TEST_BASH:-bash}" "$TOOLS/wt" rm -f wip-branch
  [[ ! -d "$dir" && ! -e "$db" && ! -d "$lock" ]]
}

@test "wt: ocr --pr fetches PR into worktree and runs ocr-box review against main" {
  cd "$BATS_TEST_TMPDIR"
  make_repo origin_repo
  git clone -q "$BATS_TEST_TMPDIR/origin_repo" myproj
  # Simulate refs/pull/42/head on origin
  git_q -C origin_repo checkout -b pr-src
  echo "change" >origin_repo/file.txt
  git -C origin_repo add file.txt
  git_q -C origin_repo commit -m "pr change"
  git -C origin_repo update-ref refs/pull/42/head HEAD

  llm_serve qwen3-coder
  export OCR_BOX_HOME="$BATS_TEST_TMPDIR/ocr-home" OCR_BOX_RUNTIME=crun OCR_BOX_PROXY=0 \
    LOCAL_LLM_URL="file://$BATS_TEST_TMPDIR/llm/v1" LOCAL_LLM_API_KEY=sk-test
  cd myproj
  local mb cd_file="$BATS_TEST_TMPDIR/cd_target"
  mb="$(git branch --show-current)"
  WT_CD_FILE="$cd_file" run "${BOX_TEST_BASH:-bash}" "$TOOLS/wt" ocr --pr 42
  [[ $status -eq 0 ]]
  local pr_dir="$BATS_TEST_TMPDIR/worktrees/myproj/pr-42"
  [[ -f "$pr_dir/file.txt" && "$(cat "$cd_file")" == "$pr_dir" ]]
  run_has --workdir "$pr_dir"
  run_has review --from
  run_has --from "$mb"
  run_has --to HEAD
  # wt init works outside a git repo (e.g. from config.fish at shell startup)
  cd "$BATS_TEST_TMPDIR"
  run "${BOX_TEST_BASH:-bash}" "$TOOLS/wt" init fish
  [[ $status -eq 0 && $output == *"function wt"* ]]
}

@test "wt: -g groups by branch, ls works from the feature root, --repos hits each repo" {
  cd "$BATS_TEST_TMPDIR"
  make_repo alpha
  make_repo beta
  local dir
  dir="$(cd alpha && "${BOX_TEST_BASH:-bash}" "$TOOLS/wt" add -g shared)"
  [[ $dir == "$BATS_TEST_TMPDIR/worktrees/shared/alpha" ]]
  (cd beta && "${BOX_TEST_BASH:-bash}" "$TOOLS/wt" add -g shared)
  # resolution finds the grouped worktree even though the default layout is <repo>/<branch>
  [[ "$(cd alpha && "${BOX_TEST_BASH:-bash}" "$TOOLS/wt" path shared)" == "$dir" ]]
  # ls at the feature root (no repo) lists every repo's worktree
  cd "$BATS_TEST_TMPDIR/worktrees/shared"
  run "${BOX_TEST_BASH:-bash}" "$TOOLS/wt" ls
  [[ $status -eq 0 && $output == *"shared/alpha"* && $output == *"shared/beta"* ]]
  cd "$BATS_TEST_TMPDIR"
  git_q -C "$dir" commit --allow-empty -m "alpha change"
  git_q -C "$BATS_TEST_TMPDIR/worktrees/shared/beta" commit --allow-empty -m "beta change"
  (cd "$BATS_TEST_TMPDIR/worktrees/shared" && "${BOX_TEST_BASH:-bash}" "$TOOLS/wt" merge --repos)
  [[ "$(git -C alpha log -1 --format=%s)" == "alpha change" ]]
  [[ "$(git -C beta log -1 --format=%s)" == "beta change" ]]
  [[ ! -d "$BATS_TEST_TMPDIR/worktrees/shared" ]]
}

@test "box-secret: set, get in \$(...), show, remove" {
  fake_secret_tool
  run "$TOOLS/box-secret" set db <<<"s3cret"
  [[ $status -eq 0 && $output == "stored db" ]]
  [[ $("$TOOLS/box-secret" get db) == s3cret ]]
  run "$TOOLS/box-secret" show db
  [[ $output == "db is set" ]]
  run "$TOOLS/box-secret" remove db
  [[ $output == "removed db" ]]
  run "$TOOLS/box-secret" get db
  [[ $status -ne 0 && $output == *"box-secret set db"* ]]
}

@test "box-secret: get won't print to a terminal" {
  command -v script >/dev/null || skip "no script(1)"
  fake_secret_tool
  printf s3cret >"$FAKE_DIR/secrets/db"
  # a terminal on stdout: util-linux script takes -c CMD, BSD/macOS's takes
  # CMD after the file (uname is stubbed here, so ask script which it is)
  if script --version >/dev/null 2>&1; then
    run script -qec "'$TOOLS/box-secret' get db" /dev/null
  else
    run script -q /dev/null "$TOOLS/box-secret" get db
  fi
  [[ $output == *"not printing db to a terminal"* && $output != *s3cret* ]]
}

@test "box-secret: keeps spaces at either end, and a last line without a newline" {
  fake_secret_tool
  printf %s '  s3 cret  ' | "$TOOLS/box-secret" set db
  [[ $("$TOOLS/box-secret" get db) == '  s3 cret  ' ]]
}

@test "box-secret: a name with a quote or backslash is refused" {
  run "$TOOLS/box-secret" set 'a"b'
  [[ $status -eq 2 && $output == *"can't hold"* ]]
  run "$TOOLS/box-secret" set 'a\b'
  [[ $status -eq 2 ]]
}

# macOS's security, keeping each item in a file named after its account. It
# logs its argv, and takes `-i` commands on stdin with -X hex, as the real one.
fake_security() {
  mkdir -p "$BATS_TEST_TMPDIR/bin" "$FAKE_DIR/keychain"
  cat >"$BATS_TEST_TMPDIR/bin/security" <<'EOF'
#!/bin/bash
echo "$*" >>"$FAKE_DIR/security.argv"
item() { printf '%s/keychain/%s' "$FAKE_DIR" "$(printf %s "$1" | tr / _)"; }
if [ "$1" = -i ]; then
  read -r line
  acct=${line#*-a \"}; acct=${acct%%\" -X *}
  hex=${line##* -X }
  printf "$(printf %s "$hex" | sed 's/../\\x&/g')" >"$(item "$acct")"
  exit 0
fi
cmd=$1; shift
while [ $# -gt 0 ]; do [ "$1" = -a ] && acct=$2; shift; done
case $cmd in
  find-generic-password) [ -f "$(item "$acct")" ] && cat "$(item "$acct")" ;;
  delete-generic-password) rm "$(item "$acct")" ;;
esac
EOF
  chmod +x "$BATS_TEST_TMPDIR/bin/security"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
}

@test "box-secret: on macOS the secret goes to security on stdin, never in argv" {
  as_mac
  fake_security
  local secret=' p@ss "w$rd\ %s '
  printf %s "$secret" | "$TOOLS/box-secret" set gh:/a/b
  [[ $("$TOOLS/box-secret" get gh:/a/b) == "$secret" ]]
  run grep -F 'p@ss' "$FAKE_DIR/security.argv"
  [[ $status -ne 0 ]]
}

@test "box-gh-token: a box-secret keyed by the current directory outside a repo" {
  fake_secret_tool
  cd "$BATS_TEST_TMPDIR"
  run "$TOOLS/box-gh-token" show
  [[ $status -eq 0 && $output == "no secret gh:$BATS_TEST_TMPDIR" ]]
  "$TOOLS/box-gh-token" set <<<"tok"
  [[ $("$TOOLS/box-secret" get "gh:$BATS_TEST_TMPDIR") == tok ]]
}

@test "box-gh-token: get without a token names box-gh-token set" {
  fake_secret_tool
  cd "$BATS_TEST_TMPDIR"
  run "$TOOLS/box-gh-token" get
  [[ $status -ne 0 && $output == *"run \`box-gh-token set\`"* ]]
}

@test "gh: no --gh means no token is passed, even if one is stored" {
  load_lib
  BOX_ENV_PREFIX=CL_BOX
  git init -q "$BATS_TEST_TMPDIR/repo"; cd "$BATS_TEST_TMPDIR/repo"
  _box_gh_token() { echo tok; }
  _box_gh_env
  [[ ${#BOX_GH_ENV[@]} -eq 0 && -z ${GH_TOKEN-} ]]
}
@test "gh: --gh passes the main checkout's token from a worktree" {
  fake_secret_tool
  load_lib
  BOX_ENV_PREFIX=CL_BOX; CL_BOX_GH=1
  git init -q -b main "$BATS_TEST_TMPDIR/repo"; cd "$BATS_TEST_TMPDIR/repo"
  git_q commit --allow-empty -m init
  git worktree add -q "$BATS_TEST_TMPDIR/wt" -b feat
  "$TOOLS/box-gh-token" set <<<"tok-repo"
  cd "$BATS_TEST_TMPDIR/wt"; _box_gh_env
  [[ $GH_TOKEN == tok-repo && " ${BOX_GH_ENV[*]} " == *" --env GH_TOKEN "* ]]
}
@test "gh: --gh without a stored token is refused" {
  fake_secret_tool
  load_lib
  BOX_ENV_PREFIX=CL_BOX; CL_BOX_GH=1
  git init -q "$BATS_TEST_TMPDIR/repo"; cd "$BATS_TEST_TMPDIR/repo"
  run _box_gh_env
  [[ $status -eq 1 ]]
  [[ $output == *"box-gh-token set"* ]]
}
@test "gh: --gh=host passes the host's gh token, not the stored one" {
  load_lib
  BOX_ENV_PREFIX=CL_BOX; box_parse_args --gh=host
  git init -q "$BATS_TEST_TMPDIR/repo"; cd "$BATS_TEST_TMPDIR/repo"
  _box_gh_token() { echo tok-repo; }
  gh() { [[ $* == "auth token" ]] && echo tok-host; }
  _box_gh_env
  [[ $GH_TOKEN == tok-host && " ${BOX_GH_ENV[*]} " == *" --env GH_TOKEN "* ]]
}
@test "gh: --gh=host without a host token is refused" {
  load_lib
  BOX_ENV_PREFIX=CL_BOX; CL_BOX_GH=host
  gh() { return 1; }
  run _box_gh_env
  [[ $status -eq 1 ]]
  [[ $output == *"gh auth login"* ]]
}

