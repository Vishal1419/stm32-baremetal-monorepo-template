#!/usr/bin/env bash
# gen-vscode.sh -- regenerate .vscode/ configs and .code-workspace
# Usage: gen-vscode.sh [--workspace-only]
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VSCODE="$ROOT/.vscode"
WORKSPACE_ONLY="${1:-}"
PROJECT_NAME="$(basename "$ROOT")"

mkdir -p "$VSCODE"

# -- Detect tool paths (works on macOS Homebrew and Linux) --------------------
detect_tool() {
    # $1 = primary binary name, rest = fallback absolute paths
    local _name="$1"; shift
    local _found
    _found="$(which "$_name" 2>/dev/null || true)"
    [ -n "$_found" ] && echo "$_found" && return
    for candidate in "$@"; do
        [ -x "$candidate" ] && echo "$candidate" && return
    done
    # Return the which-based path even if missing -- gives a clear path in settings
    echo "/usr/bin/$_name"
}

detect_brew_prefix() {
    local bp
    bp="$(brew --prefix 2>/dev/null || true)"
    echo "${bp:-/usr/local}"
}

BREW="$(detect_brew_prefix)"

ARM_GCC="$(detect_tool arm-none-eabi-gcc \
    "$BREW/bin/arm-none-eabi-gcc" \
    /opt/homebrew/bin/arm-none-eabi-gcc \
    /usr/local/bin/arm-none-eabi-gcc)"

ARM_GDB="$(detect_tool arm-none-eabi-gdb \
    "$BREW/bin/arm-none-eabi-gdb" \
    /opt/homebrew/bin/arm-none-eabi-gdb \
    /usr/local/bin/arm-none-eabi-gdb \
    "$(which gdb-multiarch 2>/dev/null || true)")"

OPENOCD="$(detect_tool openocd \
    "$BREW/bin/openocd" \
    /opt/homebrew/bin/openocd \
    /usr/local/bin/openocd)"

ARM_TOOLCHAIN_DIR="$(dirname "$ARM_GCC")"

# -- Discover C apps (have a .board file) -------------------------------------
C_APPS=()
for dot_board in "$ROOT"/*/.board; do
    [ -f "$dot_board" ] || continue
    C_APPS+=("$(basename "$(dirname "$dot_board")")")
done

# -- Discover TS projects (have package.json, no .board) ----------------------
TS_APPS=()
for d in "$ROOT"/*/; do
    dname="$(basename "$d")"
    if [ -f "$d/package.json" ] && [ ! -f "$d/.board" ]; then
        TS_APPS+=("$dname")
    fi
done

# -- Discover shared libs (src/, no .board, no package.json) ------------------
SHARED_APPS=()
_RESERVED="boards scripts .vscode"
for d in "$ROOT"/*/; do
    dname="$(basename "$d")"
    if [ -d "$d/src" ] && [ ! -f "$d/.board" ] && [ ! -f "$d/package.json" ]; then
        is_reserved=0
        for r in $_RESERVED; do
            [ "$dname" = "$r" ] && is_reserved=1 && break
        done
        [ "$is_reserved" -eq 0 ] && SHARED_APPS+=("$dname")
    fi
done

# -- Discover board-specific shared libs (src/, .board, no Makefile) ----------
BS_SHARED_APPS=()
for d in "$ROOT"/*/; do
    dname="$(basename "$d")"
    if [ -d "$d/src" ] && [ -f "$d/.board" ] && [ ! -f "$d/Makefile" ]; then
        BS_SHARED_APPS+=("$dname")
    fi
done

# -- Helper: read a variable from board.mk ------------------------------------
board_var() {
    local board_mk="$1"
    local var="$2"
    grep -E "^${var}[[:space:]]*:?=" "$board_mk" \
        | head -1 \
        | sed 's/.*:=\s*//' \
        | tr -d ' \t'
}

