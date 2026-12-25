# Declarative remote environment for non-NixOS coding VMs: headless, zsh
# login shell (same live config as the desktop — the cfg input; bash is
# deliberately NOT configured), shared configs (nvim, starship.toml, lfrc,
# btop/htop) from the nixos-config flake input — one canonical copy, pinned
# by flake lock. nvim comes from the cfg input (live fedora dotfiles)
# instead — see below.
#
# Host identity (username/homeDirectory) comes from home/remote-user.nix,
# written and STAGED by the bootstrap on the target host — a flake in a git
# tree is sourced from the git index, so an untracked file would be invisible
# to nix. Falls back to ruben so the flake still evaluates locally.
{
  config,
  pkgs,
  lib,
  # flake inputs, passed via extraSpecialArgs from flake.nix
  scripts,
  skills,
  nixos-config,
  cfg,
  ...
}:

let
  remoteUser =
    if builtins.pathExists ./remote-user.nix
    then import ./remote-user.nix
    else {
      name = "ruben";
      home = "/home/ruben";
    };

  # judge model for the glm-auto.ts pi extension (synced from the local
  # machine's ~/.pi/agent/extensions by bin/code-remote) — must match the
  # extension's PI_AUTO_JUDGE_MODEL default; change both together
  glmJudgeModel = "qwen2.5:1.5b-instruct";

  # nvim version pin: the cfg nvim config (compat shims in lua/buba/
  # compat.lua + lazy-lock.json plugin pins) is known-good with this minor
  # series — the same one the fedora desktop runs (F44 ships 0.12). nvim
  # itself comes from the locked nixpkgs, which floats on `nix flake
  # update`; the assertion below turns a silent jump (e.g. to 0.13, where
  # vim.tbl_flatten is removed) into a loud build failure instead of a
  # subtly broken editor on the remote. Bump ONLY after testing the new
  # nvim against the desktop config (checkhealth + telescope/treesitter
  # smoke test) and bumping cfg if the compat shim / lazy-lock need it.
  supportedNvimVersion = "0.12.";
