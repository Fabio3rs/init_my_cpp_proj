#!/bin/bash
# Enable strict variable handling and catch errors in pipelines.
set -u
set -o pipefail

# Function to display usage information.
usage() {
    cat <<EOF
Usage: $0 [options] <project_name> [+module[@ref] ...] [+@profile ...] [-module ...]

Options:
  -h                    Display this help message.
  -i                    Install dependencies.
  -f                    Force script to proceed even if errors occur.
  -d                    Enable debugging.
  -p <project_directory>
                        Specify the project directory (defaults to <project_name>).
  -c <C_STANDARD>       Set the default C standard (default: 11).
  -x <CXX_STANDARD>     Set the default C++ standard (default: 20).
  --cmake-min <VERSION> Set minimum required CMake version.
  --catalog <PATH>      Path to catalog.ini (default: catalog.ini next to script).
  --fetch-content       Use CMake FetchContent instead of git submodules.
  --validate-catalog    Verify catalog pins against upstream Git refs.
  --dry-run             Show resolved dependencies and CMake version without creating files.
EOF
    exit 1
}

# Function to install dependencies.
install_deps() {
    # Detect package manager and install dependencies accordingly
    if command -v apt-get &>/dev/null; then
        echo "Detected apt-get (Ubuntu/Debian)..."
        # Update package list first
        sudo apt-get update

        # Install CMake if missing.
        if ! command -v cmake &>/dev/null; then
            echo "Installing CMake..."
            sudo apt-get install -y cmake
        fi

        # Install Git if missing.
        if ! command -v git &>/dev/null; then
            echo "Installing Git..."
            sudo apt-get install -y git
        fi

        # Install Ninja if missing.
        if ! command -v ninja &>/dev/null; then
            echo "Installing Ninja..."
            sudo apt-get install -y ninja-build
        fi

        # Install GoogleTest development files.
        sudo apt-get install -y libgtest-dev

    elif command -v dnf &>/dev/null; then
        echo "Detected dnf (Fedora/RHEL)..."

        # Install CMake if missing.
        if ! command -v cmake &>/dev/null; then
            echo "Installing CMake..."
            sudo dnf install -y cmake
        fi

        # Install Git if missing.
        if ! command -v git &>/dev/null; then
            echo "Installing Git..."
            sudo dnf install -y git
        fi

        # Install Ninja if missing.
        if ! command -v ninja &>/dev/null; then
            echo "Installing Ninja..."
            sudo dnf install -y ninja-build
        fi

        # Install GoogleTest development files.
        sudo dnf install -y gtest-devel

    elif command -v pacman &>/dev/null; then
        echo "Detected pacman (Arch Linux)..."

        # Update package database first
        sudo pacman -Sy

        # Install CMake if missing.
        if ! command -v cmake &>/dev/null; then
            echo "Installing CMake..."
            sudo pacman -S --noconfirm cmake
        fi

        # Install Git if missing.
        if ! command -v git &>/dev/null; then
            echo "Installing Git..."
            sudo pacman -S --noconfirm git
        fi

        # Install Ninja if missing.
        if ! command -v ninja &>/dev/null; then
            echo "Installing Ninja..."
            sudo pacman -S --noconfirm ninja
        fi

        # Install GoogleTest development files.
        sudo pacman -S --noconfirm gtest

    else
        echo "Warning: No supported package manager found (apt-get, dnf, pacman)."
        echo "Please install the following packages manually:"
        echo "- cmake"
        echo "- git"
        echo "- ninja-build (or ninja)"
        echo "- gtest/libgtest-dev"
        exit 1
    fi
}

# Default configuration.
IGNORE_SCRIPT_ERRORS=0
SCRIPT_DEBUG=0

# Default standards.
DEFAULT_CXX_STD="20"
DEFAULT_C_STD="11"

ENABLE_C_EXTENSIONS="ON"
ENABLE_CXX_EXTENSIONS="ON"

# Set default generator to Ninja (fallback to Unix Makefiles if Ninja is not available).
GENERATOR="Ninja"
if ! command -v ninja &>/dev/null; then
    GENERATOR="Unix Makefiles"
fi

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
PROJECT_DIR=""
PROJECT_NAME=""
DRY_RUN=0
VALIDATE_CATALOG=0
FETCH_CONTENT=0
USER_CMAKE_MIN=""
CATALOG_FILE="${INITCPP_CATALOG:-${SCRIPT_DIR}/catalog.ini}"
RAW_TOKENS=()

