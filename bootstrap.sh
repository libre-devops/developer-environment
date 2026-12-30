#!/usr/bin/env bash
#
# bootstrap.sh - provision the Libre DevOps developer environment on Ubuntu
#
# What gets installed is listed in manifest.ini, not here. A private overlay
# can add to that list without changing this repository (see README.md).
#
# Idempotent: safe to re-run. Each section skips work already done.
#
# Usage:
#   ./bootstrap.sh              # everything
#   ./bootstrap.sh --list       # show sections without running
#   ./bootstrap.sh apt lang     # run only the named sections
#   ./bootstrap.sh verify       # listed in the manifest, missing from the machine
#   ./bootstrap.sh drift        # on the machine, missing from the manifest
#   ./bootstrap.sh check        # the manifest itself is consistent
#
set -euo pipefail

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Corporate proxy. Leave empty on a personal machine.
# Example: PROXY="http://127.0.0.1:3128"
PROXY="${PROXY:-}"

# Corporate root CA to trust, if any. Path to a .crt on the Windows side or
# already inside WSL. Leave empty to skip.
CORP_CA="${CORP_CA:-}"

# Third-party apt repos (Microsoft, HashiCorp, Puppet) publish per-suite.
# 26.04 is "resolute"; those vendors usually lag a new LTS by a few months.
# Set to "auto" once they catch up.
REPO_SUITE="${REPO_SUITE:-noble}"

# Install Homebrew and its packages.
INSTALL_BREW="${INSTALL_BREW:-true}"

# Whether this machine has a desktop, which decides the desktop section:
# auto, true or false. auto means a graphical session is installed and this is
# not WSL.
DEVENV_DESKTOP="${DEVENV_DESKTOP:-auto}"

# A private overlay: a directory with a manifest.ini of its own, settings in
# config.env and extra steps in overlay.sh. All three are optional. The default
# is a clone beside this one, named <this repository>-private.
if [ -n "${DEVENV_OVERLAY:-}" ] && [ ! -d "$DEVENV_OVERLAY" ]; then
  printf 'DEVENV_OVERLAY is set to %s, which is not a directory\n' "$DEVENV_OVERLAY" >&2
  exit 2
fi
OVERLAY="${DEVENV_OVERLAY:-${REPO_DIR}-private}"
[ -d "$OVERLAY" ] || OVERLAY=""

MANIFESTS=("$REPO_DIR/manifest.ini")
if [ -n "$OVERLAY" ] && [ -f "$OVERLAY/manifest.ini" ]; then
  MANIFESTS+=("$OVERLAY/manifest.ini")
fi

# Settings an overlay supplies: GIT_USER_NAME, GIT_USER_EMAIL, GIT_SIGNING_KEY.
# The environment can set them too.
if [ -n "$OVERLAY" ] && [ -f "$OVERLAY/config.env" ]; then
  # shellcheck source=/dev/null
  . "$OVERLAY/config.env"
fi

SECRETS_FILE="$HOME/.config/shell/secrets.env"
LOCAL_BIN="$HOME/.local/bin"
BREW="/home/linuxbrew/.linuxbrew/bin/brew"
PS_MODULE_DIR="$HOME/.local/share/powershell/Modules"

# What the machine held before its first run, so that drift does not report it.
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/developer-environment"

# Python for the shared developer virtualenv at ~/.venvs/developer
VENV_PYTHON="${VENV_PYTHON:-3.12}"

# The sections a manifest may hold. check reports any other name as a typo.
MANIFEST_SECTIONS=(apt apt-vendor desktop-apt desktop-bins desktop-snap bins
                   brew brew-cask uv-pythons uv-tools venv node npm terraform
                   az-extensions psmodules secrets commands ignore)

# Where software comes from, for verify and drift.
SOURCES=(apt snap brew brew-cask bins uv-tools npm az-extensions psmodules)

# This script runs outside a login shell, so it puts the places it installs
# into on PATH itself. Brew goes last, so that it never shadows a system
# binary: the same precedence as the block the shell section writes.
export PATH="$LOCAL_BIN:$PATH:${BREW%/brew}"

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

log()  { printf '\n\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[warn]\033[0m %s\n' "$*" >&2; }
skip() { printf '     \033[2mskip: %s\033[0m\n' "$*"; }

have() { command -v "$1" >/dev/null 2>&1; }

# A command that resolves under /mnt is the Windows one that WSL appends to
# PATH. It is not part of a provisioned Linux toolchain.
native() {
  local p
  p="$(command -v "$1" 2>/dev/null || true)"
  case "$p" in
    ""|/mnt/*) return 1 ;;
    *)         return 0 ;;
  esac
}

sorted() { LC_ALL=C sort -u; }

ARCH_DEB="$(dpkg --print-architecture)"

# Several upstreams name their release assets with the GNU architecture rather
# than the Debian one, so keep both spellings to hand.
case "$ARCH_DEB" in
  amd64) ARCH_GNU="x86_64" ;;
  arm64) ARCH_GNU="aarch64" ;;
  *)     ARCH_GNU="$(uname -m)" ;;
esac

. /etc/os-release
SUITE="$REPO_SUITE"
[ "$SUITE" = "auto" ] && SUITE="$UBUNTU_CODENAME"

# Download a URL to stdout, honouring proxy.
fetch() { curl -fsSL --retry 3 "$@"; }

# apt-get install that never stops to ask a question.
apt_install() { sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$@"; }

# Add a deb822 apt source with a dearmoured key.
# add_repo <name> <key-url> <repo-url> [suite] [components]
add_repo() {
  local name="$1" keyurl="$2" repourl="$3" suite="${4:-$SUITE}" comps="${5:-main}"
  local keyring="/etc/apt/keyrings/${name}.gpg"
  local srcfile="/etc/apt/sources.list.d/${name}.sources"

  if [ -f "$srcfile" ] && [ -f "$keyring" ]; then
    skip "apt repo $name"
    return 0
  fi

  sudo install -d -m 0755 /etc/apt/keyrings

  local tmpkey; tmpkey="$(mktemp)"
  if ! fetch -o "$tmpkey" "$keyurl"; then
    rm -f "$tmpkey"
    warn "could not fetch signing key for '${name}': ${keyurl}"
    warn "skipping this repo; packages from it will not install"
    return 0
  fi

  # gpg --dearmor passes binary keys through unchanged, so this handles
  # both .asc (armoured) and .gpg (binary) sources.
  if ! sudo gpg --dearmor --yes -o "$keyring" < "$tmpkey"; then
    rm -f "$tmpkey"
    warn "signing key for '${name}' was not valid OpenPGP data: ${keyurl}"
    return 0
  fi
  rm -f "$tmpkey"
  sudo chmod 0644 "$keyring"

  sudo tee "$srcfile" >/dev/null <<EOF
Types: deb
URIs: ${repourl}
Suites: ${suite}
Components: ${comps}
Architectures: ${ARCH_DEB}
Signed-By: ${keyring}
EOF
  APT_DIRTY=1
}

APT_DIRTY=0
apt_refresh() {
  if [ "$APT_DIRTY" = "1" ]; then
    sudo apt-get update -qq
    APT_DIRTY=0
  fi
}

# Install a .deb from a URL if the named binary is missing.
# deb_install <binary> <url>
# A download or install that fails here must warn and let the run continue.
# One unavailable vendor asset should leave a degraded machine, not an aborted
# provisioner that has skipped everything after it.
deb_install() {
  local bin="$1" url="$2" tmp
  if have "$bin"; then skip "$bin already installed"; return 0; fi
  tmp="$(mktemp -d)"
  if ! fetch -o "$tmp/pkg.deb" "$url"; then
    rm -rf "$tmp"
    warn "could not download ${bin}: ${url}"
    return 0
  fi
  apt_install "$tmp/pkg.deb" \
    || warn "could not install ${bin} from ${url}"
  rm -rf "$tmp"
}

# Extract a single binary from a tarball into ~/.local/bin.
# tar_install <binary> <url> <path-inside-archive>
tar_install() {
  local bin="$1" url="$2" inner="$3" tmp
  if have "$bin"; then skip "$bin already installed"; return 0; fi
  tmp="$(mktemp -d)"
  if ! fetch -o "$tmp/a.tgz" "$url"; then
    rm -rf "$tmp"
    warn "could not download ${bin}: ${url}"
    return 0
  fi
  if ! tar -xzf "$tmp/a.tgz" -C "$tmp"; then
    warn "could not unpack the archive for ${bin}: ${url}"
  elif ! install -Dm755 "$tmp/$inner" "$LOCAL_BIN/$bin"; then
    warn "the archive for ${bin} did not contain '${inner}'"
  fi
  rm -rf "$tmp"
}

# Resolve the latest release tag for a GitHub repo.
#
# Read from the /releases/latest redirect rather than the API, because the
# unauthenticated API allows 60 requests an hour per IP and this script makes
# several. The API stays as a fallback.
#
# Returns 1 and warns when the tag cannot be resolved. Callers must use
# "|| true" so that set -e does not abort the run over it.
gh_latest() {
  local tag url
  url="$(fetch -I -o /dev/null -w '%{url_effective}' \
    "https://github.com/$1/releases/latest" 2>/dev/null)" || true
  case "$url" in
    */releases/tag/*) tag="${url##*/tag/}" ;;
    *)                tag="" ;;
  esac

  if [ -z "$tag" ]; then
    tag="$(fetch "https://api.github.com/repos/$1/releases/latest" 2>/dev/null \
      | grep -m1 '"tag_name"' | cut -d'"' -f4)" || true
  fi

  if [ -z "$tag" ]; then
    warn "could not resolve the latest release of $1 (no releases published, rate limited, or no network)"
    return 1
  fi
  printf '%s\n' "$tag"
}

