#!/usr/bin/env bash
# code-remote bootstrap — runs ON THE REMOTE host, from the cloned repo
# (~/code-remote). Idempotent: safe to re-run at any time. Everything
# declarative lives in flake.nix + home/; this script is the thin imperative
# residue nix cannot express: git identity seed, base tools, nix install,
# HM activation, zsh login shell, pi, nvim plugin fetch + warm-up, user linger.
set -euo pipefail

# nix version ON THE HOSTS must match the nix that computes flake.lock on
# the desktop (the lock producer): narHash in the lock is only reproducible
# across identical nix generations (the NAR serialization ordering changed
# between 2.32 and 2.35 — same tree, different hash). Bump this TOGETHER with
# the desktop's nix, then re-run `nix flake update` on the desktop.
NIX_VERSION=2.32.4

BIN="$HOME/.local/bin"
TMP="$(mktemp -d)"
SRCDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
trap 'rm -rf "$TMP"' EXIT

# profile dirs may not exist yet on a fresh host — add what does, for the
# tools this script itself needs (nix, pi) and the shims
for p in /nix/var/nix/profiles/default/bin "$HOME/.nix-profile/bin" "$HOME/.pi/agent/bin" "$BIN"; do
  [ -d "$p" ] && export PATH="$p:$PATH"
done

info() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m  ✓\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m  !\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m  ✗\033[0m %s\n' "$*"; exit 1; }

have() { command -v "$1" >/dev/null 2>&1; }

ARCH="$(uname -m)"
case "$ARCH" in
  x86_64 | aarch64) ;;
  *) die "unsupported architecture: $ARCH" ;;
esac

fetch() { curl -fsSL -o "$2" "$1" || die "download failed: $1"; }

# --- per-host identity for the HM profile -------------------------------------
# The identity file must be STAGED (git add): a flake in a git tree is sourced
# from the git index — an untracked file is invisible to nix.
REPO_ROOT=""
stage_remote_user() {
  REPO_ROOT="$(cd "$SRCDIR/.." && pwd)"
  [ -d "$REPO_ROOT/.git" ] || die "bootstrap must run from a code-remote git clone (got: $REPO_ROOT)"
  printf '{ name = "%s"; home = "%s"; }\n' "$(id -un)" "$HOME" \
    > "$REPO_ROOT/home/remote-user.nix"
  git -C "$REPO_ROOT" add -f home/remote-user.nix
  ok "host identity staged ($(id -un) @ $HOME)"
}

# --- git identity (pre-HM) ----------------------------------------------------
# HM puts the same identity into ~/.config/git/config, but only ~10 min into a
# fresh bootstrap (nix install + closure downloads) — commits made before that
# would get git's fallback identity ("Ubuntu <user@host>"). Seed the exact
# file HM will take over; keep name/email in sync with home/remote-default.nix.
GIT_NAME="Ruben Hutter"
GIT_EMAIL="ruben.hutter@rubenhutter.ch"
seed_git_identity() {
  local cfg="$HOME/.config/git/config"
  [ -f "$cfg" ] && return 0 # exists (HM-managed or user-provided) — leave it
  mkdir -p "$(dirname "$cfg")"
  printf '[user]\n\tname = %s\n\temail = %s\n' "$GIT_NAME" "$GIT_EMAIL" > "$cfg"
  ok "git identity seeded ($GIT_NAME <$GIT_EMAIL>)"
}

# --- base prerequisites -------------------------------------------------------
wait_pkg_lock() { # fresh Ubuntu boots run apt-daily/unattended-upgrades first
  have apt-get || return 0
  local waited=0
  while :; do
    if have fuser; then
      sudo fuser /var/lib/dpkg/lock-frontend /var/lib/apt/lists/lock >/dev/null 2>&1 || return 0
    else
      ps -eo comm= | grep -qxE 'apt-get|apt|dpkg|unattended-upgr' || return 0
    fi
    if [ "$waited" -eq 0 ]; then info "apt busy (first-boot unattended-upgrade?) — waiting"; fi
    [ "$waited" -ge 300 ] && { warn "apt lock still held after 5 min — trying anyway"; return 0; }
    sleep 10; waited=$((waited + 10))
  done
}

pkg_install() {
  local pkgs="$1"
  if ! have sudo; then
    warn "no sudo — cannot install: $pkgs"
    return 1
  fi
  have apt-get || { warn "no apt-get — Debian/Ubuntu only; install manually: $pkgs"; return 1; }
  wait_pkg_lock && sudo apt-get update -qq && sudo apt-get install -y $pkgs
}

