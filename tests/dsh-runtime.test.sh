#!/bin/sh
set -eu
unset CDPATH

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

if [ "$#" -eq 0 ]; then
    repo=$(cd "$(dirname "$0")/.." && pwd -P)
    parent=$(cd "${TMPDIR:-/tmp}" && pwd -P)
    umask 077
    root=$(mktemp -d "$parent/dsh-runtime-test.XXXXXXXX")
    trap 'case "$root" in "$parent"/dsh-runtime-test.????????) rm -rf -- "${root:?}";; esac' 0
    trap 'exit 1' HUP INT TERM
    mkdir -p "$root/tools" "$root/tmp" "$root/home/.config/dsh/bin" "$root/home/.local/bin"
    for name in node pnpm; do
        command -v "$name" >/dev/null || fail "install $name before running this test"
    done
    [ -x /usr/bin/lockf ] && [ -x /bin/zsh ] || fail 'the lock checks require the stock macOS lockf and zsh'
    for name in git mise jq timeout; do
        binary=$(PATH=/usr/bin:/bin command -v "$name") || binary=$(command -v "$name") ||
            { [ "$name" = timeout ] && binary=$(command -v gtimeout); } || fail "install $name before running this test"
        ln -s "$binary" "$root/tools/$name"
    done
    cp "$repo/.config/dsh/runtime.zsh" "$root/home/.config/dsh/"
    cp "$repo/.config/dsh/bin/dsh" "$root/home/.config/dsh/bin/"
    ln -s ../../.config/dsh/bin/dsh "$root/home/.local/bin/dsh"
    # A session can export credentials, alternate Git configurations, and its own mise paths.
    # None belong in the test; Git may use only the local file transport even if the URL changes.
    # The deadline also catches a blocking prune that waits for a lease held by the test itself.
    env -i HOME="$root/home" PATH="$root/tools:/usr/bin:/bin:/usr/sbin:/sbin" LC_ALL=C \
        TMPDIR="$root/tmp" XDG_DATA_HOME="$root/data home" XDG_CONFIG_HOME="$root/config" \
        XDG_STATE_HOME="$root/state" XDG_CACHE_HOME="$root/cache" MISE_DATA_DIR="$root/mise" \
        MISE_OFFLINE=1 MISE_DISABLE_TELEMETRY=1 COREPACK_ENABLE_NETWORK=0 \
        npm_config_offline=true pnpm_config_offline=true pnpm_config_update_notifier=false \
        npm_config_registry=http://127.0.0.1:1/ GIT_CONFIG_NOSYSTEM=1 GIT_ALLOW_PROTOCOL=file \
        GIT_TERMINAL_PROMPT=0 FIXTURE_STATE="$root/probe" \
        timeout -k 5 120 sh "$repo/tests/dsh-runtime.test.sh" "$root" "$(command -v node)" "$(command -v pnpm)"
    exit
fi

[ "$#" -eq 3 ] && [ "$HOME" = "$1/home" ] && [ "$FIXTURE_STATE" = "$1/probe" ] || fail 'run this test without arguments'
root=$1
runtime=$HOME/.config/dsh/runtime.zsh
launcher=$HOME/.local/bin/dsh
current=$XDG_DATA_HOME/dsh/current
remote=$root/upstream.git
src=$root/source
node_dir=$root/node
pnpm_dir=$root/pnpm
caller="$root/caller with spaces"
mkdir -p "$FIXTURE_STATE" "$caller" "$node_dir/bin" "$pnpm_dir/node_modules/.bin" \
    "$src/scripts/primary-runtime" "$src/release"
cd "$caller"

# A private copy distinguishes mise's pinned Node from a system Node on the caller's PATH.
# The linked pnpm is the installed package manager, not a replacement command.
node_binary=$("$2" -p 'process.execPath') || fail 'a working Node executable is required'
cp "$node_binary" "$node_dir/bin/node"
ln -s "$3" "$pnpm_dir/node_modules/.bin/pnpm"
node_version=$("$node_dir/bin/node" -p 'process.versions.node')
pnpm_version=$(PATH="$node_dir/bin:$PATH" "$pnpm_dir/node_modules/.bin/pnpm" --version) || fail 'pnpm must work offline with an empty HOME'
mise link "node@$node_version" "$node_dir"
mise link "npm:pnpm@$pnpm_version" "$pnpm_dir"
tools() { mise -C "$src" exec "node@$node_version" "npm:pnpm@$pnpm_version" -- "$@"; }