# Resolve the latest release tag for a GitLab project.
#
# glab is developed on GitLab. Its GitHub repo is a read-only mirror that
# publishes no GitHub releases at all, so gh_latest can never resolve it and
# the download URL came out malformed every time.
# gl_latest <project path, for example gitlab-org/cli>
gl_latest() {
  local tag url
  url="$(fetch -I -o /dev/null -w '%{url_effective}' \
    "https://gitlab.com/$1/-/releases/permalink/latest" 2>/dev/null)" || true
  case "$url" in
    */-/releases/*) tag="${url##*/releases/}" ;;
    *)              tag="" ;;
  esac

  if [ -z "$tag" ]; then
    warn "could not resolve the latest release of gitlab.com/$1"
    return 1
  fi
  printf '%s\n' "$tag"
}

# Put the newest Node.js that nvm holds on PATH. nvm only does this in an
# interactive shell.
node_path() {
  local d
  d="$(compgen -G "$HOME/.nvm/versions/node/*/bin" | sort -V | tail -n 1)" || true
  if [ -n "$d" ]; then
    case ":$PATH:" in
      *":$d:"*) ;;
      *)        export PATH="$d:$PATH" ;;
    esac
  fi
}

# True on a machine with a desktop. The session files exist only where a
# desktop environment is installed, and WSL has none of its own.
is_desktop() {
  case "$DEVENV_DESKTOP" in
    true)  return 0 ;;
    false) return 1 ;;
  esac
  if grep -qi microsoft /proc/version 2>/dev/null; then
    return 1
  fi
  compgen -G '/usr/share/wayland-sessions/*.desktop' >/dev/null \
    || compgen -G '/usr/share/xsessions/*.desktop' >/dev/null
}

# ---------------------------------------------------------------------------
# The manifest
# ---------------------------------------------------------------------------

# manifest <section>
# The entries of that section from every manifest, the overlay's after this
# repository's: one per line, without comments, blank lines or repeats.
manifest() {
  local f
  for f in "${MANIFESTS[@]}"; do
    awk -v want="[$1]" '
      /^\[[a-z-]+\][[:space:]]*$/ {
        sub(/[[:space:]]+$/, "")
        on = ($0 == want)
        next
      }
      on {
        sub(/(^|[[:space:]]+)#.*$/, "")
        gsub(/^[[:space:]]+|[[:space:]]+$/, "")
        if ($0 != "") print
      }
    ' "$f"
  done | awk '!seen[$0]++'
}

# expected <source>
# What this machine should hold from that source, for verify.
expected() {
  case "$1" in
    apt)
      manifest apt
      manifest apt-vendor
      if is_desktop; then manifest desktop-apt; fi
      ;;
    snap)
      if is_desktop; then manifest desktop-snap | awk '{ print $1 }'; fi
      ;;
    brew|brew-cask)
      if [ "$INSTALL_BREW" = "true" ]; then manifest "$1" | sed 's#.*/##'; fi
      ;;
    *)
      manifest "$1" | awk '{ print $1 }'
      ;;
  esac
}

# known <source>
# Every name the manifest gives for that source, for drift. Wider than
# expected: a desktop package on a server is still a listed package, and three
# of the standalone binaries arrive as .deb files, so apt knows them too.
known() {
  case "$1" in
    apt)
      manifest apt
      manifest apt-vendor
      manifest desktop-apt
      manifest bins
      manifest desktop-bins
      ;;
    bins)
      manifest bins
      manifest desktop-bins
      ;;
    snap)
      manifest desktop-snap | awk '{ print $1 }'
      ;;
    brew|brew-cask)
      manifest "$1" | sed 's#.*/##'
      ;;
    *)
      manifest "$1" | awk '{ print $1 }'
      ;;
  esac
}

# installed <source>
# What somebody chose to put on this machine from that source. For apt that is
# the packages marked manual, without the base system: a dependency is not a
# choice, and neither is a package of priority required, important or standard.
installed() {
  local f
  case "$1" in
    apt)
      LC_ALL=C comm -23 \
        <(apt-mark showmanual | sorted) \
        <(dpkg-query -W -f='${Package} ${Priority}\n' \
            | awk '$2 == "required" || $2 == "important" || $2 == "standard" { print $1 }' \
            | sorted)
      ;;
    snap)
      if native snap; then
        snap list 2>/dev/null | awk 'NR > 1 { print $1 }'
      fi
      ;;
    brew)
      if [ -x "$BREW" ]; then
        "$BREW" leaves --installed-on-request | sed 's#.*/##'
      fi
      ;;
    brew-cask)
      if [ -x "$BREW" ]; then
        "$BREW" list --cask -1
      fi
      ;;
    bins)
      # Everything in ~/.local/bin except the links uv keeps there for its
      # tools and Pythons, which the uv sections own.
      for f in "$LOCAL_BIN"/*; do
        [ -e "$f" ] || continue
        case "$(readlink "$f" 2>/dev/null || true)" in
          */uv/tools/*|*/uv/python/*) continue ;;
        esac
        printf '%s\n' "${f##*/}"
      done
      ;;
    uv-tools)
      if have uv; then
        uv tool list 2>/dev/null | awk '$2 ~ /^v[0-9]/ { print $1 }'
      fi
      ;;
    npm)
      node_path
      if native npm; then
        npm ls -g --depth=0 --parseable 2>/dev/null | sed -n 's#.*/node_modules/##p'
      fi
      ;;
    az-extensions)
      if native az; then
        az extension list --query '[].name' -o tsv 2>/dev/null
      fi
      ;;
    psmodules)
      if [ -d "$PS_MODULE_DIR" ]; then
        ls -1 "$PS_MODULE_DIR"
      fi
      ;;
  esac
}