ensure_base() {
  local missing="" t
  for t in git curl tar unzip; do
    have "$t" || missing="$missing $t"
  done
  if [ -n "$missing" ]; then
    warn "missing base tools:$missing"
    pkg_install "$missing" || die "these are required to bootstrap:$missing"
  fi
}

# --- nix (official installer; needs sudo once for /nix) -----------------------
install_nix() {
  local nixbin found=""
  for nixbin in /nix/var/nix/profiles/default/bin/nix "$HOME/.nix-profile/bin/nix"; do
    if [ -x "$nixbin" ]; then
      found=1
      if "$nixbin" --version 2>/dev/null | grep -q "$NIX_VERSION"; then
        ok "nix present ($("$nixbin" --version 2>/dev/null))"
        return
      fi
      warn "nix version mismatch: $("$nixbin" --version 2>/dev/null) != $NIX_VERSION — must match the lock-producing desktop nix"
      break
    fi
  done
  if ! have sudo; then
    die "no sudo — nix needs to create /nix; give the user sudo or install nix manually"
  fi
  [ -d /run/systemd/system ] || die "no systemd — the nix multi-user install needs it (VM/server, not a bare container)"
  if [ -n "$found" ]; then
    info "reinstalling nix $NIX_VERSION (version self-heal — official installer, multi-user)"
  else
    info "installing nix $NIX_VERSION (official installer, multi-user — takes a minute)"
  fi
  fetch "https://releases.nixos.org/nix/nix-$NIX_VERSION/install" "$TMP/nix-install"
  sh "$TMP/nix-install" --daemon --yes || die "nix install failed" # --yes: unattended
  ok "nix $NIX_VERSION installed"
  export PATH="/nix/var/nix/profiles/default/bin:$HOME/.nix-profile/bin:$PATH"
}

# --- pre-existing nix profile repairs -----------------------------------------
# Profiles migrated from nix-env can contain clang and binutils at the same
# priority. Both provide bin/as: nix profile rejects that pair on EVERY later
# rebuild, including HM's removal of its old home-manager-path. Move only the
# existing clang element to a unique lower priority, retaining its exact store
# paths (and therefore every output and its locked version).
repair_clang_binutils_profile_collision() {
  local profile="${1:-$HOME/.nix-profile}"
  [ -e "$profile/manifest.json" ] || return 0

  local manifest="$TMP/nix-profile-elements.json"
  if ! nix profile list --json --profile "$profile" >"$manifest" 2>/dev/null; then
    warn "could not inspect existing nix profile — activation will retry it"
    return 0
  fi

  local repair
  if ! repair="$(CODE_REMOTE_PROFILE_JSON="$manifest" nix eval --impure --raw --expr '
    let
      profile = builtins.fromJSON (builtins.readFile (builtins.getEnv "CODE_REMOTE_PROFILE_JSON"));
      elements = builtins.attrValues profile.elements;
      priority = element: element.priority or 5;
      wrappers = name: builtins.filter
        (element: builtins.any
          (path: builtins.match (".*-" + name + "-wrapper-[0-9.]+") path != null)
          element.storePaths)
        elements;
      clang = wrappers "clang";
      binutils = wrappers "binutils";
      maxPriority =
        if elements == [] then 0
        else builtins.head (builtins.sort (a: b: a > b) (map priority elements));
      paths = element: builtins.concatStringsSep " " element.storePaths;
    in
      if builtins.length clang == 1
         && builtins.length binutils == 1
         && (builtins.head clang).storePaths != (builtins.head binutils).storePaths
         && priority (builtins.head clang) == priority (builtins.head binutils)
      then builtins.concatStringsSep "\n" [
        (toString (maxPriority + 1))
        (paths (builtins.head binutils))
        (paths (builtins.head clang))
      ]
      else ""
  ')"; then
    warn "could not evaluate existing nix profile — activation will retry it"
    return 0
  fi
  [ -n "$repair" ] || return 0

  local -a repair_lines binutils_paths clang_paths
  mapfile -t repair_lines <<<"$repair"
  local new_priority="${repair_lines[0]}"
  read -r -a binutils_paths <<<"${repair_lines[1]}"
  read -r -a clang_paths <<<"${repair_lines[2]}"

  # Check both actual files instead of assuming future wrapper layouts still
  # collide on bin/as.
  local clang_wrapper="" path
  for path in "${clang_paths[@]}"; do
    if [ -e "$path/bin/as" ]; then clang_wrapper="$path"; break; fi
  done
  [ -n "$clang_wrapper" ] || return 0

  local binutils_wrapper=""
  for path in "${binutils_paths[@]}"; do
    if [ -e "$path/bin/as" ]; then binutils_wrapper="$path"; break; fi
  done
  [ -n "$binutils_wrapper" ] || return 0

  info "repairing pre-existing clang/binutils bin/as collision (clang priority $new_priority)"
  nix profile remove --profile "$profile" "$clang_wrapper" \
    || die "could not remove existing clang entry for profile repair"
  nix profile add --profile "$profile" --priority "$new_priority" "${clang_paths[@]}" \
    || die "could not restore clang after profile repair (store paths: ${clang_paths[*]})"
  ok "existing clang/binutils preserved; nix profile can rebuild"
}

