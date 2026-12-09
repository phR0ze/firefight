# firefight build recipes. Recipes that need the flake's dev shell enter it when run outside of it.

set shell := ["bash", "-euo", "pipefail", "-c"]

# Colors fall back to empty strings when there is no terminal (e.g. CI or scripts)
red := `tput setaf 1 2>/dev/null || true`
cyan := `tput setaf 6 2>/dev/null || true`
nc := `tput sgr0 2>/dev/null || true`

# Throwaway server data dir, agent config and run state for `just run`
data := "/tmp/ff-test"

# List available commands
default:
    @just --list --unsorted

# Build a target: just build [linux [release|debug]|android [release|debug]|icons]
build target="linux" mode="release":
    #!/usr/bin/env bash
    set -euo pipefail
    usage() { echo "{{red}}$1{{nc}}"; echo "Usage: just build [linux [release|debug]|android [release|debug]|icons]"; exit 1; }
    case "{{target}}" in linux|android|icons) ;; *) usage "Unknown build target: {{target}}" ;; esac
    [[ "{{mode}}" =~ ^(release|debug)$ ]] || usage "Unknown mode: {{mode}} (use release or debug)"
    [ -n "${IN_NIX_SHELL:-}" ] || exec nix develop "{{justfile_directory()}}" --command just build "{{target}}" "{{mode}}"
    case "{{target}}" in
      linux)
        echo "{{cyan}}:: Building the server, agent and Linux app ({{mode}})...{{nc}}"
        cargo build {{ if mode == "release" { "--release" } else { "" } }}
        (cd app && flutter build linux --{{mode}})
        ;;
      android)
        # Both modes are signed with the debug key, for sideloading
        echo "{{cyan}}:: Building the Android APK ({{mode}})...{{nc}}"
        just _apk {{mode}}
        mkdir -p build
        cp app/build/app/outputs/flutter-apk/app-{{mode}}.apk build/firefight-{{mode}}.apk
        echo " > APK at {{cyan}}build/firefight-{{mode}}.apk{{nc}}"
        ;;
      icons)
        echo "{{cyan}}:: Rendering the Android launcher and Linux tray icons from app/assets/icon/*.svg...{{nc}}"
        just _icons
        ;;
    esac

# Install a build on a USB-connected device: just install android [release|debug]
install target mode="release":
    #!/usr/bin/env bash
    set -euo pipefail
    usage() { echo "{{red}}$1{{nc}}"; echo "Usage: just install android [release|debug]"; exit 1; }
    [ "{{target}}" = android ] || usage "Unknown install target: {{target}}"
    [[ "{{mode}}" =~ ^(release|debug)$ ]] || usage "Unknown mode: {{mode}} (use release or debug)"
    [ -n "${IN_NIX_SHELL:-}" ] || exec nix develop "{{justfile_directory()}}" --command just install "{{target}}" "{{mode}}"
    just build android {{mode}}
    echo "{{cyan}}:: Installing the Android APK ({{mode}}) on the connected device...{{nc}}"
    adb install -r build/firefight-{{mode}}.apk

