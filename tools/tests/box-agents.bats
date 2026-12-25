#!/usr/bin/env bats
load helpers

# -------------------------------------------------------------- pi-box sync ----
pi_default() {
  python3 -c 'import json,os
s = json.load(open(os.path.join(os.environ["PI_BOX_HOME"], ".pi/agent/settings.json")))
print(s["defaultProvider"] + "/" + s["defaultModel"])'
}

# what Ctrl+S on a model in /model leaves behind
pi_pick() {
  PI_BOX_HOME="$PI_BOX_HOME" PICK="$1" python3 -c 'import json,os
p = os.path.join(os.environ["PI_BOX_HOME"], ".pi/agent/settings.json")
s = json.load(open(p))
s["defaultProvider"], _, s["defaultModel"] = os.environ["PICK"].partition("/")
json.dump(s, open(p, "w"))'
}

@test "pi sync: seeds the default model on a fresh home" {
  llm_serve qwen3-coder llama-4-scout
  pi_sync
  [[ $status -eq 0 && $output == *"default model local/qwen3-coder"* ]]
  [[ $(pi_default) == local/qwen3-coder ]]
}

@test "pi sync: moves a model saved in the box back onto the first served one" {
  llm_serve qwen3-coder llama-4-scout
  pi_sync
  pi_pick local/llama-4-scout
  pi_sync
  [[ $output == *"default model local/qwen3-coder"* ]]
  [[ $(pi_default) == local/qwen3-coder ]]
}

@test "pi sync: follows the server when a preset disappears" {
  llm_serve qwen3-coder
  pi_sync
  llm_serve radiance-2
  pi_sync
  [[ $status -eq 0 && $output == *"default model local/radiance-2"* ]]
  [[ $(pi_default) == local/radiance-2 ]]
}

@test "pi sync: PI_BOX_DEFAULT wins, and has to be served" {
  llm_serve qwen3-coder
  PI_BOX_DEFAULT=opencode-go/minimax-m2.7 pi_sync
  [[ $status -eq 0 ]]
  [[ $(pi_default) == opencode-go/minimax-m2.7 ]]
  PI_BOX_DEFAULT=local/not-a-model pi_sync
  [[ $status -ne 0 && $output == *"not served"* ]]
}

@test "pi sync: maps thinking levels and defaults from /model/info" {
  mkdir -p "$BATS_TEST_TMPDIR/llm/model"
  cat >"$BATS_TEST_TMPDIR/llm/model/info" <<'JSON'
{"data":[
  {"model_name":"qwen4","model_info":{"max_input_tokens":262144,"supports_reasoning":true,"thinking_levels":["off","low","high","xhigh"],"default_thinking_level":"high","supports_vision":true}},
  {"model_name":"flint","model_info":{"max_input_tokens":262144,"supports_reasoning":true,"thinking_levels":["high"],"default_thinking_level":"high"}},
  {"model_name":"plain","model_info":{"max_input_tokens":32768}}
]}
JSON
  pi_sync
  [[ $status -eq 0 ]]
  python3 - "$PI_BOX_HOME/.pi/agent/models.json" "$PI_BOX_HOME/.pi/agent/settings.json" <<'PY'
import json, sys
models = {m["id"]: m for m in json.load(open(sys.argv[1]))["providers"]["local"]["models"]}
assert models["qwen4"]["reasoning"] is True
assert models["qwen4"]["compat"] == {"supportsReasoningEffort": True}
assert models["qwen4"]["thinkingLevelMap"] == {
    "off": "none", "minimal": None, "low": "low", "medium": None,
    "high": "high", "xhigh": "xhigh", "max": None,
}
assert models["flint"]["reasoning"] is True
assert models["flint"]["compat"] == {"supportsReasoningEffort": False}
assert models["flint"]["thinkingLevelMap"] == {
    "off": None, "minimal": None, "low": None, "medium": None,
    "high": "high", "xhigh": None, "max": None,
}
assert "reasoning" not in models["plain"] and "thinkingLevelMap" not in models["plain"]
assert models["qwen4"]["input"] == ["text", "image"]
assert "input" not in models["flint"] and "input" not in models["plain"]

settings = json.load(open(sys.argv[2]))
assert settings["modelThinkingLevels"] == {"local/qwen4": "high", "local/flint": "high"}
settings["modelThinkingLevels"] = {"local/qwen4": "low", "local/flint": "off"}
json.dump(settings, open(sys.argv[2], "w"))
PY
  pi_sync
  [[ $status -eq 0 ]]
  python3 - "$PI_BOX_HOME/.pi/agent/settings.json" <<'PY'
import json, sys
mtl = json.load(open(sys.argv[1]))["modelThinkingLevels"]
assert mtl == {"local/qwen4": "low", "local/flint": "high"}, mtl
PY
}