# Parse command-line options and dependency tokens.
while [[ $# -gt 0 ]]; do
    case "$1" in
        -h|--help)
            usage
            ;;
        -i)
            install_deps
            exit 0
            ;;
        -p)
            [[ $# -lt 2 ]] && { echo "Option -p requires an argument." >&2; usage; }
            PROJECT_DIR="$2"; shift 2
            ;;
        -f)
            IGNORE_SCRIPT_ERRORS=1; shift
            ;;
        -d)
            SCRIPT_DEBUG=1; shift
            ;;
        -c)
            [[ $# -lt 2 ]] && { echo "Option -c requires an argument." >&2; usage; }
            DEFAULT_C_STD="$2"; shift 2
            ;;
        -x)
            [[ $# -lt 2 ]] && { echo "Option -x requires an argument." >&2; usage; }
            DEFAULT_CXX_STD="$2"; shift 2
            ;;
        --cmake-min)
            [[ $# -lt 2 ]] && { echo "Option --cmake-min requires an argument." >&2; usage; }
            USER_CMAKE_MIN="$2"; shift 2
            ;;
        --catalog)
            [[ $# -lt 2 ]] && { echo "Option --catalog requires an argument." >&2; usage; }
            CATALOG_FILE="$2"; shift 2
            ;;
        --validate-catalog)
            VALIDATE_CATALOG=1; shift
            ;;
        --dry-run)
            DRY_RUN=1; shift
            ;;
        --fetch-content)
            FETCH_CONTENT=1; shift
            ;;
        +@*|+*|-*)
            # Distinguish dependency tokens (+mod, +@prof, -mod) from unknown flags (--foo).
            if [[ "$1" == --* ]]; then
                echo "Invalid option: $1" >&2; usage
            elif [[ "$1" == -* && -z "${PROJECT_NAME}" && ${#1} -eq 2 ]]; then
                echo "Invalid option: $1" >&2; usage
            fi
            RAW_TOKENS+=("$1"); shift
            ;;
        *)
            if [[ -z "${PROJECT_NAME}" ]]; then
                PROJECT_NAME="$1"
            else
                echo "Unexpected argument: $1" >&2; usage
            fi
            shift
            ;;
    esac
done

# Enable debugging if requested.
if [[ ${SCRIPT_DEBUG} -eq 1 ]]; then
    set -x
fi

# Exit on error unless we are forcing errors to be ignored.
if [[ ${IGNORE_SCRIPT_ERRORS} -eq 0 ]]; then
    set -e
fi

# Ensure a project name is provided.
if [[ -z "${PROJECT_NAME}" && $VALIDATE_CATALOG -eq 0 ]]; then
    echo "Error: Project name is required." >&2
    usage
fi

# Version comparison helpers (using sort -V).
ver_ge() {
    [[ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -n1)" == "$2" ]]
}

ver_max() {
    ver_ge "$1" "$2" && echo "$1" || echo "$2"
}

# Catalog associative arrays.
declare -A MOD_URL MOD_VERSION MOD_COMMIT MOD_INTEGRATION MOD_TARGET MOD_MIN_CMAKE
declare -A MOD_SYSTEM MOD_EXCLUDE MOD_SCOPE MOD_LINK_SCOPE MOD_INCLUDE MOD_PATH
declare -A MOD_CMAKE_OPTS MOD_SOURCES MOD_IMPL_DEFINES MOD_CUSTOM_CMAKE PROFILE_MODULES MOD_SUBDIR MOD_REQUIRES MOD_LINK MOD_SKIP_SUBMODULES

load_catalog() {
    local file="$1" cur_type="" cur_name="" line key val
    [[ -f "$file" ]] || return 0
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%%#*}"
        line="${line#"${line%%[![:space:]]*}"}"
        line="${line%"${line##*[![:space:]]}"}"
        [[ -z "$line" ]] && continue
        if [[ "$line" =~ ^\[(module|profile)[[:space:]]+\"([^\"]+)\"\]$ ]]; then
            cur_type="${BASH_REMATCH[1]}"
            cur_name="${BASH_REMATCH[2]}"
            continue
        fi
        if [[ "$line" =~ ^([a-zA-Z0-9_-]+)[[:space:]]*=[[:space:]]*(.*)$ ]]; then
            key="${BASH_REMATCH[1]}"
            val="${BASH_REMATCH[2]}"
            if [[ "$cur_type" == "profile" && "$key" == "modules" ]]; then
                PROFILE_MODULES["$cur_name"]="$val"
            elif [[ "$cur_type" == "module" ]]; then
                case "$key" in
                    url)             MOD_URL["$cur_name"]="$val" ;;
                    version)         MOD_VERSION["$cur_name"]="$val" ;;
                    commit)          MOD_COMMIT["$cur_name"]="$val" ;;
                    source-subdir)   MOD_SUBDIR["$cur_name"]="$val" ;;
                    requires)        MOD_REQUIRES["$cur_name"]="$val" ;;
                    link-library)    MOD_LINK["$cur_name"]+="${val}"$'\n' ;;
                    skip-git-submodules) MOD_SKIP_SUBMODULES["$cur_name"]="$val" ;;
                    integration)     MOD_INTEGRATION["$cur_name"]="$val" ;;
                    target)          MOD_TARGET["$cur_name"]="$val" ;;
                    min-cmake)       MOD_MIN_CMAKE["$cur_name"]="$val" ;;
                    system)          MOD_SYSTEM["$cur_name"]="$val" ;;
                    exclude-from-all) MOD_EXCLUDE["$cur_name"]="$val" ;;
                    scope)           MOD_SCOPE["$cur_name"]="$val" ;;
                    link-scope)      MOD_LINK_SCOPE["$cur_name"]="$val" ;;
                    include)         MOD_INCLUDE["$cur_name"]="$val" ;;
                    path)            MOD_PATH["$cur_name"]="$val" ;;
                    custom-cmake)    MOD_CUSTOM_CMAKE["$cur_name"]="$val" ;;
                    cmake-option)    MOD_CMAKE_OPTS["$cur_name"]+="${val}"$'\n' ;;
                    source)          MOD_SOURCES["$cur_name"]+="${val}"$'\n' ;;
                    impl-define)     MOD_IMPL_DEFINES["$cur_name"]+="${val}"$'\n' ;;
                esac
            fi
        fi
    done < "$file"
}