# present <source>
# Everything on this machine from that source, chosen or not, for verify.
present() {
  case "$1" in
    apt)
      dpkg-query -W -f='${db:Status-Abbrev} ${Package}\n' 2>/dev/null \
        | awk '$1 == "ii" { print $2 }'
      ;;
    brew)
      if [ -x "$BREW" ]; then
        "$BREW" list --formula -1
      fi
      ;;
    *)
      installed "$1"
      ;;
  esac
}

# ignore_filter <source>
# Drop the names on stdin that an [ignore] entry for that source matches.
ignore_filter() {
  local pats
  pats="$(manifest ignore \
    | awk -v s="$1" -F': *' '$1 == s { sub(/^[^:]*: */, ""); print }')"
  if [ -z "$pats" ]; then
    cat
  else
    grep -v -E -f <(printf '%s\n' "$pats") || true
  fi
}

baseline_file() { printf '%s/baseline-%s.txt\n' "$STATE_DIR" "$1"; }

# ---------------------------------------------------------------------------
# Sections
# ---------------------------------------------------------------------------

section_proxy() {
  log "Proxy and CA trust"

  if [ -z "$PROXY" ]; then
    skip "no PROXY set"
  else
    sudo tee /etc/apt/apt.conf.d/00proxy >/dev/null <<EOF
Acquire::http::Proxy "${PROXY}";
Acquire::https::Proxy "${PROXY}";
EOF
    # /etc/environment is read by non-shell consumers too (systemd, VS Code server)
    local noproxy="localhost,127.0.0.1,::1,.local,.internal"
    sudo sed -i '/^\(http\|https\|no\|HTTP\|HTTPS\|NO\)_proxy=/d;/^\(HTTP\|HTTPS\|NO\)_PROXY=/d' /etc/environment
    sudo tee -a /etc/environment >/dev/null <<EOF
http_proxy=${PROXY}
https_proxy=${PROXY}
HTTP_PROXY=${PROXY}
HTTPS_PROXY=${PROXY}
no_proxy=${noproxy}
NO_PROXY=${noproxy}
EOF
    export http_proxy="$PROXY" https_proxy="$PROXY"
    export HTTP_PROXY="$PROXY" HTTPS_PROXY="$PROXY"
    export no_proxy="$noproxy" NO_PROXY="$noproxy"
  fi

  if [ -z "$CORP_CA" ]; then
    skip "no CORP_CA set"
  elif [ ! -f "$CORP_CA" ]; then
    warn "CORP_CA set to '$CORP_CA' but that file does not exist"
  else
    apt_install ca-certificates
    sudo install -Dm644 "$CORP_CA" \
      "/usr/local/share/ca-certificates/$(basename "${CORP_CA%.*}").crt"
    sudo update-ca-certificates
  fi
}

section_apt() {
  log "Base packages from the Ubuntu archive"

  local pkgs p
  mapfile -t pkgs < <(manifest apt)

  sudo apt-get update -qq

  # One call is quick, but apt installs nothing at all when it cannot find one
  # of the names. So when the call fails, go through the list one package at a
  # time: the rest still install and the warning names the one at fault.
  if ! apt_install "${pkgs[@]}"; then
    warn "the single install failed; installing one package at a time"
    for p in "${pkgs[@]}"; do
      apt_install "$p" || warn "could not install ${p}"
    done
  fi

  git lfs install --skip-repo >/dev/null
}

section_repos() {
  log "Third-party apt repositories (suite: ${SUITE})"

  # Microsoft: azure-cli, powershell, dotnet
  add_repo microsoft \
    "https://packages.microsoft.com/keys/microsoft.asc" \
    "https://packages.microsoft.com/ubuntu/${SUITE//noble/24.04}/prod" \
    "$SUITE" "main"

  # Azure CLI has its own feed and is not carried in the prod one, at least
  # not for noble. Its absence there is what made the single apt-get call
  # below fail, which silently took powershell and gh down with it.
  add_repo azure-cli \
    "https://packages.microsoft.com/keys/microsoft.asc" \
    "https://packages.microsoft.com/repos/azure-cli" \
    "$SUITE" "main"

  # HashiCorp: kept for packer/vault/consul if you want them later.
  add_repo hashicorp \
    "https://apt.releases.hashicorp.com/gpg" \
    "https://apt.releases.hashicorp.com" \
    "$SUITE" "main"

  # GitHub CLI. Note the keyring is .gpg (binary); there is no .asc variant.
  add_repo githubcli \
    "https://cli.github.com/packages/githubcli-archive-keyring.gpg" \
    "https://cli.github.com/packages" \
    "stable" "main"

  # Puppet (for pdk). Their signing key filename carries a rotation date that
  # changes periodically, so use the release deb, which configures both the
  # repo and the correct key for us.
  if [ ! -f /etc/apt/sources.list.d/puppet-tools.list ] && ! have pdk; then
    local ptmp; ptmp="$(mktemp -d)"
    if fetch -o "$ptmp/puppet.deb" \
        "https://apt.puppet.com/puppet-tools-release-${SUITE}.deb"; then
      apt_install "$ptmp/puppet.deb" && APT_DIRTY=1
    else
      warn "no puppet-tools release deb for ${SUITE}; pdk will be skipped"
    fi
    rm -rf "$ptmp"
  else
    skip "puppet repo"
  fi

  # Cloudflare (cloudflared)
  add_repo cloudflare \
    "https://pkg.cloudflare.com/cloudflare-main.gpg" \
    "https://pkg.cloudflare.com/cloudflared" \
    "$SUITE" "main"

  # Aqua Security (trivy)
  add_repo trivy \
    "https://aquasecurity.github.io/trivy-repo/deb/public.key" \
    "https://aquasecurity.github.io/trivy-repo/deb" \
    "$SUITE" "main"

  apt_refresh

  log "Vendor packages"

  # One package per call, deliberately. A single apt-get naming several
  # packages installs none of them if any one is unavailable, so an azure-cli
  # that the vendor has not published for this suite used to take powershell
  # and gh with it, and the warning blamed all three.
  local p vendor
  mapfile -t vendor < <(manifest apt-vendor)
  for p in "${vendor[@]}"; do
    apt_install "$p" \
      || warn "${p} is unavailable for ${SUITE}; check that the vendor publishes that suite"
  done

  # Microsoft carries one SDK series per suite and retires the older ones, so
  # take the newest that resolves rather than pinning a version that ages out.
  local d
  for d in dotnet-sdk-10.0 dotnet-sdk-9.0 dotnet-sdk-8.0; do
    if apt_install "$d" 2>/dev/null; then
      break
    fi
  done
  have dotnet || warn "no dotnet SDK installed"
}

# --- Standalone binaries ----------------------------------------------------
#
# One recipe for each [bins] and [desktop-bins] entry: bin_<name>, with any
# hyphen in the name written as an underscore. A recipe is called only when
# the command is missing. An overlay's overlay.sh can hold more of them.

# yq (mikefarah) - note Ubuntu's "yq" package is the wrong project
bin_yq() {
  if fetch -o "$LOCAL_BIN/yq" \
      "https://github.com/mikefarah/yq/releases/latest/download/yq_linux_${ARCH_DEB}"; then
    chmod 0755 "$LOCAL_BIN/yq"
  else
    rm -f "$LOCAL_BIN/yq"
    warn "could not download yq"
  fi
}

# tenv - terraform/tofu/terragrunt/atmos version manager
bin_tenv() {
  local t
  t="$(gh_latest tofuutils/tenv || true)"
  if [ -n "$t" ]; then
    deb_install tenv \
      "https://github.com/tofuutils/tenv/releases/download/${t}/tenv_${t}_${ARCH_DEB}.deb"
  fi
}