# ----------------------------------------------------------- pi-box quiet ----
# the packages settings.json lists, one per line
pi_packages() {
  python3 -c 'import json,os
s = json.load(open(os.path.join(os.environ["PI_BOX_HOME"], ".pi/agent/settings.json")))
print("\n".join(s["packages"]))'
}

@test "pi quiet: offline, with packages from the image" {
  llm_serve qwen3-coder
  pi_run --shell -c true
  [[ $status -eq 0 ]]
  # The stub image advertises the packages label: no "predates" rebuild.
  call_lacks "podman build"
  run_has --env PI_OFFLINE=1
  run_has --env DEEPSEEK_API_KEY
  run_has --env QWEN_TOKEN_PLAN_INDIVIDUAL_API_KEY
  python3 - "$PI_BOX_HOME/.pi/agent/models.json" <<'PY'
import json, sys
cfg = json.load(open(sys.argv[1]))
for name in ("qwen-token-plan", "qwen-token-plan-individual"):
    assert "qwen4-max" in [m["id"] for m in cfg["providers"][name]["models"]], name
PY
  [[ $(pi_packages) == "/opt/pi-packages/node_modules/@dietrichgebert/ponytail
/opt/pi-packages/node_modules/pi-hide-providers" ]]
  TAVILY_API_KEY=tv pi_run --search --shell -c true
  [[ $(pi_packages) == *$'\n'/opt/pi-packages/node_modules/@tavily/pi-extension ]]
}

@test "pi quiet: an older home's package sources move to the image's copies" {
  mkdir -p "$BATS_TEST_TMPDIR/pi-home/.pi/agent"
  echo '{"packages": ["git:github.com/DietrichGebert/ponytail", "npm:pi-hide-providers",
    "npm:@tavily/pi-extension", "npm:something-else"]}' \
    >"$BATS_TEST_TMPDIR/pi-home/.pi/agent/settings.json"
  echo '{}' >"$BATS_TEST_TMPDIR/pi-home/.pi/agent/models.json"
  pi_run --shell -c true
  [[ $status -eq 0 ]]
  [[ $(pi_packages) == "/opt/pi-packages/node_modules/@dietrichgebert/ponytail
/opt/pi-packages/node_modules/pi-hide-providers
npm:something-else" ]]
}

@test "pi quiet: an image without the packages label rebuilds with them baked in" {
  llm_serve qwen3-coder
  FAKE_PI_PKGS=0 pi_run --shell -c true
  [[ $status -eq 0 && $output == *"predates the baked-in pi packages"* ]]
  call_has "podman build"
  grep -qx 'LABEL pi-box.packages=1' "$FAKE_DIR/Dockerfile"
}

# --------------------------------------------- opencode-box sync -------------
# Same file-backed server; the box keeps its own config and its recent-model
# state under OC_BOX_HOME, which is the container's whole /root.
# what opencode starts on: the first entry of its recent models
oc_start() {
  python3 -c 'import json,os
s = json.load(open(os.path.join(os.environ["OC_BOX_HOME"], ".local/state/opencode/model.json")))
print(s["recent"][0]["providerID"] + "/" + s["recent"][0]["modelID"])'
}

# what /model leaves behind when you pick another one
oc_pick() {
  OC_BOX_HOME="$OC_BOX_HOME" PICK="$1" python3 -c 'import json,os
p = os.path.join(os.environ["OC_BOX_HOME"], ".local/state/opencode/model.json")
s = json.load(open(p))
pid, _, mid = os.environ["PICK"].partition("/")
s["recent"][0] = {"providerID": pid, "modelID": mid}
json.dump(s, open(p, "w"))'
}

@test "opencode sync: seeds the provider and starts on the first served model" {
  llm_serve qwen3-coder llama-4-scout
  oc_sync
  [[ $status -eq 0 && $output == *"synced 2 local model(s)"* ]]
  [[ $(oc_start) == localllm/qwen3-coder ]]
  python3 -c 'import json,os
cfg = json.load(open(os.path.join(os.environ["OC_BOX_HOME"], ".config/opencode/opencode.json")))
p = cfg["provider"]["localllm"]
assert p["options"]["baseURL"] == os.environ["LOCAL_LLM_URL"], p["options"]
assert p["options"]["apiKey"] == "{env:LOCAL_LLM_API_KEY}", p["options"]
assert set(p["models"]) == {"qwen3-coder", "llama-4-scout"}, p["models"]
assert "model" not in cfg, "a pin here would outrank the recent models"
assert cfg["plugin"] == ["/opt/opencode-plugins/node_modules/@dietrichgebert/ponytail/.opencode/plugins/ponytail.mjs"]'
}

@test "opencode sync: OC_BOX_DEFAULT picks where the box starts" {
  llm_serve qwen3-coder llama-4-scout
  OC_BOX_DEFAULT=localllm/llama-4-scout oc_sync
  [[ $status -eq 0 && $output == *"current model localllm/llama-4-scout"* ]]
  [[ $(oc_start) == localllm/llama-4-scout ]]
}

@test "opencode sync: a model picked in the box lasts until the next sync" {
  llm_serve qwen3-coder llama-4-scout
  oc_sync
  oc_pick localllm/llama-4-scout
  oc_sync
  [[ $(oc_start) == localllm/qwen3-coder ]]
}

@test "opencode sync: maps thinking levels to reasoning and variants" {
  mkdir -p "$BATS_TEST_TMPDIR/llm/model"
  cat >"$BATS_TEST_TMPDIR/llm/model/info" <<'JSON'
{"data":[
  {"model_name":"qwen4","model_info":{"max_input_tokens":262144,"supports_reasoning":true,"thinking_levels":["off","low","high","xhigh"],"default_thinking_level":"high"}},
  {"model_name":"flint","model_info":{"max_input_tokens":262144,"supports_reasoning":true,"thinking_levels":["high"],"default_thinking_level":"high"}},
  {"model_name":"plain","model_info":{"max_input_tokens":32768}}
]}
JSON
  oc_sync
  [[ $status -eq 0 ]]
  python3 - "$OC_BOX_HOME/.config/opencode/opencode.json" <<'PY'
import json, sys
models = json.load(open(sys.argv[1]))["provider"]["localllm"]["models"]
assert models["qwen4"]["reasoning"] is True
assert models["qwen4"]["variants"] == {
    "off": {"reasoningEffort": "none"},
    "low": {"reasoningEffort": "low"},
    "high": {"reasoningEffort": "high"},
    "xhigh": {"reasoningEffort": "xhigh"},
}
assert models["flint"]["reasoning"] is True
assert "variants" not in models["flint"]
assert "reasoning" not in models["plain"] and "variants" not in models["plain"]
PY
}

# -------------------------------------------- opencode-box private server ----
# 2.0's background service registers itself in the shared home, once per user,
# so two boxes on one home would overwrite each other's registration and both
# TUIs loop on "Your session will resume automatically". The box runs each
# agent with its own server instead.
@test "opencode: the agent gets a private server, so boxes don't fight" {
  make_repo main
  git_q -C main worktree add -b foo ../agents/foo
  llm_serve qwen3-coder
  cd main
  oc_run
  [[ $status -eq 0 ]]
  run_has --standalone
  run_has opencode-box --standalone
  local main_db
  main_db="$(grep '^OPENCODE_DB=' "$FAKE_DIR/run.args")"
  [[ $main_db == OPENCODE_DB=agentbox-default-main-*.db ]]
  cd ../agents/foo
  oc_run --continue
  run_has --standalone
  local foo_db
  foo_db="$(grep '^OPENCODE_DB=' "$FAKE_DIR/run.args")"
  [[ $foo_db == OPENCODE_DB=agentbox-default-foo-*.db && $foo_db != "$main_db" ]]
  oc_run .
  run_has --standalone
  # A second opencode-box in the same worktree is refused while the lock is held.
  local lock="$XDG_RUNTIME_DIR/agentbox-locks/opencode-${foo_db#OPENCODE_DB=}"
  lock="${lock%.db}"
  mkdir -p "$lock" && echo $$ >"$lock/pid"
  oc_run
  [[ $status -ne 0 && $output == *"another box (pid $$)"* ]]
  # --shell still gets in for debugging.
  oc_run --shell -c true
  [[ $status -eq 0 ]]
}

@test "opencode: bash and a subcommand keep their command" {
  llm_serve qwen3-coder
  oc_run --shell -c true
  run_lacks --standalone
  oc_run session list
  run_lacks --standalone
}

@test "opencode: --server is refused; a prompt that mentions it is not" {
  llm_serve qwen3-coder
  oc_run --server http://127.0.0.1:4000
  [[ $status -ne 0 && $output == *"--server is not supported"* ]]
  call_lacks "podman run"
  oc_run run "add --server support"
  [[ $status -eq 0 ]]
  run_lacks --server
}

# -------------------------------------------- opencode-box web search --------
# what the config pins web search to: {"provider":...} or false
oc_websearch() {
  python3 -c 'import json,os
print(json.dumps(json.load(open(os.path.join(os.environ["OC_BOX_HOME"],
  ".config/opencode/opencode.json"))).get("websearch")))'
}

@test "opencode config: uses models.dev's Alibaba Token Plan provider" {
  llm_serve qwen3-coder
  mkdir -p "$BATS_TEST_TMPDIR/qwen"
  printf '%s' '{"data":[{"id":"qwen4-max"},{"id":"qwen3.8-max"},{"id":"qwen-image-3.0-pro"}]}' \
    >"$BATS_TEST_TMPDIR/qwen/models"
  QWEN_TOKEN_PLAN_INDIVIDUAL_API_KEY=test QWENCLOUD_BASE_URL="file://$BATS_TEST_TMPDIR/qwen" \
    oc_run --shell -c true
  [[ $status -eq 0 ]]
  python3 - "$OC_BOX_HOME/.config/opencode/opencode.json" "$BATS_TEST_TMPDIR" <<'PY'
import json, sys
providers = json.load(open(sys.argv[1]))["provider"]
assert "qwencloud" not in providers, providers
p = providers["alibaba-token-plan"]
assert p["options"]["baseURL"] == "file://" + sys.argv[2] + "/qwen", p
assert p["options"]["apiKey"] == "{env:QWEN_TOKEN_PLAN_INDIVIDUAL_API_KEY}", p
assert {"qwen4-max", "qwen3.8-max"} <= set(p["models"]), p["models"]
assert "qwen-image-3.0-pro" not in p["models"], p["models"]
# No limit in the config: models.dev's entry supplies the real one.
assert p["models"]["qwen4-max"] == {}, p["models"]
PY
  run_has --env DEEPSEEK_API_KEY
  run_has --env QWEN_TOKEN_PLAN_INDIVIDUAL_API_KEY
}

@test "opencode config: migrates qwencloud to Alibaba Token Plan" {
  llm_serve qwen3-coder
  mkdir -p "$BATS_TEST_TMPDIR/qwen"
  printf '%s' '{"data":[{"id":"deepseek-v4.1-flash"}]}' >"$BATS_TEST_TMPDIR/qwen/models"
  mkdir -p "$BATS_TEST_TMPDIR/oc-home/.config/opencode" \
    "$BATS_TEST_TMPDIR/oc-home/.local/state/opencode"
  cat >"$BATS_TEST_TMPDIR/oc-home/.config/opencode/opencode.json" <<'EOF'
{"model":"qwencloud/deepseek-v4.1-flash",
 "provider":{"qwencloud":{"npm":"@ai-sdk/openai-compatible","name":"qwencloud",
 "options":{"baseURL":"https://old.example/v1","apiKey":"old","keep":"yes"},
 "models":{"deepseek-v4.1-flash":{"limit":{"context":262144,"output":32768},"keep":"yes"},
           "hand-added":{}}}}}
EOF
  cat >"$BATS_TEST_TMPDIR/oc-home/.local/state/opencode/model.json" <<'EOF'
{"recent":[{"providerID":"qwencloud","modelID":"deepseek-v4.1-flash"},
           {"providerID":"local","modelID":"x"}],
 "favorite":[{"providerID":"qwencloud","modelID":"qwen4-max"}],
 "variant":{"qwencloud/deepseek-v4.1-flash":"max","other/model":"x"},
 "speed":{"qwencloud/qwen4-max":"fast"}}
EOF
  QWEN_TOKEN_PLAN_INDIVIDUAL_API_KEY=test QWENCLOUD_BASE_URL="file://$BATS_TEST_TMPDIR/qwen" \
    oc_run --shell -c true
  [[ $status -eq 0 ]]
  python3 - "$OC_BOX_HOME" "$BATS_TEST_TMPDIR" <<'PY'
import json, os, sys
home, tmp = sys.argv[1], sys.argv[2]
providers = json.load(open(os.path.join(home, ".config/opencode/opencode.json")))["provider"]
assert "qwencloud" not in providers, providers
p = providers["alibaba-token-plan"]
assert p["name"] == "Qwen Token Plan", p
assert p["options"] == {"baseURL": "file://" + tmp + "/qwen", "keep": "yes",
                        "apiKey": "{env:QWEN_TOKEN_PLAN_INDIVIDUAL_API_KEY}"}, p
assert p["models"]["deepseek-v4.1-flash"] == {"keep": "yes"}, p["models"]
assert p["models"]["hand-added"] == {}, p["models"]
cfg = json.load(open(os.path.join(home, ".config/opencode/opencode.json")))
assert cfg["model"] == "alibaba-token-plan/deepseek-v4.1-flash", cfg["model"]
state = json.load(open(os.path.join(home, ".local/state/opencode/model.json")))
assert state["recent"][0]["providerID"] == "alibaba-token-plan", state
assert state["favorite"][0]["providerID"] == "alibaba-token-plan", state
assert state["recent"][1]["providerID"] == "local", state
assert state["variant"] == {"alibaba-token-plan/deepseek-v4.1-flash": "max",
                            "other/model": "x"}, state
assert state["speed"] == {"alibaba-token-plan/qwen4-max": "fast"}, state
PY
}

@test "opencode search: --search names the provider, so 2.0 never asks" {
  llm_serve qwen3-coder
  TAVILY_API_KEY=tv oc_run --search --shell -c true
  [[ $status -eq 0 ]]
  [[ $(oc_websearch) == '{"provider": "tavily"}' ]]
  run_has --env TAVILY_API_KEY
}

@test "opencode search: a provider named once is undone by the next launch without it" {
  llm_serve qwen3-coder
  TAVILY_API_KEY=tv oc_run --search --shell -c true
  [[ $(oc_websearch) == '{"provider": "tavily"}' ]]
  oc_run --shell -c true
  [[ $(oc_websearch) == false ]]
}

@test "opencode search: without --search the tool is off, not offered" {
  llm_serve qwen3-coder
  TAVILY_API_KEY=tv oc_run --shell -c true
  [[ $status -eq 0 && $(oc_websearch) == false ]]
  run_lacks TAVILY_API_KEY
}

@test "opencode plugins: migrate npm references, preserve other plugins and removals" {
  llm_serve qwen3-coder
  oc_sync
  local cfg="$OC_BOX_HOME/.config/opencode/opencode.json"
  echo '{"plugin":["@dietrichgebert/ponytail","other-plugin"]}' >"$cfg"
  oc_run --shell -c true
  [[ $status -eq 0 ]]
  python3 - "$cfg" <<'PY'
import json, sys
cfg = json.load(open(sys.argv[1]))
assert cfg["plugin"] == ["/opt/opencode-plugins/node_modules/@dietrichgebert/ponytail/.opencode/plugins/ponytail.mjs", "other-plugin"]
PY
  echo '{"plugin":[]}' >"$cfg"
  oc_run --shell -c true
  [[ $status -eq 0 ]]
  python3 - "$cfg" <<'PY'
import json, sys
assert json.load(open(sys.argv[1]))["plugin"] == []
PY
  echo '{}' >"$cfg"
  oc_run --shell -c true
  [[ $status -eq 0 ]]
  python3 - "$cfg" <<'PY'
import json, sys
assert "plugin" not in json.load(open(sys.argv[1]))
PY
}

@test "opencode plugins: an older image rebuilds with Ponytail baked in" {
  llm_serve qwen3-coder
  FAKE_OC_PLUGINS=0 oc_run --shell -c true
  [[ $status -eq 0 && $output == *"predates the baked-in OpenCode plugins"* ]]
  call_has "podman build"
  grep -q 'npm install --prefix /opt/opencode-plugins --omit=dev --legacy-peer-deps' "$FAKE_DIR/Dockerfile"
  grep -q '@dietrichgebert/ponytail' "$FAKE_DIR/Dockerfile"
  grep -qx 'LABEL opencode-box.plugins=1' "$FAKE_DIR/Dockerfile"
  grep -q 'test -f "/opt/opencode-plugins/node_modules/@dietrichgebert/ponytail/.opencode/plugins/ponytail.mjs"' "$FAKE_DIR/Dockerfile"
  grep -q 'command -v opencode' "$FAKE_DIR/Dockerfile"
}

@test "opencode quiet: no catalog fetch, update check or LSP downloads" {
  llm_serve qwen3-coder
  oc_run --shell -c true
  [[ $status -eq 0 ]]
  run_has --env OPENCODE_DISABLE_MODELS_FETCH=1
  run_has --env OPENCODE_DISABLE_AUTOUPDATE=1
  run_has --env OPENCODE_DISABLE_LSP_DOWNLOAD=1
  run_has --env OPENCODE_DISABLE_SHARE=true
}

@test "opencode search: --search without a key is refused before anything runs" {
  llm_serve qwen3-coder
  TAVILY_API_KEY= oc_run --search --shell -c true
  [[ $status -ne 0 && $output == *"needs TAVILY_API_KEY"* ]]
}