# Run a component locally, restarting it if already running: just run [server|deck|agent|client|android]
run target:
    #!/usr/bin/env bash
    set -euo pipefail
    case "{{target}}" in server|deck|agent|client|android) ;; *)
      echo "{{red}}Unknown run target: {{target}}{{nc}}"
      echo "Usage: just run [server|deck|agent|client|android]"
      exit 1
      ;;
    esac
    [ -n "${IN_NIX_SHELL:-}" ] || exec nix develop "{{justfile_directory()}}" --command just run "{{target}}"

    case "{{target}}" in
      server)
        cmd=(cargo run -p firefight-server -- --data-dir "{{data}}")
        ;;
      deck)
        token="{{data}}/admin_token"
        if [ ! -f "$token" ]; then
          echo "{{red}}No admin token in {{data}} yet; start the server first: just run server{{nc}}" >&2
          exit 1
        fi
        cd app
        cmd=(flutter run -d linux -a --mode=server -a --server=localhost:7878 -a "--token=$(cat "$token")")
        ;;
      agent)
        cmd=(cargo run -p firefight-agent -- --server localhost:7878 --name "Test box" --config "{{data}}/agent.toml")
        ;;
      client)
        cd app
        cmd=(flutter run -d linux -a --mode=client)
        ;;
      android)
        # A USB-connected phone wins over an emulator. The emulator is slow to boot, so it is
        # left running between restarts.
        devices() { adb devices | awk 'NR > 1 && $2 == "device" { print $1 }'; }
        device=$(devices | grep -v '^emulator-' | head -n1 || true)
        if [ -n "$device" ]; then
          echo "{{cyan}}:: Running on device $device; use the server's LAN address{{nc}}"
        else
          device=$(devices | grep '^emulator-' | head -n1 || true)
          if [ -z "$device" ]; then
            nix run .#emulator
            device=$(devices | grep '^emulator-' | head -n1)
          fi
          echo "{{cyan}}:: Running in the emulator; the server is at 10.0.2.2:7878{{nc}}"
        fi
        cd app
        cmd=(flutter run -d "$device")
        ;;
    esac

    # Stop a previous run of this target, along with everything it started (e.g. the
    # binary under cargo, the app under flutter). The environment marker guards against
    # the recorded pid having been reused by an unrelated process.
    marker="FIREFIGHT_RUN={{target}}"
    pidfile="{{data}}/run/{{target}}.pid"
    mkdir -p "$(dirname "$pidfile")"
    if [ -f "$pidfile" ]; then
      old=$(cat "$pidfile")
      if tr '\0' '\n' < "/proc/$old/environ" 2>/dev/null | grep -qx "$marker"; then
        tree() { echo "$1"; for c in $(pgrep -P "$1"); do tree "$c"; done; }
        alive() { for p; do kill -0 "$p" 2>/dev/null && return 0; done; return 1; }
        pids=$(tree "$old")
        echo "stopping the running {{target}} (pid $old)"
        kill $pids 2>/dev/null || true
        for _ in $(seq 50); do alive $pids || break; sleep 0.1; done
        kill -9 $pids 2>/dev/null || true
      fi
    fi

    export FIREFIGHT_RUN="{{target}}"
    echo $$ > "$pidfile"
    exec "${cmd[@]}"

# Bump a version: just bump [rust|app] [patch|minor|major] (rust: server and agent; app: control deck and mobile)
bump target level="patch":
    #!/usr/bin/env bash
    set -euo pipefail
    usage() { echo "{{red}}$1{{nc}}"; echo "Usage: just bump [rust|app] [patch|minor|major]"; exit 1; }
    case "{{target}}" in
      rust) old=$(sed -n 's/^version = "\(.*\)"$/\1/p' Cargo.toml | head -n1) ;;
      app) old=$(sed -n 's/^version: \([^+]*\).*$/\1/p' app/pubspec.yaml) ;;
      *) usage "Unknown bump target: {{target}}" ;;
    esac
    IFS=. read -r major minor patch <<< "$old"
    case "{{level}}" in
      major) major=$((major + 1)); minor=0; patch=0 ;;
      minor) minor=$((minor + 1)); patch=0 ;;
      patch) patch=$((patch + 1)) ;;
      *) usage "Unknown level: {{level}}" ;;
    esac
    new="$major.$minor.$patch"
    case "{{target}}" in
      rust)
        sed -i "0,/^version = \".*\"$/s//version = \"$new\"/" Cargo.toml
        sed -i "/^name = \"firefight-\(agent\|core\|server\)\"$/{n;s/^version = \".*\"$/version = \"$new\"/}" Cargo.lock
        echo "{{cyan}}:: Bumped server and agent $old -> $new{{nc}}"
        ;;
      app)
        # APK builds stamp their own build number (see _apk); this one covers `flutter run` and Linux
        build=$(sed -n 's/^version: .*+\([0-9]*\)$/\1/p' app/pubspec.yaml)
        build=$((build + 1))
        sed -i "s/^version: .*/version: $new+$build/" app/pubspec.yaml
        echo "{{cyan}}:: Bumped control deck and mobile $old -> $new{{nc}} (build $build)"
        ;;
    esac