bin_glab() {
  local g
  g="$(gl_latest gitlab-org/cli || true)"
  if [ -n "$g" ]; then
    deb_install glab \
      "https://gitlab.com/gitlab-org/cli/-/releases/${g}/downloads/glab_${g#v}_linux_${ARCH_DEB}.deb"
  fi
}

# conftest (OPA policy testing)
bin_conftest() {
  local c
  c="$(gh_latest open-policy-agent/conftest || true)"; c="${c#v}"
  if [ -n "$c" ]; then
    tar_install conftest \
      "https://github.com/open-policy-agent/conftest/releases/download/v${c}/conftest_${c}_Linux_${ARCH_GNU}.tar.gz" \
      "conftest"
  fi
}

bin_terraform_docs() {
  local td
  td="$(gh_latest terraform-docs/terraform-docs || true)"
  if [ -n "$td" ]; then
    tar_install terraform-docs \
      "https://github.com/terraform-docs/terraform-docs/releases/download/${td}/terraform-docs-${td}-linux-${ARCH_DEB}.tar.gz" \
      "terraform-docs"
  fi
}

# The release is a .zip, not the .tar.gz that tar_install expects.
bin_tflint() {
  local tmp
  tmp="$(mktemp -d)"
  if ! fetch -o "$tmp/tflint.zip" \
      "https://github.com/terraform-linters/tflint/releases/latest/download/tflint_linux_${ARCH_DEB}.zip"; then
    warn "could not download tflint"
  elif ! unzip -q -o "$tmp/tflint.zip" tflint -d "$tmp"; then
    warn "could not unpack tflint (is unzip installed?)"
  else
    install -Dm755 "$tmp/tflint" "$LOCAL_BIN/tflint"
  fi
  rm -rf "$tmp"
}

# gitleaks names its amd64 asset x64.
bin_gitleaks() {
  local v arch
  v="$(gh_latest gitleaks/gitleaks || true)"; v="${v#v}"
  case "$ARCH_DEB" in
    amd64) arch="x64" ;;
    *)     arch="$ARCH_DEB" ;;
  esac
  if [ -n "$v" ]; then
    tar_install gitleaks \
      "https://github.com/gitleaks/gitleaks/releases/download/v${v}/gitleaks_${v}_linux_${arch}.tar.gz" \
      "gitleaks"
  fi
}

# just - try the archive first, fall back to the release tarball
bin_just() {
  local j
  if ! apt_install just 2>/dev/null; then
    j="$(gh_latest casey/just || true)"
    if [ -n "$j" ]; then
      tar_install just \
        "https://github.com/casey/just/releases/download/${j}/just-${j}-${ARCH_GNU}-unknown-linux-musl.tar.gz" \
        "just"
    fi
  fi
}

# Install the linter itself. The bash in this repo has to stay clean at
# -S warning, so it belongs on the machine and not only in CI. Static
# binary, so no sudo is needed, but the asset is .tar.xz rather than the
# .tar.gz that tar_install expects, hence the longhand.
# Note: a comment must not begin with the word shellcheck, because that is
# the directive prefix and the parser rejects it.
bin_shellcheck() {
  local sc tmp
  sc="$(gh_latest koalaman/shellcheck || true)"
  if [ -n "$sc" ]; then
    tmp="$(mktemp -d)"
    if ! fetch -o "$tmp/sc.tar.xz" \
        "https://github.com/koalaman/shellcheck/releases/download/${sc}/shellcheck-${sc}.linux.${ARCH_GNU}.tar.xz"; then
      warn "could not download shellcheck ${sc}"
    elif ! tar -xJf "$tmp/sc.tar.xz" -C "$tmp"; then
      warn "could not unpack shellcheck (is xz-utils installed?)"
    else
      install -Dm755 "$tmp/shellcheck-${sc}/shellcheck" "$LOCAL_BIN/shellcheck" \
        || warn "unexpected layout inside the shellcheck archive"
    fi
    rm -rf "$tmp"
  fi
}

bin_keybase() {
  deb_install keybase \
    "https://prerelease.keybase.io/keybase_${ARCH_DEB}.deb"
}

# starship prompt.
#
# Install into ~/.local/bin rather than the installer's default of
# /usr/local/bin. To write there the installer calls "sudo -v" to
# pre-validate, and sudo -v asks for a password even under NOPASSWD:ALL
# because it matches no specific command. With no TTY that blocks forever
# rather than failing, which hangs the whole run.
bin_starship() {
  fetch https://starship.rs/install.sh \
    | sh -s -- --yes --bin-dir "$LOCAL_BIN" \
    || warn "starship install failed"
}

# uv (brings uvx, and manages python + tool installs)
bin_uv() {
  fetch https://astral.sh/uv/install.sh | sh || warn "uv install failed"
}

# ldo-go, the Go build of the Libre DevOps CLI. The release asset is the bare
# binary.
bin_ldo_go() {
  if fetch -o "$LOCAL_BIN/ldo-go" \
      "https://github.com/libre-devops/ldo-go-cli/releases/latest/download/ldo-go-linux-${ARCH_DEB}"; then
    chmod 0755 "$LOCAL_BIN/ldo-go"
  else
    rm -f "$LOCAL_BIN/ldo-go"
    warn "could not download ldo-go"
  fi
}

# Go, as the official archive in ~/.local/go, with go and gofmt linked into
# ~/.local/bin. Any recent release will do, because the go command fetches the
# toolchain that a project's go.mod names. The archive is some 70 MB and
# unpacks to four times that, so it is staged beside its target and not in
# /tmp, which is memory on many machines. A Go that is already unpacked there
# is only linked.
bin_go() {
  local root="$HOME/.local/go" list v f sum stage
  if [ ! -x "$root/bin/go" ]; then
    list="$(fetch 'https://go.dev/dl/?mode=json' || true)"
    v="$(jq -r '.[0].version // empty' <<<"$list" 2>/dev/null || true)"
    f="${v}.linux-${ARCH_DEB}.tar.gz"
    sum="$(jq -r --arg f "$f" '.[0].files[] | select(.filename == $f) | .sha256' \
      <<<"$list" 2>/dev/null || true)"
    if [ -z "$v" ] || [ -z "$sum" ]; then
      warn "could not read the newest Go release from go.dev (is jq installed?)"
      return 0
    fi

    mkdir -p "$HOME/.local"
    stage="$(mktemp -d "$HOME/.local/go-stage.XXXXXX")"
    if ! fetch -o "$stage/$f" "https://go.dev/dl/$f"; then
      warn "could not download ${f}"
    elif ! printf '%s  %s\n' "$sum" "$stage/$f" | sha256sum -c --status; then
      warn "${f} does not match the checksum go.dev publishes; nothing was installed"
    elif ! tar -xzf "$stage/$f" -C "$stage"; then
      warn "could not unpack ${f}"
    else
      rm -rf "$root"
      mv "$stage/go" "$root" || warn "could not move Go into ${root}"
    fi
    rm -rf "$stage"
  fi

  if [ -x "$root/bin/go" ]; then
    ln -sfn "$root/bin/go" "$LOCAL_BIN/go"
    ln -sfn "$root/bin/gofmt" "$LOCAL_BIN/gofmt"
  fi
}

# run_recipes <manifest section>
run_recipes() {
  local b fn names
  mapfile -t names < <(manifest "$1")
  for b in "${names[@]}"; do
    if have "$b"; then
      skip "$b"
      continue
    fi
    fn="bin_${b//-/_}"
    if declare -F "$fn" >/dev/null; then
      "$fn"
    else
      warn "no install recipe for '${b}': it needs a ${fn} function"
    fi
  done
}