git init -q --bare "$remote"
git config --global "url.file://$remote.insteadOf" https://github.com/hashiiiii/deepseek-harness.git
printf '{"nodeVersion":"%s"}\n' "$node_version" > "$src/scripts/primary-runtime/lock.json"
cat > "$src/package.json" <<JSON
{
    "name": "release-info",
    "version": "1.0.0",
    "private": true,
    "packageManager": "pnpm@$pnpm_version",
    "scripts": {"build": "sh build.sh"},
    "dependencies": {"fixture-release": "link:./release"}
}
JSON
printf '{"name":"fixture-release","main":"label.json"}\n' > "$src/release/package.json"
printf '"first"\n' > "$src/release/label.json"
cat > "$src/build.sh" <<'SH'
set -eu
pwd -P >> "$FIXTURE_STATE/builds"
if [ -f "$FIXTURE_STATE/block-build" ]; then
    printf '%s\n' "$$" > "$FIXTURE_STATE/build.ready"
    while [ ! -f "$FIXTURE_STATE/build.go" ]; do sleep 0.05; done
fi
mkdir -p apps/cli/lib
cp cli.cjs apps/cli/lib/bin.js
SH
cat > "$src/cli.cjs" <<'JS'
const fs = require('node:fs');
const [mode, ...args] = process.argv.slice(2);
if (mode === '--hold') {
    // Reading the lease file must not release the kernel lock protecting this process.
    fs.readFileSync(require('node:path').join(__dirname, '../../../.in-use'));
    fs.writeFileSync(`${process.env.FIXTURE_STATE}/session.ready`, String(process.pid));
    if (fs.readSync(0, Buffer.alloc(1)) !== 1) throw Error('The session input closed too soon');
}
if (mode === '--inspect') {
    const input = fs.readFileSync(0, 'utf8');
    const values = [process.execPath, process.cwd(), process.env.PATH, process.env.DSH_TELEMETRY_DISABLED, input, ...args];
    process.stdout.write(values.join('\0') + '\0');
    process.exitCode = 37;
} else if (mode === '--version' || mode === '--hold') {
    // Reading this dependency after release catches removal of an active build.
    console.log(require('fixture-release'));
} else {
    throw Error(`Unknown option: ${mode}`);
}
JS
tools pnpm install --offline --lockfile-only

# The bare repository has a real branch and history but never needs an index or a network remote.
publish() (
    cd "$src"
    previous=$(git --git-dir="$remote" rev-parse --verify refs/heads/shiguredo 2>/dev/null) || previous=
    {
        printf '%s\n' 'commit refs/heads/shiguredo' 'committer Fixture <fixture@example.invalid> 1000000000 +0000' 'data 7' 'fixture'
        [ -z "$previous" ] || printf 'from %s\n' "$previous"
        for file in package.json pnpm-lock.yaml scripts/primary-runtime/lock.json release/package.json release/label.json build.sh cli.cjs; do
            printf 'M 100644 inline %s\ndata %s\n' "$file" "$(wc -c < "$file" | tr -d ' ')"
            cat "$file"
            printf '\n'
        done
        printf '\ndone\n'
    } | git --git-dir="$remote" fast-import --quiet --done
)
sync_dsh() { "$runtime" sync; }
reject() { if "$@" > "$root/rejected.log" 2>&1; then fail "unexpected success: $*"; fi; }
physical() { (cd "$1" && pwd -P); }
builds() { wc -l < "$FIXTURE_STATE/builds" | tr -d ' '; }
# BSD lockf calls flock(2) independently of the runtime. Status 75 means contention, not a missing file.
bsd_lock_busy() {
    lock_status=0; /usr/bin/lockf -kns -t 0 "$1" true || lock_status=$?
    [ "$lock_status" = 75 ] || fail "expected a held BSD lock at $1, got status $lock_status"
}
under_shared_lock() {
    /bin/zsh -dfc '
        set -eu
        zmodload zsh/system
        zsystem flock -r -t 0 -f lease "$1"
        shift
        "$@"
        zsystem flock -u "$lease"
    ' hold "$@"
}
await_file() {
    remaining=300
    until [ -s "$1" ]; do
        kill -0 "$2" 2>/dev/null && [ "$remaining" -gt 0 ] || { cat "$3" >&2; fail "process $2 did not reach $1"; }
        remaining=$((remaining - 1))
        sleep 0.1
    done
}