# --- home-manager -------------------------------------------------------------
hm_switch() {
  [ -n "$REPO_ROOT" ] || stage_remote_user
  # flakes must be on for the build; via env, NOT nix.conf — home-manager owns
  # ~/.config/nix/nix.conf after activation and aborts on conflicts
  export NIX_CONFIG="experimental-features = nix-command flakes"
  # conflicting pre-HM dotfiles are moved to <path>.pre-home-manager by
  # activation instead of aborting (all the standalone CLI's `-b` flag does)
  export HOME_MANAGER_BACKUP_EXT=pre-home-manager
  have nix || die "nix not on PATH — install failed?"
  repair_clang_binutils_profile_collision
  local cfg=remote
  [ "$ARCH" = "aarch64" ] && cfg=remote-aarch64
  info "building home-manager generation ($cfg) — mostly cache.nixos.org downloads"
  local out gen
  out="$(nix build "$REPO_ROOT#homeConfigurations.$cfg.activationPackage" \
    --no-link --print-out-paths)" || die "home-manager build failed (see error above)"
  gen="$(printf '%s\n' "$out" | tail -1)"
  info "activating generation"
  "$gen/activate" || die "activation failed (see conflicting-file errors above)"
  export PATH="$HOME/.nix-profile/bin:$PATH" # created by THIS activation — the early loop missed it
  ok "home-manager active ($(readlink "$HOME/.nix-profile" 2>/dev/null | grep -oE 'home-manager-generation|[0-9]+-link' || echo 'generation set'))"
}

# --- login shell (zsh) ---------------------------------------------------------
# ssh spawns the passwd shell — without this, ssh logins would still land in
# bash even though zsh + its config are installed. Boot/systemd are unaffected
# (they never use the user's login shell), and scripts keep running bash
# explicitly. The PROFILE path is the chsh target (stable across rebuilds,
# unlike the store path); chsh requires it listed in /etc/shells first.
enable_zsh_login_shell() {
  local zshbin="$HOME/.nix-profile/bin/zsh"
  [ -x "$zshbin" ] || { warn "zsh not in the nix profile — login shell unchanged"; return 0; }
  if ! grep -qxF "$zshbin" /etc/shells 2>/dev/null; then
    if have sudo; then
      if echo "$zshbin" | sudo tee -a /etc/shells >/dev/null; then
        ok "zsh added to /etc/shells"
      else
        warn "could not write /etc/shells — chsh would reject the nix zsh"
      fi
    else
      warn "no sudo — cannot add $zshbin to /etc/shells"
    fi
  fi
  if have sudo && [ "$(getent passwd "$(id -un)" | cut -d: -f7)" != "$zshbin" ]; then
    if sudo chsh -s "$zshbin" "$(id -un)" >/dev/null 2>&1; then
      ok "login shell set to zsh (effective on the next ssh login)"
    else
      warn "chsh failed — login shell unchanged (run: sudo chsh -s $zshbin)"
    fi
  fi
}

# --- user linger ---------------------------------------------------------------
# tmux >= 3.8 spawns panes as systemd user scopes; without linger, the user
# manager stops when the ssh session closes and kills detached tmux servers.
enable_linger() {
  loginctl show-user "$(id -un)" --property=Linger 2>/dev/null | grep -q yes && return 0
  if have sudo && sudo loginctl enable-linger "$(id -un)" 2>/dev/null; then
    ok "user linger enabled (tmux survives ssh disconnects)"
  else
    warn "could not enable linger — detached tmux sessions die on disconnect"
  fi
}