section_bins() {
  log "Standalone binaries"
  mkdir -p "$LOCAL_BIN"
  run_recipes bins
}

section_lang() {
  log "Language toolchains"

  local n v t p list pythons tools nodes tfs npms

  # nvm (was via brew; use upstream installer instead)
  if [ ! -d "$HOME/.nvm" ]; then
    n="$(gh_latest nvm-sh/nvm || true)"
    if [ -n "$n" ]; then
      fetch "https://raw.githubusercontent.com/nvm-sh/nvm/${n}/install.sh" \
        | PROFILE=/dev/null bash || warn "nvm install failed"
    fi
  else skip "nvm"; fi

  # Node.js through nvm. nvm.sh does not survive set -e or set -u, so each
  # call runs in a subshell without them.
  mapfile -t nodes < <(manifest node)
  if [ "${#nodes[@]}" -gt 0 ] && [ -s "$HOME/.nvm/nvm.sh" ]; then
    for v in "${nodes[@]}"; do
      if compgen -G "$HOME/.nvm/versions/node/v${v}*" >/dev/null; then
        skip "node ${v}"
        continue
      fi
      (
        set +eu
        # shellcheck source=/dev/null
        . "$HOME/.nvm/nvm.sh"
        nvm install "$v" >/dev/null
      ) || warn "could not install Node.js ${v}"
    done
    if [ ! -f "$HOME/.nvm/alias/default" ]; then
      (
        set +eu
        # shellcheck source=/dev/null
        . "$HOME/.nvm/nvm.sh"
        nvm alias default "${nodes[0]}" >/dev/null
      ) || warn "could not make Node.js ${nodes[0]} the default"
    fi
  fi

  # Global npm packages, into the newest Node.js.
  mapfile -t npms < <(manifest npm)
  if [ "${#npms[@]}" -gt 0 ]; then
    node_path
    if native npm; then
      list="$(installed npm || true)"
      for p in "${npms[@]}"; do
        if grep -qxF "$p" <<<"$list"; then
          skip "npm: ${p}"
        else
          npm install -g --silent "$p" || warn "could not install the npm package ${p}"
        fi
      done
    else
      warn "no npm on PATH; the npm packages were skipped"
    fi
  fi

  # Global CLI tools via uv, replacing pipx-managed installs.
  # Project-scoped Python libraries go in ~/.venvs/developer instead.
  if have uv; then
    mapfile -t pythons < <(manifest uv-pythons)
    uv python install "$VENV_PYTHON" "${pythons[@]}" || true

    mapfile -t tools < <(manifest uv-tools)
    list="$(installed uv-tools || true)"
    for t in "${tools[@]}"; do
      if grep -qxF "$t" <<<"$list"; then
        skip "uv tool: ${t}"
      else
        uv tool install --quiet "$t" || warn "${t} install failed"
      fi
    done
  fi

  # Terraform through tenv. tenv puts a terraform command on PATH, but that
  # command has nothing to run until a version is installed.
  mapfile -t tfs < <(manifest terraform)
  if [ "${#tfs[@]}" -gt 0 ]; then
    if have tenv; then
      for v in "${tfs[@]}"; do
        if [ -d "$HOME/.tenv/Terraform/${v}" ]; then
          skip "terraform ${v}"
        else
          tenv tf install "$v" >/dev/null || warn "could not install Terraform ${v}"
        fi
      done
      if [ ! -f "$HOME/.tenv/Terraform/version" ]; then
        tenv tf use "${tfs[0]}" >/dev/null \
          || warn "could not make Terraform ${tfs[0]} the default"
      fi
    else
      warn "tenv not on PATH; run the 'bins' section first"
    fi
  fi
}

section_venv() {
  log "Developer virtualenv (~/.venvs/developer)"

  if ! have uv; then
    warn "uv not on PATH; run the 'bins' section first"
    return 0
  fi

  local venv="$HOME/.venvs/developer" pkgs
  mapfile -t pkgs < <(manifest venv)
  mkdir -p "$HOME/.venvs"

  if [ ! -d "$venv" ]; then
    uv venv --python "$VENV_PYTHON" "$venv"
  else
    skip "venv exists"
  fi

  if [ "${#pkgs[@]}" -gt 0 ]; then
    VIRTUAL_ENV="$venv" uv pip install --quiet --upgrade "${pkgs[@]}" \
      || warn "some venv packages failed to install"
  fi

  local marker="# developer venv"
  if ! grep -qF "$marker" "$HOME/.bashrc" 2>/dev/null; then
    cat >> "$HOME/.bashrc" <<'EOF'

# developer venv
dev() { . "$HOME/.venvs/developer/bin/activate"; }
EOF
  fi
}

section_brew() {
  if [ "$INSTALL_BREW" != "true" ]; then
    log "Homebrew"; skip "INSTALL_BREW is not true"
    return 0
  fi

  log "Homebrew"

  # Homebrew's own documented prerequisites on Linux
  apt_install build-essential procps curl file git

  if [ ! -x "$BREW" ]; then
    NONINTERACTIVE=1 bash -c \
      "$(fetch https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
  else
    skip "brew already installed"
  fi

  if [ ! -x "$BREW" ]; then
    warn "brew install did not produce a usable binary; skipping formulae"
    return 0
  fi

  # brew is called by its full path, and its shellenv is not loaded here: that
  # would put brew first on this script's PATH, ahead of the system binaries,
  # which is the opposite of what the shell section sets up and made verify
  # report the wrong copy of gh, just and trivy as the one in use.

  # Brew builds from source when no bottle matches, which needs the proxy
  # visible to the compiler toolchain too.
  if [ -n "$PROXY" ]; then
    export ALL_PROXY="$PROXY"
    export HOMEBREW_NO_AUTO_UPDATE=1
  fi

  # A formula from a tap is listed by its full name, tap first, which is also
  # what makes brew add the tap. brew list knows it by the last part.
  local todo=() formulae casks
  local p
  mapfile -t formulae < <(manifest brew)
  for p in "${formulae[@]}"; do
    if "$BREW" list --formula "${p##*/}" >/dev/null 2>&1; then
      skip "brew: $p"
    else
      todo+=("$p")
    fi
  done

  if [ "${#todo[@]}" -gt 0 ]; then
    log "brew install: ${todo[*]}"
    "$BREW" install "${todo[@]}" || warn "one or more formulae failed; re-run this section"
  fi

  mapfile -t casks < <(manifest brew-cask)
  for p in "${casks[@]}"; do
    if "$BREW" list --cask "${p##*/}" >/dev/null 2>&1; then
      skip "brew cask: $p"
    else
      "$BREW" install --cask "$p" || warn "could not install the cask ${p}"
    fi
  done

  "$BREW" cleanup --prune=all >/dev/null 2>&1 || true
}