# -- Helper: transitive SHARED-dependency resolution ---------------------------
# resolve_transitive_shared_names <start_name>
# Prints one name per line: every shared library reachable by walking
# <start_name>'s own libs.mk "SHARED += ../X" entries, then X's libs.mk, and
# so on. Does NOT include <start_name> itself. Cycle-safe (each name visited
# at most once). Does NOT walk REGISTER_LIB/REGISTER_HEADER_LIB entries
# (e.g. libopencm3) -- those stay private to the project that declares them,
# never propagated to consumers, so two projects can pin different versions
# of the same third-party library with no conflict.
resolve_transitive_shared_names() {
    local start="$1"
    local visited="|"
    local queue=("$start")
    local result=()

    while [ "${#queue[@]}" -gt 0 ]; do
        local current="${queue[0]}"
        queue=("${queue[@]:1}")

        local libs_mk="$ROOT/$current/libs.mk"
        [ -f "$libs_mk" ] || continue

        while IFS= read -r line; do
            case "$line" in
                SHARED*=*)
                    local dep
                    dep="$(echo "$line" | sed 's/.*=[[:space:]]*//' | tr -d ' \t')"
                    dep="$(echo "$dep" | sed 's|^\.\./||')"
                    [ -z "$dep" ] && continue
                    case "$visited" in
                        *"|$dep|"*) continue ;;
                    esac
                    visited="${visited}${dep}|"
                    result+=("$dep")
                    queue+=("$dep")
                    ;;
            esac
        done < "$libs_mk"
    done

    printf '%s\n' "${result[@]+"${result[@]}"}"
}

# -- Build pipe-delimited app data for Python ---------------------------------
APP_DATA=""
for app in "${C_APPS[@]+"${C_APPS[@]}"}"; do
    board="$(cat "$ROOT/$app/.board")"
    board_mk="$ROOT/boards/$board/board.mk"
    mcu_family="$(board_var "$board_mk" MCU_FAMILY)"
    mcu_def="$(echo "$mcu_family" | tr '[:lower:]' '[:upper:]' | tr -d '/')"
    openocd_target="$(board_var "$board_mk" OPENOCD_TARGET)"
    svd_raw="$(board_var "$board_mk" SVD_FILE)"
    if [ -n "$svd_raw" ]; then
        # SVD_FILE may contain a make expression like:
        #   $(dir $(lastword $(MAKEFILE_LIST)))STM32F767.svd
        # Extract just the filename (last component after closing paren or slash)
        svd_file="$(echo "$svd_raw" | sed 's/.*[)\/]//')"
        # The file lives beside board.mk in the board directory
        svd_path="\${workspaceFolder}/boards/${board}/${svd_file}"
    else
        svd_path=""
    fi
    # Transitive SHARED resolution -- direct entries plus everything each of
    # them (recursively) depends on. All shared libs are flat siblings of
    # this app, so every dependency name resolves to ../<name>/inc|src
    # regardless of how many hops away it is.
    shared_paths=""
    while IFS= read -r dep; do
        [ -z "$dep" ] && continue
        shared_paths="${shared_paths}:${dep}"
    done < <(resolve_transitive_shared_names "$app")
    APP_DATA="${APP_DATA}${app}|${board}|${mcu_def}|${openocd_target}|${svd_path}|${mcu_family}|${shared_paths}
"
done

TS_DATA=""
for ts in "${TS_APPS[@]+"${TS_APPS[@]}"}"; do
    TS_DATA="${TS_DATA}${ts}
"
done

# -- Shared lib data, now including each one's own transitive SHARED deps -----
SHARED_DATA=""
for sh in "${SHARED_APPS[@]+"${SHARED_APPS[@]}"}"; do
    shared_paths=""
    while IFS= read -r dep; do
        [ -z "$dep" ] && continue
        shared_paths="${shared_paths}:${dep}"
    done < <(resolve_transitive_shared_names "$sh")
    SHARED_DATA="${SHARED_DATA}${sh}|${shared_paths}
"
done

BS_SHARED_DATA=""
for sh in "${BS_SHARED_APPS[@]+"${BS_SHARED_APPS[@]}"}"; do
    board="$(cat "$ROOT/$sh/.board")"
    board_mk="$ROOT/boards/$board/board.mk"
    mcu_family="$(board_var "$board_mk" MCU_FAMILY)"
    mcu_def="$(echo "$mcu_family" | tr '[:lower:]' '[:upper:]' | tr -d '/')"
    shared_paths=""
    while IFS= read -r dep; do
        [ -z "$dep" ] && continue
        shared_paths="${shared_paths}:${dep}"
    done < <(resolve_transitive_shared_names "$sh")
    BS_SHARED_DATA="${BS_SHARED_DATA}${sh}|${mcu_def}|${mcu_family}|${shared_paths}
