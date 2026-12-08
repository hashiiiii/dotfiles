#!/bin/zsh -f
# On macOS, zsh/system and lockf(1) both honor the old launcher's BSD file locks.
emulate -R sh
set -eu
zmodload zsh/system

root=${XDG_DATA_HOME:-"$HOME/.local/share"}/dsh
case $root in /*) ;; *) root=$(pwd -P)/$root ;; esac
current=$root/current
dev_checkout=$HOME/workspace/deepseek-harness-me
remote=https://github.com/hashiiiii/deepseek-harness.git
branch=refs/heads/shiguredo
cli=apps/cli/lib/bin.js

die() { printf '%s\n' "$*" >&2; exit 1; }
physical_dir() (CDPATH='' cd -P "$1" && pwd -P)

node_tool() {
    jq -er '.nodeVersion | strings | select(length > 0) | "node@" + .' \
        "$1/scripts/primary-runtime/lock.json"
}

launch() {
    repo=$1
    [ -f "$repo/$cli" ] || die "$2"
    shift 2
    # Only DSH needs its pinned Node. Its tools inherit the caller's PATH and cwd.
    tool=$(node_tool "$repo" 9>&-)
    node=$(mise -C "$repo" which node --tool "$tool" 9>&-)
    export DSH_TELEMETRY_DISABLED=1
    exec "$node" "$repo/$cli" "$@"
}

run() {
    case ${DSH_LOCAL_CHECKOUT:-} in
        /*) launch "$DSH_LOCAL_CHECKOUT" "Run 'pnpm run build' in $DSH_LOCAL_CHECKOUT before using this checkout." "$@" ;;
        '') ;;
        *) die 'DSH_LOCAL_CHECKOUT must be an absolute path.' ;;
    esac
    hint="Run 'mise run dsh-sync' in the dotfiles repository to install DSH."
    if [ ! -L "$current" ]; then
        launch "$dev_checkout" "$hint" "$@"
    fi
    : >>"$root/switch.lock"
    zsystem flock -rf switch_fd "$root/switch.lock"
    repo=$(physical_dir "$current")
    : >>"$repo/.in-use"
    # If Node held this lock, closing another descriptor for .in-use would release it.
    # Replacing zsh with cat closes the holder's spare writer. The pipe then reaches
    # EOF when Node exits, even after SIGKILL, and cat releases the lock.
    coproc {
        trap '' HUP INT QUIT TERM PIPE ALRM USR1 USR2
        zsystem flock -erf lease_fd "$repo/.in-use" || exit 1
        print -r -- ready || exit 1
        exec /bin/cat >/dev/null 2>&1
    }
    IFS= read -rp reply && [ "$reply" = ready ] || die "Could not lease build: $repo"
    exec 9>&p
    zsystem flock -u "$switch_fd"
    launch "$repo" "$hint" "$@"
}

check_build_path() {
    [ "${1%/*}" = "$builds" ] && [ ! -L "$1" ] && [ "$(physical_dir "$1")" = "$1" ] ||
        die "Refusing to remove unexpected build: $1"
}

cleanup_build() {
    if [ -n "$pending" ]; then
        [ ! -L "$pending/current" ] || rm -f "$pending/current"
        rmdir "$pending"
    fi
    # A signal can arrive just after mv has activated this build.
    if [ -n "$repo" ] && [ ! "$current" -ef "$repo" ]; then
        check_build_path "$repo"
        rm -rf "${repo:?}"
    fi
}

build_checkout() (
    cd "$1" || die "DSH checkout not found: $1"
    tool=$(node_tool .)
    pnpm=$(jq -er '.packageManager | strings | select(startswith("pnpm@") and length > 5)' package.json)
    # pnpm may use a checkout-local store in the sandbox. Changing stores would purge node_modules.
    if [ -d .pnpm-store ] && [ -f node_modules/.modules.yaml ] &&
        jq -e --arg prefix "$(pwd -P)/.pnpm-store/" '(.storeDir // "") | startswith($prefix)' node_modules/.modules.yaml >/dev/null 2>&1; then
        export PNPM_CONFIG_STORE_DIR="$PWD/.pnpm-store"
    fi
    set -- mise exec "$tool" "npm:$pnpm" --
    "$@" pnpm install --frozen-lockfile
    "$@" pnpm run build
    "$@" node "$cli" --version
)

build() {
    # pnpm launchers can contain absolute paths. Never move the built tree.
    repo=$(mktemp -d "$builds/$revision-XXXXXXXX")
    pending=
    trap cleanup_build 0
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    : >>"$repo/.in-use"
    git -C "$repo" init --quiet
    git -C "$repo" fetch --quiet --no-tags --depth=1 "$remote" "$revision"
    git -C "$repo" checkout --quiet --detach FETCH_HEAD
    build_checkout "$repo"

    pending=$(mktemp -d "$root/.switch.XXXXXXXX")
    ln -s "builds/${repo##*/}" "$pending/current"
    : >>"$root/switch.lock"
    zsystem flock -f switch_fd "$root/switch.lock"
    [ ! -e "$current" ] || [ -L "$current" ] || die "Refusing to replace unmanaged path: $current"
    # The directory operand makes mv rename the link itself on both BSD and GNU.
    mv -f "$pending/current" "$root/"
    repo=
    zsystem flock -u "$switch_fd"
}

prune() {
    for old in "$builds"/*; do
        [ -d "$old" ] && [ ! -L "$old" ] && [ ! "$old" -ef "$current" ] || continue
        [ -f "$old/.in-use" ] && [ ! -L "$old/.in-use" ] || continue
        check_build_path "$old"
        /usr/bin/lockf -knst 0 "$old/.in-use" /bin/rm -rf "${old:?}" || {
            rc=$?
            [ "$rc" -eq 75 ] || return "$rc"
        }
    done
}

sync() {
    mkdir -p "$root/builds"
    root=$(physical_dir "$root")
    current=$root/current
    builds=$(physical_dir "$root/builds")
    # Old and new syncs must not prune each other's in-progress builds.
    : >>"$root/sync.lock"
    zsystem flock -f sync_fd "$root/sync.lock"
    tip=$(git ls-remote --exit-code "$remote" "$branch")
    revision=${tip%%[[:space:]]*}
    case $revision in ''|*[!0123456789abcdef]*) die "Invalid Git revision: $revision" ;; esac
    case ${#revision} in 40|64) ;; *) die "Invalid Git revision: $revision" ;; esac
    active=
    if [ -L "$current" ] && [ -d "$current" ]; then active=$(physical_dir "$current"); fi
    name=${active##*/}
    if [ "${name#"$revision"-}" != "$name" ] && [ -f "$current/$cli" ]; then
        printf 'DSH is up to date at %.12s.\n' "$revision"
    else
        printf 'Building DSH at %.12s...\n' "$revision"
        build
        printf 'Activated DSH at %.12s.\n' "$revision"
    fi
    prune
}

case ${1-} in
    run) shift; run "$@" ;;
    sync) sync ;;
    dev-run) shift; launch "$dev_checkout" "Run 'mise run dsh-dev-sync' in the dotfiles repository to build $dev_checkout." "$@" ;;
    dev-sync) build_checkout "$dev_checkout" ;;
    *) die 'Usage: runtime.zsh run|dev-run [arguments...] | sync | dev-sync' ;;
esac