# --- pi (not in nixpkgs — official install.sh into ~/.pi/agent/bin) -----------
install_pi() {
  if have pi && pi --version >/dev/null 2>&1; then
    if pi update </dev/null >/dev/null 2>&1; then
      ok "pi updated ($(pi --version 2>/dev/null | head -1))"
    else
      ok "pi present ($(pi --version 2>/dev/null | head -1))"
    fi
  # setsid: no controlling tty → pi's installer skips its [y/n] menus and
  # takes the default action — keeps this flow unattended
  elif curl -fsSL https://pi.dev/install.sh | setsid sh; then
    ok "pi installed"
  else
    warn "pi install failed (continuing without it)"
    return 0
  fi
  export PATH="$HOME/.pi/agent/bin:$PATH" # so the reconcile below and later steps see it
  # settings.json may declare packages (themes, extensions) — reconcile them
  pi update --extensions </dev/null >/dev/null 2>&1 \
    || warn "pi package reconcile failed (run manually: pi update --extensions)"
}

# --- nvim plugins (versions pinned by the desktop lazy-lock.json) -------------
# :Lazy restore installs exactly the commits from lazy-lock.json. :Lazy sync
# would instead UPDATE plugins to their spec branch HEAD — nvim-treesitter's
# default branch is the rewritten `main` (no nvim-treesitter.configs), which
# breaks the config's legacy-API after/plugin files. (lazy's trailing attempt
# to rewrite the read-only store lockfile errors harmlessly; nothing to write.)
nvim_lazy_restore() {
  have nvim || { warn "nvim not on PATH — skipping lazy restore"; return 0; }
  if nvim --headless "+Lazy! restore" +qa >/dev/null 2>&1; then
    ok "nvim plugins (lazy restore, pinned by lazy-lock.json)"
  else
    warn "lazy restore failed — run inside nvim: :Lazy! restore"
  fi
}

# --- nvim warm-up -------------------------------------------------------------
# First config load triggers async installs (mason LSP servers, treesitter
# parsers, copilot) — do them HERE, headlessly, so the first interactive open
# (possibly pi's ctrl+g editor) isn't eaten by install popups. mason-lspconfig
# SKIPS ensure_installed in headless mode, so drive its settings directly.
# Two passes — single-attempt races (observed with tinymist) retry here.
nvim_warmup() {
  have nvim || { warn "nvim not on PATH — skipping warm-up"; return 0; }
  local scratch warm pass
  scratch="$(mktemp --suffix=.md)"
  warm="$(mktemp)"
  cat >"$warm" <<'EOF'
local mappings = require("mason-lspconfig.mappings")
local settings = require("mason-lspconfig.settings")
local reg = require("mason-registry")
local function install_missing()
  local n = 0
  for _, server in ipairs(settings.current.ensure_installed) do
    local ok, pkg = pcall(function()
      local name = mappings.get_mason_map().lspconfig_to_package[server] or server
      local p = reg.get_package(name)
      if not p:is_installed() then p:install() end
      return true
    end)
    if ok then n = n + 1 end
  end
  return n
end
reg.refresh(function() install_missing() end)
local last, stable, waited = -1, 0, 0
while stable < 5 and waited < 420 do
  local ok, count = pcall(function() return #reg.get_installed_package_names() end)
  if ok then
    if count == last then stable = stable + 1 else stable = 0 end
    last = count
  end
  vim.wait(3000)
  waited = waited + 3
end
print(("warmup: %d mason packages (%ds)"):format(last, waited))
vim.cmd("qa!")
EOF
  for pass in 1 2; do
    info "nvim warm-up pass $pass — first-ever run takes a few minutes"
    if nvim --headless "$scratch" -c "luafile $warm" >/dev/null 2>&1; then
      ok "warm-up pass $pass done"
    else
      warn "warm-up pass $pass incomplete — first interactive open finishes the rest"
    fi
  done
  rm -f "$scratch" "$warm"
}

# --- main ---------------------------------------------------------------------
# Guarded so the regression tests can source individual functions without
# running the host-mutating bootstrap.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  seed_git_identity # before the long steps: closes the no-identity window
  ensure_base
  install_nix
  stage_remote_user
  hm_switch
  enable_zsh_login_shell
  install_pi
  nvim_lazy_restore
  nvim_warmup
  enable_linger

  info "bootstrap done."
fi
