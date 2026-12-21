{ pkgs, config, ... }:

{
  programs.zsh = {
    enable = true;
    autosuggestions.enable = true;
    syntaxHighlighting.enable = true;
    histSize = 100000;
    histFile = "$HOME/.local/state/zsh/history";

    shellAliases = {
      ll = "ls -l";
      ".." = "cd ..";

      restore_from_git = "cd ~/nix && git fetch origin && git reset --hard origin/main && sudo nixos-rebuild switch --flake . && mkdir -p -m 700 ~/.local/share/gnupg && (sops -d --extract '[\"gpg_private_key\"]' secrets.yaml | gpg --import || echo 'Warning: Could not import GPG key.') && (echo '🔒 Restoring moonbeauty settings, avatars, and password store...' && sops -d resources.tar | tar -xf - -C ~ || echo 'Warning: Failed to restore backup archive.')";

      nix-switch = "sudo nixos-rebuild switch --flake ~/nix";
      wallpaper = "/home/moonburst/nix/hosts/common/scripts/wallpaper.sh";
      grab = "scripts/alias_scripts/search.sh";
      remove-orphans = "scripts/alias_scripts/remove-orphans.sh";
      scan = "$HOME/scripts/alias_scripts/virusscan.sh";
      windows = "sudo virsh start win11";
      comfy = "source /home/moonburst/ComfyUI/bin/activate; cd ComfyUI && HSA_OVERRIDE_GFX_VERSION=11.0.0 python main.py";
      gifmaker = "magick -delay 5 -dispose background -loop 0 *.png output.gif";
      crashlogs = "journalctl -b -1 -n 100";
      bootlogs = "journalctl -b -0 -n 300";
      alarm = "$HOME/scripts/alias_scripts/alarm.sh";
      swaystart = "exec sway";
      update-grub = "sudo grub-mkconfig -o /boot/grub/grub.cfg";
      unbind-6400 = "echo '0000:2b:00.0' | sudo tee /sys/bus/pci/devices/0000:2b:00.0/driver/unbind";
      bind-6400 = "echo '0000:2b:00.0' | sudo tee /sys/bus/pci/drivers/amdgpu/bind";
      historycleaner = "$HOME/scripts/alias_scripts/historycleaner.sh";
      nolog = "unset HISTFILE";
      hupdate = "$HOME/update_horizon.sh";
      search = "nix search nixpkgs";
      open = "xdg-open";
    };

	interactiveShellInit = ''
	export SOPS_AGE_KEY_FILE="$HOME/.config/sops/age/moon_keys.txt"
	SAVEHIST=$HISTSIZE
	setopt BANG_HIST

      if [ -z "$XDG_RUNTIME_DIR" ]; then
        export XDG_RUNTIME_DIR="/run/user/$(id -u)"
      fi
      if [ -z "$DBUS_SESSION_BUS_ADDRESS" ] && [ -S "$XDG_RUNTIME_DIR/bus" ]; then
        export DBUS_SESSION_BUS_ADDRESS="unix:path=$XDG_RUNTIME_DIR/bus"
      fi

      zstyle ':completion:*:*:ssh:*:hosts' hosts moonbeauty childsol lunarchild
      zstyle ':completion:*:*:scp:*:hosts' hosts moonbeauty childsol lunarchild
      zstyle ':completion:*:ssh:*' users ' '
      zstyle ':completion:*:*:ssh:*:*' tag-order hosts

      nupdate() {
        local HOSTNAME=$(hostname)
        local FLAKE_PATH="$HOME/nix"

        if [ ! -d "$FLAKE_PATH" ]; then
          echo "Error: Flake path '$FLAKE_PATH' does not exist."
          return 1
        fi

        local AGE_KEY="$HOME/.config/sops/age/moon_keys.txt"

        local MOONBEAUTY_SETTINGS="$HOME/.config/moonbeauty/settings.json"
        if [ -f "$MOONBEAUTY_SETTINGS" ]; then
          if [ -f "$AGE_KEY" ]; then
            if ! bash "$FLAKE_PATH/hosts/common/scripts/backup-moonbeauty.sh"; then
              echo "Warning: Moonbeauty backup failed."
            fi
          else
            echo "Warning: Age key '$AGE_KEY' not found. Skipping moonbeauty backup."
          fi
        fi

        echo "Rebuilding and switching NixOS configuration..."
        sudo nixos-rebuild switch --flake "$FLAKE_PATH#$HOSTNAME" --log-format bar-with-logs --quiet --option warn-dirty false
      }

      # Rebuild moonbeauty, push the flake to GitHub, then have childsol pull
      # it and rebuild. Pass --update to run `nix flake update` first.
      update-all() {
        if [ "$(hostname)" != "moonbeauty" ]; then
          echo "update-all: run this on moonbeauty."
          return 1
        fi
        cd "$HOME/nix" || return 1
        if [ "''${1:-}" = "--update" ]; then
          nix flake update || return 1
        fi
        # Nix flakes ignore untracked files, so stage everything first.
        git add -A || return 1
        nupdate || return 1
        echo "Committing and pushing flake to GitHub..."
        git add -A || return 1
        if ! git diff --cached --quiet; then
          git commit -m "Update from moonbeauty $(date -Iseconds)" || return 1
        fi
        local branch="$(git branch --show-current)"
        git push origin HEAD || return 1
        sudo update-childsol "$branch"
      }

      quarter() {
        local filename="$1"
        magick "$filename" -crop 50%x50% +adjoin "''${filename%.*}_%d.''${filename##*.}"
      }

      quarter400px() {
        local filename="$1"
        magick "$filename" -crop 50%x50% +adjoin -resize 400x400! "''${filename%.*}_%d.''${filename##*.}"
      }

      zmodload zsh/complist
      bindkey '^e' edit-command-line
      autoload -Uz edit-command-line; zle -N edit-command-line
      [ -f "$HOME/.config/fastfetch/fastfetch.sh" ] && "$HOME/.config/fastfetch/fastfetch.sh"
    '';
  };

  environment.sessionVariables = {
    SOPS_AGE_KEY_FILE = "/home/moonburst/.config/sops/age/moon_keys.txt";
    XDG_CACHE_HOME  = "$HOME/.cache";
    XDG_CONFIG_HOME = "$HOME/.config";
    XDG_DATA_HOME   = "$HOME/.local/share";
    XDG_STATE_HOME  = "$HOME/.local/state";
    MESA_SHADER_CACHE_MAX_SIZE = "4G";
    GDK_BACKEND = "wayland,x11";
    NIXOS_OZONE_WL = "1";
    OBS_PLATFORM = "wayland";
    QML_XHR_ALLOW_FILE_READ = "1";
    WLR_DRM_NO_MODIFIERS = "1";
    WLR_NO_HARDWARE_CURSORS = "1";
    WLR_RENDERER_ALLOW_SOFTWARE = "1";
    WLR_RENDERER = "gles2";
    XDG_SESSION_TYPE = "wayland";
    CARGO_HOME = "$HOME/.local/share/cargo";
    DOTNET_CLI_HOME = "$HOME/.local/share/dotnet";
    GNUPGHOME = "$HOME/.local/share/gnupg";
    GOPATH = "$HOME/.local/share/go";
    NPM_CONFIG_CACHE = "$HOME/.cache/npm";
    NPM_CONFIG_INIT_MODULE = "$HOME/.config/npm/config/npm-init.js";
    PASSWORD_STORE_DIR = "$HOME/.local/share/pass";
    RUSTUP_HOME = "$HOME/.local/share/rustup";
    CLIPHIST_DB_PATH = "/tmp/cliphist_db";
    QT_LOGGING_RULES = "qt.text.font.db.debug=false";
    EDITOR = "${config.apps.editor.pname or config.apps.editor.name or "micro"}";
    TERMINAL = "${config.apps.terminal.pname or config.apps.terminal.name or "ghostty"}";
  };

  users.defaultUserShell = pkgs.zsh;

  programs.zsh.promptInit = ''
    autoload -Uz colors && colors
    PROMPT="%{$fg[yellow]%}[%D{%T}] %{$fg[blue]%}%n@%m: %{$fg[green]%}%~%{$reset_color%} $"
  '';
}