reject "$launcher" --version
grep -F 'mise run dsh-sync' "$root/rejected.log" >/dev/null || fail 'the missing installation diagnostic omitted the recovery command'
reject "$runtime" dev-run --version
grep -F 'mise run dsh-dev-sync' "$root/rejected.log" >/dev/null || fail 'the missing DEV build diagnostic suggested the wrong task'
publish
sync_dsh
[ -L "$current" ] || fail 'the first sync did not activate a build'
old=$(physical "$current")
[ "$("$launcher" --version)" = first ] || fail 'the launcher did not select the first build'
# An existing checkout must still start before the first managed build is available.
mkdir -p "$HOME/workspace"
checkout=$HOME/workspace/deepseek-harness-me
cp -RP "$old" "$checkout"
printf '"checkout"\n' > "$checkout/release/label.json"
[ "$(XDG_DATA_HOME="$root/fresh" "$launcher" --version)" = checkout ] || fail 'the fork checkout did not start'
# Testing an unpushed patch must not switch the installed build for other sessions.
[ "$(DSH_LOCAL_CHECKOUT="$checkout" "$launcher" --version)" = checkout ] || fail 'the explicit checkout did not override the installed build'
[ "$("$launcher" --version)" = first ] || fail 'the checkout override changed the default build'
reject env DSH_LOCAL_CHECKOUT="$root/not-built" "$launcher" --version
reject env DSH_LOCAL_CHECKOUT=. "$launcher" --version
set -- '' 'two words' '--' '*' 'line
break'
printf 'caller input' > "$root/input"
printf '%s\0' "$node_dir/bin/node" "$caller" "$PATH" 1 'caller input' "$@" > "$root/expected"
status=0; DSH_TELEMETRY_DISABLED=0 "$launcher" --inspect "$@" < "$root/input" > "$root/actual" || status=$?
[ "$status" = 37 ] || fail "the launcher returned $status instead of 37"
cmp "$root/expected" "$root/actual" || fail 'the launcher changed the interpreter, cwd, PATH, telemetry setting, standard input, or arguments'
sync_dsh
[ "$(physical "$current")" = "$old" ] && [ "$(builds)" = 1 ] || fail 'an unchanged revision was rebuilt'

# A gated build makes the period before activation observable without guessing how long pnpm takes.
session=; builder=; contender=
finish() {
    touch "$FIXTURE_STATE/build.go"
    for pid in "$session" "$builder" "$contender"; do
        [ -z "$pid" ] || { kill "$pid" 2>/dev/null || :; wait "$pid" 2>/dev/null || :; }
    done
}
trap finish 0
trap 'exit 1' HUP INT TERM
mkfifo "$FIXTURE_STATE/session.in"
"$launcher" --hold < "$FIXTURE_STATE/session.in" > "$root/session.out" 2> "$root/session.err" & session=$!
exec 6> "$FIXTURE_STATE/session.in"
await_file "$FIXTURE_STATE/session.ready" "$session" "$root/session.err"
[ "$(cat "$FIXTURE_STATE/session.ready")" = "$session" ] || fail 'the launcher did not hand its process ID to Node'
bsd_lock_busy "$old/.in-use"
under_shared_lock "$old/.in-use" true || fail 'the active session excluded another reader'
printf '"second"\n' > "$src/release/label.json"
publish
touch "$FIXTURE_STATE/block-build"
"$runtime" sync > "$root/builder.log" 2>&1 & builder=$!
await_file "$FIXTURE_STATE/build.ready" "$builder" "$root/builder.log"
[ "$("$launcher" --version)" = first ] || fail 'a launch observed the unfinished build'
bsd_lock_busy "$XDG_DATA_HOME/dsh/sync.lock"
reject under_shared_lock "$XDG_DATA_HOME/dsh/sync.lock" true
"$runtime" sync > "$root/contender.log" 2>&1 & contender=$!
touch "$FIXTURE_STATE/build.go"
wait "$builder" || { cat "$root/builder.log" >&2; fail 'the active sync failed'; }; builder=
wait "$contender" || { cat "$root/contender.log" >&2; fail 'the concurrent sync failed'; }; contender=
new=$(physical "$current")
[ "$new" != "$old" ] && [ "$("$launcher" --version)" = second ] || fail 'the second build was not activated'
# Moving a finished build could break launchers that embed their installation path.
printf '%s\n' "$old" "$new" > "$root/build-paths"
cmp "$root/build-paths" "$FIXTURE_STATE/builds" || fail 'the two revisions were not built once each at their final paths'
[ -d "$old" ] || fail 'sync pruned a build with a running session'
printf x >&6
exec 6>&-
wait "$session" || { cat "$root/session.err" >&2; fail 'the old session could not read its dependency after activation'; }; session=
[ "$(cat "$root/session.out")" = first ] || fail 'the old session loaded the wrong release'