in
{
  home.username = remoteUser.name;
  home.homeDirectory = remoteUser.home;
  home.stateVersion = "25.11";

  home.sessionVariables.EDITOR = "nvim";

  # Explicit PATH order (not sessionPath): ~/.local/bin must stay FIRST so
  # the wl-copy OSC52 shim shadows the profile's real wl-copy on headless
  # hosts; ~/.nix-profile/bin is spelled out so PATH never depends on the
  # system nix profile.d script (absent on single-user nix installs).
  home.sessionVariables.PATH =
    "$HOME/.local/bin:$HOME/.pi/agent/bin:$HOME/.nix-profile/bin:$PATH";

  # git — same settings as the desktop, except signing off (no gpg keys on
  # remotes). bootstrap.sh seeds the same identity pre-activation; keep the
  # two in sync.
  programs.git = {
    enable = true;
    settings = {
      user = {
        name = "Ruben Hutter";
        email = "ruben.hutter@rubenhutter.ch";
      };
      commit.gpgSign = false;
      init.defaultBranch = "main";
      pull.rebase = false;
    };
    ignores = [
      "**/.claude/settings.local.json"
    ];
  };

  # gh credential helper for git: gh auth itself is provisioned by
  # bin/code-remote (PAT from local pass → `gh auth login --with-token`).
  # Lets git push/pull over https non-interactively (agents, scripts).
  programs.gh.enable = true;

  # nvim version pin (see supportedNvimVersion in let) — enforced via
  # home-manager's assertion machinery: failed assertions abort the build
  assertions = [
    {
      assertion = lib.hasPrefix supportedNvimVersion pkgs.neovim-unwrapped.version;
      message = ''
        nixpkgs now ships neovim ${pkgs.neovim-unwrapped.version}, but the cfg
        nvim config is known-good with ${supportedNvimVersion}x only — pin
        nixpkgs back in flake.lock, or test the new nvim against the config
        and bump cfg + supportedNvimVersion together
      '';
    }
  ];

  # nvim: full config from the cfg input — the live fedora ~/.cfg dotfiles,
  # so remotes run exactly what the desktop runs (below, in home.file);
  # store-symlinked; plugins resolved at runtime by lazy.nvim, pinned by its
  # lazy-lock.json. No embedded interpreters on headless remotes.
  # Version: whatever the locked nixpkgs ships (0.12.6 — same as the F44
  # desktop; see supportedNvimVersion assertion above).
  programs.neovim = {
    enable = true;
    withRuby = false;
    withPython3 = false;
  };

  # HM-managed files (one home.file definition — same-module duplicates are
  # a module-system error):
  # - nvim config + zsh (.zshrc, .zsh with aliases/functions) from the cfg
  #   input (live ~/.cfg), starship.toml (headless variant) from the
  #   nixos-config input
  # - repo-local headless glue: .zprofile (login-shell env — the desktop
  #   .zprofile boots niri and is NOT used here) and .zshenv (PATH for
  #   one-shot `ssh host cmd`, which loads nothing else)
  # - ~/scripts: executables from the scripts input (cht.sh, tmux session
  #   manager, wtree, ...)
  # - ~/.agents/skills: the skills/ subtree — one store symlink, read-only
  #   by design (update via `nix flake update` + re-run bootstrap)
  # - ~/.local/bin/wl-copy: OSC52 clipboard shim (see inside)
  home.file = {
    ".config/nvim".source = cfg + "/.config/nvim";
    ".config/starship.toml".source = nixos-config + "/home/programs/assets/starship.toml";

    # zsh — the login/interactive shell, same live config as the desktop
    # (interactive polish in .zshrc; aliases + functions in .zsh/). The three
    # plugins (fzf-tab, autosuggestions, syntax-highlighting) are nixpkgs
    # packages below; the cfg .zshrc sources them from these profile paths
    # via fallbacks baked into the one canonical file. Login shell itself is
    # switched by the bootstrap (chsh) — HM cannot do that on non-NixOS.
    ".zshrc".source = cfg + "/.zshrc";
    ".zsh".source = cfg + "/.zsh";
    ".zprofile".text = ''
      # Headless login-shell env for zsh — repo-local glue (the desktop
      # .zprofile boots niri and is NOT used here). Sourced by login shells
      # (ssh, tmux panes); interactive polish lives in .zshrc.

      # state dirs zsh expects: compdump + shared history — zsh does not
      # create missing parent dirs
      mkdir -p "$HOME/.cache/zsh" "$HOME/.local/share/zsh"

      # nix daemon profile script (both nix profiles on PATH, XDG data dirs)
      [[ -e /nix/var/nix/profiles/default/etc/profile.d/nix-daemon.sh ]] \
          && . /nix/var/nix/profiles/default/etc/profile.d/nix-daemon.sh

      # HM session vars (PATH order from home.sessionVariables, EDITOR, XDG
      # dirs): .profile sources this for bash login shells, zsh ignores
      # .profile — so source it here as well.
      [ -r "$HOME/.nix-profile/etc/profile.d/hm-session-vars.sh" ] && \
          . "$HOME/.nix-profile/etc/profile.d/hm-session-vars.sh"

      # PATH (deduped via typeset -U), user dirs in front — same order as
      # home.sessionVariables.PATH; ~/.local/bin FIRST so the wl-copy OSC52
      # shim shadows any real wl-copy. $path UNQUOTED: in zsh a quoted array
      # ("$path") expands as ONE space-joined word and would corrupt PATH.
      typeset -U path PATH
      path=(
          "$HOME/.local/bin"
          "$HOME/.pi/agent/bin"
          "$HOME/.nix-profile/bin"
          $path
      )
    '';
    ".zshenv".text = ''
      # Sourced by EVERY zsh invocation — including the `zsh -c <cmd>` that
      # sshd runs for one-shot remote commands (`ssh host cmd` loads nothing
      # else): keep the nix-profile tools visible there. Mirrors
      # home.sessionVariables.PATH; system dirs stay behind the prepends.
      typeset -U path PATH
      path=(
          "$HOME/.local/bin"
          "$HOME/.pi/agent/bin"
          "$HOME/.nix-profile/bin"
          $path
      )
    '';
    ".agents/skills".source = "${skills}/skills";
    ".local/bin/wl-copy" = {
      text = ''
        #!/bin/sh
        # Headless hosts have no clipboard — pipe selections to tmux, which
        # forwards them to the attached terminal as OSC52 (load-buffer -w).
        # On a real Wayland session, defer to the real wl-copy (looked up in
        # fixed dirs, NOT via PATH — that would recurse onto this shim).
        if [ -n "''${WAYLAND_DISPLAY:-}" ]; then
            for d in "$HOME/.nix-profile/bin" /usr/bin /usr/local/bin /bin; do
                [ -x "$d/wl-copy" ] && exec "$d/wl-copy" "$@"
            done
        fi
        exec tmux load-buffer -w -
      '';
      executable = true;
    };
    # `wtree` as a plain command: ~/.local/bin is first on PATH, so agents'
    # non-interactive shells (which don't source the alias layer) and humans
    # get it alike. Points at the same store file as ~/scripts/wtree.sh.
    ".local/bin/wtree".source = scripts + "/wtree.sh";
  } // builtins.listToAttrs (
    map (script: {
      name = "scripts/${script}";
      value = {
        source = scripts + "/${script}";
        executable = true;
      };
    }) (builtins.attrNames (builtins.readDir scripts))
  );

  # bash: intentionally NOT configured — zsh is the login shell (bootstrap
  # chsh) and the only interactive shell humans and agents get; aliases,
  # functions and the tm picker all come from the cfg .zshrc/.zsh above.
  # The personal-alias data layer is ~/.bashrc-personal, pushed by
  # bin/code-remote and sourced by the cfg zshrc (see its comment there).

  programs.starship = {
    enable = true;
    enableFishIntegration = false;
  };

  programs.fzf.enable = true;

  # direnv + nix-direnv: `use flake` dev shells, cached so a VPS doesn't
  # re-evaluate on every cd
  programs.direnv = {
    enable = true;
    nix-direnv.enable = true;
  };

  # the nix daemon is installed by the bootstrap; this is just the HM-managed
  # CLI in the profile (required by the module, keeps `nix` on PATH)
  nix = {
    enable = true;
    package = pkgs.nix;
    settings.experimental-features = [
      "nix-command"
      "flakes"
    ];
  };

  # tmux — zsh panes (login shells), OSC52 yank for headless hosts (see wl-copy shim)
  programs.tmux = {
    enable = true;
    terminal = "screen-256color";
    baseIndex = 1;
    escapeTime = 0;
    keyMode = "vi";
    mouse = true;
    prefix = "C-a";

    plugins = with pkgs.tmuxPlugins; [
      sensible
      vim-tmux-navigator
      {
        plugin = catppuccin;
        extraConfig = ''
          # ported from the live desktop ~/.tmux.conf catppuccin block
          set -g @catppuccin_flavour 'mocha'
          set -g @catppuccin_window_status_style "basic"
          set -g @catppuccin_status_left_separator ""
          set -g @catppuccin_status_module_text_bg "default"
          set -g @catppuccin_status_application_icon_bg "default"
          set -g @catppuccin_status_application_icon_fg "#{@thm_maroon}"
          set -g @catppuccin_status_session_icon_bg "default"
          set -g @catppuccin_status_session_icon_fg "#{?client_prefix,#{@thm_red},#{@thm_green}}"
          set -g @catppuccin_status_host_icon_bg "default"
          set -g @catppuccin_status_host_icon_fg "#{@thm_mauve}"
          # show (short) hostname so remote machines are distinguishable
          set -g @catppuccin_host_text " #{host}"
          # status-right must be set HERE, not in extraConfig below: home-manager
          # emits extraConfig after all plugin run-shells, so a status-right set
          # there clobbers the #(continuum_save.sh) hook continuum prepends at
          # load — auto-save never fires and sessions are lost on reboot.
          # Desktop parity: application + session + host (no uptime module).
          set -g status-right "#{E:@catppuccin_status_application}"
          set -ag status-right "#{E:@catppuccin_status_session}"
          set -ag status-right "#{E:@catppuccin_status_host}"
        '';
      }
      {
        plugin = resurrect;
        extraConfig = ''
          # must be set BEFORE continuum loads: its background restore script
          # reads @continuum-restore at plugin-load time, and extraConfig loads
          # after all plugins (too late — restore would silently stay off)
          set -g @resurrect-capture-pane-contents 'on'
          set -g @continuum-restore 'on'
          set -g @continuum-save-interval '5'
        '';
      }
      continuum
    ];

    extraConfig = ''
      # Terminal colors
      set -ga terminal-overrides ",xterm-256color*:Tc"
      set-window-option -g window-style bg=terminal
      set-window-option -g window-active-style bg=terminal

      # OSC52 clipboard: tmux only forwards buffers when the OUTER terminal
      # advertises the Ms capability — stock terminfo does not, so declare it
      # (canonical xterm format; do NOT hardcode "c;" in the middle: strict
      # terminals misparse the resulting 4-field sequence). set-clipboard on
      # makes tmux also push its own buffer changes (the wl-copy shim's
      # load-buffer -w) as OSC52 to the attached terminal.
      set -as terminal-overrides ',*:Ms=\E]52;%p1%s;%p2%s\7'
      set -s set-clipboard on

      # OSC52 yank — explicit, NOT the tmux-yank plugin: the plugin detects
      # wl-copy via $WAYLAND_DISPLAY/$DISPLAY, which a headless host never
      # has, so its `y` binding would pipe to nothing. Pipe copy-mode y and
      # mouse drag through the shim instead (~/.local/bin/wl-copy).
      set -g copy-command "tmux load-buffer -w -"
      bind -T copy-mode-vi y send-keys -X copy-pipe-and-cancel "tmux load-buffer -w -"
      bind -T copy-mode-vi MouseDragEnd1Pane send-keys -X copy-pipe-and-cancel "tmux load-buffer -w -"

      set-environment -g COLORTERM truecolor
      # same order as sessionVariables.PATH above; $PATH here is the login
      # shell's startup PATH (profile already sourced)
      set-environment -g PATH "$HOME/.local/bin:$HOME/.pi/agent/bin:$HOME/.nix-profile/bin:$PATH"

      # zsh panes (login shells: .zprofile sets PATH/XDG, .zshrc loads
      # plugins + starship + the tm-guarded greeting). Store path — stable
      # until a nixpkgs bump; the same binary the bootstrap chsh targets via
      # ~/.nix-profile/bin/zsh.
      set -g default-shell ${pkgs.zsh}/bin/zsh

      set -g renumber-windows on

      # pass modified keys (Alt+Enter etc.) through to TUIs like pi
      set -s extended-keys on
      set -s extended-keys-format csi-u

      # Send prefix
      bind C-a send-prefix

      # Splitting panes
      unbind %
      bind | split-window -h -c "#{pane_current_path}"
      unbind '"'
      bind - split-window -v -c "#{pane_current_path}"

      # Reload config
      unbind r
      bind r source-file ~/.config/tmux/tmux.conf

      # Resize panes
      bind -r j resize-pane -D 5
      bind -r k resize-pane -U 5
      bind -r l resize-pane -R 5
      bind -r h resize-pane -L 5

      bind -r m resize-pane -Z

      # Vi copy mode — keep `y`/mouse-drag on the OSC52 pipe (rebinding them
      # to plain copy-selection silently disables clipboard forwarding)
      bind -T copy-mode-vi 'v' send -X begin-selection

      # focus events: TUIs see focus changes; the pi attention hook dequeues
      # an entry when its pane gets focus (pane-focus-in)
      set -g focus-events on

      # Custom scripts (~/scripts, from the scripts flake input)
      bind i run-shell "tmux neww $HOME/scripts/cht.sh"
      # unified jump box: pi attention entries on top (oldest-first), sessions
      # below — the Python rewrite (desktop parity; needs python3, see packages)
      bind -n M-f display-popup -E -w 60% -h 60% $HOME/scripts/tmux_session_manager.py

      # pi attention queue hooks (the script is DELETE-ONLY — entries are
      # created by pi's notify extension). Desktop parity minus walrus: the
      # walrus time tracker is a local cargo build, not packaged for remotes.
      set-hook -g client-session-changed "run-shell -b '$HOME/scripts/pi_attention_hook.sh client-session-changed #{hook_session_name}'"
      set-hook -g session-closed "run-shell -b '$HOME/scripts/pi_attention_hook.sh session-closed #{hook_session_name}'"
      set-hook -gw pane-focus-in "run-shell -b '$HOME/scripts/pi_attention_hook.sh pane-focus-in #{hook_pane}'"
      set-hook -gw pane-died "run-shell -b '$HOME/scripts/pi_attention_hook.sh prune-dead-panes'"
      set-hook -gw pane-exited "run-shell -b '$HOME/scripts/pi_attention_hook.sh prune-dead-panes'"
      set-hook -g after-kill-pane "run-shell -b '$HOME/scripts/pi_attention_hook.sh prune-dead-panes'"
      set-hook -g window-closed "run-shell -b '$HOME/scripts/pi_attention_hook.sh prune-dead-panes'"

      # Status bar config — status-right itself is set in the catppuccin plugin
      # block above (setting it here would clobber continuum's save hook)
      set -g status-right-length 100
      set -g status-left-length 100
      set -g status-left ""

      # --- float boxes: rounded border box around every window tab and badge --
      # 3 status rows: border / content / border — tightest possible with box
      # borders. Ported from the live desktop ~/.tmux.conf (unpadded
      # status-format variant). Replaces plain `set -g status on`.
      set -g @box_window_width "#{e|+:#{w:#{p-2:window_index}},#{e|+:1,#{w:#{=/7/…:window_name}}}}"
      set -g @box_application_width "#{e|+:#{w:#{E:@catppuccin_application_icon}},#{w:#{=/6/…:pane_current_command}}}"
      set -g @box_session_width "#{e|+:#{w:#{E:@catppuccin_session_icon}},#{w:#{=/6/…:session_name}}}"
      set -g @box_host_width "#{e|+:#{w:#{E:@catppuccin_host_icon}},#{w:#{=/5/…:host}}}"
      set -g status 3
      set -g status-style "bg=default,fg=#{@thm_fg}"  # transparent band (plugin sets opaque mantle otherwise)
      set -g @_ctp_status_bg "default"
      set -gF @box_fg "#{@thm_overlay_0}"      # box line (inactive)
      set -gF @box_fg_act "#{@thm_mauve}"     # box line (focused window)
      set -g status-format[0] "#[bg=default]#{W:#[range=window|#{window_index}]#[fg=#{?window_active,#{@box_fg_act},#{@box_fg}}]╭#{R:─,#{E:@box_window_width}}╮}#[align=right]#[fg=#{@box_fg}]╭#{R:─,#{E:@box_application_width}}╮#[fg=#{@box_fg}]╭#{R:─,#{E:@box_session_width}}╮#[fg=#{@box_fg}]╭#{R:─,#{E:@box_host_width}}╮"
      set -g status-format[1] "#[bg=default]#{W:#[range=window|#{window_index}]#[fg=#{?window_active,#{@box_fg_act},#{@box_fg}}]│#{?window_active,#[fg=#{@thm_mauve}],#[fg=#{@thm_overlay_2}]}#{p-2:window_index}#[fg=#{@thm_fg}] #{=/7/…:window_name}#[fg=#{?window_active,#{@box_fg_act},#{@box_fg}}]│}#[align=right]#[fg=#{@box_fg}]│#[fg=#{@thm_maroon}]#{E:@catppuccin_application_icon}#[fg=#{@thm_fg}]#{=/6/…:pane_current_command}#[fg=#{@box_fg}]│#[fg=#{@box_fg}]│#[fg=#{?client_prefix,#{@thm_red},#{@thm_green}}]#{E:@catppuccin_session_icon}#[fg=#{@thm_fg}]#{=/6/…:session_name}#[fg=#{@box_fg}]│#[fg=#{@box_fg}]│#[fg=#{@thm_mauve}]#{E:@catppuccin_host_icon}#[fg=#{@thm_fg}]#{=/5/…:host}#[fg=#{@box_fg}]│"
      set -g status-format[2] "#[bg=default]#{W:#[range=window|#{window_index}]#[fg=#{?window_active,#{@box_fg_act},#{@box_fg}}]╰#{R:─,#{E:@box_window_width}}╯}#[align=right]#[fg=#{@box_fg}]╰#{R:─,#{E:@box_application_width}}╯#[fg=#{@box_fg}]╰#{R:─,#{E:@box_session_width}}╯#[fg=#{@box_fg}]╰#{R:─,#{E:@box_host_width}}╯"

      # Resurrect/continuum settings live in the resurrect plugin block above
    '';
  };

  # small desktop-parity tools
  programs.lf.enable = true;
  programs.lf.extraConfig = builtins.readFile (nixos-config + "/home/programs/assets/lfrc");
  programs.bat.enable = true;
  programs.bat.config.theme = "Catppuccin Mocha";
  programs.lazygit = {
    enable = true;
    settings = {
      gui.skipRewordInEditorWarning = true;
      promptToReturnFromSubprocess = false;
    };
  };

  # btop/htop rewrite their configs on every in-TUI change — seed the shared
  # versions once, then the tools own them
  programs.btop.enable = true;
  home.activation.btopConfigSeed = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    CONFIG="$HOME/.config/btop/btop.conf"
    if [ ! -f "$CONFIG" ]; then
      $DRY_RUN_CMD mkdir -p "$HOME/.config/btop"
      $DRY_RUN_CMD install -m 644 ${nixos-config + "/home/programs/assets/btop.conf"} "$CONFIG"
    fi
  '';

  home.activation.htopConfigSeed = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    RC="$HOME/.config/htop/htoprc"
    if [ ! -f "$RC" ]; then
      $DRY_RUN_CMD mkdir -p "$HOME/.config/htop"
      $DRY_RUN_CMD install -m 644 ${nixos-config + "/home/programs/assets/htoprc"} "$RC"
    fi
  '';

  # --- ollama: local judge for the glm-auto.ts pi extension --------------------
  # The extension (synced by bin/code-remote) routes zai/auto prompts;
  # ambiguous-length ones are judged by this local model — free, private, no
  # API round-trip. Without the service the extension still works, via a
  # remote glm-5.3-flash judge call. CPU-only ollama build: the 1.5B judge
  # needs no GPU. Mirrors the extension's documented manual Ollama setup.
  systemd.user.services.ollama = {
    Unit.Description = "Ollama LLM server (local judge for the glm-auto pi extension)";
    Service = {
      ExecStart = "${pkgs.ollama}/bin/ollama serve";
      Environment = [
        "OLLAMA_HOST=127.0.0.1:11434"
        "OLLAMA_MODELS=%h/.local/share/ollama/models"
      ];
      Restart = "on-failure";
      RestartSec = 3;
    };
    Install.WantedBy = [ "default.target" ];
  };

  # Enable/start the service and pull the judge model once (~1GB, Q4 —
  # cached afterwards, so re-running bootstrap is a cheap no-op). MUST run
  # after reloadSystemd (the unit is only linked + started by that step —
  # note the lowercase "d", a wrong name here is silently ignored by the
  # DAG sort). Best-effort: a missing user systemd session or a failed pull
  # warns instead of aborting the whole activation.
  home.activation.ollamaJudgeModel = lib.hm.dag.entryAfter [ "onFilesChange" "reloadSystemd" ] ''
    if command -v systemctl >/dev/null; then
      systemctl --user enable --now ollama.service >/dev/null 2>&1 || true
    fi
    for _ in 1 2 3 4 5; do # give a fresh service a moment to listen
      $DRY_RUN_CMD ${pkgs.ollama}/bin/ollama list >/dev/null 2>&1 && break
      sleep 1
    done
    if ! $DRY_RUN_CMD ${pkgs.ollama}/bin/ollama list 2>/dev/null | grep -q '^${glmJudgeModel}'; then
      if $DRY_RUN_CMD ${pkgs.ollama}/bin/ollama pull ${glmJudgeModel}; then
        printf '  ✓ judge model pulled (%s)\n' "${glmJudgeModel}"
      else
        printf '  ! judge model pull failed (is ollama.service up? run: ollama pull ${glmJudgeModel})\n' >&2
      fi
    fi
  '';

  # lean, headless set — GUI-heavy desktop stuff stays in nixos-config
  home.packages = with pkgs; [
    # nvim runtime deps: gcc (treesitter parser + mason builds), unzip
    # (mason installs), wl-clipboard (clipboard registers; OSC52 shim for
    # tmux yank), tree-sitter. go: mason builds gopls from source
    # (`go install`), like the desktop's /usr/bin/go — without it every
    # nvim start throws a mason ensure_installed(gopls) failure
    gcc
    go
    unzip
    wl-clipboard
    tree-sitter

    # pi runtime (pi itself is installed imperatively by the bootstrap)
    nodejs

    # tmux_session_manager.py — the tm picker + M-f jump box (scripts input,
    # stdlib-only Python; called by the cfg zsh greeting, tm.zsh and tmux's
    # M-f popup)
    python3

    # local judge server for the glm-auto extension (systemd user service +
    # activation hook above); CPU-only build — the judge model needs no GPU
    ollama

    # LSPs mason can NOT build on lean hosts (no go/cargo on PATH); the
    # nvim config's ensure_installed deliberately omits them
    gopls
    nil

    # utilities
    wget
    curl
    tree
    ripgrep
    fd
    jq
    zip
    htop

    # zsh + its three plugins (packages, NOT programs.zsh: that module would
    # generate its own .zshrc and clash with the cfg-sourced one above).
    # Login shell itself is switched by the bootstrap (chsh). eza: fzf-tab's
    # cd preview. glow: `q` markdown rendering (cfg zshrc falls back to cat
    # without it). fastfetch: the .zshrc greeting (desktop parity).
    zsh
    zsh-autosuggestions
    zsh-syntax-highlighting
    zsh-fzf-tab
    eza
    glow
    fastfetch

    # gh: installed via programs.gh above (also wires the git credential
    # helper) — auth provisioned by bin/code-remote (PAT from local pass →
    # `gh auth login --with-token`)
  ];
}
