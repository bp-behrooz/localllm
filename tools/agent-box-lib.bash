# shellcheck shell=bash
# agent-box-lib.bash: the half of every *-box script that isn't about the agent —
# image lifecycle, the per-port forwards to the host, the Docker bridge, and the
# `container run` flags they all pass.
#
# Two hosts run the same image: a Mac, through Apple's `container` CLI (a VM),
# and Linux (Arch), through rootless podman — no VM, and the Mac-only machinery
# (the gateway forwards) is skipped there. Everything
# host-specific below branches on BOX_CTR.
#
# A library, not a program: it has no shebang, isn't executable, and each *-box
# script sources the copy sitting next to it.
#
# The sourcing script sets these variables first:
#
#   BOX_IMAGE        image tag to build and run       (e.g. "claude-box")
#   BOX_NAME_PREFIX  prefix for container names       (e.g. "cl")
#   BOX_ENV_PREFIX   its user-facing env-knob prefix  (e.g. "CL_BOX")
#   BOX_HOME         host dir mounted as the box's /root
#   BOX_KEEP         paths under BOX_HOME that `--clean` preserves, relative
#                    (e.g. (.claude) — the logins and settings, not the runtimes)
#   BOX_CAN_SYNC     optional: 1 if the box adds --sync / --sync-only (default 0)
#   BOX_NPM_PKG      optional: the agent's npm package, and BOX_NPM_TAG the
#                    version or tag it installs; a launch then warns when the
#                    image is behind what the tag points to now
#
# BOX_ENV_PREFIX is how the shared knobs stay named after their own tool:
# everything below reads ${BOX_ENV_PREFIX}_DOCKER, _DOCKER_SOCK, _HOST_PORT,
# _HOST_GATEWAY, _SSH, _SEARCH, _CPUS, _MEMORY, _PROFILE, _RO and _RUNTIME, and names that same
# variable when it has to complain about it.
#
# ...and defines one function:
#
#   box_dockerfile_agent   writes the agent-specific Dockerfile tail (its
#                          `npm install -g`, any ENV, the ENTRYPOINT) to stdout;
#                          box_build_image appends it to the shared base,
#                          followed by ~/.box.default.dockerfile and ~/.box.<profile>.dockerfile.

[[ ${BASH_SOURCE[0]} != "$0" ]] || {
  echo "error: agent-box-lib.bash is a library; source it from a *-box script." >&2
  exit 1
}

# The tools next to this lib (box-gh-token, box-secret). The scripts source it
# by its resolved path, so this is the real directory.
BOX_LIB_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# BOX_HOME must be absolute: `env *_BOX_HOME=~/...` leaves a literal `~`,
# which bash treats as a relative dir while Apple's `container` expands it.
[[ -z ${BOX_HOME-} || $BOX_HOME == /* ]] || {
  echo "error: ${BOX_ENV_PREFIX}_HOME '$BOX_HOME' must be an absolute path (use \$HOME/...)" >&2
  exit 1
}
while [[ ${BOX_HOME-} == */ && $BOX_HOME != / ]]; do BOX_HOME="${BOX_HOME%/}"; done

# The host runtime: Apple's `container` CLI on a Mac, rootless podman on Linux
# (setup in tools/README.md).
if [[ $(uname -s) == Linux ]]; then
  BOX_CTR=(podman)
else
  BOX_CTR=(container)
fi

# Read one of the shared knobs under the sourcing script's own prefix:
# box_knob CPUS 4  ->  $CL_BOX_CPUS, or 4. Split in two steps so it behaves the
# same on macOS's bash 3.2 as on a modern one.
box_knob() {
  local var="${BOX_ENV_PREFIX}_$1" val
  val="${!var-}"
  printf '%s' "${val:-${2-}}"
}

# BOX_TIMING=1 stamps each launch phase with elapsed ms, to see where startup
# goes. Off by default. python3 (already required) supplies the clock: macOS
# date has no %N and bash 3.2 no EPOCHREALTIME.
_BOX_T0=
_box_timing() {
  [[ ${BOX_TIMING:-0} == 1 ]] || return 0
  local now
  now="$(python3 -c 'import time;print(int(time.time()*1000))' 2>/dev/null)" || return 0
  [[ -n $_BOX_T0 ]] || _BOX_T0=$now
  printf '==> timing: %6d ms  %s\n' "$((now - _BOX_T0))" "$1" >&2
}

# _box_port N: success (0) when N is a TCP port, failure (1) otherwise. A leading
# zero would read as octal in arithmetic, so read the value as decimal.
_box_port() {
  [[ $1 =~ ^[0-9]+$ ]] || return 1
  (( 10#$1 >= 1 && 10#$1 <= 65535 ))
}

# _box_ports LIST: append each comma-separated port in LIST to BOX_HOST_PORTS,
# skipping repeats. Returns 1 (appending nothing) if any part is not a port.
_box_ports() {
  local list="$1" p q _box_ports_arr
  [[ -n $list ]] || return 0
  local IFS=,
  read -ra _box_ports_arr <<<"$list"
  for p in "${_box_ports_arr[@]}"; do
    _box_port "$p" || return 1
  done
  for p in "${_box_ports_arr[@]}"; do
    p=$((10#$p))
    for q in ${BOX_HOST_PORTS[@]+"${BOX_HOST_PORTS[@]}"}; do
      [[ $q == "$p" ]] && continue 2
    done
    BOX_HOST_PORTS+=("$p")
  done
  return 0
}

# ----------------------------------------------------------------- flags -----
# Parses common flags shared by all boxes:
#   --rebuild, --build-only, --clean, --clean-all, --clean-data, --ssh, --gh[=host], --docker[=host], --search,
#   --host-port <port>, --proxy[=PATH], --no-proxy, --fence, --no-fence,
#   --gpu[=NODES], --profile[=NAME], --ro, --shell
# plus (--sync, --sync-only) when BOX_CAN_SYNC=1. A --clean flag on its own is
# the whole command; with --rebuild or --build-only it runs first and the build
# follows (see box_clean_or_exit). --host-port takes a port or a comma-separated
# list, repeatable, into BOX_HOST_PORTS (see _box_host_port_args).
# Remaining arguments are left in BOX_ARGS; caller typically runs:
#   box_parse_args "$@"
#   set -- ${BOX_ARGS[@]+"${BOX_ARGS[@]}"}
box_parse_args() {
  REBUILD=0
  BUILD_ONLY=0
  CLEAN=
  SYNC=0
  SYNC_ONLY=0
  BOX_SHELL=0
  BOX_HOST_PORTS=()

  while [[ $# -gt 0 ]]; do
    case "$1" in
    --rebuild)
      REBUILD=1
      shift
      ;;
    --build-only)
      BUILD_ONLY=1
      shift
      ;;
    --clean)
      CLEAN=keep
      shift
      ;;
    --clean-all)
      CLEAN=all
      shift
      ;;
    --clean-data)
      CLEAN=data
      shift
      ;;
    --ssh)
      printf -v "${BOX_ENV_PREFIX}_SSH" '%s' 1
      shift
      ;;
    --gh)
      printf -v "${BOX_ENV_PREFIX}_GH" '%s' 1
      shift
      ;;
    --gh=host)
      printf -v "${BOX_ENV_PREFIX}_GH" '%s' host
      shift
      ;;
    --docker)
      printf -v "${BOX_ENV_PREFIX}_DOCKER" '%s' 1
      shift
      ;;
    --docker=host)
      printf -v "${BOX_ENV_PREFIX}_DOCKER" '%s' host
      shift
      ;;
    --host-port)
      [[ $# -ge 2 ]] || {
        echo "error: --host-port requires a port" >&2
        exit 1
      }
      [[ -n $2 ]] && _box_ports "$2" || {
        echo "error: --host-port '$2': not a port" >&2
        exit 1
      }
      shift 2
      ;;
    --host-port=*)
      [[ -n ${1#--host-port=} ]] && _box_ports "${1#--host-port=}" || {
        echo "error: --host-port '${1#--host-port=}': not a port" >&2
        exit 1
      }
      shift
      ;;
    --search)
      printf -v "${BOX_ENV_PREFIX}_SEARCH" '%s' 1
      shift
      ;;
    --proxy)
      printf -v "${BOX_ENV_PREFIX}_PROXY" '%s' 1
      shift
      ;;
    --proxy=*)
      printf -v "${BOX_ENV_PREFIX}_PROXY" '%s' "${1#--proxy=}"
      shift
      ;;
    --no-proxy)
      printf -v "${BOX_ENV_PREFIX}_PROXY" '%s' 0
      shift
      ;;
    --fence)
      printf -v "${BOX_ENV_PREFIX}_FENCE" '%s' 1
      shift
      ;;
    --no-fence)
      printf -v "${BOX_ENV_PREFIX}_FENCE" '%s' 0
      shift
      ;;
    --gpu)
      printf -v "${BOX_ENV_PREFIX}_GPU" '%s' all
      shift
      ;;
    --gpu=*)
      printf -v "${BOX_ENV_PREFIX}_GPU" '%s' "${1#--gpu=}"
      shift
      ;;
    --profile)
      [[ $# -ge 2 ]] || {
        echo "error: --profile requires an argument" >&2
        exit 1
      }
      printf -v "${BOX_ENV_PREFIX}_PROFILE" '%s' "$2"
      shift 2
      ;;
    --ro)
      printf -v "${BOX_ENV_PREFIX}_RO" '%s' 1
      shift
      ;;
    --shell)
      BOX_SHELL=1
      shift
      ;;
    --profile=*)
      printf -v "${BOX_ENV_PREFIX}_PROFILE" '%s' "${1#--profile=}"
      shift
      ;;
    --sync)
      [[ ${BOX_CAN_SYNC:-0} -eq 1 ]] || break
      SYNC=1
      shift
      ;;
    --sync-only)
      [[ ${BOX_CAN_SYNC:-0} -eq 1 ]] || break
      SYNC_ONLY=1
      shift
      ;;
    --)
      shift
      break
      ;;
    *)
      break
      ;;
    esac
  done

  BOX_ARGS=("$@")

  # These names become part of file paths (~/.box.NAME.env, ~/.box.NAME.dockerfile),
  # image tags and volume names, so keep them to a plain word.
  local knob val
  for knob in PROFILE PROJECT; do
    val="$(box_knob "$knob")"
    [[ -z $val || $val =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*$ ]] || {
      echo "error: ${BOX_ENV_PREFIX}_$knob '$val': use letters, digits, '_', '.' and '-'" >&2
      exit 1
    }
  done

  # 1 is the box's own engine, host the host's.
  val="$(box_knob DOCKER 0)"
  [[ $val == [01] || $val == host ]] || {
    echo "error: ${BOX_ENV_PREFIX}_DOCKER '$val': use 1 (the box's own engine) or host" >&2
    exit 1
  }

  val="$(box_knob RO 0)"
  [[ $val == [01] ]] || {
    echo "error: ${BOX_ENV_PREFIX}_RO '$val': use 1 for --ro or 0" >&2
    exit 1
  }

  # The flag wins over ${BOX_ENV_PREFIX}_HOST_PORT (same syntax).
  if [[ -z ${BOX_HOST_PORTS[*]-} ]]; then
    val="$(box_knob HOST_PORT)"
    _box_ports "$val" || {
      echo "error: ${BOX_ENV_PREFIX}_HOST_PORT '$val': not a port" >&2
      exit 1
    }
  fi
}

# --------------------------------------------------------------- runtime -----
# podman's OCI runtime for `run`: krun (a microVM) unless ${BOX_ENV_PREFIX}_RUNTIME
# names another, e.g. crun for a plain container. Under WSL2, crun: krun there
# needs nested KVM, and Ubuntu doesn't package it. On a Mac only what was set.
box_runtime() {
  if [[ ${BOX_CTR[0]} != podman ]]; then
    box_knob RUNTIME
  elif _box_is_wsl; then
    box_knob RUNTIME crun
  else
    box_knob RUNTIME krun
  fi
}

# WSL2's kernel names itself, e.g. 6.6.87.2-microsoft-standard-WSL2.
_box_is_wsl() {
  [[ ${BOX_CTR[0]} == podman && "$(uname -r)" == *[Mm]icrosoft* ]]
}

