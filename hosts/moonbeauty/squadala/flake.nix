{
  description = "Squadala! co-op for Ocarina of Time (Longshot): newest source build plus a self-updating launcher for your own .nup";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

    # Follows the main branch. `nix flake update` moves to the newest commit.
    squadala = {
      url = "github:daurosk/oot-remake-multiplayer";
      flake = false;
    };
  };

  outputs = { self, nixpkgs, squadala }:
    let
      systems = [ "x86_64-linux" "aarch64-linux" ];
      forAllSystems = f: nixpkgs.lib.genAttrs systems (system: f (import nixpkgs { inherit system; }));
      version = squadala.shortRev or squadala.rev or "main";
    in
    {
      packages = forAllSystems (pkgs:
        let
          # CMake fetches these at build time. Nix has no network in the
          # build sandbox, so fetch them here at the same commits.
          enet = pkgs.fetchFromGitHub {
            owner = "lsalzman";
            repo = "enet";
            rev = "2662c0de09e36f2a2030ccc2c528a3e4c9e8138a"; # v1.3.18
            hash = "sha256-zGSlQnEP8n0Lk4JOHnO2oXEuNDL3z4n+MYsMu2uWW3k=";
          };
          monocypher = pkgs.fetchFromGitHub {
            owner = "LoupVaillant";
            repo = "Monocypher";
            rev = "0d85f98c9d9b0227e42cf795cb527dff372b40a4"; # 4.0.2
            hash = "sha256-RrM8Ep/CM7U5Q4+4FAHfBknb6b0upohoiqy4f7eMye0=";
          };
          speexdsp = pkgs.fetchFromGitHub {
            owner = "xiph";
            repo = "speexdsp";
            rev = "1b28a0f61bc31162979e1f26f3981fc3637095c8"; # SpeexDSP-1.2.1
            hash = "sha256-D4jhXqiHXnmaP/uOLtZOJsXartIoq+QDan9kP/MN4wg=";
          };
          fmt = pkgs.fetchFromGitHub {
            owner = "fmtlib";
            repo = "fmt";
            rev = "407c905e45ad75fc29bf0f9bb7c5c2fd3475976f"; # 12.1.0
            hash = "sha256-ZmI1Dv0ZabPlxa02OpERI47jp7zFfjpeWCy1WyuPYZ0=";
          };

          # Runtime tools for the launcher. The kit expects a normal Linux
          # system; these make it work from any shell on NixOS.
          launcherTools = with pkgs; [
            bash curl unzip coreutils findutils gnused gawk gnugrep util-linux
            (python3.withPackages (ps: [ ps.zstandard ]))
            rsync gnutar gzip xz zstd which procps
          ];

          # One command to play co-op with the newest release and your own
          # .nup. It downloads the newest release kit the first time, lets the
          # kit update itself on every start, keeps your .nup path, and runs
          # the kit's own start script (which downloads Longshot's builder and
          # builds the game from your .nup). State lives in
          # ~/.local/share/squadala-launcher and ~/.local/share/squadala.
          squadala-launcher = pkgs.writeShellScriptBin "squadala" ''
            export PATH="${pkgs.lib.makeBinPath launcherTools}:$PATH"
            set -euo pipefail

            usage() {
              cat <<'EOF'
            Squadala co-op launcher (Nix)

              squadala [GAME.nup] [kit option...]   start co-op (host or join in the game)
              squadala --game FILE.nup              set or change your game file
              squadala --update                     update the release kit now, do not play

            The newest release kit is downloaded on first start. On every start the
            kit updates itself (auto_update = yes) and keeps your saves and settings.
            Your game file path is remembered after you pass it once. When /mnt/3TBHDD
            is mounted, the game and its cache are kept in /mnt/3TBHDD/Squadala.
            Set SQUADALA_HOME to use another folder.
            EOF
            }

            state="''${XDG_DATA_HOME:-$HOME/.local/share}/squadala-launcher"
            kit="$state/kit"
            game=""
            pass=()
            update_only=0

            while (($#)); do
              case "$1" in
                -h|--help) usage; exit 0 ;;
                --game)
                  [[ $# -ge 2 ]] || { echo "squadala: --game needs a .nup path" >&2; exit 2; }
                  game=$2; shift 2 ;;
                --update) update_only=1; shift ;;
                *.nup)
                  if [[ -z $game ]]; then game=$1; shift; else pass+=("$1"); shift; fi ;;
                *) pass+=("$1"); shift ;;
              esac
            done

            mkdir -p "$state"

            # Keep the game, build cache and profile on the big drive when it
            # is mounted. The kit obeys SQUADALA_HOME for all of them.
            if [[ -z ''${SQUADALA_HOME-} ]] && mountpoint -q /mnt/3TBHDD 2>/dev/null; then
              export SQUADALA_HOME=/mnt/3TBHDD/Squadala
            fi

            # Remember the game file the user named.
            if [[ -n $game ]]; then
              [[ -f $game ]] || { echo "squadala: game file not found: $game" >&2; exit 1; }
              game=$(cd "$(dirname "$game")" && pwd)/$(basename "$game")
              printf '%s\n' "$game" >"$state/game-path"
            fi

            fetch_kit() {
              local tmp inner expected actual url sha_url zip
              local api="https://api.github.com/repos/daurosk/oot-remake-multiplayer/releases/latest"
              tmp=$(mktemp -d)
              echo "Fetching the newest Squadala release kit..."
              if ! curl -fsSL "$api" -o "$tmp/release.json"; then
                echo "squadala: cannot reach GitHub to find the newest release" >&2
                rm -rf "$tmp"; exit 1
              fi
              url=$(grep -oE '"browser_download_url"[[:space:]]*:[[:space:]]*"[^"]*Squadala-[^"]*-linux\.zip"' "$tmp/release.json" \
                | head -n1 | sed -E 's/.*"([^"]+)"$/\1/')
              if [[ -z $url ]]; then
                echo "squadala: no Linux kit in the newest release" >&2
                rm -rf "$tmp"; exit 1
              fi
              sha_url="$url.sha256"
              zip="$tmp/kit.zip"
              echo "Downloading $url"
              if ! curl -fL "$url" -o "$zip" || ! curl -fsSL "$sha_url" -o "$tmp/kit.sha256"; then
                echo "squadala: download failed: $url" >&2
                rm -rf "$tmp"; exit 1
              fi
              expected=$(awk 'NR == 1 { print $1 }' "$tmp/kit.sha256" | tr 'A-F' 'a-f')
              actual=$(sha256sum "$zip" | awk '{ print $1 }')
              if [[ -z $expected || $expected != "$actual" ]]; then
                echo "squadala: SHA-256 check failed for $url" >&2
                rm -rf "$tmp"; exit 1
              fi
              mkdir -p "$tmp/unpack"
              unzip -q "$zip" -d "$tmp/unpack"
              inner=$(find "$tmp/unpack" -mindepth 1 -maxdepth 1 -type d | head -n1)
              if [[ -z $inner || ! -f $inner/start-squadala.sh ]]; then
                echo "squadala: the downloaded kit has no start-squadala.sh" >&2
                rm -rf "$tmp"; exit 1
              fi
              rm -rf "$kit"
              mv "$inner" "$kit"
              rm -rf "$tmp"
              echo "Kit ready in $kit"
            }

            if [[ ! -f "$kit/start-squadala.sh" ]]; then
              fetch_kit
            fi

            # Always update automatically. The kit keeps saves and settings
            # when it updates. Set this after every start so a kit update
            # cannot turn it back to asking.
            for opt in "$kit/data/coop-options.ini" "$kit/Squadala files/data/coop-options.ini"; do
              [[ -f $opt ]] || continue
              if grep -qE '^[[:space:]]*auto_update[[:space:]]*=' "$opt"; then
                sed -i -E 's/^[[:space:]]*auto_update[[:space:]]*=.*/auto_update = yes/' "$opt"
              else
                printf '\nauto_update = yes\n' >>"$opt"
              fi
            done

            if ((update_only)); then
              if [[ -f "$kit/Squadala files/scripts/update.sh" ]]; then
                updater="$kit/Squadala files/scripts/update.sh"
              else
                updater="$kit/scripts/update.sh"
              fi
              code=0
              bash "$updater" --launch || code=$?
              if ((code == 3)); then
                echo "Kit updated."
              elif ((code == 0)); then
                echo "Kit is already the newest."
              else
                echo "squadala: update failed (code $code)" >&2
                exit "$code"
              fi
              exit 0
            fi

            # The game file: from this run, or the one saved before, or the
            # kit's own memory (it finds and stores the .nup itself).
            if [[ -z $game && -f "$state/game-path" ]]; then
              IFS= read -r saved <"$state/game-path" || saved=""
              if [[ -n $saved && -f $saved ]]; then game=$saved; fi
            fi
            args=()
            [[ -n $game ]] && args+=(--game "$game")
            if (( ''${#pass[@]} )); then args+=("''${pass[@]}"); fi
            cd "$kit"
            exec bash "$kit/start-squadala.sh" "''${args[@]}"
          '';

          squadala-coop = pkgs.stdenv.mkDerivation {
            pname = "squadala-coop";
            inherit version;
            src = squadala;

            nativeBuildInputs = [ pkgs.cmake pkgs.ninja ];

            cmakeFlags = [
              "-DCOOP_BUILD_TESTS=OFF"
              "-DCOOP_BUILD_PROGRAMS=ON"
              "-DCOOP_BUILD_HOOKSHOT=ON"
              "-DFETCHCONTENT_FULLY_DISCONNECTED=ON"
              "-DFETCHCONTENT_SOURCE_DIR_ENET=${enet}"
              "-DFETCHCONTENT_SOURCE_DIR_MONOCYPHER=${monocypher}"
              "-DFETCHCONTENT_SOURCE_DIR_SPEEXDSP=${speexdsp}"
              "-DFETCHCONTENT_SOURCE_DIR_FMT=${fmt}"
            ];

            # The game itself (Longshot + your own game file) is not built
            # here. This is the co-op module and the tools around it.
            installPhase = ''
              runHook preInstall

              install -Dm755 hookshot/hookshot_coop.so "$out/lib/squadala/hookshot_coop.so"
              install -Dm755 server/coop_server "$out/bin/coop_server"
              install -Dm755 tools/coop_test/coop_test "$out/bin/coop_test"
              install -Dm755 steam_link/squadala-steam-link "$out/bin/squadala-steam-link"
              install -Dm644 steam_link/steam_appid.txt "$out/bin/steam_appid.txt"

              runHook postInstall
            '';

            meta = {
              description = "Squadala! co-op module (hookshot_coop.so), relay server and tools";
              license = pkgs.lib.licenses.gpl3Only;
              platforms = pkgs.lib.platforms.linux;
              mainProgram = "coop_server";
            };
          };
        in
        {
          default = squadala-coop;
          squadala-coop = squadala-coop;
          squadala-launcher = squadala-launcher;
        });

      apps = forAllSystems (pkgs:
        let
          system = pkgs.stdenv.hostPlatform.system;
          pkg = self.packages.${system}.squadala-coop;
          launcher = self.packages.${system}.squadala-launcher;
        in
        {
          # Set-and-forget co-op launcher: always the newest release kit,
          # builds the game from your own .nup, auto-updates on each start.
          default = {
            type = "app";
            program = "${launcher}/bin/squadala";
          };
          game = {
            type = "app";
            program = "${launcher}/bin/squadala";
          };
          coop-server = {
            type = "app";
            program = "${pkg}/bin/coop_server";
          };
        });
    };
}
