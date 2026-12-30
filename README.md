<div align="center">
  <a href="https://libredevops.org">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="https://libredevops.org/assets/libre-devops-white.png">
      <img alt="Libre DevOps" src="https://libredevops.org/assets/libre-devops-black.png" width="300">
    </picture>
  </a>
</div>

# Developer Environment

The Libre DevOps developer environment: one list of what a development machine
needs, and a script that makes an Ubuntu machine match it.

[![CI](https://github.com/libre-devops/developer-environment/actions/workflows/ci.yml/badge.svg)](https://github.com/libre-devops/developer-environment/actions/workflows/ci.yml)
[![License](https://img.shields.io/github/license/libre-devops/developer-environment)](./LICENSE)

---

## Quick start

On Ubuntu 26.04, on a laptop or in WSL2:

```bash
git clone https://github.com/libre-devops/developer-environment.git ~/src/developer-environment
cd ~/src/developer-environment
./bootstrap.sh
```

The script is idempotent. Run it again after a partial failure, or after
editing the list.

```bash
./bootstrap.sh --list          # show the sections without running anything
./bootstrap.sh apt repos       # run only those two
./bootstrap.sh verify          # what the list has and the machine lacks
./bootstrap.sh drift           # what the machine has and the list lacks
```

Sections run in this order: `proxy`, `apt`, `repos`, `bins`, `lang`, `venv`,
`brew`, `psmodules`, `azext`, `desktop`, `shell`, `git`, `ssh`, `overlay`,
`verify`, `drift`. Two more run only by name: `check` and `baseline`.

Most sections need `sudo`. On a machine without passwordless sudo, run the
script from an interactive terminal so it can prompt.

## The manifest

[manifest.ini](./manifest.ini) is the list. `bootstrap.sh` holds how to install
things, never which things. To add a tool, add a line under the section that
installs it, and a comment when the name does not say why it is there.

| Section | Installed by |
| --- | --- |
| `apt` | The Ubuntu archive |
| `apt-vendor` | Vendor repositories: Microsoft, GitHub, Puppet, Cloudflare, Aqua |
| `bins` | A release download, by a `bin_<name>` recipe in the script |
| `desktop-apt`, `desktop-bins`, `desktop-snap` | The archive, a recipe and the Snap Store, on a machine with a desktop only |
| `brew`, `brew-cask` | Homebrew |
| `uv-pythons`, `uv-tools`, `venv` | uv: Pythons, command line tools, and the shared virtualenv at `~/.venvs/developer` |
| `node`, `npm` | nvm, then npm into the newest Node.js |
| `terraform` | tenv |
| `az-extensions` | `az extension add` |
| `psmodules` | The PowerShell Gallery, at user scope |
| `secrets` | Nothing: names for the template in `~/.config/shell/secrets.env` |
| `commands` | Nothing: commands that `verify` expects to resolve |
| `ignore` | Nothing: what `drift` must not report, each with its reason |

`pwsh` and `az` are not optional. A machine without them is not provisioned.

## Verify and drift

The two checks are opposites, and both exit non-zero when they find something,
so either can gate.

`verify` reads the manifest and names what the machine lacks: a command that
does not resolve, a package, tool, extension or module that is not installed,
a Python, Node.js or Terraform version that its manager does not hold.

`drift` reads the machine and names what the manifest lacks: anything somebody
installed by hand with apt, snap, Homebrew, uv, npm, `az extension add` or
`Install-Module`, or dropped into `~/.local/bin`. This is how the list stays
true. For each line it prints, do one of four things:

1. Add it to the manifest, because every machine should have it.
2. Add an `[ignore]` line with the reason, because it is not a choice.
3. Keep it for this machine alone: add its name to the file for its source in
   `~/.local/state/developer-environment`, for example `baseline-apt.txt` or
   `baseline-brew.txt`. Other machines still report it.
4. Remove it from the machine.

For apt, `drift` looks only at packages marked as manually installed, and not
at the base system. The first full run on a new machine also records what the
operating system came with, in those same files, so the installer's own
packages and snaps are never reported. `drift` ends by saying how many things
the machine keeps for itself.

`drift` sees those sources and no others. A tool unpacked by hand somewhere
else, outside a package manager and outside `~/.local/bin`, is invisible to
it. Link such a tool into `~/.local/bin` and `drift` will name it.

## A private overlay

The manifest here is the shared toolchain. Whatever is yours alone goes in an
overlay: a directory with any of these three files.

| File | Purpose |
| --- | --- |
| `manifest.ini` | More entries, under the same section names. They are added to this repository's. |
| `config.env` | Settings: `GIT_USER_NAME`, `GIT_USER_EMAIL`, `GIT_SIGNING_KEY`. |
| `overlay.sh` | More `bin_<name>` recipes, and an `overlay_run` function for steps of your own. |

The script finds an overlay cloned beside this repository and named
`developer-environment-private`, or the directory in `DEVENV_OVERLAY`.

```bash
git clone git@github.com:<you>/developer-environment-private.git ~/src/developer-environment-private
~/src/developer-environment/bootstrap.sh
```

Without an overlay the script sets no git identity and switches on no commit
signing.

## Configuration

All configuration is by environment variable, so the same script works on a
personal machine and behind a corporate proxy.

| Variable | Default | Purpose |
| --- | --- | --- |
| `PROXY` | empty | Corporate proxy, for example `http://127.0.0.1:3128`. Written to apt config and `/etc/environment`. Leave empty on a personal machine. |
| `CORP_CA` | empty | Path to a corporate root CA to add to the system trust store. |
| `REPO_SUITE` | `noble` | Suite to request from third-party apt repos. Vendors lag a new LTS, so 26.04 borrows `noble`. Set to `auto` once they publish `resolute`. |
| `INSTALL_BREW` | `true` | Install Homebrew and its formulae. |
| `VENV_PYTHON` | `3.12` | Python version for the shared developer virtualenv. |
| `DEVENV_OVERLAY` | the sibling `-private` clone | Path to a private overlay. |
| `DEVENV_DESKTOP` | `auto` | `true` or `false` forces the `desktop` section on or off. `auto` runs it where a desktop session is installed and the machine is not WSL. |

Example, on the corporate Windows build:

```bash
PROXY="http://127.0.0.1:3128" CORP_CA="/mnt/c/certs/corp-root.crt" ./bootstrap.sh
```

## Secrets

No secrets belong in this repository, or in an overlay. Real values live in
`~/.config/shell/secrets.env` at mode 0600, sourced from `.bashrc` and never
committed. `bootstrap.sh` creates that file on first run as a template of
commented-out variable names, taken from the `secrets` section. `.gitignore`
covers `secrets.env`, `.env`, `*.key`, `*.asc` and `*.pem`.

Smoke tests for the credentials the environment depends on:

```bash
ssh -T git@github.com
echo test | gpg --clearsign > /dev/null
git -C ~/src/developer-environment commit --allow-empty -m 'signing test'
```

## Targets

| Target | State |
| --- | --- |
| Ubuntu 26.04 LTS, on a laptop or a virtual machine | Supported |
| Ubuntu 26.04 LTS on WSL2 | Supported |
| A corporate Windows build with WSL behind a CNTLM proxy | `PROXY` and `CORP_CA`; an apt based distribution only |
| A container image or devcontainer | Planned |
| An Ansible role | Planned |
| Nix or NixOS | Not planned |

Nix was weighed and left out. It would be a second list to keep level with this
one, because the corporate targets cannot install it. Several tools here (tenv,
uv, nvm, `az extension add`) fetch ordinary Linux binaries, which NixOS does not
run as they come.

Work inside the Linux filesystem. Repositories belong under `~/src/`. Working
under `/mnt/c` in WSL makes git pathologically slow over the 9p bridge and
introduces CRLF line endings that break shebangs.

## Licence

[MIT](./LICENSE).