"
done

# -- Python generates all JSON (avoids shell JSON formatting bugs) -------------
python3 - \
    "$ROOT" "$VSCODE" "$PROJECT_NAME" "$WORKSPACE_ONLY" \
    "$APP_DATA" "$TS_DATA" "$SHARED_DATA" "$BS_SHARED_DATA" \
    "$ARM_GCC" "$ARM_GDB" "$OPENOCD" "$ARM_TOOLCHAIN_DIR" \
<< 'PYEOF'
import sys, json, os, subprocess

root                = sys.argv[1]
vscode              = sys.argv[2]
project_name        = sys.argv[3]
workspace_only      = sys.argv[4]
app_data_raw        = sys.argv[5]
ts_data_raw         = sys.argv[6]
shared_data_raw     = sys.argv[7]
bs_shared_data_raw  = sys.argv[8]  if len(sys.argv) > 8  else ""
arm_gcc             = sys.argv[9]  if len(sys.argv) > 9  else ""
arm_gdb             = sys.argv[10] if len(sys.argv) > 10 else ""
openocd             = sys.argv[11] if len(sys.argv) > 11 else ""
arm_toolchain       = sys.argv[12] if len(sys.argv) > 12 else ""

def shared_include_paths(root, names, prefix="${workspaceFolder}/.."):
    """For each shared-lib name, add inc/ and/or src/ -- whichever actually
    exists on disk. Mirrors 'resolve both, whichever is available'."""
    paths = []
    for name in names:
        inc_dir = os.path.join(root, name, "inc")
        src_dir = os.path.join(root, name, "src")
        if os.path.isdir(inc_dir):
            paths.append(f"{prefix}/{name}/inc")
        if os.path.isdir(src_dir):
            paths.append(f"{prefix}/{name}/src")
    return paths

# Parse app data
apps = []
for line in app_data_raw.splitlines():
    line = line.strip()
    if not line:
        continue
    parts = line.split("|")
    apps.append({
        "name":           parts[0],
        "board":          parts[1],
        "mcu_def":        parts[2],
        "openocd_target": parts[3],
        "svd_path":       parts[4] if len(parts) > 4 else "",
        "mcu_family":     parts[5] if len(parts) > 5 else "",
        "shared_paths":   [p for p in parts[6].split(":") if p] if len(parts) > 6 else [],
    })

ts_apps = [l.strip() for l in ts_data_raw.splitlines() if l.strip()]

shared_apps = []
for line in shared_data_raw.splitlines():
    line = line.strip()
    if not line:
        continue
    parts = line.split("|")
    shared_apps.append({
        "name":         parts[0],
        "shared_paths": [p for p in parts[1].split(":") if p] if len(parts) > 1 else [],
    })

bs_shared_apps = []
for line in bs_shared_data_raw.splitlines():
    line = line.strip()
    if not line:
        continue
    parts = line.split("|")
    bs_shared_apps.append({
        "name":         parts[0],
        "mcu_def":      parts[1] if len(parts) > 1 else "",
        "mcu_family":   parts[2] if len(parts) > 2 else "",
        "shared_paths": [p for p in parts[3].split(":") if p] if len(parts) > 3 else [],
    })

workspace_file = os.path.join(root, f"{project_name}.code-workspace")

# -- .code-workspace ----------------------------------------------------------
# Collect all sub-project names to exclude from the root folder view.
# Each sub-project is already visible as its own workspace root -- showing
# them inside the root folder too causes duplicates in the explorer.
all_sub_names = (
    [app["name"] for app in apps] +
    ts_apps +
    [sh["name"] for sh in shared_apps] +
    [sh["name"] for sh in bs_shared_apps]
)

# Build files.exclude for the root folder: hide each sub-project folder
root_excludes = {name + "/": True for name in all_sub_names}
# Also hide other clutter from the root view
root_excludes.update({
    "**/.git":          True,
    "**/.gitmodules":   False,  # keep visible -- useful to see
})