# The BSD utility only takes exclusive locks. A separate reader also covers shared leases.
/usr/bin/lockf -kns -t 5 "$old/.in-use" "$runtime" sync
[ -d "$old" ] || fail 'pruning ignored the BSD lease'
under_shared_lock "$old/.in-use" "$runtime" sync
[ -d "$old" ] || fail 'pruning ignored the shared lease'
sync_dsh
[ ! -e "$old" ] || fail 'pruning kept the unused build after the last lock was released'

# Fail each stage separately: even a usable CLI is not enough if the build could not finish.
cp "$src/package.json" "$root/good-manifest"
jq '.dependencies.extra = "link:./release"' "$root/good-manifest" > "$src/package.json"
publish
reject sync_dsh
[ "$(builds)" = 2 ] || fail 'the build ran despite a stale lockfile'
[ "$(physical "$current")" = "$new" ] || fail 'a failed install changed the active build'
jq '.scripts.build += " && test -f missing-asset"' "$root/good-manifest" > "$src/package.json"
publish
reject sync_dsh
[ "$(builds)" = 3 ] && [ "$(physical "$current")" = "$new" ] || fail 'a failed build changed the active build'
cp "$root/good-manifest" "$src/package.json"
printf 'not JSON\n' > "$src/release/label.json"
publish
reject sync_dsh
[ "$(builds)" = 4 ] || fail 'the smoke test fixture did not finish building'
[ "$(physical "$current")" = "$new" ] && [ "$("$launcher" --version)" = second ] || fail 'a failed smoke check displaced the working build'
set -- "$XDG_DATA_HOME/dsh/builds"/*
[ "$#" = 1 ] && [ "$1" = "$new" ] || fail 'a failed sync left an unfinished build behind'

# A later valid revision must still activate without pruning anything outside the managed builds.
printf '"third"\n' > "$src/release/label.json"
publish
build_dir=$XDG_DATA_HOME/dsh/builds
mkdir "$build_dir/unmanaged" "$root/outside"
touch "$build_dir/unmanaged/personal" "$root/outside/.in-use"
ln -s "$root/outside" "$build_dir/external"
sync_dsh
[ "$("$launcher" --version)" = third ] || fail 'sync did not recover after a failed revision'
[ -f "$build_dir/unmanaged/personal" ] && [ -L "$build_dir/external" ] && [ -f "$root/outside/.in-use" ] || fail 'pruning changed an unmanaged build or a symlink target'

# Moving the link inside an existing directory would falsely report successful activation.
collision="$root/collision/dsh/current"
mkdir -p "$collision"
printf 'keep\n' > "$collision/personal"
reject env XDG_DATA_HOME="$root/collision" "$runtime" sync
set -- "$collision"/*
[ "$#" = 1 ] && [ "$1" = "$collision/personal" ] && [ "$(cat "$1")" = keep ] || fail 'sync wrote inside the existing directory'
mkdir -p "$root/file/dsh"
printf 'keep\n' > "$root/file/dsh/current"
reject env XDG_DATA_HOME="$root/file" "$runtime" sync
[ ! -L "$root/file/dsh/current" ] && [ "$(cat "$root/file/dsh/current")" = keep ] || fail 'sync replaced the existing file'

# A checkout installed inside a sandbox can use its own store rather than pnpm's default.
dev_home=$root/dev-home
checkout=$dev_home/workspace/deepseek-harness-me
git clone --quiet --branch shiguredo "file://$remote" "$checkout"
tools pnpm --dir "$checkout" install --frozen-lockfile --store-dir "$checkout/.pnpm-store"

# Editing the checkout twice without changing HEAD must produce two distinct DEV builds.
# A provider probe only launches the compiled CLI; it must never put build output on ACP stdout.
active=$(physical "$current")
for label in local-patch revised-patch; do
    printf "console.log('%s');\n" "$label" > "$checkout/cli.cjs"
    HOME="$dev_home" "$runtime" dev-sync
    [ "$(HOME="$dev_home" "$runtime" dev-run --version)" = "$label" ] || fail 'DEV did not launch the latest local change'
done
printf 'exit 23\n' >> "$checkout/build.sh"
reject env HOME="$dev_home" "$runtime" dev-sync
[ "$(physical "$current")" = "$active" ] && [ "$("$launcher" --version)" = third ] || fail 'a DEV build changed the normal profile'
printf '%s\n' 'PASS: DSH runtime integration tests'