# A pwsh resolving under /mnt is the Windows one that WSL appends to PATH.
# It is not part of a provisioned Linux toolchain, so neither install into it
# nor count it as present.
linux_pwsh() {
  local p
  p="$(command -v pwsh 2>/dev/null || true)"
  case "$p" in
    ""|/mnt/*) return 1 ;;
    *)         printf '%s\n' "$p" ;;
  esac
}

# ps_module_present <module-name>
ps_module_present() {
  pwsh -NoProfile -NonInteractive -Command \
    "if (Get-Module -ListAvailable -Name '$1') { exit 0 } else { exit 1 }" \
    >/dev/null 2>&1
}

section_psmodules() {
  log "PowerShell modules (user scope)"

  if ! linux_pwsh >/dev/null; then
    warn "no Linux pwsh on PATH; run the 'repos' section first"
    return 0
  fi

  # Trust the gallery once so that Install-Module does not stop on the
  # untrusted repository prompt in a non-interactive shell.
  pwsh -NoProfile -NonInteractive -Command \
    "Set-PSRepository -Name PSGallery -InstallationPolicy Trusted -ErrorAction SilentlyContinue" \
    >/dev/null 2>&1 || true

  # Az and Microsoft.Graph are meta-modules that pull in dozens of sub-modules
  # each, so a cold install of either takes several minutes. That is expected
  # and is not a hang.
  # LibreDevOpsHelpers is Libre DevOps's own module. If it does not resolve
  # from the public gallery, register the feed with PSGALLERY_TOKEN first.
  local m modules
  mapfile -t modules < <(manifest psmodules)
  for m in "${modules[@]}"; do
    if ps_module_present "$m"; then
      skip "pwsh module ${m}"
      continue
    fi

    case "$m" in
      Az|Microsoft.Graph) log "installing ${m} (this one takes several minutes)" ;;
      *)                  log "installing ${m}" ;;
    esac
    if ! pwsh -NoProfile -NonInteractive -Command \
        "Install-Module -Name '${m}' -Scope CurrentUser -Repository PSGallery -Force -AllowClobber -ErrorAction Stop"; then
      if [ "$m" = "LibreDevOpsHelpers" ]; then
        warn "could not install ${m}; if it is not on the public gallery, register that feed with PSGALLERY_TOKEN first"
      else
        warn "could not install PowerShell module ${m}"
      fi
    fi
  done
}

section_azext() {
  log "Azure CLI extensions"

  local e exts list
  mapfile -t exts < <(manifest az-extensions)
  if [ "${#exts[@]}" -eq 0 ]; then
    skip "none listed"
    return 0
  fi

  if ! native az; then
    warn "no Linux az on PATH; run the 'repos' section first"
    return 0
  fi

  list="$(installed az-extensions || true)"
  for e in "${exts[@]}"; do
    if grep -qxF "$e" <<<"$list"; then
      skip "az extension ${e}"
    else
      az extension add --name "$e" --only-show-errors \
        || warn "could not add the az extension ${e}"
    fi
  done
}

section_desktop() {
  log "Desktop applications"

  if ! is_desktop; then
    skip "no desktop on this machine; DEVENV_DESKTOP=true overrides"
    return 0
  fi

  local p pkgs snaps line parts
  mapfile -t pkgs < <(manifest desktop-apt)
  for p in "${pkgs[@]}"; do
    apt_install "$p" || warn "could not install ${p}"
  done

  mkdir -p "$LOCAL_BIN"
  run_recipes desktop-bins

  mapfile -t snaps < <(manifest desktop-snap)
  if [ "${#snaps[@]}" -eq 0 ]; then
    return 0
  fi
  if ! native snap; then
    warn "no snap command; the desktop snaps were skipped"
    return 0
  fi

  # An entry is a name, then any flags for snap install, such as --classic.
  for line in "${snaps[@]}"; do
    read -r -a parts <<<"$line"
    if snap list "${parts[0]}" >/dev/null 2>&1; then
      skip "snap: ${parts[0]}"
    else
      sudo snap install "${parts[@]}" || warn "could not install the snap ${parts[0]}"
    fi
  done
}

section_shell() {
  log "Shell configuration"

  local s

  mkdir -p "$(dirname "$SECRETS_FILE")"
  if [ ! -f "$SECRETS_FILE" ]; then
    # Names from the manifest, commented out. An entry that carries its own
    # value, such as one variable set from another, is written as it stands.
    {
      printf '%s\n' \
        "# Secrets and per-machine config. Never commit this file." \
        "# Populate with freshly rotated values." \
        ""
      while IFS= read -r s; do
        case "$s" in
          *=*) printf '# export %s\n' "$s" ;;
          *)   printf '# export %s=""\n' "$s" ;;
        esac
      done < <(manifest secrets)
    } > "$SECRETS_FILE"
    chmod 0600 "$SECRETS_FILE"
  else
    chmod 0600 "$SECRETS_FILE"
    skip "secrets.env exists"
  fi

  # Rewrite the managed block on every run rather than skipping when it is
  # already there. A block that can only ever be appended can never be
  # corrected on a machine that has already been provisioned, which quietly
  # made every later fix to it a manual edit.
  if grep -qF "# >>> bootstrap managed >>>" "$HOME/.bashrc" 2>/dev/null; then
    sed -i '/^# >>> bootstrap managed >>>$/,/^# <<< bootstrap managed <<<$/d' \
      "$HOME/.bashrc"
    # Drop the blank lines that deletion leaves at the end, so repeated runs
    # do not accumulate them.
    sed -i -e :a -e '/^$/{$d;N;ba' -e '}' "$HOME/.bashrc"
  fi

  cat >> "$HOME/.bashrc" <<'EOF'

# >>> bootstrap managed >>>
export LANG=en_GB.UTF-8
alias ls='ls --color=auto'
alias grep='grep --color=auto'

# PATH precedence, lowest to highest.
# Brew goes in first so that anything installed via apt, uv or a direct
# binary drop takes priority over a brew formula of the same name.
[ -x /home/linuxbrew/.linuxbrew/bin/brew ] && \
  eval "$(/home/linuxbrew/.linuxbrew/bin/brew shellenv)"

# brew shellenv prepends its own bin, which lands it ahead of /usr/bin and
# lets a formula shadow the apt package of the same name: gh, just, trivy,
# cloudflared, and graphviz's dot and poppler's pdftotext. Put the system
# paths back in front so the precedence above is what actually happens.
# Duplicate PATH entries are harmless, because the first match wins.
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:$PATH"

# What "go install" builds
export PATH="$HOME/go/bin:$PATH"

export PATH="$HOME/.local/bin:$PATH"

export NVM_DIR="$HOME/.nvm"
[ -s "$NVM_DIR/nvm.sh" ] && . "$NVM_DIR/nvm.sh"
[ -s "$NVM_DIR/bash_completion" ] && . "$NVM_DIR/bash_completion"

# GPG needs a TTY for pinentry when signing commits
export GPG_TTY="$(tty)"

# Secrets live outside version control
[ -f "$HOME/.config/shell/secrets.env" ] && . "$HOME/.config/shell/secrets.env"

# Non-secret Azure defaults
export ARM_STORAGE_USE_AZUREAD="true"
export ARM_USE_CLI="true"

command -v starship >/dev/null && eval "$(starship init bash)"
# <<< bootstrap managed <<<
EOF
}

section_git() {
  log "Git configuration"

  # Resolve to a stable absolute path. Prefer the distro package over brew,
  # so the config survives a `brew cleanup` or a brew reinstall. This is
  # deliberately not `command -v`, which would depend on which sections of
  # this script have already run and modified PATH.
  local gh_path glab_path
  for c in /usr/bin/gh /home/linuxbrew/.linuxbrew/bin/gh; do
    [ -x "$c" ] && { gh_path="$c"; break; }
  done
  gh_path="${gh_path:-$(command -v gh || echo /usr/bin/gh)}"

  for c in /usr/bin/glab /home/linuxbrew/.linuxbrew/bin/glab; do
    [ -x "$c" ] && { glab_path="$c"; break; }
  done
  glab_path="${glab_path:-$(command -v glab || echo /usr/bin/glab)}"

  # Who commits is not this repository's to say. It comes from the overlay's
  # config.env, or from the environment. Signing is switched on only with a
  # key, because without one it makes every commit fail.
  if [ -n "${GIT_USER_NAME:-}" ] && [ -n "${GIT_USER_EMAIL:-}" ]; then
    git config --global user.name  "$GIT_USER_NAME"
    git config --global user.email "$GIT_USER_EMAIL"
  else
    skip "git identity: GIT_USER_NAME and GIT_USER_EMAIL are not set"
  fi
  if [ -n "${GIT_SIGNING_KEY:-}" ]; then
    git config --global user.signingkey "$GIT_SIGNING_KEY"
    git config --global commit.gpgsign true
  else
    skip "commit signing: GIT_SIGNING_KEY is not set"
  fi
  git config --global gpg.program gpg

  # Without a desktop there is no graphical passphrase prompt, and GPG then
  # fails to import or use a secret key with "Bad secret key", which says
  # nothing of the cause. A desktop has a prompt of its own, so leave it be.
  if is_desktop; then
    skip "gpg-agent: the desktop has its own passphrase prompt"
  elif [ -f "$HOME/.gnupg/gpg-agent.conf" ]; then
    skip "gpg-agent.conf exists"
  else
    install -d -m 0700 "$HOME/.gnupg"
    printf '%s\n' \
      "pinentry-program /usr/bin/pinentry-curses" \
      "allow-loopback-pinentry" > "$HOME/.gnupg/gpg-agent.conf"
    chmod 0600 "$HOME/.gnupg/gpg-agent.conf"
  fi

  git config --global core.editor nano
  git config --global core.longpaths true
  git config --global credential.useHttpPath true
  git config --global credential.azreposCredentialType oauth

  git config --global alias.a "add --all"
  git config --global alias.c "commit"
  git config --global alias.p "push"

  # Rebuild credential helpers against real paths, not brew's
  for host in "https://github.com" "https://gist.github.com"; do
    git config --global --unset-all "credential.${host}.helper" 2>/dev/null || true
    git config --global --add "credential.${host}.helper" ""
    git config --global --add "credential.${host}.helper" "!${gh_path} auth git-credential"
  done
  git config --global --unset-all "credential.https://gitlab.com.helper" 2>/dev/null || true
  git config --global --add "credential.https://gitlab.com.helper" ""
  git config --global --add "credential.https://gitlab.com.helper" "!${glab_path} auth git-credential"

  git config --global filter.lfs.process "git-lfs filter-process"
  git config --global filter.lfs.required true
  git config --global filter.lfs.clean "git-lfs clean -- %f"
  git config --global filter.lfs.smudge "git-lfs smudge -- %f"
}

section_ssh() {
  log "SSH directory permissions"
  mkdir -p "$HOME/.ssh"
  chmod 0700 "$HOME/.ssh"
  [ -f "$HOME/.ssh/id_ed25519" ]     && chmod 0600 "$HOME/.ssh/id_ed25519"
  [ -f "$HOME/.ssh/id_ed25519.pub" ] && chmod 0644 "$HOME/.ssh/id_ed25519.pub"
  [ -f "$HOME/.ssh/known_hosts" ]    && chmod 0644 "$HOME/.ssh/known_hosts"

  if [ ! -f "$HOME/.ssh/config" ]; then
    cat > "$HOME/.ssh/config" <<'EOF'
Host *
    AddKeysToAgent yes
    IdentityFile ~/.ssh/id_ed25519
    ServerAliveInterval 60

Host github.com
    User git
    IdentitiesOnly yes

Host gitlab.com
    User git
    IdentitiesOnly yes
EOF
    chmod 0600 "$HOME/.ssh/config"
  else
    chmod 0600 "$HOME/.ssh/config"
    skip "ssh config exists"
  fi

  if [ ! -f "$HOME/.ssh/id_ed25519" ]; then
    warn "no private key at ~/.ssh/id_ed25519 - copy it from a machine that has it"
  fi
}

section_overlay() {
  log "Overlay"

  if [ -z "$OVERLAY" ]; then
    skip "no overlay beside this repository, and DEVENV_OVERLAY is not set"
    return 0
  fi

  # overlay.sh was read before the sections ran, so that its recipes were
  # there for the bins section. Its own steps go in an overlay_run function.
  if declare -F overlay_run >/dev/null; then
    overlay_run
  else
    skip "${OVERLAY} has no overlay_run step"
  fi
}

section_verify() {
  log "Verification: listed in the manifest, missing from this machine"
  local missing=0
  # Two traps here, both of which made this check report the wrong answer.
  #
  # WSL appends the Windows PATH to the Linux PATH, so a tool installed only on
  # the Windows side still resolves. az and pwsh are the usual culprits, and
  # both are mandatory, so a Windows az would have passed this check on a box
  # with no Linux az at all. A /mnt/ resolution is not a provisioned Linux
  # toolchain, so count it as missing and say why.
  #
  # graphviz is checked as "dot" because the package ships dot, neato and
  # friends but never a binary called graphviz, so the package name could never
  # resolve and always reported missing.
  local resolved b cmds
  node_path
  mapfile -t cmds < <({
    manifest commands
    manifest bins
    if is_desktop; then manifest desktop-bins; fi
  } | awk '!seen[$0]++')
  for b in "${cmds[@]}"; do
    resolved="$(command -v "$b" 2>/dev/null || true)"
    case "$resolved" in
      "")
        printf '  \033[0;31mmiss\033[0m %s\n' "$b"
        missing=1
        ;;
      /mnt/*)
        printf '  \033[0;31mmiss\033[0m %-14s (Windows side only: %s)\n' "$b" "$resolved"
        missing=1
        ;;
      *)
        printf '  \033[0;32mok\033[0m   %-14s %s\n' "$b" "$resolved"
        ;;
    esac
  done

  if [ -x "$HOME/.venvs/developer/bin/python" ]; then
    printf '  \033[0;32mok\033[0m   %-14s %s\n' "venv" \
      "$("$HOME/.venvs/developer/bin/python" -V 2>&1)"
  else
    printf '  \033[0;31mmiss\033[0m ~/.venvs/developer\n'; missing=1
  fi

  # Every entry of the manifest, by the source that installs it. The commands
  # above prove the tools people type; this proves the rest of the list.
  # PowerShell modules follow further down, because only pwsh can say which
  # of them it can load.
  local s want miss m
  for s in apt snap brew brew-cask uv-tools npm az-extensions; do
    want="$(expected "$s" | sorted)"
    [ -n "$want" ] || continue
    miss="$(LC_ALL=C comm -23 \
      <(printf '%s\n' "$want") \
      <(present "$s" 2>/dev/null | sorted))" || true
    if [ -z "$miss" ]; then
      printf '  \033[0;32mok\033[0m   %-14s %s listed, all present\n' \
        "$s" "$(printf '%s\n' "$want" | wc -l)"
    else
      while IFS= read -r m; do
        printf '  \033[0;31mmiss\033[0m %-14s %s\n' "$s" "$m"
      done <<<"$miss"
      missing=1
    fi
  done

  # The versions that uv, nvm and tenv must hold. That uv, node and terraform
  # resolve as commands says nothing about which versions are behind them, so
  # look where each keeps them, as the lang section does before it installs.
  local v pydir
  pydir="$(uv python dir 2>/dev/null || true)"
  for s in uv-pythons node terraform; do
    want="$(manifest "$s")"
    [ -n "$want" ] || continue
    miss=""
    while IFS= read -r v; do
      case "$s" in
        uv-pythons)
          compgen -G "${pydir:-/nonexistent}/cpython-${v}[.-]*" >/dev/null || miss+="${v} "
          ;;
        node)
          compgen -G "$HOME/.nvm/versions/node/v${v}*" >/dev/null || miss+="${v} "
          ;;
        terraform)
          [ -d "$HOME/.tenv/Terraform/${v}" ] || miss+="${v} "
          ;;
      esac
    done <<<"$want"
    if [ -z "$miss" ]; then
      printf '  \033[0;32mok\033[0m   %-14s %s listed, all present\n' \
        "$s" "$(printf '%s\n' "$want" | wc -l)"
    else
      for m in $miss; do
        printf '  \033[0;31mmiss\033[0m %-14s %s\n' "$s" "$m"
      done
      missing=1
    fi
  done

  if [ -x "$BREW" ]; then
    log "Binaries present in more than one place (first listed wins)"
    # PATH often names a directory twice, and /bin is /usr/bin, so count each
    # real place once.
    local places
    for b in gh starship just conftest trivy terraform-docs cloudflared; do
      places="$(type -a -p "$b" 2>/dev/null | sed 's#^/bin/#/usr/bin/#' | awk '!seen[$0]++')"
      if [ "$(printf '%s\n' "$places" | grep -c .)" -gt 1 ]; then
        printf '  %-14s %s\n' "$b" "$(printf '%s\n' "$places" | paste -sd' ')"
      fi
    done
  fi

  if [ -z "${GIT_SIGNING_KEY:-}" ]; then
    skip "gpg signing key: GIT_SIGNING_KEY is not set"
  elif gpg --list-secret-keys "$GIT_SIGNING_KEY" >/dev/null 2>&1; then
    printf '  \033[0;32mok\033[0m   gpg signing key present\n'
  else
    printf '  \033[0;31mmiss\033[0m gpg signing key %s not imported\n' "$GIT_SIGNING_KEY"
    missing=1
  fi

  # pwsh and az are mandatory, and so are these modules, so a machine without
  # them is not provisioned. Only ever check against a Linux pwsh.
  if linux_pwsh >/dev/null; then
    local modules
    mapfile -t modules < <(manifest psmodules)
    for m in "${modules[@]}"; do
      if ps_module_present "$m"; then
        printf '  \033[0;32mok\033[0m   %-14s %s\n' "psmodule" "$m"
      else
        printf '  \033[0;31mmiss\033[0m %-14s %s\n' "psmodule" "$m"
        missing=1
      fi
    done
  else
    printf '  \033[0;31mmiss\033[0m psmodules    (no Linux pwsh to check against)\n'
    missing=1
  fi

  if [ "$missing" = "0" ]; then
    log "All checks passed."
    return 0
  fi

  warn "Some items missing. Re-run, or install those individually."
  return 1
}

# The other half of verify. verify finds what the manifest lists and the
# machine lacks. drift finds what somebody installed and never wrote down,
# which is how the manifest goes out of date without anyone noticing.
section_drift() {
  log "Drift: on this machine, missing from the manifest"

  local s unknown extra e total=0 own=0
  for s in "${SOURCES[@]}"; do
    # Installed, in no manifest and not ignored.
    unknown="$(LC_ALL=C comm -23 \
        <(installed "$s" 2>/dev/null | sorted) \
        <(known "$s" | sorted) \
      | ignore_filter "$s")" || true
    [ -n "$unknown" ] || continue

    # Of those, what this machine holds as its own is not drift: what the
    # operating system came with, and any name added to the file by hand.
    extra="$(LC_ALL=C comm -23 \
        <(printf '%s\n' "$unknown") \
        <(cat "$(baseline_file "$s")" 2>/dev/null | sorted))" || true
    own=$((own + $(printf '%s\n' "$unknown" | grep -c .)))
    [ -n "$extra" ] || continue
    own=$((own - $(printf '%s\n' "$extra" | grep -c .)))

    while IFS= read -r e; do
      printf '  \033[0;33munlisted\033[0m %-14s %s\n' "$s" "$e"
      total=$((total + 1))
    done <<<"$extra"
  done

  # Say so every time, so that what a machine keeps for itself is never
  # forgotten.
  if [ "$own" -gt 0 ]; then
    skip "${own} more belong to this machine alone: ${STATE_DIR}"
  fi

  if [ "$total" = "0" ]; then
    log "Nothing unlisted."
    return 0
  fi

  warn "${total} installed but not listed. For each: list it in a manifest.ini, give it an [ignore] line with the reason, keep it for this machine alone, or remove it. README.md says how, under Verify and drift."
  return 1
}

# Record what the machine holds now as its own, so that drift never reports
# it. The driver does this before the first run on a new machine, when all of
# it came with the operating system. Run by name on a machine that is already
# in use, it accepts everything installed so far, listed or not.
section_baseline() {
  log "Baseline: what this machine holds before provisioning"

  local s
  mkdir -p "$STATE_DIR"
  for s in "${SOURCES[@]}"; do
    { installed "$s" 2>/dev/null || true; } | sorted > "$(baseline_file "$s")"
    printf '  %-14s %s\n' "$s" "$(wc -l < "$(baseline_file "$s")")"
  done
}

# The manifest itself: section names that nothing reads, standalone binaries
# without a recipe, and ignore lines for a source that does not exist.
section_check() {
  log "Manifest check"

  local bad=0 f s b fn
  for f in "${MANIFESTS[@]}"; do
    while IFS= read -r s; do
      case " ${MANIFEST_SECTIONS[*]} " in
        *" $s "*) ;;
        *) warn "${f}: unknown section [${s}]"; bad=1 ;;
      esac
    done < <(sed -n 's/^\[\(.*\)\][[:space:]]*$/\1/p' "$f")
  done

  while IFS= read -r b; do
    fn="bin_${b//-/_}"
    if ! declare -F "$fn" >/dev/null; then
      warn "${b} is listed as a binary and has no ${fn} recipe"
      bad=1
    fi
  done < <(manifest bins; manifest desktop-bins)

  while IFS= read -r s; do
    case " ${SOURCES[*]} " in
      *" ${s%%:*} "*) ;;
      *) warn "[ignore] '${s}' does not start with a source (${SOURCES[*]})"; bad=1 ;;
    esac
  done < <(manifest ignore)

  if [ "$bad" = "0" ]; then
    log "The manifest is consistent."
  fi
  return "$bad"
}

# ---------------------------------------------------------------------------
# Overlay steps
# ---------------------------------------------------------------------------

# Read here, after every helper and recipe above, so that overlay.sh can use
# them, add bin_<name> recipes of its own and define overlay_run.
if [ -n "$OVERLAY" ] && [ -f "$OVERLAY/overlay.sh" ]; then
  # shellcheck source=/dev/null
  . "$OVERLAY/overlay.sh"
fi

# ---------------------------------------------------------------------------
# Driver
# ---------------------------------------------------------------------------

# check and baseline are not here: they run only when named.
SECTIONS=(proxy apt repos bins lang venv brew psmodules azext desktop shell git ssh overlay verify drift)

if [ "${1:-}" = "--list" ]; then
  printf '%s\n' "${SECTIONS[@]}"
  exit 0
fi

# The first full run on a machine: before anything is installed, record what
# the operating system came with. The managed block in .bashrc marks a machine
# that an earlier version of this script has already provisioned, where the
# same record would hide everything installed by hand since.
if [ "$#" -eq 0 ] && [ ! -d "$STATE_DIR" ] \
    && ! grep -qF "# >>> bootstrap managed >>>" "$HOME/.bashrc" 2>/dev/null; then
  section_baseline
fi

if [ "$#" -gt 0 ]; then
  SECTIONS=("$@")
fi

# verify, drift and check report rather than provision, so let their result
# set the exit status without aborting whatever was queued behind them. Every
# other section keeps the set -e behaviour, where a genuine failure stops the
# run.
REPORT_RC=0

for s in "${SECTIONS[@]}"; do
  if ! declare -F "section_${s}" >/dev/null; then
    warn "unknown section: ${s}"
    continue
  fi

  case "$s" in
    verify|drift|check) "section_${s}" || REPORT_RC=1 ;;
    *)                  "section_${s}" ;;
  esac
done

log "Done. Open a new shell, or run: source ~/.bashrc"
exit "$REPORT_RC"