if [[ $VALIDATE_CATALOG -eq 1 ]]; then
    [[ -r "$CATALOG_FILE" ]] || { echo "Error: Cannot read '$CATALOG_FILE'." >&2; exit 1; }
    load_catalog "$CATALOG_FILE"
    [[ ${#MOD_URL[@]} -gt 0 ]] || { echo "Error: Empty catalog." >&2; exit 1; }
    for mod in "${!MOD_URL[@]}"; do
        url="${MOD_URL[$mod]}"
        ref="${MOD_VERSION[$mod]:-}"
        sha="${MOD_COMMIT[$mod]:-}"
        if [[ -z "$ref" || ! "$sha" =~ ^[0-9a-f]{40}$ ]]; then
            echo "Error: Invalid catalog pin for '$mod'." >&2
            exit 1
        fi
        case "$ref" in
            main|master)
                checkout="$(mktemp -d)"
                if (
                    cd "$checkout" && git init -q &&
                    git fetch -q --filter=blob:none "$url" "refs/heads/$ref" &&
                    git merge-base --is-ancestor "$sha" FETCH_HEAD
                ); then
                    pinned="$sha"
                else
                    pinned=""
                fi
                rm -rf -- "$checkout"
                ;;
            *)
                refs="$(git ls-remote --exit-code "$url" "refs/tags/$ref" "refs/tags/$ref^{}")" || exit 1
                pinned="$(awk -v tag="refs/tags/$ref" '
                    $2 == tag { object=$1 }
                    $2 == tag "^{}" { commit=$1 }
                    END { print (commit != "" ? commit : object) }
                ' <<< "$refs")"
                ;;
        esac
        if [[ "$pinned" != "$sha" ]]; then
            echo "Error: '$mod' pin '$sha' does not match upstream '$ref'." >&2
            exit 1
        fi
        printf '%s %s %s\n' "$mod" "$ref" "$sha"
    done
    exit 0
fi

SELECTED_ORDER=()
declare -A SELECTED_REFS EXCLUDED VISIT

add_module_selection() {
    local mod="$1" ref="$2"
    if [[ -z "${MOD_URL[$mod]+x}" ]]; then
        echo "Error: Unknown module '$mod' (not found in ${CATALOG_FILE})." >&2
        exit 1
    fi
    unset 'EXCLUDED[$mod]'
    if [[ -z "${SELECTED_REFS[$mod]+x}" ]]; then
        SELECTED_ORDER+=("$mod")
        SELECTED_REFS["$mod"]="$ref"
    elif [[ -n "$ref" ]]; then
        SELECTED_REFS["$mod"]="$ref"
    fi
}

remove_module_selection() {
    local mod="$1" new_order=() m
    EXCLUDED["$mod"]=1
    unset "SELECTED_REFS[$mod]"
    for m in "${SELECTED_ORDER[@]}"; do
        [[ "$m" == "$mod" ]] || new_order+=("$m")
    done
    SELECTED_ORDER=("${new_order[@]}")
}

if [[ ${#RAW_TOKENS[@]} -gt 0 ]]; then
    load_catalog "${CATALOG_FILE}"
    for tok in "${RAW_TOKENS[@]}"; do
        if [[ "$tok" == +@* ]]; then
            prof="${tok#+@}"
            if [[ -z "${PROFILE_MODULES[$prof]+x}" ]]; then
                echo "Error: Unknown profile '$prof' in ${CATALOG_FILE}." >&2
                exit 1
            fi
            for pm in ${PROFILE_MODULES[$prof]}; do
                add_module_selection "$pm" ""
            done
        elif [[ "$tok" == +* ]]; then
            spec="${tok#+}"
            if [[ "$spec" == *@* ]]; then
                add_module_selection "${spec%%@*}" "${spec#*@}"
            else
                add_module_selection "$spec" ""
            fi
        elif [[ "$tok" == -* ]]; then
            remove_module_selection "${tok#-}"
        fi
    done
fi

visit_module() {
    local mod="$1" dep
    case "${VISIT[$mod]:-}" in
        done) return 0 ;;
        visiting) echo "Error: Dependency cycle at '$mod'." >&2; return 1 ;;
    esac
    VISIT["$mod"]=visiting
    for dep in ${MOD_REQUIRES[$mod]:-}; do
        if [[ -n "${EXCLUDED[$dep]:-}" || -z "${MOD_URL[$dep]:-}" ]]; then
            echo "Error: '$mod' requires unavailable module '$dep'." >&2
            return 1
        fi
        if [[ "${MOD_SCOPE[$mod]:-lib}" == lib && "${MOD_SCOPE[$dep]:-lib}" == test ]]; then
            echo "Error: Library '$mod' requires test-only module '$dep'." >&2
            return 1
        fi
        SELECTED_REFS["$dep"]="${SELECTED_REFS[$dep]:-}"
        visit_module "$dep" || return 1
    done
    VISIT["$mod"]=done
    SELECTED_ORDER+=("$mod")
}

requested_modules=("${SELECTED_ORDER[@]}")
SELECTED_ORDER=()
for mod in "${requested_modules[@]}"; do
    visit_module "$mod" || exit 1
done

# Compute required minimum CMake version.
REQUIRED_CMAKE_MIN="3.16"
if [[ "${DEFAULT_CXX_STD}" == "26" ]]; then
    REQUIRED_CMAKE_MIN="$(ver_max "${REQUIRED_CMAKE_MIN}" "3.25")"
elif [[ "${DEFAULT_CXX_STD}" == "23" ]]; then
    REQUIRED_CMAKE_MIN="$(ver_max "${REQUIRED_CMAKE_MIN}" "3.20")"
fi
for mod in "${SELECTED_ORDER[@]}"; do
    if [[ -n "${MOD_MIN_CMAKE[$mod]:-}" ]]; then
        REQUIRED_CMAKE_MIN="$(ver_max "${REQUIRED_CMAKE_MIN}" "${MOD_MIN_CMAKE[$mod]}")"
    fi
    if [[ ${FETCH_CONTENT} -eq 1 && ( "${MOD_INTEGRATION[$mod]:-cmake}" != "cmake" || -n "${MOD_SUBDIR[$mod]:-}" ) ]]; then
        REQUIRED_CMAKE_MIN="$(ver_max "${REQUIRED_CMAKE_MIN}" "3.18")"
    fi
done

CMAKE_MIN="${REQUIRED_CMAKE_MIN}"
if [[ -n "${USER_CMAKE_MIN}" ]]; then
    if ! ver_ge "${USER_CMAKE_MIN}" "${REQUIRED_CMAKE_MIN}"; then
        echo "Error: --cmake-min ${USER_CMAKE_MIN} is incompatible; selected features/modules require at least CMake ${REQUIRED_CMAKE_MIN}." >&2
        exit 1
    fi
    CMAKE_MIN="${USER_CMAKE_MIN}"
fi

# Resolve a module's requested ref (default commit, explicit SHA, or tag/branch via git ls-remote).
resolve_ref() {
    local mod="$1" ref="${SELECTED_REFS[$1]}" url="${MOD_URL[$1]}" sha=""
    if [[ -z "$ref" ]]; then
        echo "${MOD_COMMIT[$mod]}"
        return 0
    fi
    if [[ "$ref" =~ ^[0-9a-fA-F]{40}$ ]]; then
        echo "$ref"
        return 0
    fi
    local ls_out
    ls_out="$(git ls-remote "$url" "refs/tags/${ref}^{}" "refs/tags/${ref}" "refs/heads/${ref}" 2>/dev/null || true)"
    sha="$(printf '%s\n' "$ls_out" | awk -v r="$ref" '
        $2 == "refs/tags/" r "^{}" { peeled=$1 }
        $2 == "refs/tags/" r       { tag=$1 }
        $2 == "refs/heads/" r      { head=$1 }
        END {
            if (peeled != "") print peeled;
            else if (tag != "") print tag;
            else if (head != "") print head;
        }')"
    if [[ -z "$sha" ]]; then
        echo "Error: Could not resolve ref '${ref}' for module '${mod}' (${url})." >&2
        return 1
    fi
    echo "$sha"
}

declare -A RESOLVED_COMMITS
for mod in "${SELECTED_ORDER[@]}"; do
    RESOLVED_COMMITS["$mod"]="$(resolve_ref "$mod")" || exit 1
done

if [[ ${DRY_RUN} -eq 1 ]]; then
    mode="submodule"; [[ ${FETCH_CONTENT} -eq 1 ]] && mode="fetch-content"
    echo "Dry run for project '${PROJECT_NAME}' (CMake >= ${CMAKE_MIN}, C${DEFAULT_C_STD}, C++${DEFAULT_CXX_STD}, ${mode}):"
    if [[ ${#SELECTED_ORDER[@]} -eq 0 ]]; then
        echo "  (no vendor modules selected)"
    else
        for mod in "${SELECTED_ORDER[@]}"; do
            ref="${SELECTED_REFS[$mod]}"
            label="${ref:-${MOD_VERSION[$mod]:-default}}"
            loc="${MOD_PATH[$mod]:-vendor/${mod}}"
            [[ ${FETCH_CONTENT} -eq 1 ]] && loc="FetchContent"
            echo "  - ${mod} (${label}) -> ${RESOLVED_COMMITS[$mod]} [${loc}]"
        done
    fi
    exit 0
fi

# Function to validate project name.
validate_project_name() {
    local project_name="$1"

    # Check if project name is empty
    if [[ -z "$project_name" ]]; then
        echo "Error: Project name cannot be empty." >&2
        return 1
    fi

    # Check if project name contains spaces
    if [[ "$project_name" =~ \  ]]; then
        echo "Error: Project name cannot contain spaces." >&2
        return 1
    fi

    # Check if project name contains invalid characters
    if [[ ! "$project_name" =~ ^[a-zA-Z0-9_-]+$ ]]; then
        echo "Error: Project name can only contain letters, numbers, underscores, and hyphens." >&2
        return 1
    fi

    # Check if project name starts with a letter or underscore (good C++ practice)
    if [[ ! "$project_name" =~ ^[a-zA-Z_] ]]; then
        echo "Warning: Project name should start with a letter or underscore for better C++ compatibility." >&2
    fi

    return 0
}

# Validate the project name.
validate_project_name "${PROJECT_NAME}" || exit 1

# If no project directory was specified, default to the project name.
if [[ -z "${PROJECT_DIR}" ]]; then
    PROJECT_DIR="${PROJECT_NAME}"
fi

# Check if the project directory exists and is not empty.
if [[ -d "${PROJECT_DIR}" ]]; then
    if [[ -n "$(ls -A "${PROJECT_DIR}" 2>/dev/null)" ]]; then
        echo "Error: Directory '${PROJECT_DIR}' is not empty." >&2
        exit 1
    fi
fi

# Create the project directory structure.
mkdir -p "${PROJECT_DIR}/include" "${PROJECT_DIR}/src" "${PROJECT_DIR}/build" "${PROJECT_DIR}/tests"

# Initialize a new Git repository.
cd "${PROJECT_DIR}" || { echo "Failed to enter directory ${PROJECT_DIR}"; exit 1; }
git init

# Add vendor submodules and build CMake vendor snippets if modules were selected.
VENDOR_CMAKE_BLOCK=""
LIB_LINK_LINES=""
HAS_VENDOR_GTEST=0

emit_add_subdir() {
    local path="$1" exclude="$2" sys="$3" indent="$4"
    local args="\"${path}\""
    [[ "$exclude" == "true" ]] && args+=" EXCLUDE_FROM_ALL"
    if [[ "$sys" == "true" ]]; then
        if ver_ge "${CMAKE_MIN}" "3.25"; then
            printf '%sadd_subdirectory(%s SYSTEM)\n' "$indent" "$args"
        else
            printf '%sif(CMAKE_VERSION VERSION_GREATER_EQUAL "3.25")\n' "$indent"
            printf '%s    add_subdirectory(%s SYSTEM)\n' "$indent" "$args"
            printf '%selse()\n' "$indent"
            printf '%s    add_subdirectory(%s)\n' "$indent" "$args"
            printf '%sendif()\n' "$indent"
        fi
    else
        printf '%sadd_subdirectory(%s)\n' "$indent" "$args"
    fi
}

if [[ ${#SELECTED_ORDER[@]} -gt 0 ]]; then
    [[ ${FETCH_CONTENT} -eq 0 ]] && mkdir -p vendor
    FC_DECLARE_BLOCK=""
    FC_TARGETS_BLOCK=""

    for mod in "${SELECTED_ORDER[@]}"; do
        url="${MOD_URL[$mod]}"
        path="${MOD_PATH[$mod]:-vendor/${mod}}"
        sha="${RESOLVED_COMMITS[$mod]}"
        integ="${MOD_INTEGRATION[$mod]:-cmake}"
        target="${MOD_TARGET[$mod]:-$mod}"
        sys="${MOD_SYSTEM[$mod]:-true}"
        exclude="${MOD_EXCLUDE[$mod]:-true}"
        scope="${MOD_SCOPE[$mod]:-lib}"
        subdir="${MOD_SUBDIR[$mod]:-}"

        if [[ ${FETCH_CONTENT} -eq 0 ]]; then
            git submodule add "$url" "$path" || exit 1
            git -C "$path" rev-parse --verify "${sha}^{commit}" >/dev/null 2>&1 || {
                echo "Error: Commit '${sha}' not found in module '${mod}' (${url})." >&2
                exit 1
            }
            git -C "$path" checkout --detach "$sha" || exit 1
            git add "$path" || exit 1
            src_root="\${PROJECT_SOURCE_DIR}/${path}"
        else
            src_root="\${${mod}_SOURCE_DIR}"
        fi

        [[ "$mod" == "googletest" ]] && HAS_VENDOR_GTEST=1
        [[ "$scope" == "lib" ]] && LIB_LINK_LINES+="    ${target}"$'\n'

        indent=""
        if [[ "$scope" == "test" ]]; then
            indent="    "
        fi

        # Acquisition block (FetchContent_Declare or submodule CMake options/add_subdirectory).
        if [[ ${FETCH_CONTENT} -eq 1 ]]; then
            FC_DECLARE_BLOCK+=$'\n'"# ${mod}"$'\n'
            [[ "$scope" == "test" ]] && FC_DECLARE_BLOCK+="if(ENABLE_TESTS)"$'\n'
            while IFS= read -r opt_line; do
                [[ -z "$opt_line" ]] && continue
                opt_name="${opt_line%%:*}"
                opt_rest="${opt_line#*:}"
                opt_type="${opt_rest%%=*}"
                opt_val="${opt_rest#*=}"
                FC_DECLARE_BLOCK+="${indent}set(${opt_name} ${opt_val} CACHE ${opt_type} \"\")"$'\n'
            done <<< "${MOD_CMAKE_OPTS[$mod]:-}"

            FC_DECLARE_BLOCK+="${indent}FetchContent_Declare("$'\n'
            FC_DECLARE_BLOCK+="${indent}    ${mod}"$'\n'
            FC_DECLARE_BLOCK+="${indent}    GIT_REPOSITORY ${url}"$'\n'
            FC_DECLARE_BLOCK+="${indent}    GIT_TAG ${sha}"$'\n'
            [[ "$integ" != "cmake" ]] && FC_DECLARE_BLOCK+="${indent}    SOURCE_SUBDIR _initcpp_no_cmake"$'\n'
            if [[ "$integ" == cmake && -n "$subdir" ]]; then
                FC_DECLARE_BLOCK+="${indent}    SOURCE_SUBDIR \"${subdir}\""$'\n'
            fi
            if [[ "${MOD_SKIP_SUBMODULES[$mod]:-}" == true ]]; then
                FC_DECLARE_BLOCK+="${indent}    GIT_SUBMODULES \"\""$'\n'
            fi
            if [[ "$sys" == "true" ]]; then
                if ver_ge "${CMAKE_MIN}" "3.25"; then
                    FC_DECLARE_BLOCK+="${indent}    SYSTEM"$'\n'
                else
                    FC_DECLARE_BLOCK+="${indent}    \${_initcpp_fc_sys}"$'\n'
                fi
            fi
            if [[ "$exclude" == "true" ]]; then
                if ver_ge "${CMAKE_MIN}" "3.28"; then
                    FC_DECLARE_BLOCK+="${indent}    EXCLUDE_FROM_ALL"$'\n'
                else
                    FC_DECLARE_BLOCK+="${indent}    \${_initcpp_fc_excl}"$'\n'
                fi
            fi
            FC_DECLARE_BLOCK+="${indent})"$'\n'
            [[ "$scope" == "test" ]] && FC_DECLARE_BLOCK+="endif()"$'\n'

        else
            VENDOR_CMAKE_BLOCK+=$'\n'"# ${mod}"$'\n'
            [[ "$scope" == "test" ]] && VENDOR_CMAKE_BLOCK+="if(ENABLE_TESTS)"$'\n'
        fi

        # Integration block (shared for header-only, sources, custom; cmake only for submodule).
        mod_target_block=""
        case "$integ" in
            cmake)
                if [[ ${FETCH_CONTENT} -eq 0 ]]; then
                    while IFS= read -r opt_line; do
                        [[ -z "$opt_line" ]] && continue
                        opt_name="${opt_line%%:*}"
                        opt_rest="${opt_line#*:}"
                        opt_type="${opt_rest%%=*}"
                        opt_val="${opt_rest#*=}"
                        VENDOR_CMAKE_BLOCK+="${indent}set(${opt_name} ${opt_val} CACHE ${opt_type} \"\")"$'\n'
                    done <<< "${MOD_CMAKE_OPTS[$mod]:-}"
                    VENDOR_CMAKE_BLOCK+="$(emit_add_subdir "${path}${subdir:+/$subdir}" "$exclude" "$sys" "$indent")"$'\n'
                fi
                ;;
            header-only)
                inc_sub="${MOD_INCLUDE[$mod]:-.}"
                inc_path="${src_root}"
                [[ "$inc_sub" != "." ]] && inc_path+="/${inc_sub}"
                sys_kw=""; [[ "$sys" == "true" ]] && sys_kw="SYSTEM "
                mod_target_block+="${indent}add_library(${target} INTERFACE)"$'\n'
                mod_target_block+="${indent}target_include_directories(${target} ${sys_kw}INTERFACE"$'\n'
                mod_target_block+="${indent}    \"${inc_path}\""$'\n'
                mod_target_block+="${indent})"$'\n'
                ;;
            sources)
                inc_sub="${MOD_INCLUDE[$mod]:-.}"
                inc_path="${src_root}"
                [[ "$inc_sub" != "." ]] && inc_path+="/${inc_sub}"
                sys_kw=""; [[ "$sys" == "true" ]] && sys_kw="SYSTEM "
                src_list=""
                if [[ -n "${MOD_IMPL_DEFINES[$mod]:-}" ]]; then
                    mkdir -p vendor_integrations
                    impl_file="vendor_integrations/${mod}_impl.cpp"
                    : > "$impl_file"
                    while IFS= read -r def_line; do
                        [[ -z "$def_line" ]] && continue
                        printf '#define %s\n#include <%s>\n\n' "${def_line%%:*}" "${def_line#*:}" >> "$impl_file"
                    done <<< "${MOD_IMPL_DEFINES[$mod]}"
                    src_list+="    ${impl_file}"$'\n'
                fi
                while IFS= read -r src_line; do
                    [[ -z "$src_line" ]] && continue
                    src_list+="    \"${src_root}/${src_line}\""$'\n'
                done <<< "${MOD_SOURCES[$mod]:-}"
                mod_target_block+="${indent}add_library(${target} STATIC"$'\n'
                mod_target_block+="${src_list}${indent})"$'\n'
                mod_target_block+="${indent}target_include_directories(${target} ${sys_kw}PUBLIC"$'\n'
                mod_target_block+="${indent}    \"${inc_path}\""$'\n'
                mod_target_block+="${indent})"$'\n'
                ;;
            custom)
                custom_src="${MOD_CUSTOM_CMAKE[$mod]:-${SCRIPT_DIR}/templates/${mod}.cmake}"
                if [[ -f "$custom_src" ]]; then
                    mod_target_block+="${indent}set(INITCPP_${mod}_SOURCE_DIR \"${src_root}\")"$'\n'
                    mod_target_block+="$(cat "$custom_src")"$'\n'
                else
                    echo "Error: Custom CMake template '${custom_src}' not found for '${mod}'." >&2
                    exit 1
                fi
                ;;
            *)
                echo "Error: Unknown integration type '${integ}' for module '${mod}'." >&2
                exit 1
                ;;
        esac

        if [[ "$integ" == sources || "$integ" == header-only ]]; then
            link_scope=PUBLIC
            [[ "$integ" == header-only ]] && link_scope=INTERFACE
            while IFS= read -r library; do
                [[ -z "$library" ]] && continue
                mod_target_block+="${indent}target_link_libraries(${target} ${link_scope} ${library})"$'\n'
            done <<< "${MOD_LINK[$mod]:-}"
        fi

        if [[ ${FETCH_CONTENT} -eq 1 ]]; then
            [[ "$scope" == "test" ]] && FC_TARGETS_BLOCK+="if(ENABLE_TESTS)"$'\n'
            FC_TARGETS_BLOCK+="${indent}FetchContent_MakeAvailable(${mod})"$'\n'
            FC_TARGETS_BLOCK+="${mod_target_block}"
            [[ "$scope" == "test" ]] && FC_TARGETS_BLOCK+="endif()"$'\n'
        else
            VENDOR_CMAKE_BLOCK+="${mod_target_block}"
            [[ "$scope" == "test" ]] && VENDOR_CMAKE_BLOCK+="endif()"$'\n'
        fi
    done

    if [[ ${FETCH_CONTENT} -eq 1 ]]; then
        VENDOR_CMAKE_BLOCK=$'\n'"include(FetchContent)"$'\n'
        if ! ver_ge "${CMAKE_MIN}" "3.25"; then
            VENDOR_CMAKE_BLOCK+=$'\n'"set(_initcpp_fc_sys \"\")"$'\n'
            VENDOR_CMAKE_BLOCK+="if(CMAKE_VERSION VERSION_GREATER_EQUAL \"3.25\")"$'\n'
            VENDOR_CMAKE_BLOCK+="    set(_initcpp_fc_sys SYSTEM)"$'\n'
            VENDOR_CMAKE_BLOCK+="endif()"$'\n'
        fi
        if ! ver_ge "${CMAKE_MIN}" "3.28"; then
            VENDOR_CMAKE_BLOCK+=$'\n'"set(_initcpp_fc_excl \"\")"$'\n'
            VENDOR_CMAKE_BLOCK+="if(CMAKE_VERSION VERSION_GREATER_EQUAL \"3.28\")"$'\n'
            VENDOR_CMAKE_BLOCK+="    set(_initcpp_fc_excl EXCLUDE_FROM_ALL)"$'\n'
            VENDOR_CMAKE_BLOCK+="endif()"$'\n'
        fi
        VENDOR_CMAKE_BLOCK+="${FC_DECLARE_BLOCK}"
        VENDOR_CMAKE_BLOCK+="${FC_TARGETS_BLOCK}"
    fi
fi

# Create .gitignore if it doesn't already exist.
if [[ ! -f .gitignore ]]; then
    cat <<'EOF' > .gitignore
.vscode
.cache
.env
bin

# Prerequisites
*.d

# Compiled Object files
*.slo
*.lo
*.o
*.obj

# Precompiled Headers
*.gch
*.pch

# Compiled Dynamic libraries
*.so
*.dylib
*.dll

# Compiled Static libraries
*.lai
*.la
*.a
*.lib

# Executables
*.exe
*.out
*.app

### VisualStudioCode ###
.vscode/*
.vscode/
!.vscode/settings.json
!.vscode/tasks.json
!.vscode/launch.json
!.vscode/extensions.json

build
EOF
fi

# Create the main CMakeLists.txt if it does not exist.
if [[ ! -f CMakeLists.txt ]]; then
    {
        cat <<EOF
# ============================================================
# Project header
# ============================================================

cmake_minimum_required(VERSION ${CMAKE_MIN})
project(${PROJECT_NAME} LANGUAGES C CXX)

set(CMAKE_EXPORT_COMPILE_COMMANDS ON)

option(ENABLE_TESTS "Enable tests" ON)
EOF

        if [[ -n "${VENDOR_CMAKE_BLOCK}" ]]; then
            cat <<EOF

# ============================================================
# Vendor dependencies
# ============================================================
${VENDOR_CMAKE_BLOCK}
EOF
        fi

        cat <<EOF

# ============================================================
# Project configuration
# ============================================================

set(CMAKE_C_STANDARD ${DEFAULT_C_STD})
set(CMAKE_CXX_STANDARD ${DEFAULT_CXX_STD})
set(CMAKE_C_STANDARD_REQUIRED ON)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_C_EXTENSIONS ${ENABLE_C_EXTENSIONS})
set(CMAKE_CXX_EXTENSIONS ${ENABLE_CXX_EXTENSIONS})

if ("\${CMAKE_BUILD_TYPE}" STREQUAL "Debug")
    set(SHOULD_ENABLE_SANITIZERS ON)
else()
    set(SHOULD_ENABLE_SANITIZERS OFF)
endif()

option(ENABLE_SANITIZERS "Enable sanitizers" \${SHOULD_ENABLE_SANITIZERS})

if (\${CMAKE_CXX_COMPILER_ID} STREQUAL "GNU")
    message(STATUS "Setting G++ flags")
    add_compile_options(-Wall -Werror -Wextra -Wformat-security -Wconversion -Wsign-conversion -Wno-gnu -Wno-gnu-statement-expression)
elseif (\${CMAKE_CXX_COMPILER_ID} STREQUAL "MSVC")
    message(STATUS "Setting MSVC flags")
    add_compile_options(/W4 /WX)
elseif (\${CMAKE_CXX_COMPILER_ID} STREQUAL "Clang")
    message(STATUS "Setting Clang flags")
    add_compile_options(-Werror -Weverything -Wno-c++98-compat -Wno-c++98-compat-pedantic -Wno-padded -Wno-global-constructors -Wno-exit-time-destructors -Wno-weak-vtables -Wno-documentation -Wno-documentation-unknown-command)
endif()

if(ENABLE_SANITIZERS)
    set(SANITIZER_FLAGS
        -fno-omit-frame-pointer
        -fsanitize=address
        -fsanitize=alignment
        -fsanitize=bool
        -fsanitize=bounds
        -fsanitize=enum
        -fsanitize=float-cast-overflow
        -fsanitize=float-divide-by-zero
        -fsanitize=integer-divide-by-zero
        -fsanitize=leak
        -fsanitize=nonnull-attribute
        -fsanitize=pointer-compare
        -fsanitize=pointer-overflow
        -fsanitize=pointer-subtract
        -fsanitize=return
        -fsanitize=returns-nonnull-attribute
        -fsanitize=shift
        -fsanitize=signed-integer-overflow
        -fsanitize=undefined
        -fsanitize=unreachable
        -fsanitize=vla-bound
        -fsanitize=vptr
        -g
    )

    add_compile_options(\${SANITIZER_FLAGS})
    add_link_options(\${SANITIZER_FLAGS})

    if (\${CMAKE_CXX_COMPILER_ID} STREQUAL "Clang")
        message(STATUS "Setting Clang-specific sanitizer flags")
        add_compile_options(-fsanitize=implicit-conversion -fsanitize=unsigned-integer-overflow)
        add_link_options(-fsanitize=implicit-conversion -fsanitize=unsigned-integer-overflow)
    endif()
endif()

# ============================================================
# Project sources
# ============================================================

file(GLOB_RECURSE PROJECT_SOURCES
    "\${PROJECT_SOURCE_DIR}/src/*.cpp"
)

list(REMOVE_ITEM PROJECT_SOURCES
    "\${PROJECT_SOURCE_DIR}/src/main.cpp"
)

message(STATUS "Sources: \${PROJECT_SOURCES}")

add_library(${PROJECT_NAME}_lib STATIC \${PROJECT_SOURCES})
add_executable(${PROJECT_NAME} src/main.cpp)

# ============================================================
# Target configuration and linking
# ============================================================

target_include_directories(${PROJECT_NAME}_lib PUBLIC
    "\${PROJECT_SOURCE_DIR}/include"
)
EOF

        if [[ -n "${LIB_LINK_LINES}" ]]; then
            printf '\ntarget_link_libraries(%s_lib PUBLIC\n%s)\n' "${PROJECT_NAME}" "${LIB_LINK_LINES}"
        fi

        cat <<EOF

target_link_libraries(${PROJECT_NAME} PRIVATE
    ${PROJECT_NAME}_lib
)

if(CMAKE_VERSION VERSION_GREATER_EQUAL "3.16" AND EXISTS "\${PROJECT_SOURCE_DIR}/include/stdafx.hpp")
    target_precompile_headers(${PROJECT_NAME}_lib PRIVATE
        "\${PROJECT_SOURCE_DIR}/include/stdafx.hpp"
    )
    target_precompile_headers(${PROJECT_NAME} REUSE_FROM
        ${PROJECT_NAME}_lib
    )
    message(STATUS "Precompiled headers enabled for faster compilation")
endif()

# ============================================================
# Tests
# ============================================================
EOF

        if [[ ${HAS_VENDOR_GTEST} -eq 1 ]]; then
            cat <<EOF

if(ENABLE_TESTS)
    enable_testing()
    include(GoogleTest)
    add_subdirectory(tests)
endif()
EOF
        else
            cat <<EOF

if(ENABLE_TESTS)
    include(CTest)
    enable_testing()
    find_package(GTest QUIET)
    if(GTest_FOUND)
        message(STATUS "GTest found, enabling tests")
        include(GoogleTest)
        add_subdirectory(tests)
    else()
        message(WARNING "GTest not found, tests will be disabled. Install GTest to enable testing.")
        set(ENABLE_TESTS OFF)
    endif()
endif()
EOF
        fi
    } > CMakeLists.txt
fi

# Create tests/CMakeLists.txt if it doesn't exist.
if [[ ! -f tests/CMakeLists.txt ]]; then
    gtest_targets="GTest::GTest GTest::Main"
    [[ ${HAS_VENDOR_GTEST} -eq 1 ]] && gtest_targets="GTest::gtest_main"
    cat <<EOF > tests/CMakeLists.txt
add_executable(${PROJECT_NAME}_tests
    test.cpp
)

target_link_libraries(${PROJECT_NAME}_tests PRIVATE
    ${PROJECT_NAME}_lib
    ${gtest_targets}
)

gtest_discover_tests(${PROJECT_NAME}_tests)
EOF
fi

# Create sample header and source files if they do not exist.
if [[ ! -f include/stdafx.hpp ]]; then
    cat <<EOF > include/stdafx.hpp
#pragma once
#include <iostream>
EOF
fi

if [[ ! -f src/main.cpp ]]; then
    cat <<EOF > src/main.cpp
#include "stdafx.hpp"

int main() {
    std::cout << "Hello, World!" << std::endl;
    return 0;
}
EOF
fi

if [[ ! -f src/lib.cpp ]]; then
    cat <<EOF > src/lib.cpp
#include "stdafx.hpp"

// Library implementation.
EOF
fi

if [[ ! -f tests/test.cpp ]]; then
    cat <<EOF > tests/test.cpp
#include <gtest/gtest.h>

TEST(SampleTest, BasicTest) {
    EXPECT_EQ(1, 1);
}
EOF
fi

# Stage and (optionally) commit the initial files.
git add .
git commit -m "Initial project structure" || true

echo ""
echo "✅ Project '${PROJECT_NAME}' initialized successfully!"
echo "📁 Location: ${PROJECT_DIR}"
echo "🏗️  Build system: CMake with ${GENERATOR}"
echo "⚙️  C++ Standard: C++${DEFAULT_CXX_STD}"
echo ""
echo "Next steps:"
echo "  1. cd ${PROJECT_DIR}"
echo "  2. cmake --build build        # Build the project"
echo "  3. ./build/${PROJECT_NAME}    # Run the executable"
if command -v ctest &>/dev/null && [[ -d "tests" ]]; then
echo "  4. cd build && ctest          # Run tests (if available)"
fi
echo ""

# Configure the project with CMake.
pushd build > /dev/null
echo "Configuring build system with ${GENERATOR}..."
if cmake .. "-G${GENERATOR}"; then
    echo "✅ Build configuration successful!"
    echo ""
    echo "Ready to build! Run 'cmake --build build' to compile your project."
else
    echo "❌ Build configuration failed. Please check the error messages above."
    exit 1
fi
popd > /dev/null