# Remove artifacts: just clean [build|all] (all: also cargo and flutter build caches)
clean target="build":
    #!/usr/bin/env bash
    set -euo pipefail
    case "{{target}}" in
      build)
        echo "{{cyan}}:: Removing build output (build/, result)...{{nc}}"
        rm -rf build result
        ;;
      all)
        echo "{{cyan}}:: Removing build output and caches (build/, result, target/, app/build/, app/.dart_tool/)...{{nc}}"
        rm -rf build result target app/build app/.dart_tool
        ;;
      *)
        echo "{{red}}Unknown clean target: {{target}}{{nc}}"
        echo "Usage: just clean [build|all]"
        exit 1
        ;;
    esac

# flutter_launcher_icons writes the square, adaptive (foreground + #0F1115 background) and themed
# icons. It has no round-icon option, so the legacy android:roundIcon set is rendered here directly.
[working-directory: 'app']
_icons:
    #!/usr/bin/env bash
    set -euo pipefail
    mkdir -p build/icon
    for f in assets/icon/*.svg; do
        resvg -w 1024 -h 1024 "$f" "build/icon/$(basename "$f" .svg).png"
    done
    dart run flutter_launcher_icons
    res=android/app/src/main/res
    for d in mdpi:48 hdpi:72 xhdpi:96 xxhdpi:144 xxxhdpi:192; do
        resvg -w "${d#*:}" -h "${d#*:}" assets/icon/icon-round.svg "$res/mipmap-${d%%:*}/ic_launcher_round.png"
    done
    cp "$res/mipmap-anydpi-v26/ic_launcher.xml" "$res/mipmap-anydpi-v26/ic_launcher_round.xml"
    # Bundled as a Flutter asset for the Linux client display's tray icon
    resvg -w 64 -h 64 assets/icon/tray-icon.svg assets/tray_icon.png

# The tray plugins only run in the Linux client display (see app/lib/main.dart), but their native
# library, cnativeapi, has a build hook that compiles its C++ core with the NDK for every Android ABI.
# The APK build swaps in a copy of the package without the hook: its Dart bindings still compile,
# and nothing on Android ever loads the library. pubspec.lock is restored afterwards.
[working-directory: 'app']
_apk mode:
    #!/usr/bin/env bash
    set -euo pipefail
    version=$(awk '/^  cnativeapi:/ { found = 1 } found && $1 == "version:" { gsub(/"/, "", $2); print $2; exit }' pubspec.lock)
    src="${PUB_CACHE:-$HOME/.pub-cache}/hosted/pub.dev/cnativeapi-$version"
    [ -d "$src" ] || flutter pub get >/dev/null
    stub=build/android-stubs/cnativeapi
    rm -rf "$stub" && mkdir -p "$stub"
    cp -r "$src/lib" "$stub/"
    chmod -R u+w "$stub"
    # A path dependency can't be part of the package's upstream workspace.
    sed '/^resolution: workspace/d' "$src/pubspec.yaml" > "$stub/pubspec.yaml"

    cp pubspec.lock build/pubspec.lock.orig
    restore() {
        rm -f pubspec_overrides.yaml
        mv build/pubspec.lock.orig pubspec.lock
        flutter pub get >/dev/null
    }
    trap restore EXIT
    printf 'dependency_overrides:\n  cnativeapi:\n    path: %s\n' "$stub" > pubspec_overrides.yaml
    # flutter build only re-resolves packages when pubspec.yaml or pubspec.lock changed, not the
    # overrides, so without this it keeps the real package and runs its NDK build hook anyway.
    flutter pub get >/dev/null
    # Android only installs an APK over the existing app when its version code is higher, so
    # each build takes minutes since the epoch (always rising, and far below Android's limit).
    flutter build apk --{{mode}} --build-number=$(( $(date +%s) / 60 ))