# WSL2 is a VM, but your distro lives in it too: an escape from crun lands
# there, next to your files and, unless /etc/wsl.conf turns them off, the
# Windows drives (/mnt/c) and Windows programs (interop). Say which are open.
BOX_WSL_CONF=/etc/wsl.conf
_box_wsl_note() {
  _box_is_wsl && [[ "$(box_runtime)" != krun ]] || return 0
  local open=()
  [[ "$(_box_wsl_conf automount enabled)" == false ]] || open+=("Windows drives (/mnt/c)")
  [[ "$(_box_wsl_conf interop enabled)" == false ]] || open+=("Windows programs (interop)")
  [[ ${#open[@]} -gt 0 ]] || return 0
  echo "==> WSL2: no VM of its own (crun); an escape lands in this distro, with" >&2
  if [[ ${#open[@]} -eq 2 ]]; then
    echo "    ${open[0]} and ${open[1]} reachable. See docs/WSL2.md" >&2
  else
    echo "    ${open[0]} reachable. See docs/WSL2.md" >&2
  fi
}

# _box_wsl_conf SECTION KEY: the value in BOX_WSL_CONF, lowercased; empty if unset.
_box_wsl_conf() {
  [[ -r $BOX_WSL_CONF ]] || return 0
  awk -v s="[$1]" -v k="$2=" '
    { sub(/[#;].*/, ""); gsub(/[ \t\r]/, ""); $0 = tolower($0) }
    /^\[/ { sec = ($0 == s); next }
    sec && index($0, k) == 1 { v = substr($0, length(k) + 1) }
    END { print v }' "$BOX_WSL_CONF"
}

# One `podman info` per launch serves both the rootless check and SELinux: each
# rootless call is a few hundred ms, and a launch used to make two. Cached in a
# global; the first caller pays, the rest reuse. Empty when podman can't answer.
BOX_PODMAN_SECURITY=
_box_podman_security() {
  [[ ${BOX_CTR[0]} == podman && -z $BOX_PODMAN_SECURITY ]] || return 0
  BOX_PODMAN_SECURITY="$(podman info \
    --format '{{.Host.Security.Rootless}}|{{.Host.Security.SELinuxEnabled}}' 2>/dev/null)" || BOX_PODMAN_SECURITY=
  # An older podman without the SELinux field fails the combined template: fall
  # back to the rootless flag alone, and _box_selinux asks the kernel as it used to.
  if [[ -z $BOX_PODMAN_SECURITY ]]; then
    local r
    r="$(podman info --format '{{.Host.Security.Rootless}}' 2>/dev/null)" || r=
    [[ -z $r ]] || BOX_PODMAN_SECURITY="$r|"
  fi
}

box_require_runtime() {
  if [[ ${BOX_CTR[0]} == podman ]]; then
    command -v podman >/dev/null 2>&1 || {
      echo "error: podman not found. Install with: sudo pacman -S podman" >&2
      exit 1
    }
    # Rootful (sudo podman) would make everything the box writes root-owned on
    # the host, which breaks the next launch's config sync and git inside the
    # box. Rootless maps the box's root to your own uid.
    local rootless
    # stderr stays out: podman warns there (cgroup manager etc.) even when fine
    _box_podman_security
    [[ -n $BOX_PODMAN_SECURITY ]] || {
      echo "error: podman is not usable here; run \`podman info\` to see why" >&2
      exit 1
    }
    rootless="${BOX_PODMAN_SECURITY%%|*}"
    [[ $rootless == true ]] || {
      echo "error: podman is not rootless here; run the box as your own user (see tools/README.md)" >&2
      exit 1
    }
    _box_wsl_note
    # krun boots each container as a libkrun microVM over KVM: the agent gets
    # its own kernel instead of sharing the host's, much like the Mac's VM.
    # It is the default, so say how to opt out rather than quietly drop the VM.
    if [[ "$(box_runtime)" == krun ]]; then
      command -v krun >/dev/null 2>&1 || {
        echo "error: the box runs under krun, which isn't installed: sudo pacman -S krun" >&2
        echo "       (or ${BOX_ENV_PREFIX}_RUNTIME=crun for a plain container, no VM)" >&2
        exit 1
      }
      [[ -r /dev/kvm && -w /dev/kvm ]] || {
        echo "error: the box runs under krun, which needs read/write on /dev/kvm (the kvm group)" >&2
        echo "       (or ${BOX_ENV_PREFIX}_RUNTIME=crun for a plain container, no VM)" >&2
        exit 1
      }
    fi
    _box_timing "runtime checked"
    return 0
  fi

  if ! command -v container >/dev/null 2>&1; then
    echo "error: 'container' CLI not found. Install with: brew install container" >&2
    exit 1
  fi

  if ! container system status >/dev/null 2>&1; then
    echo "==> starting container runtime" >&2
    container system start
  fi
  # Before the build, not after: a box that won't start shouldn't wait for one.
  # --build-only starts no box, so it has nothing to ask.
  [[ ${BUILD_ONLY:-0} -eq 1 ]] || _box_old_alias_down
  # After that: taking the alias down restarts the container system, which
  # can move the default network.
  _box_resolve_gateway
  _box_timing "runtime checked"
}

# ----------------------------------------------------------------- image -----
box_have_image() {
  local json
  if [[ ${BOX_CTR[0]} == podman ]]; then
    # The existence check doubles as the one label inspect the launch needs:
    # store the labels here, in the main shell, for later readers to inherit.
    json="$(podman image inspect --format '{{json .Config.Labels}}' "$BOX_IMAGE" 2>/dev/null)" || return 1
    _box_labels_store "$json"
    return 0
  fi
  # The same for Apple's runtime: its inspect answers existence and labels at
  # once, so capture it here rather than let every reader's subshell inspect
  # again and throw the answer away.
  json="$("${BOX_CTR[@]}" image inspect "$BOX_IMAGE" 2>/dev/null)" || return 1
  [[ -n $json ]] || return 1
  _box_labels_store "$(printf '%s' "$json" | _box_container_labels)"
}

box_remove_images() {
  local ids
  _BOX_IMAGE_LABELS_SET=0   # the image is going; don't reuse its labels
  if [[ ${BOX_CTR[0]} == podman ]]; then
    ids=$(podman ps -a --format '{{.Names}}' 2>/dev/null |
      grep "^$BOX_NAME_PREFIX-" || true)
    for c in $ids; do
      podman rm -f "$c" >/dev/null 2>&1 || true
    done
    if box_have_image; then
      echo "==> removing image $BOX_IMAGE" >&2
      podman image rm -f "$BOX_IMAGE" >/dev/null
      _BOX_IMAGE_LABELS_SET=0   # box_have_image just cached the labels of the gone image
    fi
    podman image prune -f >/dev/null 2>&1 || true
    return 0
  fi
  ids=$(container list --all --format json 2>/dev/null |
    grep -o "\"name\":\"$BOX_NAME_PREFIX-[^\"]*\"" | cut -d'"' -f4 || true)
  for c in $ids; do
    container delete --force "$c" >/dev/null 2>&1 || true
  done
  if box_have_image; then
    echo "==> removing image $BOX_IMAGE" >&2
    container image delete "$BOX_IMAGE" >/dev/null
    _BOX_IMAGE_LABELS_SET=0   # box_have_image just cached the labels of the gone image
  fi
  container image prune >/dev/null 2>&1 || true
}

# The proxy's CA. It is made on first use -- by the first launch -- so nothing
# has to remember that step. The key stays in ~/.config/agent-box/mitm and
# never enters a box; the certificate is copied into a per-launch directory
# mounted read-only, and box-entry installs it into the trust store. The image
# carries no CA, so the same image works on every machine and a CA rotation
# needs no rebuild. Images built before this carry the certificate baked in
# and an agent-box.ca label recording it; a launch still insists that one
# matches, since their box-entry won't install the mounted certificate, and a
# mismatch would fail every TLS request through the proxy in a way that reads
# like a network problem.
_box_ca_dir() { printf '%s' "${BOX_PROXY_CONFDIR:-${XDG_CONFIG_HOME:-$HOME/.config}/agent-box/mitm}"; }
_box_ca_cert() { printf '%s/mitmproxy-ca-cert.pem' "$(_box_ca_dir)"; }

_box_ca_stamp() {
  local cert
  cert="$(_box_ca_cert)"
  [[ -f $cert ]] || return 0
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$cert" | cut -c1-16
  else
    shasum -a 256 "$cert" | cut -c1-16
  fi
}

_box_ca_ensure() {
  local dir
  dir="$(_box_ca_dir)"
  # The proxy signs with the key, in the bundle mitmproxy reads; without them
  # it would quietly make a CA of its own that no image trusts.
  [[ -f "$(_box_ca_cert)" && -f $dir/mitmproxy-ca-key.pem && -f $dir/mitmproxy-ca.pem ]] && return 0
  if [[ -f "$(_box_ca_cert)" && ! -f $dir/mitmproxy-ca-key.pem ]]; then
    echo "error: the proxy CA in $dir has its certificate but no key; restore" >&2
    echo "       mitmproxy-ca-key.pem, or delete the directory for a new CA (then --rebuild)" >&2
    exit 1
  fi
  mkdir -p "$(_box_ca_dir)"
  "$BOX_LIB_DIR/box-proxy" ca --confdir "$(_box_ca_dir)" >/dev/null || {
    echo "error: could not create the proxy CA; openssl has to be installed" >&2
    exit 1
  }
  echo "==> proxy: made a CA in $(_box_ca_dir)" >&2
}

# The base every box shares. Written from a quoted heredoc, so it lands in the
# Dockerfile verbatim — no doubled backslashes, no escaped $(...).
#
# Its comments land in the Dockerfile too, which Apple caps (see
# box_build_image), so the longer story of box-entry's --docker part is here:
# with BOX_DIND set, it unpacks box-dind.sh from BOX_DIND_SH (gzip'd, base64)
# into /tmp and starts the engine before the hooks, so they can use it too.
# The host hands the script over at launch rather than baking it in, to keep
# the image small. It then stays around like it does for exit hooks, and stops
# the engine after them.
# update-ca-certificates output is captured and shown only on failure, to hide
# benign OpenSSL rehash and macOS NFD filename warnings.
box_dockerfile_base() {
  cat <<'EOF'
# fully qualified: podman won't guess a registry for a short name
FROM docker.io/library/ubuntu:26.04
ENV DEBIAN_FRONTEND=noninteractive

# Node 22 ships in 26.04's repos, so no NodeSource needed
# Ubuntu's mirrors over https: their port 80 has stopped answering. The base image
# has no CA bundle yet, so this first run skips peer verification; apt checks
# every package against the archive's GPG signatures, not TLS, so that is no
# weaker than the http it replaces. Later apt runs verify, ca-certificates being in.
# Split into ~45-85 MiB layers so pulls stream in parallel instead of waiting
# on one ~330 MiB blob.
RUN sed -i 's|http://|https://|' /etc/apt/sources.list.d/ubuntu.sources \
 && apt-get -o Acquire::https::Verify-Peer=false update \
 && apt-get -o Acquire::https::Verify-Peer=false install -y --no-install-recommends \
      ca-certificates curl git ripgrep fd-find jq openssh-client \
      python3 unzip less socat \
 && ln -s /usr/bin/fdfind /usr/local/bin/fd \
 && rm -rf /var/lib/apt/lists/*

RUN apt-get update \
 && apt-get install -y --no-install-recommends build-essential \
 && rm -rf /var/lib/apt/lists/*

RUN apt-get update \
 && apt-get install -y --no-install-recommends nodejs npm \
 && rm -rf /var/lib/apt/lists/*

RUN apt-get update \
 && apt-get install -y --no-install-recommends docker.io \
 && rm -rf /var/lib/apt/lists/*

RUN apt-get update \
 && apt-get install -y --no-install-recommends docker-compose-v2 docker-buildx \
 && rm -rf /var/lib/apt/lists/*

# GitHub CLI: Ubuntu's own package lags years behind, so use GitHub's repo
RUN curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg \
      -o /usr/share/keyrings/githubcli-archive-keyring.gpg \
 && chmod go+r /usr/share/keyrings/githubcli-archive-keyring.gpg \
 && echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
      > /etc/apt/sources.list.d/github-cli.list \
 && apt-get update \
 && apt-get install -y --no-install-recommends gh \
 && rm -rf /var/lib/apt/lists/*

# mise manages the language runtimes (ruby, go, python, ...) a project asks for.
# It goes in /usr/local so the binary survives a --clean; what it installs lands
# in /root/.local/share/mise, which is the persisted home.
RUN curl -fsSL https://mise.run | MISE_INSTALL_PATH=/usr/local/bin/mise sh

# Shims, not `mise activate`: activation hooks an interactive shell's prompt,
# and an agent runs every command through a non-interactive `bash -c`, where it
# would silently do nothing. The shim dir works for both.
ENV PATH=/root/.local/share/mise/shims:$PATH

# box-entry runs ahead of the agent (box_build_image puts it in front of the
# agent's ENTRYPOINT). First it installs the proxy CA: the launch mounts just
# the certificate in /run/box-ca, and update-ca-certificates makes the system
# store trust it (a moment; the image itself carries no CA). A failed install
# stops a proxied box (BOX_CA_REQUIRED) rather than surface as network errors.
# Under krun the ssh-agent arrives as a TCP port on the host, since a
# bind-mounted Unix socket doesn't cross the VM boundary; turn it back into
# the socket ssh expects. On a Mac, each --host-port port arrives at
# its own port on the VM network's gateway (BOX_HOST_PORTS holds port:gateway
# port pairs); relay it from the box's own 127.0.0.1. Fill any empty
# VOLUME from the copy taken at build time (podman fills a new volume itself;
# Apple's container doesn't, and hands over a fresh ext4 with only
# lost+found). A failing hook stops the box:
# an agent without the services it expects is worse than an error.
# --docker starts the box's own Docker engine first (box-dind.sh).
# Then run the hooks in /etc/box-entry.d (a profile's Dockerfile can start
# services there) and hand over. With hooks in
# /etc/box-exit.d it stays around instead, and runs them once the agent exits,
# so services stop cleanly before the box is torn down. The relays' socat logs
# to /tmp/box-entry-socat.log, not the agent's terminal, each relay's share
# capped at 1 MiB (the box's /tmp is RAM); `cap` keeps reading past it, so
# socat never blocks. The label tells the host which box-entry this image has.
RUN mkdir -p /etc/box-entry.d /etc/box-exit.d \
 && printf '%s\n' '#!/bin/sh' \
      'if [ -f /run/box-ca/box-proxy.crt ]; then' \
      '  ca_out=$(cp /run/box-ca/box-proxy.crt /usr/local/share/ca-certificates/box-proxy.crt 2>&1 && update-ca-certificates 2>&1) || {' \
      '    [ -z "$ca_out" ] || printf "%s\n" "$ca_out" >&2' \
      '    echo "box-entry: could not install the proxy CA; TLS through the proxy would fail" >&2' \
      '    [ -z "$BOX_CA_REQUIRED" ] || exit 1' \
      '  }' \
      'fi' \
      'cap() { awk -v max=1048576 "{ n += length(\$0) + 1 } n <= max { print; fflush(); next } !c { print \"(log capped at 1 MiB; the rest dropped)\"; fflush(); c = 1 }" >>/tmp/box-entry-socat.log; }' \
      'if [ -n "$BOX_SSH_AGENT_TCP" ]; then' \
      '  socat "UNIX-LISTEN:$SSH_AUTH_SOCK,fork,unlink-early,mode=600" "TCP:$BOX_SSH_AGENT_TCP" 2>&1 | cap &' \
      '  i=0; while [ ! -S "$SSH_AUTH_SOCK" ] && [ $i -lt 50 ]; do sleep 0.05; i=$((i + 1)); done' \
      'fi' \
      'for m in $BOX_HOST_PORTS; do' \
      '  p=${m%%:*}' \
      '  socat "TCP-LISTEN:$p,bind=127.0.0.1,reuseaddr,fork" "TCP:$BOX_HOST_GATEWAY:${m#*:}" 2>&1 | cap &' \
      '  i=0; while ! grep -q ":$(printf %04X "$p") 00000000:0000 0A" /proc/net/tcp && [ $i -lt 50 ]; do sleep 0.05; i=$((i + 1)); done' \
      'done' \
      'if [ -f /etc/box-volumes ]; then while read -r p; do' \
      '  s="/usr/local/share/box-seed$p"' \
      '  [ -z "$(ls -A "$p" 2>/dev/null | grep -vx lost+found)" ] || continue' \
      '  cp -a "$s/." "$p/" && chown "$(stat -c %u:%g "$s")" "$p" && chmod "$(stat -c %a "$s")" "$p"' \
      'done </etc/box-volumes; fi' \
      'if [ -n "$BOX_DIND" ]; then' \
      '  printf %s "$BOX_DIND_SH" | base64 -d | gzip -d >/tmp/box-dind && unset BOX_DIND_SH && sh /tmp/box-dind start ||' \
      '    { echo "box-entry: dockerd failed; not starting the agent" >&2; exit 1; }' \
      'fi' \
      'for f in /etc/box-entry.d/*; do' \
      '  [ -x "$f" ] || continue' \
      '  "$f" || { echo "box-entry: $f failed; not starting the agent" >&2; exit 1; }' \
      'done' \
      '[ -n "$BOX_DIND$(ls /etc/box-exit.d)" ] || exec "$@"' \
      '"$@"; rc=$?' \
      'for f in /etc/box-exit.d/*; do [ -x "$f" ] && "$f"; done' \
      '[ -z "$BOX_DIND" ] || sh /tmp/box-dind stop' \
      'exit $rc' >/usr/local/bin/box-entry \
 && chmod +x /usr/local/bin/box-entry
LABEL agent-box.entry=10

EOF
  _box_dockerfile_bind0
}

# box-bind0.c, built into every image; _box_runtime_args preloads it under krun
# (see the file). The label is its checksum, so a launch can tell an image
# that has it, and an edit to it changes this layer.
BOX_BIND0_SO=/usr/local/lib/box-bind0.so
_box_bind0_stamp() { cksum <"$BOX_LIB_DIR/box-bind0.c" | cut -d' ' -f1; }
_box_dockerfile_bind0() {
  printf '%s\n' \
    "# krun: TCP listeners on port 0 are unreachable (libkrun #818); see box-bind0.c" \
    "RUN printf '%s' '$(gzip -9nc <"$BOX_LIB_DIR/box-bind0.c" | base64 | tr -d '\n')' | base64 -d | gzip -d >/tmp/box-bind0.c \\" \
    " && cc -shared -fPIC -O2 -o $BOX_BIND0_SO /tmp/box-bind0.c -ldl \\" \
    " && rm /tmp/box-bind0.c" \
    "LABEL agent-box.bind0=$(_box_bind0_stamp)"
}

# Your own additions to the image, appended after the agent's tail:
# ~/.box.default.dockerfile for every image, then ~/.box.<profile>.dockerfile
# for the profile *_BOX_PROFILE names, as with ~/.box.default.env and
# ~/.box.<profile>.env.
# The build context is empty, so RUN/ENV, not COPY.
_box_profile_dockerfile() {
  local name
  name="$(box_knob PROFILE "")"
  [[ -n $name && $name != default ]] || return 0
  printf '%s' "$HOME/.box.$name.dockerfile"
}

_box_dockerfile_custom() {
  local f
  for f in "$HOME/.box.default.dockerfile" "$(_box_profile_dockerfile)"; do
    [[ -n $f && -f $f ]] || continue
    printf '\n# ---- %s\n' "$f"
    cat "$f"
  done
}

# The VOLUME paths the additions declare, from either form (VOLUME /a /b or
# VOLUME ["/a", "/b"]). The image is rebuilt whenever the additions change, so
# this is what the image has, without asking the runtime.
_box_volume_paths() {
  _box_dockerfile_custom | sed -n 's/^[[:space:]]*VOLUME[[:space:]][[:space:]]*//p' |
    tr -d '[],"' | tr ' \t' '\n\n' | grep '^/' || true
}

# Copies each VOLUME path's built contents aside, for box-entry to fill an
# empty volume from, and lists the paths in /etc/box-volumes. Reading a VOLUME
# path after its VOLUME line is fine; only changes to it would be dropped.
_box_dockerfile_seed() {
  local paths
  paths="$(_box_volume_paths | tr '\n' ' ')"
  [[ -n ${paths// /} ]] || return 0
  printf '\n# ---- seed for the VOLUME paths (see box-entry)\n'
  printf 'RUN for p in %s; do mkdir -p "$p" "/usr/local/share/box-seed$p" && cp -a "$p/." "/usr/local/share/box-seed$p/" && echo "$p" >>/etc/box-volumes; done\n' "$paths"
}

# A profile with its own Dockerfile gets its own image (pi-box-work), so
# switching profiles doesn't rebuild every time. Called before anything uses
# BOX_IMAGE; BOX_IMAGE_BASE keeps the script's own name so a second call
# doesn't stack tags.
_box_profile_image() {
  local f
  BOX_IMAGE="${BOX_IMAGE_BASE:=$BOX_IMAGE}"
  f="$(_box_profile_dockerfile)"
  [[ -n $f && -f $f ]] || return 0
  BOX_IMAGE="$BOX_IMAGE_BASE-$(box_knob PROFILE | tr 'A-Z' 'a-z')"
}

# Where the checksum of the additions an image was built with is kept, so a
# launch can tell they changed. Missing means none.
_box_custom_stamp() {
  printf '%s' "${XDG_STATE_HOME:-$HOME/.local/state}/agent-box/$BOX_IMAGE.custom"
}

# What the image was built from: the published image's digest-pinned reference,
# or "local" for a from-scratch build. Changed additions layer on the same
# source again while it is still around.
_box_source_stamp() {
  printf '%s' "${XDG_STATE_HOME:-$HOME/.local/state}/agent-box/$BOX_IMAGE.source"
}

# The agent's npm launcher (pi, claude, opencode) has an `env node` shebang,
# so mise's shims would run the agent itself on the project's node, which can
# be older than the agent needs (pi: enableCompileCache, node 22.8). Replace
# the launcher with a wrapper on the image's own node; every other command
# keeps the project's node through the shims. A native launcher (agy) fails
# the shebang check and is left alone.
_box_dockerfile_node_pin() {
  printf '%s\n' \
    "RUN p=\"\$(command -v $1)\" \\" \
    " && if head -c 100 \"\$p\" | head -n 1 | grep -q '^#!.*node'; then \\" \
    "      r=\"\$(readlink -f \"\$p\")\" && rm \"\$p\" \\" \
    " && printf '#!/bin/sh\\nexec /usr/bin/node \"%s\" \"\$@\"\\n' \"\$r\" >\"\$p\" \\" \
    " && chmod +x \"\$p\"; fi"
}

# The publishable part of a box's image: the shared base, the agent's tail and
# the node pin — everything except the machine's own state (the proxy CA rides
# with the launch; ~/.box.*.dockerfile additions are layered on locally). CI
# builds and pushes exactly this (tools/box-image prints it), tagged with its
# recipe stamp; a launch pulls that tag instead of building, and falls back to
# a local build when the registry can't answer.
_box_dockerfile_generic() {
  local tail cmd
  # box-entry goes in front of the agent. Only the exec form can be rewritten,
  # and a tail that slipped through would pass box_run's label check (the label
  # is in the base) while skipping the ssh bridge and hooks, so insist on it.
  tail="$(box_dockerfile_agent | sed 's|^ENTRYPOINT \["|ENTRYPOINT ["/usr/local/bin/box-entry", "|')"
  [[ $tail == *'ENTRYPOINT ["/usr/local/bin/box-entry", '* ]] || {
    echo "error: $BOX_IMAGE's Dockerfile tail needs an exec-form ENTRYPOINT [\"...\"]" >&2
    return 1
  }
  cmd="$(printf '%s\n' "$tail" |
    sed -n 's|^ENTRYPOINT \["/usr/local/bin/box-entry", "\([^"]*\)".*|\1|p')"
  box_dockerfile_base
  printf '%s\n' "$tail"
  _box_dockerfile_node_pin "$cmd"
}

# The generic recipe's checksum: the tag CI publishes under and a launch pulls.
# The recipe label records it in the image; the label is not part of the sum.
_box_recipe_stamp() { _box_dockerfile_generic | cksum | cut -d' ' -f1; }

# box_build_image [note]   note is shown in the build banner, e.g. "pi@latest"
box_build_image() {
  # Cleaned up by hand rather than with a RETURN trap: bash leaves such a trap
  # registered after the function returns, and it would fire again — with $ctx
  # long gone — when box_ensure_image returns.
  local ctx note="${1-}" rc=0 nocache=() size
  # --rebuild: skip the layer cache, else `npm install ...@latest` is reused stale
  [[ ${2-0} -eq 1 ]] && nocache=(--no-cache)
  ctx=$(mktemp -d)

  {
    _box_dockerfile_generic
    printf 'LABEL agent-box.recipe=%s\n' "$(_box_recipe_stamp)"
    _box_dockerfile_custom
    _box_dockerfile_seed
  } >"$ctx/Dockerfile"

  # Apple's container caps the Dockerfile at 16384 bytes (apple/container#735)
  # and a few bytes over makes the builder drop the stream without saying why,
  # so say it here. The gzip'd bind0 blob above leaves room for ~3.5k of additions.
  size=$(wc -c <"$ctx/Dockerfile")
  if [[ ${BOX_CTR[0]} == container && $size -gt 16384 ]]; then
    echo "error: the generated Dockerfile is $size bytes; Apple's container" \
      "caps it at 16384. Shrink the additions in ~/.box.default.dockerfile or" \
      "~/.box.<profile>.dockerfile." >&2
    rm -rf "$ctx"
    return 1
  fi

  echo "==> building image $BOX_IMAGE${note:+ ($note)}" >&2
  "${BOX_CTR[@]}" build ${nocache[@]+"${nocache[@]}"} --tag "$BOX_IMAGE" "$ctx" || rc=$?
  rm -rf "$ctx"
  if [[ $rc -eq 0 ]]; then
    _box_stamps_written local
  fi
  return "$rc"
}

# The stamps a successful build leaves: the additions' checksum, what the image
# was built from (a published reference, or "local"), and the agent's version.
_box_stamps_written() {
  mkdir -p "$(dirname "$(_box_custom_stamp)")"
  _box_dockerfile_custom | cksum >"$(_box_custom_stamp)"
  printf '%s\n' "$1" >"$(_box_source_stamp)"
  [[ -z ${BOX_NPM_PKG-} ]] || _box_image_version >"$(_box_version_stamp)"
  # the image's labels changed; re-read them now, in the main shell, for the
  # readers to inherit. A failed read leaves the cache unset and the readers
  # retry, so don't let it end the launch.
  _BOX_IMAGE_LABELS_SET=0
  _box_image_labels || :
  _box_drop_stale_pulls
}

# The local half of a pulled image: the machine's Dockerfile additions and the
# VOLUME seed, layered on the published generic image. Seconds, not minutes.
_box_build_layers() {
  local ctx rc=0 nocache=()
  [[ ${2-0} -eq 1 ]] && nocache=(--no-cache)
  ctx=$(mktemp -d)
  {
    printf 'FROM %s\n' "$1"
    _box_dockerfile_custom
    _box_dockerfile_seed
  } >"$ctx/Dockerfile"
  echo "==> layering $BOX_IMAGE on $1" >&2
  "${BOX_CTR[@]}" build ${nocache[@]+"${nocache[@]}"} --tag "$BOX_IMAGE" "$ctx" || rc=$?
  rm -rf "$ctx"
  if [[ $rc -eq 0 ]]; then
    _box_stamps_written "$1"
  fi
  return "$rc"
}

# True when the Dockerfile additions differ from what the image was built with.
_box_custom_changed() {
  local built
  built="$(cat "$(_box_custom_stamp)" 2>/dev/null || printf '' | cksum)"
  [[ "$(_box_dockerfile_custom | cksum)" != "$built" ]]
}

# The agent version in the image, read once per build and kept here, so a
# launch doesn't have to start a container to know it. Empty if npm didn't say.
_box_version_stamp() {
  printf '%s' "${XDG_STATE_HOME:-$HOME/.local/state}/agent-box/$BOX_IMAGE.version"
}

_box_image_version() {
  "${BOX_CTR[@]}" run --rm --entrypoint npm "$BOX_IMAGE" ls -g --depth=0 "$BOX_NPM_PKG" 2>/dev/null |
    sed -n "s|.*$BOX_NPM_PKG@\([^ ]*\).*|\1|p" | head -1 || true
}

# What the registry has under BOX_NPM_TAG, as of the last lookup (empty if
# none worked). Every box image of this agent shares it.
_box_npm_cache() {
  printf '%s' "${XDG_STATE_HOME:-$HOME/.local/state}/agent-box/npm-$(printf '%s' "$BOX_NPM_PKG@$BOX_NPM_TAG" | tr / _)"
}

# Looks it up again, at most once a day (failures included, so being offline
# costs nothing).
_box_npm_refresh() {
  local cache v
  cache="$(_box_npm_cache)"
  [[ -z $(find "$cache" -mmin -1440 2>/dev/null) ]] || return 0
  touch "$cache"
  v="$(curl -fsS --max-time 10 "https://registry.npmjs.org/$BOX_NPM_PKG/$BOX_NPM_TAG" 2>/dev/null |
    grep -o '"version":"[^"]*"' | head -1 | cut -d'"' -f4)" || true
  [[ -z $v ]] || printf '%s\n' "$v" >"$cache"
}

# Warn when the image's agent isn't what BOX_NPM_TAG now points to.
# Nothing else notices a new release, and a profile's image only rebuilds with
# its own --profile, so it can fall far behind. The lookup runs in the
# background, so this launch compares against the previous one's answer.
_box_check_version() {
  [[ -n ${BOX_NPM_PKG-} ]] || return 0
  local stamp have want profile
  stamp="$(_box_version_stamp)"
  mkdir -p "$(dirname "$stamp")"
  # an image built before this check: ask it once
  [[ -f $stamp ]] || _box_image_version >"$stamp"
  (_box_npm_refresh) </dev/null >/dev/null 2>&1 &
  have="$(cat "$stamp")"
  want="$(cat "$(_box_npm_cache)" 2>/dev/null || true)"
  [[ -n $have && -n $want ]] || return 0
  # Only a newer registry version needs --rebuild. The image can be ahead — a
  # version knob, or a lookup cached before the release the image installed.
  [[ $(printf '%s\n%s\n' "$have" "$want" | sort -V | tail -1) == "$want" ]] || return 0
  [[ $have != "$want" ]] || return 0
  profile="$(box_knob PROFILE)"
  echo "==> $BOX_IMAGE has $BOX_NPM_PKG $have, $BOX_NPM_TAG is $want;" \
    "update with: ${0##*/}${profile:+ --profile=$profile} --rebuild" >&2
}

# The published image's repository for this box; a profile layers on its base
# box's. BOX_REGISTRY names another registry path (a fork's own, say).
_box_registry_repo() {
  printf '%s/%s' "${BOX_REGISTRY:-ghcr.io/bp-behrooz/agent-box}" "$BOX_IMAGE_BASE"
}

_box_image_exists() {
  if [[ ${BOX_CTR[0]} == podman ]]; then
    podman image inspect "$1" >/dev/null 2>&1
  else
    container image inspect "$1" >/dev/null 2>&1
  fi
}

# Pull the published image for the recipe this checkout generates, and set
# BOX_GENERIC_REF to it, digest-pinned (the recipe tag is republished when npm
# moves under it). Failure — offline, BOX_NO_PULL=1, a recipe the registry
# can't have (a local edit, a version knob) — leaves the caller to build.
_box_pull_generic() {
  local repo stamp ref digest
  BOX_GENERIC_REF=
  if [[ ${BOX_NO_PULL:-0} == 1 ]]; then
    return 1
  fi
  repo="$(_box_registry_repo)"
  stamp="$(_box_recipe_stamp)"
  ref="$repo:$stamp${BOX_TAG_SUFFIX:-}"
  echo "==> pulling $ref" >&2
  local recipe json
  if [[ ${BOX_CTR[0]} == podman ]]; then
    podman pull "$ref" >&2 || return 1
    digest="$(podman image inspect --format '{{.Digest}}' "$ref" 2>/dev/null)" || digest=
    recipe="$(podman image inspect --format '{{index .Config.Labels "agent-box.recipe"}}' "$ref" 2>/dev/null)" || recipe=
  else
    container image pull "$ref" >&2 || return 1
    json="$(container image inspect "$ref" 2>/dev/null)" || json=
    # ImageResource: a list of them or a single one, depending on the CLI's
    # version, and the descriptor under configuration or at the top.
    digest="$(printf '%s' "$json" | python3 -c 'import json,sys
try:
    d = json.load(sys.stdin)
    d = d[0] if isinstance(d, list) else d
    desc = d.get("descriptor") or d.get("configuration", {}).get("descriptor") or {}
    print(desc.get("digest", ""))
except Exception:
    pass' 2>/dev/null)" || digest=
    recipe="$(printf '%s' "$json" | _box_container_labels | python3 -c 'import json,sys
print(json.load(sys.stdin).get("agent-box.recipe", ""))' 2>/dev/null)" || recipe=
  fi
  # The registry is trusted to serve what CI pushed; this catches a wrong or
  # mis-tagged image, not a malicious one (that would take signing). The
  # recipe label is what box-image stamps on every published image.
  if [[ $recipe != "$stamp" ]]; then
    echo "warning: $ref carries recipe '${recipe:-none}', not $stamp; building locally instead" >&2
    return 1
  fi
  if [[ $digest == sha256:* ]]; then
    BOX_GENERIC_REF="$repo@$digest"
  else
    echo "warning: could not read the digest of $ref; layering on the tag, which may move" >&2
    BOX_GENERIC_REF="$ref"
  fi
}

# Each recipe is a new tag, and a pull leaves the previous recipe's image
# tagged. Untag every other recipe of this box's repository and prune: an image
# still under a box (or a running container) stays, the rest goes. Podman only;
# Apple's CLI drops unreferenced content itself.
_box_drop_stale_pulls() {
  [[ ${BOX_CTR[0]} == podman ]] || return 0
  local repo keep tag
  repo="$(_box_registry_repo)"
  keep="$repo:$(_box_recipe_stamp)${BOX_TAG_SUFFIX:-}"
  while IFS= read -r tag; do
    [[ $tag == "$repo:"* && $tag != "$keep" && $tag != *'<none>' ]] || continue
    podman image untag "$tag" "$tag" >/dev/null 2>&1 || true
  done < <(podman image ls --format '{{.Repository}}:{{.Tag}}' "$repo" 2>/dev/null)
  podman image prune -f >/dev/null 2>&1 || true
}

# Changed additions: layer on the image's recorded source when it is still
# around, else build the whole thing.
_box_relayer_or_build() {
  local src
  src="$(cat "$(_box_source_stamp)" 2>/dev/null || true)"
  if [[ -n $src && $src != local ]] && _box_image_exists "$src"; then
    _box_build_layers "$src"
  else
    box_build_image "$1"
  fi
}

# box_ensure_image $REBUILD $BUILD_ONLY [note]
box_ensure_image() {
  local rebuild="$1" build_only="$2" note="${3-}"
  _box_profile_image
  if [[ $rebuild -eq 1 ]]; then
    box_remove_images
    if _box_pull_generic; then
      _box_build_layers "$BOX_GENERIC_REF" 1
    else
      box_build_image "$note" 1
    fi
  elif ! box_have_image; then
    if _box_pull_generic; then
      _box_build_layers "$BOX_GENERIC_REF"
    else
      box_build_image "$note"
    fi
  elif [[ $build_only -eq 1 ]]; then
    box_build_image "$note"
  elif _box_custom_changed; then
    echo "==> your Dockerfile additions changed" >&2
    _box_relayer_or_build "$note"
  fi
  # Not after --rebuild, which just installed the newest. Other builds reuse a
  # cached npm layer, so they can still be behind.
  [[ $rebuild -eq 1 ]] || _box_check_version
  _box_timing "image ensured"
}

# ----------------------------------------------------------------- clean -----
# box_clean keep   drop everything in BOX_HOME except BOX_KEEP (runtimes, caches
#                  and package downloads go; the box stays logged in)
# box_clean all    delete BOX_HOME outright, after asking
box_clean() {
  local mode="$1" home="$BOX_HOME" tmp rel reply
  [[ $mode != data ]] || {
    _box_clean_data
    return
  }
  [[ -n $home && $home != "/" && $home != "$HOME" ]] || {
    echo "error: refusing to clean '$home'" >&2
    exit 1
  }
  [[ -d $home ]] || {
    echo "==> $home does not exist; nothing to clean" >&2
    return 0
  }
  echo "==> $home is $(du -sh "$home" 2>/dev/null | cut -f1)" >&2

  if [[ $mode == all ]]; then
    printf 'Delete it all, including this box'"'"'s logins? [y/N] ' >&2
    read -r reply </dev/tty || reply=""
    [[ $reply == [yY]* ]] || {
      echo "==> cancelled" >&2
      return 1
    }
    rm -rf "${home:?}"
    echo "==> removed $home" >&2
    return 0
  fi

  # Move what we keep aside, drop the rest, move it back. Handles nested keeps
  # (.local/share/opencode) without having to walk around them, and the temp dir
  # is a sibling so the moves stay on one filesystem.
  tmp="$(mktemp -d "${home%/}.clean.XXXXXX")"
  for rel in ${BOX_KEEP[@]+"${BOX_KEEP[@]}"}; do
    [[ -e "$home/$rel" ]] || continue
    mkdir -p "$tmp/$(dirname "$rel")"
    mv "$home/$rel" "$tmp/$rel"
  done
  rm -rf "${home:?}"
  mv "$tmp" "$home"
  echo "==> cleaned $home, now $(du -sh "$home" 2>/dev/null | cut -f1); kept ${BOX_KEEP[*]}" >&2
}

# box_clean_or_exit: what main does with the --clean flags. Alone, a clean is
# the whole command and nothing else runs. With --rebuild or --build-only the
# clean goes first and the build follows, so taking an agent's new major version
# is one command: `opencode-box --clean-all --rebuild`. --sync-only keeps its
# old meaning (clean, then stop) and a cancelled clean stops everything.
box_clean_or_exit() {
  [[ -n ${CLEAN-} ]] || return 0
  box_clean "$CLEAN" || exit 0
  [[ ${SYNC_ONLY:-0} -eq 0 && ( ${REBUILD:-0} -eq 1 || ${BUILD_ONLY:-0} -eq 1 ) ]] || exit 0
}

# box_clean data: delete this profile and project's service volumes, after asking.
_box_clean_data() {
  local prefix vols=() v reply
  prefix="$(_box_data_prefix)"
  while IFS= read -r v; do
    [[ $v == "$prefix"* ]] && vols+=("$v")
  done < <(_box_volume_names)
  [[ ${#vols[@]} -gt 0 ]] || {
    echo "==> no volumes for ${prefix}*" >&2
    return 0
  }
  printf '  %s\n' "${vols[@]}" >&2
  printf 'Delete these %d volume(s)? [y/N] ' "${#vols[@]}" >&2
  read -r reply </dev/tty || reply=""
  [[ $reply == [yY]* ]] || {
    echo "==> cancelled" >&2
    return 1
  }
  "${BOX_CTR[@]}" volume rm "${vols[@]}" >/dev/null
  echo "==> removed ${#vols[@]} volume(s)" >&2
}

# All volume names, one per line, from either runtime.
_box_volume_names() {
  if [[ ${BOX_CTR[0]} == podman ]]; then
    podman volume ls -q
  else
    container volume list --format json | grep -o '"name" *: *"[^"]*"' | sed 's/.*"\([^"]*\)"$/\1/'
  fi
}

# ----------------------------------------------------------- host access -----
# Everything that reaches the host goes through one per-port mechanism, so no
# box is ever given all of the host's loopback: the --host-port ports, and the
# ssh/docker bridges (a Unix socket can't cross a VM boundary, so _box_bridge
# serves it on a TCP port).
#
# podman: pasta forwards each port (-T). The box dials 127.0.0.1:<port> and
# lands on the same port of the host's 127.0.0.1, and nothing else there
# (podman adds --no-map-gw). Each box has its own pasta, so other boxes can't
# use its forwards.
#
# Mac: there is no per-port option. Each forward gets a free port on the VM
# network's gateway, which socat serves once the box is up, to the box's own
# IP only (_box_mac_forwards). The box dials the gateway; for --host-port,
# box-entry relays each port from the box's own 127.0.0.1.
BOX_PASTA_FWD=() # podman: host loopback ports to forward
BOX_MAC_FWD=()   # Mac: "<gateway port> <socat address>", one per forward

_box_gateway() { box_knob HOST_GATEWAY "${BOX_DEFAULT_GATEWAY:-192.168.64.1}"; }

# Mac: set BOX_DEFAULT_GATEWAY to the Mac's address on the default network,
# read from the runtime once per launch. It is usually 192.168.64.1, but when
# the container system recreates the default network it takes the next free
# subnet, and leftover networks may hold that one. Left unset (so the
# 192.168.64.1 fallback) if the runtime doesn't say. Newer releases print
# ipv4Gateway/ipv4Subnet, older ones gateway/address; with only a subnet the
# gateway is its first address.
_box_resolve_gateway() {
  [[ ${BOX_CTR[0]} == container ]] || return 0
  BOX_DEFAULT_GATEWAY="$("${BOX_CTR[@]}" network inspect "$(_box_default_net)" 2>/dev/null | python3 -c '
import ipaddress, json, sys
try:
    d = json.load(sys.stdin)
    d = d[0] if isinstance(d, list) else d
except Exception:
    sys.exit()
for part in (d.get("status") or {}, d.get("config") or {}, d):
    if not isinstance(part, dict):
        continue
    for k in ("ipv4Gateway", "gateway"):
        try:
            print(ipaddress.IPv4Address(str(part[k]).split("/")[0])); sys.exit()
        except (KeyError, ValueError):
            pass
    for k in ("ipv4Subnet", "subnet", "address"):
        try:
            print(ipaddress.IPv4Network(str(part[k]), strict=False).network_address + 1); sys.exit()
        except (KeyError, ValueError):
            pass
')" || BOX_DEFAULT_GATEWAY=
}

# The address the box dials for a forwarded port.
_box_forward_addr() {
  if [[ ${BOX_CTR[0]} == podman ]]; then
    printf '127.0.0.1'
  else
    _box_gateway
  fi
}

# --host-port: the agent dials 127.0.0.1:<port> as if the service ran in the
# box (see host access above).
_box_host_port_args() {
  [[ -n ${BOX_HOST_PORTS[*]-} ]] || return 0
  local list
  list="$(IFS=,; echo "${BOX_HOST_PORTS[*]}")"
  # A fenced launch picked them when it started the proxy, which relays them.
  if [[ -n ${BOX_RELAY_IP-} ]]; then
    BOX_RUN_ARGS+=(--env "BOX_HOST_GATEWAY=$BOX_RELAY_IP" --env "BOX_HOST_PORTS=${BOX_HOST_MAP[*]}")
    echo "==> host: 127.0.0.1:$list forwarded to the host through the proxy (only those, only this box)" >&2
    return 0
  fi
  if [[ ${BOX_CTR[0]} == podman ]]; then
    BOX_PASTA_FWD+=("${BOX_HOST_PORTS[@]}")
    echo "==> host: 127.0.0.1:$list forwarded to the host (only those)" >&2
    return 0
  fi

  _box_host_port_map
  BOX_RUN_ARGS+=(--env "BOX_HOST_GATEWAY=$(_box_gateway)" --env "BOX_HOST_PORTS=${BOX_HOST_MAP[*]}")
  echo "==> host: 127.0.0.1:$list forwarded to the Mac (only those, only this box)" >&2
}

# Where each --host-port port goes, for a Mac or a fenced box. BOX_HOST_MAP
# holds the port:gateway port pairs box-entry relays from the box's 127.0.0.1;
# fenced, the proxy is the gateway, and BOX_RELAY_SPECS tells its relay what
# each of its ports leads to.
#
# Mac: a free gateway port per port, served by socat once the box (fenced: the
# proxy) is up. podman, fenced: the proxy's bridge network can't reach the
# host's loopback, but under crun a Unix socket crosses into a container, so
# socat serves each port on one in a private directory the proxy mounts. The
# relay's ports are its own, from 24100: nothing else listens in the proxy.
BOX_HOST_MAP=()
BOX_RELAY_SPECS=()
_box_host_port_map() {
  local info p hint="brew install socat" i=0
  [[ ${BOX_CTR[0]} == podman ]] && hint="sudo pacman -S socat"
  info="$(_box_entry_version)"
  # 7 brought box-entry's port:gateway-port pairs, which this needs; 8 only
  # moved its socat's messages into a log
  [[ ${info:-0} -ge 7 ]] || {
    echo "error: $BOX_IMAGE predates the box-entry --host-port needs; rerun with --build-only" >&2
    exit 1
  }
  command -v socat >/dev/null || {
    echo "error: --host-port needs socat ($hint)" >&2
    exit 1
  }
  if [[ ${BOX_CTR[0]} == podman ]]; then
    # Short, for the 108-byte limit on a socket's path; mktemp makes it 0700.
    BOX_RELAY_SOCKS="$(mktemp -d "${XDG_RUNTIME_DIR:-${TMPDIR:-/tmp}}/agent-box-relay.XXXXXX")"
    _box_at_exit "rm -rf '$BOX_RELAY_SOCKS'"
    for p in "${BOX_HOST_PORTS[@]}"; do
      socat "UNIX-LISTEN:$BOX_RELAY_SOCKS/$p.sock,fork,mode=600,unlink-early" \
        "TCP:127.0.0.1:$p" 2> >(_box_socat_to) &
      # -9: SIGTERM makes socat log "exiting on signal 15" over the agent's last
      # words. disown, or bash reports the kill ("line N: PID Killed socat ...").
      _box_at_exit "kill -9 $! 2>/dev/null"
      disown $!
      BOX_HOST_MAP+=("$p:$((24100 + i))")
      BOX_RELAY_SPECS+=("$((24100 + i))=unix:/run/box-relay/$p.sock")
      i=$((i + 1))
    done
    return 0
  fi
  for p in "${BOX_HOST_PORTS[@]}"; do
    _box_free_port "$(_box_gateway)"
    BOX_MAC_FWD+=("$BOX_FREE_PORT TCP:127.0.0.1:$p")
    BOX_HOST_MAP+=("$p:$BOX_FREE_PORT")
    BOX_RELAY_SPECS+=("$BOX_FREE_PORT")
  done
}

# _box_free_port ADDR: set BOX_FREE_PORT to a port in BOX_BRIDGE_PORTS that
# nothing listens on at ADDR, reserved for this launch (_box_reserve_port). It
# starts at a random offset, so concurrent launches rarely want the same one,
# and the reservation settles it when they do: on a Mac a forward only listens
# once its box is up, seconds after the port was picked. podman: a port is free
# when nothing answers on it; host loopback refuses a closed port at once. Mac:
# no probing, as macOS may silently drop a connection to a closed port on the
# gateway (the firewall's stealth mode), each probe then hanging for over a
# minute; netstat says what listens instead, on any address.
_box_free_port() {
  local addr="$1" i p off=$RANDOM taken=" "
  if [[ ${BOX_CTR[0]} != podman ]]; then
    taken+="$(_box_listening)"
  fi
  for ((i = 0; i < BOX_BRIDGE_PORTS[1]; i++)); do
    p=$((BOX_BRIDGE_PORTS[0] + (off + i) % BOX_BRIDGE_PORTS[1]))
    [[ $taken == *" $p "* ]] && continue
    if [[ ${BOX_CTR[0]} == podman ]]; then
      (exec 3<>"/dev/tcp/$addr/$p") 2>/dev/null && continue
    fi
    _box_reserve_port "$p" || continue
    BOX_FREE_PORT=$p
    return 0
  done
  echo "error: no free port in $BOX_BRIDGE_PORTS-$((BOX_BRIDGE_PORTS[0] + BOX_BRIDGE_PORTS[1] - 1)) at $addr" >&2
  exit 1
}

# Mac: the TCP ports something listens on, on any address, space-separated.
_box_listening() {
  netstat -an -p tcp 2>/dev/null |
    awk '$NF == "LISTEN" { n = split($4, a, "."); printf "%s ", a[n] }'
}

# _box_reserve_port P: claim port P until this launch exits, or fail if a live
# launch holds it, this one included. A claim is a directory (mkdir is atomic)
# holding the owner's PID; one whose owner is gone is taken over, one with no
# PID yet is being made.
_box_reserve_port() {
  local dir owner
  dir="${XDG_STATE_HOME:-$HOME/.local/state}/agent-box/ports/$1"
  mkdir -p "$(dirname "$dir")"
  if ! mkdir "$dir" 2>/dev/null; then
    owner="$(cat "$dir/pid" 2>/dev/null)" || true
    [[ -n $owner ]] && ! kill -0 "$owner" 2>/dev/null || return 1
    rm -rf "$dir"
    mkdir "$dir" 2>/dev/null || return 1
  fi
  echo $$ >"$dir/pid"
  _box_at_exit "rm -rf '$dir'"
}

# The one --network flag for all of podman's forwards, or, on a Mac, socat for
# each forward once the box has an IP. Call last: the bridges add theirs late.
_box_forward_args() {
  if [[ ${BOX_CTR[0]} == podman ]]; then
    [[ -n ${BOX_PASTA_FWD[*]-} ]] || return 0
    local net=pasta: sep= p
    for p in "${BOX_PASTA_FWD[@]}"; do
      net+="$sep-T,$p"
      sep=,
    done
    BOX_RUN_ARGS+=(--network "$net")
  elif [[ -n ${BOX_MAC_FWD[*]-} ]]; then
    _box_mac_forwards "$BOX_RUN_NAME" ${BOX_RELAY_FROM:+"$BOX_RELAY_FROM"}
  fi
}

# _box_mac_forwards NAME [IP]: in the background, wait for the box NAME to show
# up in `container ls` with an IP, then serve each BOX_MAC_FWD on the gateway to
# that IP alone (socat's range=), so no other box can use them. A fenced box's
# forwards go to its proxy's relay instead, at IP, known before the box starts. A forward is up a
# moment after the box; the agent takes longer than that to start. Each socat
# writes its own PID to a file before it starts, and the exit trap reads that
# file only after killing the watcher, so one spawned as the launch ends isn't
# missed. A second in, the watcher checks each forward listens, and says so on
# the terminal if one doesn't: the box would just see its connections closed.
_box_mac_forwards() {
  local name="$1" gw pids watcher
  gw="$(_box_gateway)"
  pids="$(mktemp "${TMPDIR:-/tmp}/agent-box-fwd.XXXXXX")"
  (
    ip=${2-}
    for ((i = 0; i < ${BOX_FWD_TRIES:-1200}; i++)); do
      [[ -z $ip ]] || break
      ip="$(container ls 2>/dev/null | awk -v n="$name" \
        '$1 == n && $5 == "running" && $6 ~ /^[0-9.]+\// { sub(/\/.*/, "", $6); print $6 }')"
      [[ -z $ip ]] || break
      sleep 0.1
    done
    [[ -n $ip ]] || {
      echo "warning: $name showed no IP in \`container ls\` for 2 minutes; nothing is forwarded, so the box's connections to the host will be closed" >&2
      exit 1
    }
    for f in "${BOX_MAC_FWD[@]}"; do
      sh -c 'echo $$ >>"$0"; exec "$@"' "$pids" \
        socat "TCP-LISTEN:${f%% *},bind=$gw,reuseaddr,fork,range=$ip/32" "${f#* }" 2> >(_box_socat_to) &
    done
    sleep 1
    listening=" $(_box_listening)"
    for f in "${BOX_MAC_FWD[@]}"; do
      [[ $listening == *" ${f%% *} "* ]] ||
        echo "warning: nothing listens on $gw:${f%% *} for ${f#* }; see $(_box_socat_log)" >&2
    done
  ) &
  watcher=$!
  # Not a job of this shell any more, so killing it at exit is quiet: bash
  # would print the whole subshell as "Killed: 9" when the box exits first.
  disown "$watcher"
  _box_at_exit "kill -9 $watcher 2>/dev/null; sleep 0.1; kill -9 \$(cat '$pids') 2>/dev/null; rm -f '$pids'"
}

# Before the boxes forwarded port by port, --docker on a Mac reached the Mac at
# a localhost DNS domain: a pf rule, loaded once per boot (the stamp records
# which), that sends a fixed IP to all of Mac loopback, from every VM, until a
# reboot. One loaded this boot defeats the per-port forwards, so offer to take
# it down; without a yes, or without a terminal to ask on, stop. "c" goes
# ahead with it up. Nothing sets it up any more, so this asks once at most.
_box_old_alias_down() {
  [[ ${BOX_CTR[0]} == container ]] || return 0
  local stamp alias reply
  stamp="$(_box_alias_stamp)"
  [[ -f $stamp && "$(cat "$stamp")" == "$(_box_boot_time)" ]] || return 0
  alias="$(box_knob HOST_ALIAS host.container.internal)"
  echo "==> An older --docker set up $alias this boot: until it's taken down, any" >&2
  echo "    box can reach every Mac loopback port there. The boxes don't use it any" >&2
  echo "    more. Taking it down restarts the container system, which stops every" >&2
  echo "    running box. To do it yourself:" >&2
  echo "      sudo /sbin/pfctl -a com.apple/container -F nat && sudo container system dns delete $alias && container system stop && container system start && rm '$stamp'" >&2
  printf 'Take it down now (sudo)? [Y/n, c to continue with it up] ' >&2
  read -r reply <"${BOX_TTY:-/dev/tty}" || reply=n
  case $reply in
  "" | [yY]*)
    # The anchor holds only the alias's rdr, so flushing it is safe. dns delete
    # leaves every box offline until the container system restarts.
    local out
    out=$(sudo /sbin/pfctl -a com.apple/container -F nat 2>&1) || {
      printf '%s\n' "$out" >&2
      echo "error: could not take $alias down" >&2
      exit 1
    }
    sudo container system dns delete "$alias" >/dev/null 2>&1 || true
    echo "==> restarting the container system (stops running boxes)" >&2
    container system stop && container system start
    rm -f "$stamp"
    echo "==> $alias taken down" >&2
    ;;
  [cC]*)
    echo "==> continuing with $alias open to every box" >&2
    ;;
  *)
    echo "error: not starting with $alias open; take it down or reboot" >&2
    exit 1
    ;;
  esac
}

# Where the older --docker recorded the boot it set the pf rule up in.
_box_alias_stamp() {
  printf '%s' "${XDG_STATE_HOME:-$HOME/.local/state}/agent-box/host-alias.boot"
}

# The Mac's kernel boot time, in seconds.
_box_boot_time() {
  sysctl -n kern.boottime 2>/dev/null | sed 's/.*{ sec = \([0-9]*\).*/\1/'
}

# ------------------------------------------------------------------ exit -----
# Commands to run when the script exits (bridges, locks). One EXIT trap runs
# them all, so no caller's trap replaces another's.
BOX_AT_EXIT=()
_box_at_exit() {
  BOX_AT_EXIT+=("$1")
  trap '_box_run_at_exit' EXIT
}
# Runs every cleanup, newest first, and keeps the script's own exit status.
# Newest first so a thing is undone before what it was built on: a profile's
# .down before default's, a service before the reservation of its port. Under
# set -e a failing cleanup (a forwarder that already died) would otherwise end
# the trap early, skipping the rest, and become the status.
_box_run_at_exit() {
  local rc=$? c rev=()
  # reversed by prepending: bash 3.2 under set -u can't index an empty array
  for c in ${BOX_AT_EXIT[@]+"${BOX_AT_EXIT[@]}"}; do
    rev=("$c" ${rev[@]+"${rev[@]}"})
  done
  for c in ${rev[@]+"${rev[@]}"}; do
    eval "$c" || true
  done
  return "$rc"
}

# ---------------------------------------------------------------- bridge -----
# True when the box is a krun microVM, where a bind-mounted Unix socket is just
# a file to the guest kernel: connecting to it never reaches the host's listener.
_box_is_krun() {
  [[ ${BOX_CTR[0]} == podman && "$(box_runtime)" == krun ]]
}

# _box_bridge WHAT SOCK: serve the Unix socket SOCK on a TCP port the box can
# reach (see host access), for a VM that can't connect to the socket directly,
# and set BOX_BRIDGE_PORT. The listener lives as long as this script.
#
# Every host-side socat logs through _box_socat_to: its warnings (a refused
# connection, a peer outside range=) would otherwise land on the agent's screen.
#
# podman: a free port on host loopback, served now and forwarded by pasta. Any
# local user can connect to 127.0.0.1, which is why the range is fixed and
# small: one nft rule can keep other users off it (tools/README.md). Keep the
# two in step. It sits below Linux's ephemeral ports (32768+), so no outgoing
# connection lands there. Mac: a free port on the gateway, served to this box
# alone once it is up.
BOX_BRIDGE_PORTS=(24100 100) # first port, count

# Logs are bounded twice: each socat's share of its launch's log is capped at
# BOX_LOG_MAX bytes (so a log holds at most that times the launch's forwards),
# and a launch deletes all but the newest BOX_LOGS_KEPT. box-entry caps the
# box's own the same way (its /tmp is RAM). The writers share a log line by
# line: each prints whole lines, flushed, to a file opened for appending.
BOX_LOG_MAX=1048576
BOX_LOGS_KEPT=10

# _box_socat_to: copy stdin (a socat's stderr) to this launch's log until it
# has written BOX_LOG_MAX bytes, say so once, then drop the rest. It keeps
# reading, so the socat never blocks on a full pipe or dies of SIGPIPE.
_box_socat_to() {
  awk -v max="$BOX_LOG_MAX" '
    { n += length($0) + 1 }
    n <= max { print; fflush(); next }
    !capped { print "(log capped at " max " bytes; the rest dropped)"; fflush(); capped = 1 }
  ' >>"$(_box_socat_log)"
}

# This launch's socat log. The first call creates it and deletes the oldest
# launches' beyond BOX_LOGS_KEPT. $$ is the launch's PID in subshells too.
_box_socat_log() {
  local dir="${XDG_STATE_HOME:-$HOME/.local/state}/agent-box" log old
  log="$dir/socat-$$.log"
  if [[ ! -e $log ]]; then
    mkdir -p "$dir"
    touch "$log"
    ls -1t "$dir"/socat-*.log | tail -n +$((BOX_LOGS_KEPT + 1)) |
      while IFS= read -r old; do rm -f "$old"; done
  fi
  printf '%s' "$log"
}
_box_bridge() {
  local what="$1" sock="$2" hint="brew install socat"
  [[ ${BOX_CTR[0]} == podman ]] && hint="sudo pacman -S socat"
  command -v socat >/dev/null || {
    echo "error: $what needs socat ($hint)" >&2
    exit 1
  }
  if [[ ${BOX_CTR[0]} == podman ]]; then
    _box_free_port 127.0.0.1
    BOX_BRIDGE_PORT=$BOX_FREE_PORT
    socat "TCP-LISTEN:$BOX_BRIDGE_PORT,bind=127.0.0.1,reuseaddr,fork" "UNIX-CONNECT:$sock" 2> >(_box_socat_to) &
    # -9: SIGTERM makes socat log "exiting on signal 15" over the agent's last
    # words. disown, or bash reports the kill ("line N: PID Killed socat ...").
    _box_at_exit "kill -9 $! 2>/dev/null"
    disown $!
    BOX_PASTA_FWD+=("$BOX_BRIDGE_PORT")
  else
    _box_free_port "$(_box_gateway)"
    BOX_BRIDGE_PORT=$BOX_FREE_PORT
    BOX_MAC_FWD+=("$BOX_BRIDGE_PORT UNIX-CONNECT:$sock")
  fi
}

# ---------------------------------------------------------------- docker -----
box_docker_bridge() {
  # --docker=host: expose the host's Docker to the box. A Unix socket can't be bind-mounted
  # into a VM, so on a Mac and under krun socat serves it on a TCP port (see
  # _box_bridge). Under podman's crun the socket mounts straight in.
  #
  # NOTE: whatever the daemon can reach on the host (colima: its mount list), the
  # agent can reach through docker.
  BOX_DOCKER_ENV=()
  [[ "$(box_knob DOCKER 0)" == host ]] || return 0
  local sock

  if [[ ${BOX_CTR[0]} == podman ]]; then
    sock="$(box_knob DOCKER_SOCK)"
    if [[ -z "$sock" ]]; then
      # the user's podman API socket, socket-activated by systemd
      sock="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/podman/podman.sock"
      [[ -S "$sock" ]] || systemctl --user start podman.socket 2>/dev/null || true
    fi
    # podman's Docker API has no BuildKit; the box's docker CLI would reach for
    # buildx and fail, so pin `docker build` to the classic builder.
    [[ $(basename "$sock") == podman.sock ]] && BOX_DOCKER_ENV=(--env DOCKER_BUILDKIT=0)
    [[ -S "$sock" ]] || {
      echo "error: no Docker socket found at $sock" >&2
      echo "       systemctl --user enable --now podman.socket, or set ${BOX_ENV_PREFIX}_DOCKER_SOCK" >&2
      exit 1
    }
    if ! _box_is_krun; then
      # The image's docker CLI already defaults to unix:///var/run/docker.sock.
      # No relabel option: a socket's type is its own, and :z would replace it
      # with a file type, which is not what lets the box connect (_box_vol).
      BOX_DOCKER_ENV+=(--volume "$sock:/var/run/docker.sock")
      echo "==> docker: $sock -> /var/run/docker.sock (this session only)" >&2
      return 0
    fi
  else
    sock="$(box_knob DOCKER_SOCK)"
    if [[ -z "$sock" ]]; then
      for c in "$HOME/.colima/default/docker.sock" "$HOME/.docker/run/docker.sock" \
        "$HOME/.orbstack/run/docker.sock" /var/run/docker.sock; do
        [[ -S "$c" ]] && {
          sock="$c"
          break
        }
      done
    fi
    [[ -S "${sock:-}" ]] || {
      echo "error: no Docker socket found; set ${BOX_ENV_PREFIX}_DOCKER_SOCK" >&2
      exit 1
    }
  fi

  local addr
  _box_bridge "${BOX_ENV_PREFIX}_DOCKER" "$sock"
  addr="$(_box_forward_addr)"
  BOX_DOCKER_ENV+=(--env "DOCKER_HOST=tcp://$addr:$BOX_BRIDGE_PORT")
  echo "==> docker: $sock -> tcp://$addr:$BOX_BRIDGE_PORT (this session only)" >&2
}

# All the image's labels in one inspect, cached for the launch as key=value
# lines: a launch reads several (CA, plugins, entry, bind0) and each rootless
# inspect is a few hundred ms. The cache must be filled in the main shell --
# box_have_image and box_build_image do that -- because the readers run in
# $(...) subshells, which inherit it but cannot write it back. Reset after a
# build or removal changes the image.
BOX_IMAGE_LABELS=
_BOX_IMAGE_LABELS_SET=0
_box_labels_store() {
  BOX_IMAGE_LABELS="$(printf '%s' "$1" | python3 -c 'import json,sys
try:
    d = json.load(sys.stdin) or {}
except Exception:
    d = {}
for k, v in d.items():
    print(f"{k}={v}")' 2>/dev/null)"
  _BOX_IMAGE_LABELS_SET=1
}
# The labels of Apple's runtime's inspect output, as a JSON object: the CLI
# nests them deep in the OCI config of each platform variant
# (variants[].config.config.Labels), not at any fixed top level, so find the
# first labels object wherever it sits rather than guess a path. An empty one
# is not the answer -- an enclosing config can carry one before the config
# that holds the labels -- so keep looking past it. Reads the inspect's
# stdout; prints the labels, {} when the image has none.
_box_container_labels() {
  python3 -c 'import json,sys
def find(o):
    if isinstance(o, dict):
        for k, v in o.items():
            if k.lower() == "labels" and isinstance(v, dict) and v:
                return {str(a): str(b) for a, b in v.items()}
        for v in o.values():
            r = find(v)
            if r is not None:
                return r
    elif isinstance(o, list):
        for v in o:
            r = find(v)
            if r is not None:
                return r
    return None
try:
    d = json.load(sys.stdin)
except Exception:
    d = None
print(json.dumps(find(d) or {}))'
}

# Fills the cache from one inspect; non-zero when the inspect failed or came
# back empty, leaving the cache unset so the next reader retries instead of
# inheriting a cached "no labels".
_box_image_labels() {
  [[ $_BOX_IMAGE_LABELS_SET == 1 ]] && return 0
  local json
  if [[ ${BOX_CTR[0]} == podman ]]; then
    json="$(podman image inspect --format '{{json .Config.Labels}}' "$BOX_IMAGE" 2>/dev/null)" || return 1
  else
    json="$(container image inspect "$BOX_IMAGE" 2>/dev/null | _box_container_labels)" || return 1
  fi
  [[ -n $json ]] || return 1
  _box_labels_store "$json"
}

# A label that isn't a number -- the CA stamp. Empty when the image has none.
_box_image_text_label() {
  _box_image_labels
  local line val=
  while IFS= read -r line; do
    [[ $line == "$1="* ]] && { val="${line#"$1="}"; break; }
  done <<<"$BOX_IMAGE_LABELS"
  printf '%s' "$val"
}

# ------------------------------------------------------------------ data -----
# Service data persists where the Dockerfile additions say VOLUME: a named
# volume is mounted there, one set per profile and project. The project is the
# git worktree (each worktree its own), or $PWD outside git;
# ${BOX_ENV_PREFIX}_PROJECT names it instead. Names read like
# agentbox-data-myapp-1234567890-var-lib-postgresql.
_box_data_prefix() {
  local proj dir
  proj="$(box_knob PROJECT)"
  if [[ -z $proj ]]; then
    dir="$(git rev-parse --show-toplevel 2>/dev/null || pwd -P)"
    proj="$(basename "$dir" | tr -c 'A-Za-z0-9_.\n-' '-')-$(printf '%s' "$dir" | cksum | cut -d' ' -f1)"
  fi
  printf 'agentbox-%s-%s-' "$(box_knob PROFILE default)" "$proj"
}

# A numeric label of the image, from either runtime; 0 when it has none.
_box_image_label() {
  local val
  val="$(_box_image_text_label "$1")"
  [[ $val =~ ^[0-9]+$ ]] || val=0
  printf '%s' "$val"
}

# The image's agent-box.entry label.
_box_entry_version() { _box_image_label agent-box.entry; }

# One box per volume set: two databases on one data dir corrupt it. A lock dir
# holding this script's PID; one left by a box that died is taken over.
_box_data_lock() {
  local dir="${XDG_RUNTIME_DIR:-${TMPDIR:-/tmp}}/agentbox-locks/$1" pid
  mkdir -p "$(dirname "$dir")"
  if ! mkdir "$dir" 2>/dev/null; then
    pid="$(cat "$dir/pid" 2>/dev/null || true)"
    # Already ours: --docker's volume and the VOLUME ones share the lock.
    [[ $pid != "$$" ]] || return 0
    if [[ -n $pid ]] && kill -0 "$pid" 2>/dev/null; then
      echo "error: another box (pid $pid) is using $1-* (same profile and project)" >&2
      exit 1
    fi
    rm -rf "$dir"
    mkdir "$dir" || {
      echo "error: could not lock $1-*" >&2
      exit 1
    }
  fi
  echo $$ >"$dir/pid"
  _box_at_exit "rm -rf '$dir'"
}

_box_data_volumes() {
  local prefix p name n=0 info
  [[ -n "$(_box_volume_paths)" ]] || return 0
  info="$(_box_entry_version)"
  [[ ${info:-0} -ge 5 ]] || {
    echo "error: $BOX_IMAGE predates the box-entry persisted data needs; rerun with --build-only" >&2
    exit 1
  }
  prefix="$(_box_data_prefix)"
  _box_data_lock "${prefix%-}"
  while IFS= read -r p; do
    name="$prefix$(printf '%s' "${p#/}" | tr -c 'A-Za-z0-9_.\n-' '-')"
    # podman creates a missing volume on first use; Apple's container doesn't.
    if [[ ${BOX_CTR[0]} == container ]] && ! container volume inspect "$name" >/dev/null 2>&1; then
      container volume create "$name" >/dev/null
    fi
    BOX_RUN_ARGS+=(--volume "$(_box_vol "$name" "$p")")
    n=$((n + 1))
  done < <(_box_volume_paths)
  echo "==> data: $n volume(s), ${prefix}*" >&2
}

# ------------------------------------------------------------------ dind -----
# --docker gives the box a Docker engine of its own, the way Docker's sbx
# sandboxes do: dockerd runs in the box's VM as its root (box-dind.sh), and
# nothing the agent starts reaches the host's engine, unlike --docker=host.
# The VM is what makes that safe: the box gets every capability, and they stop
# at the VM's kernel. Under crun they would be root on this host, so --docker
# wants a VM (a Mac, or krun). Images live in a volume, one per profile and
# project like the VOLUME ones, so --clean-data deletes it too.
_box_dind_args() {
  [[ "$(box_knob DOCKER 0)" == 1 ]] || return 0
  local mode prefix name
  if [[ ${BOX_CTR[0]} == container ]]; then
    mode=nat
  elif _box_is_krun; then
    mode=tsi
  else
    echo "error: --docker runs an engine in the box's VM, and under $(box_runtime) there is none:" >&2
    echo "       its dockerd would be root on this host. --docker=host uses the host's engine." >&2
    exit 1
  fi
  [[ "$(_box_entry_version)" -ge 9 ]] || {
    echo "error: $BOX_IMAGE predates the box's own Docker engine; rerun with --build-only" >&2
    exit 1
  }
  prefix="$(_box_data_prefix)"
  _box_data_lock "${prefix%-}"
  name="${prefix}var-lib-docker"
  if [[ ${BOX_CTR[0]} == container ]] && ! container volume inspect "$name" >/dev/null 2>&1; then
    container volume create "$name" >/dev/null
  fi
  # DOCKER_CONFIG: box-dind.sh writes this launch's proxy into it, and every
  # launch has its own proxy address, so it goes in the box's own /tmp rather
  # than under /root, which all of this agent's boxes share. A `docker login`
  # lasts the session.
  BOX_RUN_ARGS+=(--cap-add ALL --volume "$(_box_vol "$name" /var/lib/docker)"
    --env "BOX_DIND=$mode"
    --env "BOX_DIND_SH=$(gzip -9nc <"$BOX_LIB_DIR/box-dind.sh" | base64 | tr -d '\n')"
    --env DOCKER_CONFIG=/tmp/docker-dind)
  echo "==> docker: the box's own dockerd, images in $name" >&2
}

# ----------------------------------------------------------------- mounts -----
# SELinux (Fedora, RHEL): a bind mount whose source keeps the user's label is
# unreadable inside the container -- container_t cannot open user_home_t -- and
# the box sees an empty directory rather than a permission error, because the
# shell's glob simply does not match. So podman needs a relabel option on every
# host path, and on every named volume too: one can end up with a single box's
# private label, which locks every later box out of it, root included. :z gives
# one shared label (a project, a home, a journal several
# containers may read); :Z claims the path exclusively, for the per-launch proxy
# directory nothing else reads. Apple's container takes neither and has no
# SELinux to want them, so both stay out of its argv.
#
# Sockets are deliberately not covered: a socket's type is its own
# (container_var_run_t for a runtime socket), and :z would relabel it to a file
# type, which is not what lets a container connect.
_box_selinux() {
  [[ ${BOX_CTR[0]} == podman ]] || return 1
  if [[ -z ${BOX_SELINUX-} ]]; then
    BOX_SELINUX=0
    # Reuses the one info call box_require_runtime made (or makes it now).
    _box_podman_security
    case "${BOX_PODMAN_SECURITY##*|}" in
    true) BOX_SELINUX=1 ;;
    "")
      # An older podman without the field: ask the kernel's own tool instead.
      if [[ "$(getenforce 2>/dev/null)" == Enforcing ]]; then BOX_SELINUX=1; fi
      ;;
    esac
  fi
  [[ $BOX_SELINUX == 1 ]]
}

# _box_vol SRC DST [MODE] [private]: one --volume argument, relabelled when the
# host enforces SELinux. MODE is ro or rw (or empty); private picks :Z, which
# is right for a directory made for this launch and deleted when it ends.
_box_vol() {
  local spec="$1:$2" opt=${3-}
  if _box_selinux; then
    if [[ ${4-} == private ]]; then opt=${opt:+$opt,}Z; else opt=${opt:+$opt,}z; fi
  fi
  printf '%s' "$spec${opt:+:$opt}"
}

# _box_confirm: after a warning, ask whether to go ahead. Anything but y, or no
# terminal to ask on (BOX_TTY stands in for one in tests), stops the launch.
_box_confirm() {
  local reply
  printf 'Continue anyway? [y/N] ' >&2
  { read -r reply <"${BOX_TTY:-/dev/tty}"; } 2>/dev/null || reply=n
  case $reply in
  [yY]*) ;;
  *)
    echo "error: stopped; nothing was started" >&2
    exit 1
    ;;
  esac
}

# The host paths the box gets read-write, from the --volume flags so far.
_box_writable_paths() {
  local i=0 spec src opts arg
  BOX_WRITABLE=()
  for arg in ${BOX_RUN_ARGS[@]+"${BOX_RUN_ARGS[@]}"}; do
    if [[ $i == 1 ]]; then
      i=0 spec=$arg src=${arg%%:*}
      # SRC:DST[:OPTS]; named volumes aren't host paths
      [[ $src == /* ]] || continue
      opts=${spec#*:}
      [[ $opts == *:* ]] && opts=${opts#*:} || opts=
      [[ ,$opts, == *,ro,* ]] || BOX_WRITABLE+=("$src")
    elif [[ $arg == --volume || $arg == -v ]]; then
      i=1
    fi
  done
}

# Running from $HOME, or above it, hands the box your whole home read-write:
# dotfiles, keys, shell startup files, the proxy config. Ask first.
_box_home_check() {
  local here home
  here="$(pwd -P)"
  home="$(cd "$HOME" 2>/dev/null && pwd -P)" || return 0
  [[ $home/ == "$here"/* || $here == / ]] || return 0
  echo "warning: the box mounts $here read-write, and that holds your home" >&2
  echo "         directory ($home): it could change your dotfiles, keys and shell" >&2
  echo "         startup files, and run commands the next time you open a shell." >&2
  echo "         Start it from a project directory instead." >&2
  _box_confirm
  # The proxy config's own warning would be this one again; it doesn't re-ask.
  BOX_HOME_CONFIRMED=1
}

# ------------------------------------------------------------------ proxy -----
_box_proxy_enabled() {
  case "$(box_knob PROXY 1)" in 0 | no) return 1 ;; esac
}

# Keep host values intact for rendering, model sync, and credential refreshers.
box_env() {
  local name="${1%%=*}" var
  for var in ${BOX_FAKE_ENV[@]+"${BOX_FAKE_ENV[@]}"}; do
    if [[ $name == "$var" ]]; then
      printf '%s=box-proxy-placeholder' "$name"
      return
    fi
  done
  printf '%s' "$1"
}

# --proxy runs box-proxy in a container of its own for this launch: the box
# sends its traffic there, the proxy adds the credentials on the way out, and
# every host its config doesn't name is refused. The box holds a placeholder,
# or nothing at all.
#
# A container on both platforms: on a Mac a host process has no address the box
# could reach, and keeping one shape is worth more than saving a container.
# What differs is only how the box gets to it -- a published loopback port under
# podman unfenced, the container's address on a shared network on a Mac, the
# fence network's when --fence is on (krun included).
#
# The config is ~/.box.<profile>.proxy.json with --proxy, or the path with
# --proxy=PATH. Secrets are rendered host-side (box-proxy render) into a
# directory mounted read-only; `{cmd:...}` becomes a file a host-side refresher
# keeps current, since the container has neither the keychain nor the cloud CLI.
# What the proxy container runs: the CA into a writable place, the fenced box's
# relay to its host ports if it has any (BOX_RELAY: gateway and ports), then
# mitmdump.
# shellcheck disable=SC2016 # $BOX_RELAY expands in the container
BOX_PROXY_SH='mkdir -p /tmp/mitm; cp /ca/*.pem /tmp/mitm/ && [ -f /tmp/mitm/mitmproxy-ca.pem ] || { echo "box-proxy: no CA bundle in /ca; not starting with a CA of its own" >&2; exit 1; }; [ -z "$BOX_RELAY" ] || python3 /etc/box-proxy/relay.py $BOX_RELAY & exec mitmdump -q --mode regular@0.0.0.0:8080 --set confdir=/tmp/mitm --set block_global=false -s /etc/box-proxy/addon.py'
PROXY_SH=$BOX_PROXY_SH

_box_proxy_start() {
  local knob cfg dir script journal_dir name image port url ip allow_desc
  BOX_FAKE_ENV=()
  # On by default: the box's network goes through the proxy unless told
  # otherwise, so a rule or the journal is a config change away rather than a
  # flag away. --no-proxy is the way out.
  knob="$(box_knob PROXY 1)"
  [[ $knob != 0 && $knob != no ]] || return 0
  BOX_SESSION="${BOX_SESSION:-$(date +%Y%m%d-%H%M)-$(basename "$PWD" | tr -c 'a-zA-Z0-9\n' '-')-$(od -An -N2 -tx1 /dev/urandom | tr -d ' \n')}"
  if [[ $knob == 1 ]]; then
    cfg="$HOME/.box.$(box_knob PROFILE default).proxy.json"
  else
    cfg=$knob
  fi
  case $cfg in '~/'*) cfg="$HOME/${cfg#\~/}" ;; esac
  [[ -f $cfg ]] || _box_proxy_no_config "$cfg"
  # A config the box can write is a way for it to run commands on the host
  # ({cmd:...}) and to open its own allow-list: say so and ask.
  local exposed w
  _box_writable_paths
  exposed="$("$BOX_LIB_DIR/box-proxy" exposure --config "$cfg" ${BOX_WRITABLE[@]+"${BOX_WRITABLE[@]}"})" || exit 1
  if [[ -n $exposed ]]; then
    echo "warning: the box could rewrite its proxy config, $cfg:" >&2
    while IFS= read -r w; do echo "           $w" >&2; done <<<"$exposed"
    echo "         Its {cmd:...} rules run on this host, and its allow-list is the" >&2
    echo "         box's whole network. Keep the config outside the project." >&2
    if [[ -n ${BOX_HOME_CONFIRMED-} ]]; then
      echo "         (going ahead: you said yes to the home directory above)" >&2
    else
      _box_confirm
    fi
  fi
  _box_ca_ensure
  local want have
  want="$(_box_ca_stamp)"
  have="$(_box_image_text_label agent-box.ca)"
  if [[ -n $have ]]; then
    # A baked-in CA (an image from before the launch mounts one): its box-entry
    # won't install the mounted certificate, so the baked one must match.
    [[ $want == "$have" ]] || {
      echo "error: --proxy: $BOX_IMAGE was built with another CA ($have); its TLS" >&2
      echo "       requests would fail. Rerun with --rebuild." >&2
      exit 1
    }
  else
    # No baked-in CA: box-entry installs the mounted one (entry 10 brought it).
    [[ $(_box_entry_version) -ge 10 ]] || {
      echo "error: --proxy: $BOX_IMAGE predates the proxy CA install at launch, so" >&2
      echo "       its TLS requests would fail. Rerun with --rebuild." >&2
      exit 1
    }
  fi
  # A failed CA install must stop a proxied box, not surface as network errors.
  BOX_RUN_ARGS+=(--env BOX_CA_REQUIRED=1)
  local metadata
  metadata="$(python3 -c 'import json,os,sys
path = sys.argv[1]
try:
    with open(path, encoding="utf-8") as f:
        c = json.load(f)
except OSError as e:
    sys.exit(f"error: --proxy: cannot read {path}: {e.strerror or e}")
except ValueError as e:
    sys.exit(f"error: --proxy: {path} is not valid JSON ({e})")
if not isinstance(c, dict):
    sys.exit(f"error: --proxy: {path} must be a JSON object")
p = (c.get("journal") or {}).get("path")
d = os.path.realpath(os.path.dirname(os.path.abspath(os.path.expanduser(p)))) if p else ""
home = os.path.realpath(os.path.expanduser("~"))
if d and os.path.commonpath([d, home]) == d:
    sys.exit("box-proxy: journal needs a dedicated directory, not home or an ancestor")
if d:
    os.makedirs(d, mode=0o700, exist_ok=True)
print(d)
a = c.get("allow")
print(a if isinstance(a, str) else ", ".join(map(str, a or [])))' "$cfg")" || exit 1
  { read -r journal_dir; read -r allow_desc; } <<<"$metadata"
  # Under $HOME, not TMPDIR: the container mounts this directory, and on macOS
  # a bind mount has to be on a path the runtime shares with its VM.
  dir="${XDG_STATE_HOME:-$HOME/.local/state}/agent-box/proxy/$BOX_SESSION"
  mkdir -p "$dir"
  # Queued before the render writes secrets into it, so a render or anything
  # after it that fails still takes them away. PROXY_PRINT keeps it for the
  # command it prints.
  [[ "$(box_knob PROXY_PRINT)" == 1 ]] || _box_at_exit "rm -rf '$dir'"
  script="$("$BOX_LIB_DIR/box-proxy" render --config "$cfg" --dir "$dir" \
    --out "$dir/proxy.json" --session "$BOX_SESSION" --subdir gen-0)" || {
    echo "error: --proxy: could not render $cfg" >&2
    exit 1
  }
  _box_timing "proxy rendered"
  local fake_env
  fake_env="$(python3 -c 'import json,sys
c = json.load(open(sys.argv[1]))
print(" ".join(sorted({name for r in c.get("rules") or [] for name in r.get("fake_env", [])})))' "$dir/proxy.json")" || exit 1
  IFS=' ' read -ra BOX_FAKE_ENV <<<"$fake_env"
  cp "$BOX_LIB_DIR/box-proxy-addon.py" "$dir/addon.py"
  name="$BOX_NAME_PREFIX-proxy-$$"
  # The watcher runs the credential refresher and follows edits to the config:
  # each save is validated, rendered into a new generation and the proxy told
  # to reread it (SIGHUP). What it did, or why it refused, goes to its log.
  # Inherited descriptors closed: a long-lived process has no business holding
  # anyone's pipe open (bats waits on fd 3).
  # It refuses an edit that puts the config where the box can write -- unless
  # you already said yes to that at launch.
  local watcher watch_args=()
  if [[ -z $exposed ]]; then
    for w in ${BOX_WRITABLE[@]+"${BOX_WRITABLE[@]}"}; do watch_args+=(--writable "$w"); done
  fi
  "$BOX_LIB_DIR/box-proxy" watch --config "$cfg" --dir "$dir" \
    --session "$BOX_SESSION" --refresh "$script" --journal-dir "$journal_dir" \
    ${watch_args[@]+"${watch_args[@]}"} \
    --container "$name" -- "${BOX_CTR[@]}" </dev/null >>"$dir/watch.log" 2>&1 \
    3>&- 4>&- 5>&- 6>&- 7>&- 8>&- 9>&- &
  watcher=$!
  _box_at_exit "kill $watcher 2>/dev/null"
  echo "==> proxy: edits to $cfg apply live; log in $dir/watch.log" >&2
  _box_at_exit "${BOX_CTR[*]} rm -f '$name' >/dev/null 2>&1"
  image="$(box_knob PROXY_IMAGE docker.io/mitmproxy/mitmproxy:12.3.1)"
  local mitm="${BOX_PROXY_CONFDIR:-${XDG_CONFIG_HOME:-$HOME/.config}/agent-box/mitm}"
  mkdir -p "$mitm"
  # A copy, not the confdir itself: mitmproxy may write to it, and the image's
  # trust is built around the certificate, which must not change under it.
  cp -R "$mitm" "$dir/mitm"
  # No --rm: if the proxy dies, its log is the only evidence, and --rm takes
  # the log with it. The exit trap removes it.
  local args=(-d --name "$name"
    -e BOX_PROXY_CONFIG=/etc/box-proxy/proxy.json
    -v "$(_box_vol "$dir" /etc/box-proxy ro private)"
    -v "$(_box_vol "$dir/mitm" /ca ro private)")
  [[ -z $journal_dir ]] || args+=(-v "$(_box_vol "$journal_dir" /var/journal)")

  if [[ -n ${BOX_FENCE_NET-} ]]; then
    # Apple takes the gateway and DNS from the first network: default first.
    # Only the proxy joins both networks; the box stays on the internal one.
    args+=(--network "$(_box_default_net)" --network "$BOX_FENCE_NET")
    # The host ports' forwards are picked now, as the relay needs them at start.
    if [[ -n ${BOX_HOST_PORTS[*]-} ]]; then
      _box_host_port_map
      cp "$BOX_LIB_DIR/box-proxy-relay.py" "$dir/relay.py"
      # The relay's first argument only has to be reached the outbound way:
      # the Mac's gateway, which it dials; under podman any outside address
      # (TEST-NET-1, never dialed), as the fence network has no default route.
      if [[ ${BOX_CTR[0]} == podman ]]; then
        args+=(-e "BOX_RELAY=192.0.2.1 ${BOX_RELAY_SPECS[*]}" -v "$(_box_vol "$BOX_RELAY_SOCKS" /run/box-relay rw private)")
        # SELinux denies container_t connecting to a socket an unconfined
        # process listens on, which the host's socat is, and no label on the
        # file changes that. So the proxy drops its label; the box keeps its.
        if _box_selinux; then args+=(--security-opt label=disable); fi
      else
        args+=(-e "BOX_RELAY=$(_box_gateway) ${BOX_RELAY_SPECS[*]}")
      fi
    fi
  elif [[ ${BOX_CTR[0]} == podman ]]; then
    # Unfenced: the box's pasta network reaches the host's loopback, so the
    # proxy is published there -- the same door --host-port uses, though not
    # one of your --host-port ports.
    _box_free_port 127.0.0.1
    port=$BOX_FREE_PORT
    BOX_PASTA_FWD+=("$port")
    args+=(--network podman -p "127.0.0.1:$port:8080")
  else
    # A Mac: containers on the default network cannot reach each other, and a
    # published port is only forwarded to loopback (no host socket the box
    # could dial). A network of their own is the one path both join, so the
    # launch gets one -- the fence's when fenced, its own otherwise.
    # Unfenced: one plain network provides both peer access and a route out.
    BOX_PROXY_NET="$BOX_NAME_PREFIX-net-$$"
    "${BOX_CTR[@]}" network create "$BOX_PROXY_NET" >/dev/null || {
      echo "error: --proxy: could not create network $BOX_PROXY_NET" >&2
      exit 1
    }
    _box_at_exit "${BOX_CTR[*]} network delete '$BOX_PROXY_NET' >/dev/null 2>&1"
    BOX_RUN_ARGS+=(--network "$BOX_PROXY_NET")
    args+=(--network "$BOX_PROXY_NET")
  fi

  if [[ "$(box_knob PROXY_PRINT)" == 1 ]]; then
    # The exact command, to run by hand with -d removed so it stays in the
    # foreground. The directory it mounts is left in place for it.
    printf '# its files are in %s\n' "$dir" >&2
    printf '%s ' "${BOX_CTR[@]}" run "${args[@]}" "$image" sh -c "$PROXY_SH" >&2
    printf '\n' >&2
    exit 1
  fi
  echo "==> proxy: starting $name" >&2
  # `mitmdump` by name: the image's entrypoint execs whatever it is given, so a
  # dash-first argument becomes an option to exec itself. The CA is copied out
  # of its read-only mount into /tmp first, because mitmproxy writes its cert
  # store into confdir and a bind mount is not writable from inside.
  "${BOX_CTR[@]}" run "${args[@]}" "$image" sh -c "$PROXY_SH" >&2 || {
    echo "error: --proxy: the proxy container did not start" >&2
    _box_proxy_here "$name"
    exit 1
  }
  _box_timing "proxy started"

  if [[ -n ${BOX_FENCE_NET-} ]]; then
    # Fenced: the box is only on the fence network, so it needs the proxy's
    # address there, and the host cannot dial it either.
    ip="$(_box_container_ip "$name" "$BOX_FENCE_NET")" || ip=
    [[ -n $ip ]] || _box_proxy_no_address "$name" "$BOX_FENCE_NET"
    url="http://$ip:8080"
    echo "==> proxy: $url (the box's address for it)" >&2
    if [[ -n ${BOX_HOST_MAP[*]-} ]]; then
      # The box dials the relay here. On a Mac the host serves the forwards to
      # the proxy's outbound address alone.
      BOX_RELAY_IP=$ip
      if [[ ${BOX_CTR[0]} == container ]]; then
        BOX_RELAY_FROM="$(_box_container_ip "$name" "$(_box_default_net)")" || BOX_RELAY_FROM=
        [[ -n $BOX_RELAY_FROM ]] || _box_proxy_no_address "$name" "$(_box_default_net)"
      fi
    fi
  elif [[ ${BOX_CTR[0]} == container ]]; then
    ip="$(_box_container_ip "$name" "$BOX_PROXY_NET")" || ip=
    [[ -n $ip ]] || _box_proxy_no_address "$name" "$BOX_PROXY_NET"
    url="http://$ip:8080"
    echo "==> proxy: $url (the box's address for it on $BOX_PROXY_NET)" >&2
    BOX_RUN_ARGS+=(--env "BOX_SESSION=$BOX_SESSION" \
      --env "HTTPS_PROXY=$url" --env "HTTP_PROXY=$url" \
      --env "https_proxy=$url" --env "http_proxy=$url" \
      --env "NO_PROXY=127.0.0.1,localhost,169.254.1.3,$(_box_gateway)")
    return 0
  else
    url="http://127.0.0.1:$port"
    echo "==> proxy: $url (published here, port $port)" >&2
  fi
  # The session went to the addon through the config render, not the env: the
  # container's environment would be one more place it could be read from.
  BOX_RUN_ARGS+=(--env "BOX_SESSION=$BOX_SESSION"
    --env "HTTPS_PROXY=$url"
    --env "HTTP_PROXY=$url"
    --env "https_proxy=$url"
    --env "http_proxy=$url"
    --env "NO_PROXY=127.0.0.1,localhost,169.254.1.3,$(_box_gateway)")
  echo "==> proxy: $url, $cfg (allow: ${allow_desc:-none}, session $BOX_SESSION)" >&2
  _box_timing "proxy ready"
  # Fenced: the address is the container's, and neither the host nor anything
  # else outside that network can dial it, so there is nothing to probe.
  [[ -n ${BOX_FENCE_NET-} ]] && return 0
  # Unfenced podman: the box boots for a second or more before its first request,
  # and mitmdump needs a moment to listen. Start the box now and confirm the
  # proxy comes up in the background, the way a fenced launch already does.
  _box_proxy_watch "$name" 127.0.0.1 "$port"
}

# _box_proxy_watch NAME HOST PORT: confirm a published proxy comes up, off the
# launch's critical path. The box is already starting and needs longer to boot
# than mitmdump needs to listen, so this only reports a proxy that never answers
# (or whose container died): it prints its log and stops the box, the way the old
# synchronous probe did, just after the box started rather than before.
_box_proxy_watch() {
  local name=$1 host=$2 port=$3 watcher
  # With a timeout: bash's /dev/tcp has none, so a dial that gets no answer
  # looks exactly like a hang. python3 is already needed by box-proxy.
  local probe='import socket, sys
try:
    socket.create_connection((sys.argv[1], int(sys.argv[2])), 1).close()
except OSError:
    sys.exit(1)'
  (
    for ((i = 0; i < 60; i++)); do
      python3 -c "$probe" "$host" "$port" 2>/dev/null && exit 0
      # Only a container that exited for good will never answer; don't wait
      # out the full 12s for it. Anything else means keep waiting: `podman
      # run -d` can return before the state turns running (a krun VM is still
      # booting), and an inspect can fail transiently while the box starts
      # beside this watcher -- breaking there would tear down a healthy box.
      if [[ ${BOX_CTR[0]} == podman ]]; then
        status="$(podman inspect --format '{{.State.Status}}' "$name" 2>/dev/null)" || status=
        case $status in
        exited | stopped | aborted | completed) break ;;
        esac
      fi
      sleep 0.2
    done
    echo "error: --proxy: nothing answered on ${host}:${port}" >&2
    _box_proxy_here "$name"
    # The box may not exist yet: this watcher starts before box_run creates it.
    # Keep trying until it can be stopped, or the launch itself has failed.
    for ((i = 0; i < 30; i++)); do
      "${BOX_CTR[@]}" rm -f "$BOX_RUN_NAME" >/dev/null 2>&1 && break
      sleep 0.5
    done
  ) </dev/null &
  watcher=$!
  disown "$watcher" 2>/dev/null
  _box_at_exit "kill $watcher 2>/dev/null"
}

# What to say when there is no config: the file, and a small one that would
# work. A blank error leaves you reading the source to find the schema.
_box_proxy_no_config() {
  cat >&2 <<EOF
error: --proxy: no config at $1

  An example. Put it there, or pass another file with --proxy=PATH:

  {
    "allow": ["api.github.com", "*.googleapis.com"],
    "rules": [
      {"host": "api.github.com", "header": "authorization",
       "with": "Bearer {cmd:box-gh-token get}", "fake_env": ["GH_TOKEN"]},
      {"host": "bigquery.googleapis.com", "header": "authorization",
       "with": "Bearer {cmd:gcloud auth print-access-token}", "ttl": 600,
       "fake_env": ["BQ_TOKEN", "CLOUDSDK_AUTH_ACCESS_TOKEN"]}
    ],
    "journal": {"path": "~/.local/state/agent-box/calls.jsonl",
                "calls": ["llm.example.com"]}
  }

  allow:  a list of hosts, "all" (the box's normal network) or "none".
  with:   {env:NAME} reads a host variable; {cmd:...} refreshes on the host.
  fake_env: client variable names to replace with placeholders; [] for none.
  replace: swap this text in the header instead of setting it whole.
  journal: one JSON line per tool call, for reading a session afterwards.

  Or start the box without one: --no-proxy.

  tools/README.md explains the rest.
EOF
  exit 1
}

# What the container itself says, before the exit trap removes it. "No address"
# alone says nothing: the container may be dead with a one-line reason in a log
# that the trap takes away with the launch.
_box_proxy_here() {
  local name=$1 status
  if [[ ${BOX_CTR[0]} == podman ]]; then
    status="$(podman inspect --format '{{.State.Status}} (exit {{.State.ExitCode}})' "$name" 2>/dev/null)" || status=
    [[ -z $status ]] || echo "       the container is $status" >&2
  fi
  # stderr of the logs call itself is podman saying the container is gone, which
  # the caller has just said; the container's own output is what is wanted.
  "${BOX_CTR[@]}" logs "$name" 2>/dev/null | tail -n 40 | sed 's/^/       | /' >&2
}

# No address means the container never came up (its log says why), not that the
# network is slow: dialing an empty host is what made this look like a hang.
_box_proxy_no_address() {
  echo "error: --proxy: $1 has no address on network $2" >&2
  _box_proxy_here "$1"
  echo "       (the container and its files go when this launch exits; rerun with" >&2
  echo "       ${BOX_ENV_PREFIX}_PROXY_PRINT=1 to keep them and see the command)" >&2
  exit 1
}

# The runtime's default network name, and a container's address on one.
_box_default_net() {
  [[ ${BOX_CTR[0]} == podman ]] && echo podman || echo default
}

_box_container_ip() {
  local name="$1" net="$2" i ip=
  for ((i = 0; i < ${BOX_IP_TRIES:-50}; i++)); do
    if [[ ${BOX_CTR[0]} == podman ]]; then
      ip="$(podman inspect --format "{{(index .NetworkSettings.Networks \"$net\").IPAddress}}" \
        "$name" 2>/dev/null)"
    else
      ip="$("${BOX_CTR[@]}" inspect "$name" 2>/dev/null | python3 -c '
import json, sys
net = sys.argv[1]
try:
    d = json.load(sys.stdin)[0]
except Exception:
    sys.exit()
nets = d.get("status", {}).get("networks") or []
for n in nets:
    if n.get("network") == net and n.get("ipv4Address"):
        print(n["ipv4Address"].split("/")[0]); break
' "$net")"
    fi
    [[ -n $ip ]] && { echo "$ip"; return 0; }
    sleep 0.1
  done
  return 1
}

# ------------------------------------------------------------------ fence -----
# --fence cuts the box off at the network, the way the egress branch does: it
# goes on its own --internal podman network, which has no route out, and the
# only thing on it is the host, at the network's gateway. The proxy listens
# there, so everything the box fetches goes through it or nowhere. That is what
# makes `"allow": "none"` mean offline rather than "the polite tools stay in".
#
# Nothing that would open another way out, except the host ports you name,
# which the proxy relays. krun fences too: libkrun hands the guest's sockets to
# the VMM, which opens them in the container's network namespace, so the VM is
# on the fence network like any container. Not WSL2 yet.
_box_fence_start() {
  # Fence by default whenever the proxy is on; only an explicit opt-out skips it.
  # Anything else is refused rather than read as off: a typo must not quietly
  # open the network.
  case "$(box_knob FENCE)" in
  "") _box_proxy_enabled || return 0 ;;
  1) ;;
  0) return 0 ;;
  *)
    echo "error: ${BOX_ENV_PREFIX}_FENCE='$(box_knob FENCE)': use 1 to force the fence, 0 for --no-fence" >&2
    exit 1
    ;;
  esac
  # A fence is a fence around the proxy, so it brings one: --proxy=PATH picks
  # the config, and on its own --fence means ~/.box.<profile>.proxy.json. A
  # box fenced without a proxy would have no network at all.
  case "$(box_knob PROXY)" in
  "") printf -v "${BOX_ENV_PREFIX}_PROXY" '%s' 1 ;;
  0 | no)
    echo "error: --fence needs a proxy; drop --no-proxy (or the PROXY=0/no knob)" >&2
    exit 1
    ;;
  esac
  if [[ ${BOX_CTR[0]} == podman ]]; then
    ! _box_is_wsl || {
      echo "error: --fence is not wired up for WSL2; --no-fence opts out of enforcement" >&2
      exit 1
    }
  elif [[ ${BOX_CTR[0]} != container ]]; then
    echo "error: --fence needs podman or Apple's container" >&2
    exit 1
  fi
  local knob val flag
  # A host port is one you named, so it may cross: the proxy relays it
  # (_box_host_port_map). ssh, the host's docker and egress would open
  # everything. The box's own engine (DOCKER=1) is fine: its containers leave
  # through the box's network, so the fence holds them too.
  for knob in SSH DOCKER EGRESS; do
    val="$(box_knob "$knob" 0)"
    [[ $val == 0 || ($knob == DOCKER && $val == 1) ]] && continue
    flag="--$(tr 'A-Z_' 'a-z-' <<<"$knob")"
    [[ $knob != DOCKER ]] || flag=--docker=host
    echo "error: --fence leaves no way out; drop $flag" >&2
    exit 1
  done
  BOX_FENCE_NET="$BOX_NAME_PREFIX-net-$$"
  if [[ ${BOX_CTR[0]} == podman ]]; then
    # No DNS: the box dials the proxy by address, and a network with DNS
    # becomes the proxy's only resolver, which on an internal network can't
    # resolve anything outside. Without it the proxy keeps the host's.
    podman network create --internal --disable-dns "$BOX_FENCE_NET" >/dev/null
    _box_at_exit "podman network rm -f '$BOX_FENCE_NET' >/dev/null 2>&1"
  else
    # Apple's container has the same primitive (macOS 26): host-only, no route.
    "${BOX_CTR[@]}" network create --internal "$BOX_FENCE_NET" >/dev/null || {
      echo "error: --fence: could not create network $BOX_FENCE_NET" >&2
      exit 1
    }
    _box_at_exit "${BOX_CTR[*]} network delete '$BOX_FENCE_NET' >/dev/null 2>&1"
  fi
  BOX_RUN_ARGS+=(--network "$BOX_FENCE_NET")
  echo "==> fence: $BOX_FENCE_NET (internal); only the proxy is on it too" >&2
  _box_timing "fence created"
}

# ------------------------------------------------------------------- gpu -----
# --gpu hands the box the host's AMD GPUs for ROCm: /dev/kfd plus every node in
# /dev/dri. --gpu=renderD129[,renderD130] passes only those render nodes; KFD
# shows ROCm just the GPUs whose render node the box can open, so that keeps a
# card the pool is serving from out of reach. Linux podman only, under crun:
# the agent shares the host kernel and talks to amdgpu.
_box_gpu_args() {
  local gpu node
  gpu="$(box_knob GPU)"
  [[ -n $gpu ]] || return 0
  [[ ${BOX_CTR[0]} == podman ]] && ! _box_is_wsl || {
    echo "error: --gpu needs Linux with podman (not a Mac or WSL2)" >&2
    exit 1
  }
  [[ "$(box_runtime)" != krun ]] || {
    echo "error: --gpu can't run under krun, whose VM has no /dev/kfd; unset ${BOX_ENV_PREFIX}_RUNTIME" >&2
    exit 1
  }
  BOX_RUN_ARGS+=(--device /dev/kfd --group-add keep-groups)
  if [[ $gpu == all || $gpu == 1 ]]; then
    BOX_RUN_ARGS+=(--device /dev/dri)
    echo "==> gpu: /dev/kfd and all of /dev/dri (crun, no VM)" >&2
    return 0
  fi
  for node in ${gpu//,/ }; do
    node="${node#/dev/dri/}"
    [[ $node =~ ^renderD[0-9]+$ && -e "$BOX_DRI_DIR/$node" ]] || {
      echo "error: --gpu=$gpu: $node isn't a render node in $BOX_DRI_DIR" >&2
      exit 1
    }
    BOX_RUN_ARGS+=(--device "/dev/dri/$node")
  done
  echo "==> gpu: /dev/kfd and $gpu (crun, no VM)" >&2
}
BOX_DRI_DIR="${BOX_DRI_DIR:-/dev/dri}" # the tests point it at a fake one

# --cpus and --memory from the CPUS and MEMORY knobs (default 4 / 4G). `max`
# leaves that limit off, which only a plain container can do: a VM (krun, a
# Mac) needs a size to boot with. With no memory limit the box goes first when
# the host runs out, rather than whatever else is running there.
_box_size_args() {
  local cpus mem
  cpus="$(box_knob CPUS 4)"
  mem="$(box_knob MEMORY 4G)"
  if [[ $cpus == max || $mem == max ]] &&
    { [[ ${BOX_CTR[0]} != podman ]] || _box_is_krun; }; then
    echo "error: ${BOX_ENV_PREFIX}_CPUS/MEMORY=max needs a plain container (crun, or --gpu); a VM needs a size" >&2
    exit 1
  fi
  [[ $cpus == max ]] || BOX_RUN_ARGS+=(--cpus "$cpus")
  if [[ $mem == max ]]; then
    BOX_RUN_ARGS+=(--oom-score-adj 1000)
  else
    BOX_RUN_ARGS+=(--memory "$mem")
  fi
}

# ------------------------------------------------------------- run flags -----
_box_git_env() {
  # The box never sees the host's ~/.gitconfig; pass the git identity (if the
  # host has one) so the agent's commits are authored by you.
  BOX_GIT_ENV=()
  local name email
  if name=$(git config user.name 2>/dev/null) && email=$(git config user.email 2>/dev/null) &&
    [[ -n $name && -n $email ]]; then
    BOX_GIT_ENV=(--env "GIT_AUTHOR_NAME=$name" --env "GIT_AUTHOR_EMAIL=$email"
      --env "GIT_COMMITTER_NAME=$name" --env "GIT_COMMITTER_EMAIL=$email")
  fi
}

# The repo's GitHub token, from the host keychain (`box-gh-token set`, which
# sits next to this lib). Nothing is written into the repo or ~/.box.*.
_box_gh_token() { "$BOX_LIB_DIR/box-gh-token" get; }

_box_gh_env() {
  # Select a host token; the final env pass masks it if fake_env declares it.
  # box-gh-token keys by the main worktree; --gh=host uses `gh auth token`.
  # Unmasked tokens are passed by name to keep them out of the process list.
  BOX_GH_ENV=()
  if [[ "$(box_knob GH)" == host ]]; then
    if GH_TOKEN=$(gh auth token 2>/dev/null) && [[ -n $GH_TOKEN ]]; then
      export GH_TOKEN
      BOX_GH_ENV=(--env GH_TOKEN)
      echo "==> gh: selected the host's token (every repo it can reach)" >&2
      return 0
    fi
    echo "error: --gh=host: no gh token on the host (run \`gh auth login\`)" >&2
    exit 1
  fi
  [[ "$(box_knob GH)" == 1 ]] || return 0
  if GH_TOKEN=$(_box_gh_token) && [[ -n $GH_TOKEN ]]; then
    export GH_TOKEN
    BOX_GH_ENV=(--env GH_TOKEN)
    echo "==> gh: selected the repo's token" >&2
  else
    echo "error: --gh: no token passed" >&2
    exit 1
  fi
}

# _box_profile: read ~/.box.default.env if it exists, then the profile the
# script's flag set in *_BOX_PROFILE (which must exist) on top of it. Each is
# shell lines, e.g. `export SOME_VAR=SOME_VAL`; variables go into the box by
# name, except proxied credentials, which get placeholders. Profiles live
# outside BOX_HOME, which the box mounts read-write as /root: there the agent
# could read every profile and plant lines this host then evals.
#
# A profile can also bring a host side, e.g. a proxy holding a password the box
# shouldn't see, one per launch so no two boxes share it:
#   BOX_LAUNCH_PORT=VAR[,VAR...]  a line in the .env: each VAR gets a free host
#                  port, reserved for this launch, forwarded to this box alone
#                  and passed into it. Later lines can use $VAR.
#   ~/.box.NAME.up    runs in bash on the host before the box starts, with the
#                  profile's variables set; the launch stops if it fails.
#   ~/.box.NAME.down  runs when the launch exits, even if .up failed partway.
# Both get BOX_HOOK_DIR, a private directory for this launch (a generated
# config, a pid file), deleted after .down.
_box_profile_env() { printf '%s' "$HOME/.box.$1.env"; }
_box_profile_hook() { printf '%s' "$HOME/.box.$1.$2"; }

# _box_profile_exists NAME: any of a profile's files is there.
_box_profile_exists() {
  [[ -f "$(_box_profile_env "$1")" || -f "$(_box_profile_hook "$1" up)" ||
    -f "$(_box_profile_hook "$1" down)" ]]
}

_box_profile() {
  local name
  BOX_PROFILE_ENV=()
  _box_profile_legacy default
  [[ -f "$(_box_profile_env default)" ]] && _box_profile_load default
  _box_profile_hooks default
  name="$(box_knob PROFILE "")"
  [[ -n $name && $name != default ]] || return 0
  _box_profile_legacy "$name"
  _box_profile_exists "$name" || {
    echo "error: profile '$name' not found: $(_box_profile_env "$name")" >&2
    exit 1
  }
  [[ -f "$(_box_profile_env "$name")" ]] && _box_profile_load "$name"
  _box_profile_hooks "$name"
}

# _box_profile_hooks NAME: queue ~/.box.NAME.down for the exit, then run
# ~/.box.NAME.up. Their output goes to stderr, with the launch's own messages.
_box_profile_hooks() {
  local name="$1" up down dir
  up="$(_box_profile_hook "$name" up)"
  down="$(_box_profile_hook "$name" down)"
  [[ -f $up || -f $down ]] || return 0
  # macOS's TMPDIR ends in a slash
  dir="${TMPDIR:-/tmp}"
  dir="$(mktemp -d "${dir%/}/agent-box-hook.XXXXXX")"
  # Queued before .up runs, so a .up that fails halfway is still cleaned up
  # after; the dir first, as the exit runs them newest first and .down needs it.
  _box_at_exit "rm -rf '$dir'"
  if [[ -f $down ]]; then
    _box_at_exit "echo '==> profile $name: running $down' >&2; BOX_HOOK_DIR='$dir' bash '$down' >&2 || echo 'warning: profile $name: $down failed' >&2"
  fi
  [[ -f $up ]] || return 0
  echo "==> profile $name: running $up" >&2
  BOX_HOOK_DIR="$dir" bash "$up" >&2 || {
    echo "error: profile $name: $up failed" >&2
    exit 1
  }
}

# _box_launch_ports LIST: give each variable named in LIST (comma-separated) a
# free host port of its own, forwarded and passed into the box.
_box_launch_ports() {
  local name="$1" list="$2" var vars
  [[ -n $list ]] || {
    echo "error: profile $name: BOX_LAUNCH_PORT is empty; name a variable, e.g. BOX_LAUNCH_PORT=PGPORT" >&2
    exit 1
  }
  IFS=, read -ra vars <<<"$list"
  for var in ${vars[@]+"${vars[@]}"}; do
    [[ $var =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || {
      echo "error: profile $name: BOX_LAUNCH_PORT '$list': not a variable name" >&2
      exit 1
    }
    _box_free_port 127.0.0.1
    export "$var=$BOX_FREE_PORT"
    _box_ports "$BOX_FREE_PORT"
    BOX_PROFILE_ENV+=(--env "$var")
    echo "==> profile $name: $var=$BOX_FREE_PORT, for this launch" >&2
  done
}

# Profiles used to sit in BOX_HOME. Refuse to run while one still does, so it
# doesn't stay readable (and writable) from inside the box.
_box_profile_legacy() {
  local old="$BOX_HOME/.env.$1"
  [[ -f $old ]] || return 0
  echo "error: profiles moved out of the box home; run" >&2
  echo "  mv '$old' '$(_box_profile_env "$1")'" >&2
  echo "(or delete it, if that file already has its contents)" >&2
  exit 1
}

_box_profile_load() {
  local name="$1" line n=0
  while IFS= read -r line || [[ -n $line ]]; do
    line="${line#export }"
    [[ $line =~ ^([A-Za-z_][A-Za-z0-9_]*)= ]] || continue
    if [[ ${BASH_REMATCH[1]} == BOX_LAUNCH_PORT ]]; then
      eval "$line"
      _box_launch_ports "$name" "$BOX_LAUNCH_PORT"
      unset BOX_LAUNCH_PORT
      continue
    fi
    # export, not just assign: --env NAME inherits from the environment, so a
    # bare shell variable would pass nothing.
    eval "export $line"
    BOX_PROFILE_ENV+=(--env "${BASH_REMATCH[1]}")
    n=$((n + 1))
  done <"$(_box_profile_env "$name")"
  echo "==> profile $name: $n var(s) passed" >&2
}

# podman only: box_runtime picks the OCI runtime for `run` (not for `build`,
# whose RUN steps don't need a VM each). krun sizes its VM from
# annotations rather than from --cpus/--memory, so pass those along too.
_box_runtime_args() {
  local rt mem
  rt="$(box_runtime)"
  [[ -n $rt ]] || return 0
  [[ ${BOX_CTR[0]} == podman ]] || {
    echo "==> ${BOX_ENV_PREFIX}_RUNTIME is podman-only; ignored here" >&2
    return 0
  }
  BOX_RUN_ARGS+=(--runtime "$rt")
  [[ $rt == krun ]] || return 0
  mem="$(box_knob MEMORY 4G)"
  case "$mem" in
  *[gG] | *[gG][bB]) mem=$((${mem%%[gG]*} * 1024)) ;;
  *[mM] | *[mM][bB]) mem=${mem%%[mM]*} ;;
  *)
    echo "error: ${BOX_ENV_PREFIX}_MEMORY=$mem: krun wants it in M or G" >&2
    exit 1
    ;;
  esac
  BOX_RUN_ARGS+=(--annotation "krun.cpus=$(box_knob CPUS 4)"
    --annotation "krun.ram_mib=$mem")
  echo "==> runtime: krun (${mem} MiB, $(box_knob CPUS 4) vCPUs)" >&2
  # A listener on port 0 is unreachable under krun (box-bind0.c), which stops
  # opencode's TUI from reaching its own server. Not fatal without it: most
  # agents never bind port 0.
  if [[ -n "$(_box_image_text_label agent-box.bind0)" ]]; then
    BOX_RUN_ARGS+=(--env "LD_PRELOAD=$BOX_BIND0_SO")
  else
    echo "==> krun: $BOX_IMAGE predates the port-0 fix; --rebuild if a listener is unreachable" >&2
  fi
}

# A linked worktree's (or submodule's) .git is a file pointing into the main
# repo's .git, outside $PWD, so git in the box can't find its objects. Mount
# that dir at its own path too. Read-write: commits, refs and the index live
# there.
#
# $PWD may also be a multi-repo workspace (each direct subdir a worktree), e.g.
# wt adds with -g; then every repo's .git is mounted, not just one.
_box_git_dir_volume() {
  local here d common c mode= dirs=() commons=()
  [[ $(box_knob RO 0) == 1 ]] && mode=ro
  here="$(pwd -P)"
  if git rev-parse --git-dir >/dev/null 2>&1; then
    dirs=("$here")
  else
    for d in "$here"/*/; do
      [[ -e "$d/.git" ]] && dirs+=("${d%/}")
    done
  fi
  [[ ${#dirs[@]} -gt 0 ]] || return 0
  for d in "${dirs[@]}"; do
    common="$(git -C "$d" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" || continue
    [[ $common == "$here" || $common == "$here"/* ]] && continue
    for c in ${commons[@]+"${commons[@]}"}; do
      [[ $c == "$common" ]] && continue 2
    done
    commons+=("$common")
    BOX_RUN_ARGS+=(--volume "$(_box_vol "$common" "$common" "$mode")")
    echo "==> git: $common (outside \$PWD)" >&2
  done
}

# Fills BOX_RUN_ARGS with the flags every box passes: the project mounted at its
# own Mac path (so bind-mount paths the agent hands to docker mean the same
# thing to the Mac's daemon), BOX_HOME as the box's whole /root, VM sizing, the
# docker bridge, git identity, gh token, the ssh-agent and the profile's vars.
# Call box_docker_bridge first. The per-agent --env flags stay in the calling
# script.
box_run_args() {
  # Decide the SELinux question once here: _box_vol runs in a subshell for each
  # mount, so a cache it filled there would not be seen by the next one.
  _box_selinux || :
  _box_git_env
  _box_gh_env
  _box_profile

  _box_home_check
  mkdir -p "$BOX_HOME"
  local pwd_mode=
  [[ $(box_knob RO 0) == 1 ]] && pwd_mode=ro
  # trailing '-' so GNU tr doesn't read "_.-\n" as a (reversed) range
  BOX_RUN_NAME="$BOX_NAME_PREFIX-$(basename "$PWD" | tr -c 'a-zA-Z0-9_.\n-' '-')-$$"
  BOX_RUN_ARGS=(
    -i --rm
    --name "$BOX_RUN_NAME"
    --volume "$(_box_vol "$PWD" "$PWD" "$pwd_mode")"
    --workdir "$PWD"
    --volume "$(_box_vol "$BOX_HOME" /root)"
    --tmpfs /tmp
    # mise refuses to read a project's mise.toml until it's trusted, and would
    # sit on a prompt no agent can answer. The box only ever sees $PWD.
    --env "MISE_TRUSTED_CONFIG_PATHS=$PWD"
    --env MISE_YES=1
    # Quiet common base tools (gh, npm) and CLIs that honor DO_NOT_TRACK.
    --env GH_NO_UPDATE_NOTIFIER=1
    --env GH_NO_EXTENSION_UPDATE_NOTIFIER=1
    --env NPM_CONFIG_UPDATE_NOTIFIER=false
    --env DO_NOT_TRACK=1
  )
  # The proxy CA travels with the launch, not in the image: a directory holding
  # just the certificate (never the key), mounted read-only for box-entry to
  # install. requests and httpx carry certifi's own bundle, and Node its own
  # roots; both honour these, and so does nothing that already reads the system
  # store. Only for a proxied launch: --no-proxy needs no CA, and gets none.
  if _box_proxy_enabled; then
    _box_ca_ensure
    local ca_dir
    mkdir -p "${XDG_STATE_HOME:-$HOME/.local/state}/agent-box"
    ca_dir="$(mktemp -d "${XDG_STATE_HOME:-$HOME/.local/state}/agent-box/ca.XXXXXX")"
    cp "$(_box_ca_cert)" "$ca_dir/box-proxy.crt"
    _box_at_exit "rm -rf '$ca_dir'"
    BOX_RUN_ARGS+=(
      --volume "$(_box_vol "$ca_dir" /run/box-ca ro private)"
      --env "REQUESTS_CA_BUNDLE=/etc/ssl/certs/ca-certificates.crt"
      --env "NODE_EXTRA_CA_CERTS=/etc/ssl/certs/ca-certificates.crt"
    )
  fi
  _box_size_args
  # A terminal only when there is one: `claude-box --shell -c ...` then also
  # works from a pipe or CI, where -t is refused.
  [[ -t 0 && -t 1 ]] && BOX_RUN_ARGS+=(-t)
  # The VM does not inherit the host terminal. Agents then think they are on a
  # dumb tty (Gemini warns "256-color support not detected"). Escape codes are
  # rendered by the host, so advertise a 256-color/truecolor terminal.
  local term="${TERM:-xterm-256color}"
  [[ $term == *256color* || $term == *direct* ]] || term=xterm-256color
  BOX_RUN_ARGS+=(--env "TERM=$term" --env "COLORTERM=${COLORTERM:-truecolor}")
  BOX_RUN_ARGS+=(
    ${BOX_DOCKER_ENV[@]+"${BOX_DOCKER_ENV[@]}"}
    ${BOX_GIT_ENV[@]+"${BOX_GIT_ENV[@]}"}
    ${BOX_GH_ENV[@]+"${BOX_GH_ENV[@]}"}
    ${BOX_PROFILE_ENV[@]+"${BOX_PROFILE_ENV[@]}"}
  )
  _box_git_dir_volume
  _box_fence_start
  _box_proxy_start
  _box_runtime_args
  _box_gpu_args
  _box_dind_args
  _box_host_port_args
  _box_data_volumes
  if [[ -n "$(box_knob SSH)" ]]; then
    if [[ ${BOX_CTR[0]} == podman ]]; then
      # podman has no --ssh; mount the agent socket at a fixed path instead.
      [[ -S "${SSH_AUTH_SOCK:-}" ]] || {
        echo "error: --ssh needs a running ssh-agent (SSH_AUTH_SOCK)" >&2
        exit 1
      }
      if _box_is_krun; then
        # Over a TCP port instead (_box_bridge); box-entry makes it a socket
        # again in /tmp.
        _box_bridge --ssh "$SSH_AUTH_SOCK"
        BOX_ENTRY=1
        BOX_RUN_ARGS+=(--env "BOX_SSH_AGENT_TCP=127.0.0.1:$BOX_BRIDGE_PORT"
          --env SSH_AUTH_SOCK=/tmp/ssh-agent.sock)
        echo "==> ssh: agent -> tcp://127.0.0.1:$BOX_BRIDGE_PORT -> /tmp/ssh-agent.sock" >&2
      else
        # A socket, not a file: no relabel option, as with the docker one.
        BOX_RUN_ARGS+=(--volume "$SSH_AUTH_SOCK:/ssh-agent.sock"
          --env SSH_AUTH_SOCK=/ssh-agent.sock)
      fi
    else
      BOX_RUN_ARGS+=(--ssh)
    fi
  fi
  _box_forward_args
  _box_timing "run args built"
}

# Launch the image under whatever runtime the host has. Everything else about
# the invocation is host-independent, so the *-box scripts call this instead of
# naming the CLI.
#
# With --shell (BOX_SHELL=1) the same box starts bash instead of the agent, for
# poking at it by hand: bash goes in at the first argument naming $BOX_IMAGE,
# and whatever follows goes to it (`claude-box --shell -c 'uname -a'`). It
# still runs behind box-entry, so volumes, hooks and the ssh bridge are up; an
# image from before box-entry gets plain bash instead.
#
# BOX_ENTRY=1 (set by box_run_args for --ssh under krun) needs box-entry.
box_run() {
  local args=() info var
  _box_timing "starting box"
  while [[ $# -gt 0 && $1 != "$BOX_IMAGE" ]]; do
    case $1 in
    --env | -e) args+=("$1" "$(box_env "$2")"); shift 2 ;;
    --env=*) args+=("--env=$(box_env "${1#--env=}")"); shift ;;
    -e?*) args+=("-e$(box_env "${1#-e}")"); shift ;;
    *) args+=("$1"); shift ;;
    esac
  done
  # Declarations also supply variables no profile or wrapper forwarded.
  for var in ${BOX_FAKE_ENV[@]+"${BOX_FAKE_ENV[@]}"}; do
    args+=(--env "$(box_env "$var")")
  done
  [[ ${BOX_SHELL:-0} -eq 1 || ${BOX_ENTRY:-0} -eq 1 ]] || {
    "${BOX_CTR[@]}" run ${args[@]+"${args[@]}"} "$@"
    return
  }
  info="$(_box_entry_version)"
  if [[ ${info:-0} -lt 2 && ${BOX_ENTRY:-0} -eq 1 ]]; then
    echo "error: $BOX_IMAGE predates box-entry, which --ssh under krun needs; rerun with --build-only" >&2
    exit 1
  fi
  [[ ${BOX_SHELL:-0} -eq 1 ]] || {
    "${BOX_CTR[@]}" run ${args[@]+"${args[@]}"} "$@"
    return
  }
  echo "==> --shell: bash instead of the agent" >&2
  if [[ ${info:-0} -ge 2 ]]; then
    "${BOX_CTR[@]}" run ${args[@]+"${args[@]}"} --entrypoint /usr/local/bin/box-entry "$1" bash "${@:2}"
  else
    echo "==> $BOX_IMAGE predates box-entry: no hooks (--rebuild to get them)" >&2
    "${BOX_CTR[@]}" run ${args[@]+"${args[@]}"} --entrypoint bash "$@"
  fi
}