root_folder = {
    "path": ".",
    "name": f"{project_name} (root)",
}

folders = [root_folder]
for app in apps:
    folders.append({"path": app["name"]})
for ts in ts_apps:
    folders.append({"path": ts})
for sh in shared_apps:
    folders.append({"path": sh["name"], "name": f"{sh['name']} (shared)"})
for sh in bs_shared_apps:
    folders.append({"path": sh["name"], "name": f"{sh['name']} (board-shared)"})

workspace = {
    "folders": folders,
    "settings": {
        # Apply files.exclude only to the root folder via folder-scoped settings
        # VSCode applies top-level settings to all folders; to scope to root only
        # we use the folder path key pattern.
        "files.exclude": root_excludes,
    },
}

# -- Settings of the project ---------------------------------------------------
# A project can add its own workspace settings in .vscode/project_settings.json.
# It is optional and committed: a plain JSON object of settings, added after the
# keys above. A key that is in both takes the value of the project.
# These settings are window-wide, so VSCode reads them only from the workspace
# file, not from a folder's settings.json. That is why they are merged in here.
project_settings_path = os.path.join(vscode, "project_settings.json")
if os.path.exists(project_settings_path):
    try:
        with open(project_settings_path, "r") as f:
            project_settings = json.load(f)
    except json.JSONDecodeError as error:
        print(f"ERROR: {project_settings_path}: {error}")
        sys.exit(1)
    if not isinstance(project_settings, dict):
        print(f"ERROR: {project_settings_path}: must be a JSON object of settings")
        sys.exit(1)
    workspace["settings"].update(project_settings)
    print("==> Added settings from .vscode/project_settings.json")

with open(workspace_file, "w") as f:
    json.dump(workspace, f, indent=4)
    f.write("\n")
print(f"==> Updated {project_name}.code-workspace")

if workspace_only == "--workspace-only":
    sys.exit(0)

if not apps:
    print("No C sub-projects found -- skipping VSCode config generation.")
    sys.exit(0)

print(f"==> Generating .vscode configs for: {' '.join(a['name'] for a in apps)}")
print(f"    arm-none-eabi-gcc : {arm_gcc}")
print(f"    openocd           : {openocd}")

# -- c_cpp_properties.json (one per app, written into each app's .vscode/) ----
# In a multi-root workspace each app is its own workspace root.
# VSCode resolves ${workspaceFolder} to the app directory when editing files
# inside that root -- so we write a separate c_cpp_properties.json into each
# app's own .vscode/ folder. Paths are relative to the app directory.
for app in apps:
    mcu_family_parts = app["mcu_family"].split("/") if app.get("mcu_family") else []
    family_leaf = mcu_family_parts[-1] if mcu_family_parts else ""

    config = {
        "name": app["name"],
        "includePath": [
            "${workspaceFolder}/src",
            "${workspaceFolder}/submodules/libopencm3/include",
            f"${{workspaceFolder}}/submodules/libopencm3/include/libopencm3/stm32/{family_leaf}",
            # Workspace root: files that live there (e.g. device_ids.h) are shared by every app.
            "${workspaceFolder}/..",
        ] + shared_include_paths(root, app["shared_paths"]),
        "defines": [app["mcu_def"]],
        "compilerPath": arm_gcc,
        "compilerArgs": [f"-D{app['mcu_def']}"],
        "cStandard": "c99",
        "cppStandard": "c++17",
        "intelliSenseMode": "gcc-arm",
    }

    app_vscode = os.path.join(root, app["name"], ".vscode")
    os.makedirs(app_vscode, exist_ok=True)
    app_cpp_props = os.path.join(app_vscode, "c_cpp_properties.json")
    with open(app_cpp_props, "w") as f:
        json.dump({"configurations": [config], "version": 4}, f, indent=4)
        f.write("\n")

# Also write combined config at root level for files opened from root workspace
root_configs = []
for app in apps:
    mcu_family_parts = app["mcu_family"].split("/") if app.get("mcu_family") else []
    family_leaf = mcu_family_parts[-1] if mcu_family_parts else ""
    root_configs.append({
        "name": app["name"],
        "includePath": [
            f"${{workspaceFolder}}/{app['name']}/src",
            f"${{workspaceFolder}}/{app['name']}/submodules/libopencm3/include",
            f"${{workspaceFolder}}/{app['name']}/submodules/libopencm3/include/libopencm3/stm32/{family_leaf}",
            # Workspace root: files that live there (e.g. device_ids.h) are shared by every app.
            "${workspaceFolder}",
        ] + shared_include_paths(root, app["shared_paths"], prefix="${workspaceFolder}"),
        "defines": [app["mcu_def"]],
        "compilerPath": arm_gcc,
        "compilerArgs": [f"-D{app['mcu_def']}"],
        "cStandard": "c99",
        "cppStandard": "c++17",
        "intelliSenseMode": "gcc-arm",
    })
with open(os.path.join(vscode, "c_cpp_properties.json"), "w") as f:
    json.dump({"configurations": root_configs, "version": 4}, f, indent=4)
    f.write("\n")

# -- tasks.json ---------------------------------------------------------------
tasks = []
for app in apps:
    for cmd in ("build", "clean"):
        tasks.append({
            "label":          f"{cmd} {app['name']}",
            "type":           "shell",
            "command":        f"make {cmd} APP={app['name']}",
            "options":        {"cwd": "${workspaceFolder}"},
            "group":          "build",
            "problemMatcher": ["$gcc"],
        })

with open(os.path.join(vscode, "tasks.json"), "w") as f:
    json.dump({"version": "2.0.0", "tasks": tasks}, f, indent=4)
    f.write("\n")

# -- launch.json --------------------------------------------------------------
launch_configs = []
for app in apps:
    launch_configs.append({
        "name":            f"Debug {app['name']}",
        "type":            "cortex-debug",
        "request":         "launch",
        "servertype":      "openocd",
        "configFiles":     [
            "interface/stlink.cfg",
            f"target/{app['openocd_target']}.cfg",
        ],
        "executable":      f"${{workspaceFolder}}/{app['name']}/build/firmware.elf",
        "runToEntryPoint": "main",
        "preLaunchTask":   f"build {app['name']}",
        "svdFile":         app["svd_path"],
        "liveWatch":       {"enabled": True, "samplesPerSecond": 4},
        "gdbPath":         arm_gdb,
    })

with open(os.path.join(vscode, "launch.json"), "w") as f:
    json.dump({"version": "0.2.0", "configurations": launch_configs}, f, indent=4)
    f.write("\n")

# -- c_cpp_properties.json for shared libraries ------------------------------
# If a shared library has its own libopencm3 submodule (for IntelliSense only),
# write a c_cpp_properties.json into its .vscode/ folder.
# No MCU define is set -- shared code must be family-agnostic.
# includePath now also resolves this shared lib's own transitive SHARED
# dependencies (their inc/src), same rule as apps -- but never a dependency's
# libopencm3, which stays private to the project that declared it.
for sh in shared_apps:
    ocm3_inc = os.path.join(root, sh["name"], "submodules", "libopencm3", "include")
    sh_vscode = os.path.join(root, sh["name"], ".vscode")
    os.makedirs(sh_vscode, exist_ok=True)

    sh_include_path = ["${workspaceFolder}/src", "${workspaceFolder}/inc"]
    sh_include_path += shared_include_paths(root, sh["shared_paths"])

    if os.path.isdir(ocm3_inc):
        # shims/ must come before libopencm3/include so shim headers
        # intercept #include <libopencm3/stm32/i2c.h> etc.
        shims_dir = os.path.join(root, sh["name"], "shims")
        if os.path.isdir(shims_dir):
            sh_include_path.append("${workspaceFolder}/shims")
        sh_include_path.append("${workspaceFolder}/submodules/libopencm3/include")

    sh_config = {
        "name": sh["name"],
        "includePath": sh_include_path,
        "defines": [],
        "compilerPath": arm_gcc,
        "cStandard": "c99",
        "cppStandard": "c++17",
        "intelliSenseMode": "gcc-arm",
    }
    with open(os.path.join(sh_vscode, "c_cpp_properties.json"), "w") as f:
        json.dump({"configurations": [sh_config], "version": 4}, f, indent=4)
        f.write("\n")
    print(f"==> Updated {sh['name']}/.vscode/c_cpp_properties.json")

# -- c_cpp_properties.json for board-specific shared libraries ----------------
# These have a .board file so they get the correct MCU define and full
# libopencm3 dispatch headers -- same as a regular app. Also resolves this
# library's own transitive SHARED dependencies, same as above.
for sh in bs_shared_apps:
    if not sh["mcu_def"]:
        continue
    mcu_family_parts = sh["mcu_family"].split("/") if sh.get("mcu_family") else []
    family_leaf = mcu_family_parts[-1] if mcu_family_parts else ""

    sh_config = {
        "name": sh["name"],
        "includePath": [
            "${workspaceFolder}/src",
            "${workspaceFolder}/inc",
            "${workspaceFolder}/submodules/libopencm3/include",
            f"${{workspaceFolder}}/submodules/libopencm3/include/libopencm3/stm32/{family_leaf}",
        ] + shared_include_paths(root, sh["shared_paths"]),
        "defines": [sh["mcu_def"]],
        "compilerPath": arm_gcc,
        "compilerArgs": [f"-D{sh['mcu_def']}"],
        "cStandard": "c99",
        "cppStandard": "c++17",
        "intelliSenseMode": "gcc-arm",
    }
    sh_vscode = os.path.join(root, sh["name"], ".vscode")
    os.makedirs(sh_vscode, exist_ok=True)
    with open(os.path.join(sh_vscode, "c_cpp_properties.json"), "w") as f:
        json.dump({"configurations": [sh_config], "version": 4}, f, indent=4)
        f.write("\n")
    print(f"==> Created {sh['name']}/.vscode/c_cpp_properties.json (board: {sh['mcu_def']})")

# -- settings.json -- only create if missing, preserve user's tool paths ------
settings_path = os.path.join(vscode, "settings.json")
if not os.path.exists(settings_path):
    settings = {
        "cortex-debug.openocdPath":      openocd,
        "cortex-debug.armToolchainPath": arm_toolchain,
        "cortex-debug.gdbPath":          arm_gdb,
        "C_Cpp.default.compilerPath":    arm_gcc,
        "editor.formatOnSave":           True,
        "files.associations": {
            "*.mk":   "makefile",
            ".board": "plaintext",
        },
        "markdown.styles": [
            os.path.join(root, ".vscode", "markdown.css")
        ],
    }
    with open(settings_path, "w") as f:
        json.dump(settings, f, indent=4)
        f.write("\n")
    print("==> Created .vscode/settings.json with detected tool paths")
else:
    # Merge markdown.styles into existing root settings.json
    with open(settings_path, "r") as f:
        existing = json.load(f)
    existing["markdown.styles"] = [os.path.join(root, ".vscode", "markdown.css")]
    with open(settings_path, "w") as f:
        json.dump(existing, f, indent=4)
        f.write("\n")
    print("==> Updated .vscode/settings.json (markdown.styles)")

# -- settings.json for each subproject (markdown.styles absolute path) --------
all_sub_projects = (
    [app["name"] for app in apps] +
    ts_apps +
    [sh["name"] for sh in shared_apps] +
    [sh["name"] for sh in bs_shared_apps]
)
for sub in all_sub_projects:
    sub_vscode = os.path.join(root, sub, ".vscode")
    os.makedirs(sub_vscode, exist_ok=True)
    sub_settings_path = os.path.join(sub_vscode, "settings.json")
    if not os.path.exists(sub_settings_path):
        sub_settings = {
            "markdown.styles": [
                os.path.join(root, ".vscode", "markdown.css")
            ],
        }
        with open(sub_settings_path, "w") as f:
            json.dump(sub_settings, f, indent=4)
            f.write("\n")
        print(f"==> Created {sub}/.vscode/settings.json (markdown.styles)")
    else:
        with open(sub_settings_path, "r") as f:
            existing = json.load(f)
        existing["markdown.styles"] = [os.path.join(root, ".vscode", "markdown.css")]
        with open(sub_settings_path, "w") as f:
            json.dump(existing, f, indent=4)
            f.write("\n")
        print(f"==> Updated {sub}/.vscode/settings.json (markdown.styles)")

print("==> VSCode configs regenerated successfully.")
print("    Run 'make vscode' again after any board.mk or .board change.")
PYEOF
