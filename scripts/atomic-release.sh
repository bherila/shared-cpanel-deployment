#!/usr/bin/env bash
# Manage one application's versioned releases on the host (a cPanel account or a plain Linux account).
#
# Usage:
#   atomic-release.sh begin <app> <release> <commit> <lock-seconds> <retain> <failure-policy> <initial-live-commit> [stable-directory|release-symlink] <path>...
#   atomic-release.sh capacity <app> <release> <required-kib>
#   atomic-release.sh quiesce <app> <release> <php> [memory-limit] [cron-gate]
#   atomic-release.sh prepare <app> <release> <php>
#   atomic-release.sh preflight <app> <release> <webroot-name>
#   atomic-release.sh risk <app> <release> <php>
#   atomic-release.sh activate <app> <release> <php>
#   atomic-release.sh refresh-caches <app> <release> <php> <memory-limit> <artisan-command>...
#   atomic-release.sh serve <app> <release> <php>
#   atomic-release.sh commit <app> <release> <php>
#   atomic-release.sh finalize <app> <release> <php>
#
# The stable ~/app path is never changed to a candidate until every candidate
# command has passed. State is kept outside releases so an always() finalizer
# can recover and report the actual selected code after any failed phase.
set -euo pipefail

if [ "$#" -lt 3 ]; then
    echo "usage: atomic-release.sh <command> <app> <release> [...]" >&2
    exit 2
fi

command=$1
app_name=$2
release_id=$3
shift 3

plain_name() {
    case $1 in
        '' | . | .. | .* | *[!A-Za-z0-9._-]*) return 1 ;;
    esac
}

plain_name "$app_name" || {
    echo "::error::The application name must be a plain, non-hidden account-home name." >&2
    exit 2
}
plain_name "$release_id" || {
    echo "::error::The release id must contain only letters, numbers, dot, underscore and hyphen." >&2
    exit 2
}

case $app_name in
    public_html | www | web | mail | etc | logs | tmp | ssl | cache | bin | lib | perl5 | access-logs | lscache | backups)
        echo "::error::The application name belongs to cPanel or is a webroot." >&2
        exit 2 ;;
esac

control="$HOME/.deployments/$app_name"
releases="$control/releases"
shared="$control/shared"
state_root="$control/state"
recovery_root="$control/recovery"
transaction="$state_root/$release_id"
lock="$control/deploy.lock"
stable="$HOME/$app_name"
candidate="$releases/$release_id"

read_value() {
    local name=$1
    [ -f "$transaction/$name" ] || return 1
    IFS= read -r REPLY <"$transaction/$name"
}

write_value() {
    local name=$1 value=$2 temporary
    temporary=$(mktemp "$transaction/.${name}.XXXXXX")
    printf '%s\n' "$value" >"$temporary"
    mv -f "$temporary" "$transaction/$name"
}

require_owner() {
    if [ ! -d "$transaction" ] || [ ! -f "$lock/owner" ] || [ "$(cat "$lock/owner")" != "$release_id" ]; then
        echo "::error::Release '$release_id' does not own the deployment transaction for $app_name." >&2
        exit 1
    fi
}

validate_persistent_path() {
    local path=$1
    case $path in
        '' | . | .. | /* | */ | *//* | .* | */.* | *..* | *[!A-Za-z0-9._/-]*) return 1 ;;
    esac
    case $path in
        artisan | composer.json | composer.lock | package.json | package-lock.json | yarn.lock | pnpm-lock.yaml | vite.config.* | webpack.mix.js | phpunit.xml | phpunit.xml.dist | \
        app | app/* | bootstrap | bootstrap/* | config | config/* | routes | routes/* | resources | resources/* | vendor | vendor/* | \
        public | public/index.php | public/.htaccess | public/build | public/build/* | \
        database | database/migrations | database/migrations/* | database/seeders | database/seeders/* | database/factories | database/factories/* | \
        *.sqlite | *.sqlite-journal | *.sqlite-wal | *.sqlite-shm)
            return 1 ;;
    esac
}

ensure_real_dir() {
    local path=$1 mode=${2:-700}
    if [ -L "$path" ] || { [ -e "$path" ] && [ ! -d "$path" ]; }; then
        echo "::error::Control path '$path' must be a real directory, never a symlink." >&2
        return 1
    fi
    if [ ! -d "$path" ]; then
        install -d -m "$mode" "$path"
    fi
    if [ ! -d "$path" ] || [ -L "$path" ]; then
        echo "::error::Could not establish real directory '$path'." >&2
        return 1
    fi
}

# Refuse symlink or non-directory ancestors before any persistent-path mutation.
# The leaf itself may be a file, directory, symlink, or absent and is checked by
# the caller. Missing ancestors are created only after the existing prefix has
# been proven safe.
ensure_safe_ancestors() {
    local root=$1 relative=$2 create=${3:-false} current part parent
    current=$root
    if [ ! -d "$root" ] || [ -L "$root" ]; then
        echo "::error::Persistent root '$root' is not a real directory." >&2
        return 1
    fi
    parent=${relative%/*}
    [ "$parent" != "$relative" ] || return 0
    IFS=/ read -r -a parts <<<"$parent"
    for part in "${parts[@]}"; do
        current="$current/$part"
        if [ -L "$current" ] || { [ -e "$current" ] && [ ! -d "$current" ]; }; then
            echo "::error::Persistent path '$relative' traverses unsafe ancestor '$current'." >&2
            return 1
        fi
        if [ ! -d "$current" ]; then
            [ "$create" = true ] || return 0
            install -d -m 700 "$current"
        fi
    done
}

assert_no_overlaps() {
    local paths=() path seen
    while IFS= read -r path || [ -n "$path" ]; do
        [ -n "$path" ] || continue
        validate_persistent_path "$path" || {
            echo "::error::Persistent path '$path' is unsafe or is release code rather than runtime data." >&2
            exit 2
        }
        for seen in "${paths[@]+"${paths[@]}"}"; do
            case "$path/" in "$seen/"*) echo "::error::Persistent paths '$seen' and '$path' overlap." >&2; exit 2 ;; esac
            case "$seen/" in "$path/"*) echo "::error::Persistent paths '$path' and '$seen' overlap." >&2; exit 2 ;; esac
        done
        paths+=("$path")
    done
}

selected_target() {
    if [ -L "$stable" ]; then
        readlink "$stable"
    elif [ -d "$stable" ] && [ -f "$stable/artisan" ]; then
        if [ -f "$stable/.deploy-release" ]; then printf '%s\n' stable; else printf '%s\n' legacy; fi
    elif [ ! -e "$stable" ]; then
        printf '%s\n' none
    else
        printf '%s\n' invalid
    fi
}

transaction_layout() {
    if [ -f "$transaction/layout" ]; then
        IFS= read -r REPLY <"$transaction/layout"
    else
        # Transactions created by v2.0.x predate the layout marker.
        REPLY='release-symlink'
    fi
    case $REPLY in stable-directory | release-symlink) ;; *) return 1 ;; esac
}

root_for_target() {
    case $1 in
        legacy | stable) printf '%s\n' "$stable" ;;
        none | invalid) return 1 ;;
        *) validate_release_target "$1" || return 1; printf '%s\n' "$HOME/$1" ;;
    esac
}

metadata_value() {
    local root=$1 key=$2
    [ -f "$root/.deploy-release" ] || return 1
    sed -n "s/^${key}=//p" "$root/.deploy-release" | head -1
}

prove_previous_identity() {
    local target=$1 expected_release expected_commit
    [ "$target" = stable ] || return 0
    read_value previous_release || return 1; expected_release=$REPLY
    read_value previous_commit || return 1; expected_commit=$REPLY
    [ "$(selected_target)" = stable ] || return 1
    [ "$(metadata_value "$stable" release || true)" = "$expected_release" ] || return 1
    [ "$(metadata_value "$stable" commit || true)" = "$expected_commit" ]
}

selected_candidate_root() {
    local layout expected_commit target
    transaction_layout || return 1; layout=$REPLY
    read_value commit || return 1; expected_commit=$REPLY
    target=$(selected_target)
    if [ "$layout" = stable-directory ]; then
        [ "$target" = stable ] || return 1
        [ "$(metadata_value "$stable" release || true)" = "$release_id" ] || return 1
        [ "$(metadata_value "$stable" commit || true)" = "$expected_commit" ] || return 1
        printf '%s\n' "$stable"
    else
        [ "$target" = ".deployments/$app_name/releases/$release_id" ] || return 1
        [ "$(metadata_value "$candidate" release || true)" = "$release_id" ] || return 1
        [ "$(metadata_value "$candidate" commit || true)" = "$expected_commit" ] || return 1
        printf '%s\n' "$candidate"
    fi
}

validate_release_target() {
    local target=$1 release
    case $target in
        ".deployments/$app_name/releases/"*) ;;
        *) return 1 ;;
    esac
    release=${target##*/}
    plain_name "$release" || return 1
    [ "$target" = ".deployments/$app_name/releases/$release" ] || return 1
    [ -d "$HOME/$target" ] && [ ! -L "$HOME/$target" ] && [ -f "$HOME/$target/artisan" ]
}

validate_release_target_name() {
    local target=$1 release
    case $target in
        ".deployments/$app_name/releases/"*) ;;
        *) return 1 ;;
    esac
    release=${target##*/}
    plain_name "$release" || return 1
    [ "$target" = ".deployments/$app_name/releases/$release" ]
}

validate_memory_limit() {
    local memory=${1:-}
    if [ -n "$memory" ] && [ "$memory" != -1 ] && [[ ! $memory =~ ^[1-9][0-9]*[KMGkmg]$ ]]; then
        echo "::error::Invalid atomic PHP memory limit '$memory'." >&2
        return 2
    fi
}

run_php() {
    local php=$1 memory=$2
    shift 2
    if [ -n "$memory" ]; then "$php" -d "memory_limit=$memory" "$@"; else "$php" "$@"; fi
}

artisan_mode() {
    local php=$1 root=$2 mode=$3 memory=${4:-}
    [ -x "$php" ] || { echo "::error::PHP binary '$php' is not executable." >&2; return 1; }
    [ -f "$root/artisan" ] || { echo "::error::$root has no artisan file." >&2; return 1; }
    validate_memory_limit "$memory" || return
    (cd "$root" && run_php "$php" "$memory" artisan "$mode" --no-ansi)
}

write_release_metadata() {
    local root=$1 release=$2 commit=$3 existing_release existing_commit temporary
    if [ -f "$root/.deploy-release" ]; then
        existing_release=$(sed -n 's/^release=//p' "$root/.deploy-release" | head -1)
        existing_commit=$(sed -n 's/^commit=//p' "$root/.deploy-release" | head -1)
        if [ "$existing_release" != "$release" ] || [ "$existing_commit" != "$commit" ]; then
            echo "::error::Release metadata in '$root' does not match the recovery transaction." >&2
            return 1
        fi
        return 0
    fi
    temporary=$(mktemp "$root/.deploy-release.XXXXXX")
    printf 'release=%s\ncommit=%s\ncreated_at=%s\n' "$release" "$commit" "$(date -u +%FT%TZ)" >"$temporary"
    chmod 644 "$temporary"
    mv -f "$temporary" "$root/.deploy-release"
}

maintenance_state() {
    local php=$1 root=$2 memory=${3:-}
    [ -x "$php" ] || { echo "::error::PHP binary '$php' is not executable." >&2; return 2; }
    if [ ! -f "$root/vendor/autoload.php" ] || [ ! -f "$root/bootstrap/app.php" ]; then
        echo "::error::Cannot bootstrap Laravel to determine maintenance state in '$root'." >&2
        return 2
    fi
    validate_memory_limit "$memory" || return
    # This is PHP source, not shell interpolation.
    # shellcheck disable=SC2016
    (cd "$root" && run_php "$php" "$memory" -r '
        require "vendor/autoload.php";
        $app = require "bootstrap/app.php";
        $app->make(Illuminate\Contracts\Console\Kernel::class)->bootstrap();
        exit($app->isDownForMaintenance() ? 0 : 1);
    ')
}

require_maintenance() {
    local php=$1 root=$2 memory=${3:-} status=0
    maintenance_state "$php" "$root" "$memory" || status=$?
    if [ "$status" -eq 0 ]; then return 0; fi
    if [ "$status" -eq 1 ]; then
        echo "::error::Laravel did not report maintenance mode for '$root'." >&2
    else
        echo "::error::Laravel maintenance state could not be determined for '$root'." >&2
    fi
    return 1
}

require_serving() {
    local php=$1 root=$2 memory=${3:-} status=0
    maintenance_state "$php" "$root" "$memory" || status=$?
    if [ "$status" -eq 1 ]; then return 0; fi
    if [ "$status" -eq 0 ]; then
        echo "::error::Laravel still reports maintenance mode for '$root'." >&2
    else
        echo "::error::Laravel serving state could not be determined for '$root'." >&2
    fi
    return 1
}

quiesce_rollback_candidate() {
    local php=$1 root=$2 memory=$3 previous=$4 prior_root expected_release expected_commit
    if artisan_mode "$php" "$root" down "$memory" && require_maintenance "$php" "$root" "$memory"; then
        return 0
    fi
    # A failed candidate's autoloader or cache may be precisely what needs restoring.
    # Fall back only to the exact retained prior code and its shared file maintenance.
    validate_release_target "$previous" || return 1
    prior_root="$HOME/$previous"
    read_value previous_release || return 1; expected_release=$REPLY
    read_value previous_commit || return 1; expected_commit=$REPLY
    [ "$(metadata_value "$prior_root" release || true)" = "$expected_release" ] || return 1
    [ "$(metadata_value "$prior_root" commit || true)" = "$expected_commit" ] || return 1
    [ "$(readlink -f "$root/storage")" = "$shared/storage" ] || return 1
    [ "$(readlink -f "$prior_root/storage")" = "$shared/storage" ] || return 1
    # shellcheck disable=SC2016
    (cd "$prior_root" && run_php "$php" "$memory" -r '
        require "vendor/autoload.php";
        $app = require "bootstrap/app.php";
        $app->make(Illuminate\Contracts\Console\Kernel::class)->bootstrap();
        exit($app["config"]->get("app.maintenance.driver", "file") === "file" ? 0 : 2);
    ') || return 1
    artisan_mode "$php" "$prior_root" down "$memory" || return 1
    require_maintenance "$php" "$prior_root" "$memory" || return 1
    # Standard Laravel entrypoints read this before loading the candidate autoloader.
    # Keep the shim until the restored prior release's `up` removes it.
    printf '%s\n' '<?php http_response_code(503); header("Retry-After: 30"); echo "Restoring the previous release."; exit;' \
        > "$shared/storage/framework/maintenance.php"
}

switch_stable() {
    local target=$1 temporary="$HOME/.${app_name}.next-$release_id"
    validate_release_target "$target" || {
        echo "::error::Refusing to select invalid release target '$target'." >&2
        return 1
    }
    if [ -e "$temporary" ] || [ -L "$temporary" ]; then
        echo "::error::Temporary activation path '$temporary' already exists." >&2
        return 1
    fi
    ln -s "$target" "$temporary"
    if [ -L "$stable" ]; then
        mv -Tf "$temporary" "$stable"
    elif [ ! -e "$stable" ]; then
        mv -T "$temporary" "$stable"
    else
        rm -f "$temporary"
        echo "::error::Stable path is not a symlink during activation." >&2
        return 1
    fi
}

switch_real_directory() {
    local prior_release prior_target previous current
    read_value previous_target; previous=$REPLY
    current=$(selected_target)
    [ "$current" = "$previous" ] || {
        echo "::error::Stable selection changed before real-directory activation." >&2
        return 1
    }
    if [ "$previous" != none ]; then
        [ "$previous" = stable ] || {
            echo "::error::Real-directory activation requires the selected release to be migrated first." >&2
            return 1
        }
        prior_release=$(metadata_value "$stable" release || true)
        plain_name "$prior_release" || { echo "::error::Selected real directory has invalid release metadata." >&2; return 1; }
        [ "$prior_release" != "$release_id" ] || { echo "::error::Candidate and prior release ids collide." >&2; return 1; }
        prior_target=".deployments/$app_name/releases/$prior_release"
        if [ -e "$HOME/$prior_target" ] || [ -L "$HOME/$prior_target" ]; then
            # A manually recovered v2.0 deployment may have copied the exact
            # selected release back to a real stable directory while retaining
            # the managed release as recovery evidence. Preserve both; never
            # overwrite or delete the operator-retained copy.
            prior_target=".deployments/$app_name/releases/retained-${prior_release}-${release_id}"
        fi
        if [ -e "$HOME/$prior_target" ] || [ -L "$HOME/$prior_target" ]; then
            echo "::error::Transaction-specific retained prior-release path '$prior_target' already exists." >&2
            return 1
        fi
        write_value activation_previous_release "$prior_release"
        write_value activation_previous_target "$prior_target"
        write_value phase activating_before_prior_rename
        mv -T "$stable" "$HOME/$prior_target"
        if [ -e "$stable" ] || [ -L "$stable" ]; then
            echo "::error::Stable path still exists after retaining prior code." >&2
            return 1
        fi
        [ "$(metadata_value "$HOME/$prior_target" release || true)" = "$prior_release" ] || { echo "::error::Retained prior release identity could not be proved." >&2; return 1; }
        write_value previous_target "$prior_target"
        write_value phase activating_after_prior_rename
    else
        write_value activation_previous_target none
        write_value phase activating_after_prior_rename
    fi
    mv -T "$candidate" "$stable"
    selected_candidate_root >/dev/null || { echo "::error::Candidate identity could not be proved after activation." >&2; return 1; }
    write_value phase activating_after_candidate_rename
}

with_cron_lock() {
    local callback=$1
    if ! command -v crontab >/dev/null 2>&1 || ! command -v flock >/dev/null 2>&1; then
        echo "::error::Atomic migration safety requires crontab and flock on the host." >&2
        return 1
    fi
    exec 9>"$HOME/.crontab-deploy.lock"
    flock -w 120 9 || { echo "::error::Could not acquire the shared crontab lock." >&2; return 1; }
    "$callback"
}

read_crontab() {
    local destination=$1 error_file=$2
    if crontab -l >"$destination" 2>"$error_file"; then
        return 0
    fi
    if grep -qi 'no crontab for' "$error_file"; then
        : >"$destination"
        return 0
    fi
    cat "$error_file" >&2
    return 1
}

filter_app_cron() {
    local source=$1 kept=$2 owned=$3
    awk \
        -v quoted_literal='cd "$HOME/'"$app_name"'"' \
        -v bare_literal='cd $HOME/'"$app_name" \
        -v quoted_expanded="cd \"$HOME/$app_name\"" \
        -v bare_expanded="cd $HOME/$app_name" \
        -v owned="$owned" \
        'BEGIN { ORS="\n" }
         function shell_boundary(character) {
             return character == "" || character ~ /[[:space:];&|()<>]/
         }
         function contains_cd(line, token, offset, relative, start, before, after) {
             offset = 1
             while ((relative = index(substr(line, offset), token)) != 0) {
                 start = offset + relative - 1
                 before = start == 1 ? "" : substr(line, start - 1, 1)
                 after = substr(line, start + length(token), 1)
                 if (shell_boundary(before) && shell_boundary(after)) return 1
                 offset = start + 1
             }
             return 0
         }
         {
             belongs = contains_cd($0, quoted_literal) || contains_cd($0, bare_literal) ||
                 contains_cd($0, quoted_expanded) || contains_cd($0, bare_expanded)
             if (belongs) print > owned; else print > "/dev/stdout"
         }' "$source" >"$kept"
    [ -f "$owned" ] || : >"$owned"
}

# A host whose own cron wrappers run the application only while a marker file
# exists is paused by removing that marker, exactly as owned crontab lines are
# removed: the original is kept in the transaction and put back on restore. A
# marker that was absent is never created.
validate_cron_gate() {
    local gate=$1 part rest
    [[ $gate =~ ^[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*$ ]] || return 1
    rest=$gate
    while [ -n "$rest" ]; do
        part=${rest%%/*}
        case $part in . | ..) return 1 ;; esac
        [ "$part" != "$rest" ] || break
        rest=${rest#*/}
    done
    case $gate in "$app_name" | "$app_name"/* | .deployments | .deployments/*) return 1 ;; esac
}

pause_cron_gate() {
    local gate path
    read_value cron_gate || return 0
    gate=$REPLY
    validate_cron_gate "$gate" || { echo "::error::Recorded cron gate '$gate' is invalid." >&2; return 1; }
    path="$HOME/$gate"
    if [ -L "$path" ] || { [ -e "$path" ] && [ ! -f "$path" ]; }; then
        echo "::error::Cron gate ~/$gate must be a regular file, never a symlink." >&2
        return 1
    fi
    # The restore refuses a marker in a missing or symlinked directory, so removal must too:
    # a marker that could not be put back is never taken away.
    if [ -f "$path" ] && { [ ! -d "${path%/*}" ] || [ -L "${path%/*}" ]; }; then
        echo "::error::The directory of cron gate ~/$gate is missing or a symlink; not removing it." >&2
        return 1
    fi
    if [ -f "$path" ] && [ "$(cat "$transaction/cron_gate_state" 2>/dev/null || true)" != present ]; then
        # The original is the only copy of the operator's marker: never remove it unless the
        # backup was written and reads back identical.
        if ! cp -p -- "$path" "$transaction/cron-gate-original" || ! cmp -s -- "$path" "$transaction/cron-gate-original"; then
            rm -f -- "$transaction/cron-gate-original"
            echo "::error::Could not back up cron gate ~/$gate; leaving it in place." >&2
            return 1
        fi
        write_value cron_gate_state present
    fi
    [ -f "$transaction/cron_gate_state" ] || write_value cron_gate_state absent
    rm -f -- "$path"
    if [ -e "$path" ] || [ -L "$path" ]; then
        echo "::error::Could not remove cron gate ~/$gate." >&2
        return 1
    fi
}

restore_cron_gate() {
    local gate path parent temporary
    read_value cron_gate || return 0
    gate=$REPLY
    [ "$(cat "$transaction/cron_gate_state" 2>/dev/null || true)" = present ] || return 0
    validate_cron_gate "$gate" || { echo "::error::Recorded cron gate '$gate' is invalid." >&2; return 1; }
    path="$HOME/$gate"
    if [ -L "$path" ] || { [ -e "$path" ] && [ ! -f "$path" ]; }; then
        echo "::error::Cron gate ~/$gate must be a regular file, never a symlink." >&2
        return 1
    fi
    if [ -f "$path" ] && cmp -s -- "$transaction/cron-gate-original" "$path"; then return 0; fi
    parent=${path%/*}
    if [ ! -d "$parent" ] || [ -L "$parent" ]; then
        echo "::error::The directory of cron gate ~/$gate is missing or a symlink; not restoring it." >&2
        return 1
    fi
    temporary=$(mktemp "$parent/.cron-gate.XXXXXX")
    cp -p -- "$transaction/cron-gate-original" "$temporary"
    mv -f -- "$temporary" "$path"
}

pause_cron_impl() {
    local work current kept owned error_file
    work=$(mktemp -d)
    current="$work/current"; kept="$work/kept"; owned="$work/owned"; error_file="$work/error"
    read_crontab "$current" "$error_file" || { rm -rf "$work"; return 1; }
    filter_app_cron "$current" "$kept" "$owned"
    if [ ! -f "$transaction/cron-owned" ]; then
        cp "$owned" "$transaction/cron-owned"
    fi
    if ! cmp -s "$current" "$kept"; then
        crontab "$kept"
        crontab -l | cmp -s - "$kept" || { rm -rf "$work"; echo "::error::Paused crontab did not read back exactly." >&2; return 1; }
    fi
    rm -rf "$work"
    pause_cron_gate || return 1
    write_value cron_paused true
}

pause_cron() {
    with_cron_lock pause_cron_impl
}

restore_cron_impl() {
    local work current kept ignored error_file next
    [ -f "$transaction/cron-owned" ] || return 0
    work=$(mktemp -d)
    current="$work/current"; kept="$work/kept"; ignored="$work/ignored"; error_file="$work/error"; next="$work/next"
    read_crontab "$current" "$error_file" || { rm -rf "$work"; return 1; }
    filter_app_cron "$current" "$kept" "$ignored"
    cat "$kept" "$transaction/cron-owned" >"$next"
    if ! cmp -s "$current" "$next"; then
        crontab "$next"
        crontab -l | cmp -s - "$next" || { rm -rf "$work"; echo "::error::Restored crontab did not read back exactly." >&2; return 1; }
    fi
    rm -rf "$work"
    restore_cron_gate || return 1
    write_value cron_paused false
}

restore_cron() {
    with_cron_lock restore_cron_impl
}

nearest_real_parent() {
    local path=$1
    while [ ! -e "$path" ] && [ ! -L "$path" ]; do path=${path%/*}; done
    if [ ! -d "$path" ] || [ -L "$path" ]; then
        echo "::error::Nearest existing parent '$path' is not a real directory." >&2
        return 1
    fi
    printf '%s\n' "$path"
}

report_status() {
    local php=${1:-} memory=${2:-} target live_root release commit state maintenance_status=0
    target=$(selected_target)
    case $target in
        none) release=none; commit=none; state=absent ;;
        invalid) release=invalid; commit=unknown; state=unavailable ;;
        legacy | stable)
            release=$target; commit=unknown
            if [ -f "$stable/.deploy-release" ]; then
                release=$(metadata_value "$stable" release || true)
                [ -n "$release" ] || release=invalid
                commit=$(sed -n 's/^commit=//p' "$stable/.deploy-release" | head -1)
                [ -n "$commit" ] || commit=unknown
            elif [ -f "$transaction/initial_live_commit" ]; then
                commit=$(head -1 "$transaction/initial_live_commit")
                [ -n "$commit" ] || commit=unknown
            elif [ -f "$control/legacy-live-commit" ] && [ ! -L "$control/legacy-live-commit" ]; then
                commit=$(head -1 "$control/legacy-live-commit")
                [ -n "$commit" ] || commit=unknown
            fi
            if [ -n "$php" ]; then
                maintenance_state "$php" "$stable" "$memory" || maintenance_status=$?
                case $maintenance_status in 0) state=maintenance ;; 1) state=serving ;; *) state=unavailable ;; esac
            elif [ -f "$stable/storage/framework/down" ]; then state=maintenance; else state=serving; fi ;;
        *)
            if validate_release_target "$target"; then
                live_root="$HOME/$target"
                release=${target##*/}
                commit=unknown
                if [ -f "$live_root/.deploy-release" ]; then
                    commit=$(sed -n 's/^commit=//p' "$live_root/.deploy-release" | head -1)
                    [ -n "$commit" ] || commit=unknown
                fi
                if [ -n "$php" ]; then
                    maintenance_state "$php" "$live_root" "$memory" || maintenance_status=$?
                    case $maintenance_status in 0) state=maintenance ;; 1) state=serving ;; *) state=unavailable ;; esac
                elif [ -f "$live_root/storage/framework/down" ]; then state=maintenance; else state=serving; fi
            else
                release=invalid; commit=unknown; state=unavailable
            fi ;;
    esac
    printf 'live_release=%s\nlive_commit=%s\nlive_state=%s\n' "$release" "$commit" "$state"
    echo "Selected release: $release ($commit); state: $state."
    [ "$state" != unavailable ]
}

preflight() {
    [ "$#" -eq 1 ] || { echo "usage: ... preflight <app> <release> <webroot-name-or-empty>" >&2; exit 2; }
    local webroot=$1 selected selected_root stable_device release_device path source shared_path shared_state type available source_device destination_parent destination_device source_real destination_real inventory layout
    require_owner
    transaction_layout || { echo "::error::Transaction has an invalid atomic layout." >&2; exit 1; }
    layout=$REPLY
    if [ ! -d "$candidate" ] || [ -L "$candidate" ] || [ ! -f "$candidate/artisan" ]; then
        echo "::error::Candidate release is not a real Laravel directory after upload." >&2
        exit 1
    fi
    selected=$(selected_target)
    prove_previous_identity "$selected" || { echo "::error::Managed real-directory identity changed after begin." >&2; exit 1; }
    echo "Preflight stable selection: $selected"
    if [ "$selected" = legacy ] || { [ "$layout" = stable-directory ] && [ "$selected" != stable ] && [ "$selected" != none ]; }; then
        echo 'conversion_required=true'
    else
        echo 'conversion_required=false'
    fi
    if [ "$selected" = none ]; then echo 'existing_release=false'; else echo 'existing_release=true'; fi
    if [ "$selected" != none ] && [ "$selected" != invalid ]; then
        if [ "$selected" = legacy ] || [ "$selected" = stable ]; then
            echo "Preflight stable path: real legacy directory $stable"
        else
            echo "Preflight stable path: $stable -> $selected (resolved $(readlink -f "$stable"))"
        fi
    fi
    [ "$selected" != invalid ] || { echo "::error::Stable application path has an unsupported type." >&2; exit 1; }
    if [ "$selected" = legacy ] && { [ -e "$stable/.deploy-release" ] || [ -L "$stable/.deploy-release" ]; }; then
        echo "::error::Legacy application contains reserved .deploy-release metadata; resolve it before atomic conversion." >&2
        exit 1
    fi
    case $selected in legacy | stable) selected_root=$stable ;; none) selected_root= ;; *) selected_root="$HOME/$selected" ;; esac

    stable_device=$(stat -c %d "$HOME")
    release_device=$(stat -c %d "$candidate")
    [ "$stable_device" = "$release_device" ] || {
        echo "::error::Stable and release paths are on different filesystems; atomic rename is unavailable." >&2
        exit 1
    }
    echo "Preflight filesystem device: $release_device (stable and releases match)."

    inventory=$(mktemp "$transaction/.persistent-original.XXXXXX")
    trap 'rm -f "$inventory"' RETURN
    while IFS= read -r path || [ -n "$path" ]; do
        [ -n "$path" ] || continue
        if [ -n "$selected_root" ]; then source="$selected_root/$path"; else source="$stable/$path"; fi
        shared_path=$shared/$path
        ensure_safe_ancestors "$shared" "$path" false
        if [ -n "$selected_root" ]; then ensure_safe_ancestors "$selected_root" "$path" false; fi
        ensure_safe_ancestors "$candidate" "$path" false
        if [ -L "$source" ]; then type="symlink -> $(readlink "$source") (resolved $(readlink -f "$source"))"
        elif [ -d "$source" ]; then type=directory
        elif [ -f "$source" ]; then type='file'
        elif [ -e "$source" ]; then type=other
        else type=absent
        fi
        if [ -e "$shared_path" ] || [ -L "$shared_path" ]; then shared_state=present; else shared_state=absent; fi
        echo "Preflight persistent path $path: live=$type; shared=$shared_state."
        if [ "$type" = absent ]; then printf '%s\tabsent\n' "$path" >>"$inventory"; else printf '%s\tpresent\n' "$path" >>"$inventory"; fi
        [ "$type" != other ] || { echo "::error::Persistent path '$path' has an unsupported live type." >&2; exit 1; }
        [ ! -L "$shared_path" ] || { echo "::error::Managed shared path '$shared_path' must never be a symlink." >&2; exit 1; }
        if [ -L "$source" ]; then
            source_real=$(readlink -f "$source" || true)
            destination_real=$(readlink -f "$shared_path" || true)
            if [ -z "$source_real" ] || [ -z "$destination_real" ] || [ "$source_real" != "$destination_real" ]; then
                echo "::error::Live persistent symlink '$source' is dangling or does not resolve to '$shared_path'." >&2
                exit 1
            fi
        elif [ -e "$source" ]; then
            if [ -e "$shared_path" ] || [ -L "$shared_path" ]; then
                echo "::error::Both live '$source' and managed '$shared_path' exist; refusing to choose or delete either copy." >&2
                exit 1
            fi
            destination_parent=$(nearest_real_parent "${shared_path%/*}")
            source_device=$(stat -c %d "$source")
            destination_device=$(stat -c %d "$destination_parent")
            [ "$source_device" = "$destination_device" ] || {
                echo "::error::Persistent '$path' and its managed destination are on different filesystems; explicit migration is required." >&2
                exit 1
            }
        fi
    done <"$transaction/persistent-paths"

    if [ -n "$webroot" ]; then
        plain_name "$webroot" || { echo "::error::webroot-symlink must be a plain account-home name." >&2; exit 2; }
        [ "$webroot" != "$app_name" ] || {
            echo "::error::webroot-symlink must not equal deploy-dir; that would replace the stable release link." >&2
            exit 2
        }
        if [ -L "$HOME/$webroot" ]; then
            echo "Preflight webroot: ~/$webroot -> $(readlink "$HOME/$webroot") (resolved $(readlink -f "$HOME/$webroot"))."
        elif [ -e "$HOME/$webroot" ]; then
            echo "::error::~/$webroot is a real path and cannot be managed as a webroot symlink." >&2
            exit 1
        else
            echo "Preflight webroot: ~/$webroot is absent and will be created after activation."
        fi
    fi

    available=$(df -Pk "$HOME" | awk 'NR == 2 { print $4 }')
    echo "Preflight disk: candidate=$(du -sk "$candidate" | awk '{print $1}') KiB; account filesystem available=${available:-unknown} KiB."
    if command -v quota >/dev/null 2>&1; then
        quota -s 2>/dev/null | sed -n '1,4p' | sed 's/^/Preflight quota: /' || true
    fi
    mv -f "$inventory" "$transaction/persistent-original"
    trap - RETURN
    write_value phase preflight
}

capacity() {
    [ "$#" -eq 1 ] || { echo "usage: ... capacity <app> <release> <required-kib>" >&2; exit 2; }
    local required=$1 available reserve=262144 needed quota_line quota_remaining
    require_owner
    [[ $required =~ ^[1-9][0-9]*$ ]] || { echo "::error::Required candidate size must be positive KiB." >&2; exit 2; }
    available=$(df -Pk "$control" | awk 'NR == 2 { print $4 }')
    [[ $available =~ ^[0-9]+$ ]] || { echo "::error::Could not determine remote free disk space." >&2; exit 1; }
    needed=$((required * 2 + reserve))
    echo "Pre-upload capacity: local candidate=${required} KiB; remote available=${available} KiB; required with staging reserve=${needed} KiB."
    [ "$available" -ge "$needed" ] || {
        echo "::error::Insufficient remote disk headroom for upload and safe staging." >&2
        exit 1
    }
    if command -v quota >/dev/null 2>&1; then
        quota_line=$(quota -w 2>/dev/null | awk '$2 ~ /^[0-9]+$/ && $3 ~ /^[0-9]+$/ && $4 ~ /^[0-9]+$/ { limit=($4>0?$4:$3); if (limit>0) { print limit-$2; exit } }' || true)
        if [[ $quota_line =~ ^-?[0-9]+$ ]]; then
            quota_remaining=$quota_line
            echo "Pre-upload quota remaining: ${quota_remaining} KiB."
            [ "$quota_remaining" -ge "$needed" ] || { echo "::error::Account quota has insufficient headroom." >&2; exit 1; }
        else
            echo "Pre-upload quota: installed but no reliable numeric account limit was reported."
        fi
    else
        echo "Pre-upload quota: quota command unavailable; filesystem gate enforced."
    fi
    write_value phase capacity_checked
}

# Initialization has not touched application runtime data. If any write fails,
# release only the directories created by this invocation. Inode identities
# distinguish replacement owners even when an operator reuses the release id.
begin_directory_matches() {
    local path=$1 identity=$2
    [ -n "$identity" ] && [ -d "$path" ] && [ ! -L "$path" ] \
        && [ "$(stat -c '%d:%i' -- "$path")" = "$identity" ]
}

begin_ancestors_match() {
    begin_directory_matches "$HOME/.deployments" "$begin_root_identity" \
        && begin_directory_matches "$control" "$begin_control_identity" \
        && begin_directory_matches "$releases" "$begin_releases_identity" \
        && begin_directory_matches "$state_root" "$begin_state_identity"
}

begin_lock_matches() (
    begin_ancestors_match || exit 1
    cd -P -- "$lock" || exit 1
    begin_directory_matches . "$begin_lock_identity" \
        && [ -f ./owner ] && [ ! -L ./owner ] \
        && printf '%s\n' "$release_id" | cmp -s -- ./owner - || exit 1
    begin_ancestors_match && begin_directory_matches "$lock" "$begin_lock_identity"
)

# Initial metadata uses exclusive creation while cwd holds its private inode.
# Later phases retain the ordinary overwrite API in write_value.
begin_write_value() {
    local name=$1 temporary leaf descriptor identity
    shift
    temporary=$(mktemp -u "$begin_metadata_root/.${name}.XXXXXX")
    leaf=${temporary##*/}
    set -C
    exec {descriptor}>"./$leaf"
    set +C
    identity=$(stat -c '%d:%i' -- "./$leaf")
    if [ "$begin_metadata_kind" = lock ]; then
        begin_owned_lock_metadata[$leaf]=$identity
    else
        begin_owned_metadata[$leaf]=$identity
    fi
    printf '%s\n' "$@" >&"$descriptor"
    exec {descriptor}>&-
    [ -f "./$leaf" ] && [ ! -L "./$leaf" ] \
        && [ "$(stat -c '%d:%i' -- "./$leaf")" = "$identity" ] || exit 1
    mv -T -n -- "./$leaf" "./$name"
    [ ! -e "./$leaf" ] && [ ! -L "./$leaf" ] \
        && [ -f "./$name" ] && [ ! -L "./$name" ] \
        && [ "$(stat -c '%d:%i' -- "./$name")" = "$identity" ] \
        && printf '%s\n' "$@" | cmp -s -- "./$name" - || exit 1
    if [ "$begin_metadata_kind" = lock ]; then
        begin_owned_lock_metadata[$name]=$identity
        unset 'begin_owned_lock_metadata[$leaf]'
    else
        begin_owned_metadata[$name]=$identity
        unset 'begin_owned_metadata[$leaf]'
    fi
}

begin_metadata_inventory() (
    local path=$1 identity=$2 kind=$3 entry leaf expected
    cd -P -- "$path" || exit 1
    begin_directory_matches . "$identity" || exit 1
    shopt -s nullglob dotglob
    local entries=(./*)
    if [ "$kind" = lock ]; then
        [ "${#entries[@]}" -eq 3 ] || exit 1
    else
        [ "${#entries[@]}" -eq "${#begin_owned_metadata[@]}" ] || exit 1
    fi
    for entry in "${entries[@]}"; do
        leaf=${entry#./}
        [[ $leaf =~ ^[A-Za-z0-9._-]+$ ]] || exit 1
        [ -f "$entry" ] && [ ! -L "$entry" ] || exit 1
        if [ "$kind" = lock ]; then expected=${begin_owned_lock_metadata[$leaf]:-}; else expected=${begin_owned_metadata[$leaf]:-}; fi
        [ -n "$expected" ] && [ "$(stat -c '%d:%i' -- "$entry")" = "$expected" ] || exit 1
        case $leaf in .*) exit 1 ;; esac
    done
    begin_ancestors_match && begin_directory_matches "$path" "$identity"
)

# A held working directory anchors flat metadata removal to the proven inode.
# Never recursively remove a pathname: a replacement release may appear there
# after an identity check. rmdir can only remove an empty directory.
begin_remove_directory() (
    local path=$1 identity=$2 kind=$3 entry leaf expected
    cd -P -- "$path" || exit 1
    begin_ancestors_match && begin_directory_matches . "$identity" || exit 1
    shopt -s nullglob dotglob
    local entries=(./*)
    if [ "$kind" = candidate ]; then
        [ "${#entries[@]}" -eq 0 ] || exit 1
    else
        if [ "$kind" = lock ]; then
            [ -f ./owner ] && [ ! -L ./owner ] \
                && printf '%s\n' "$release_id" | cmp -s -- ./owner - || exit 1
        fi
        for entry in "${entries[@]}"; do
            leaf=${entry#./}
            [[ $leaf =~ ^[A-Za-z0-9._-]+$ ]] || exit 1
            [ -f "$entry" ] && [ ! -L "$entry" ] || exit 1
            if [ "$kind" = lock ]; then expected=${begin_owned_lock_metadata[$leaf]:-}; else expected=${begin_owned_metadata[$leaf]:-}; fi
            [ -n "$expected" ] && [ "$(stat -c '%d:%i' -- "$entry")" = "$expected" ] || exit 1
        done
        if [ "${#entries[@]}" -gt 0 ]; then rm -f -- "${entries[@]}" || exit 1; fi
    fi
    # A replaced name after the relative unlinks keeps its contents untouched.
    begin_ancestors_match && begin_directory_matches "$path" "$identity" || exit 1
    rmdir -- "$path"
)

cleanup_begin() {
    local status=$1 path identity name detached
    # A release directory may use the filesystem's whole 255-byte component.
    # Device/inode numbers and PID keep detach names bounded independently.
    local prefix=".begin-cleanup-${begin_lock_identity//:/-}-$$"
    local candidate_detached="$releases/$prefix-candidate" transaction_detached="$state_root/$prefix-transaction" lock_detached="$control/$prefix-lock"
    [ "$status" -ne 0 ] || return 0
    echo '::error::Deployment initialization failed; checking owned initialization directories.' >&2
    if [ -n "$begin_lock_source" ] && { [ -e "$begin_lock_source" ] || [ -L "$begin_lock_source" ]; }; then
        if begin_ancestors_match && begin_directory_matches "$begin_lock_source" "$begin_lock_identity"; then
            begin_remove_directory "$begin_lock_source" "$begin_lock_identity" lock || true
        fi
        return 0
    fi
    begin_lock_matches || { echo '::warning::Initialization ownership is uncertain; lock and evidence retained.' >&2; return 0; }
    # mkdir can create a directory and still fail before returning success.
    # Without a captured inode, keep any existing path and the canonical lock.
    # If no directory exists, the failed creation needs nothing removed.
    if [ "$begin_transaction_created" = true ] && [ -z "$begin_transaction_identity" ]; then
        if [ -e "$begin_transaction_path" ] || [ -L "$begin_transaction_path" ]; then return 0; fi
        begin_transaction_created=false
    fi
    if [ "$begin_candidate_created" = true ] && [ -z "$begin_candidate_identity" ]; then
        if [ -e "$begin_candidate_path" ] || [ -L "$begin_candidate_path" ]; then return 0; fi
        begin_candidate_created=false
    fi
    if [ "$begin_transaction_created" = true ]; then
        begin_directory_matches "$begin_transaction_path" "$begin_transaction_identity" || return 0
    fi
    if [ "$begin_candidate_created" = true ]; then
        begin_directory_matches "$begin_candidate_path" "$begin_candidate_identity" || return 0
    fi
    # Keep the canonical blocker until each child is removed successfully.
    for name in candidate transaction; do
        case $name in
            candidate) [ "$begin_candidate_created" = true ] || continue; path=$begin_candidate_path; identity=$begin_candidate_identity; detached=$candidate_detached ;;
            transaction) [ "$begin_transaction_created" = true ] || continue; path=$begin_transaction_path; identity=$begin_transaction_identity; detached=$transaction_detached ;;
        esac
        [ ! -e "$detached" ] && [ ! -L "$detached" ] || return 0
        begin_lock_matches && begin_directory_matches "$path" "$identity" || return 0
        mv -T -n -- "$path" "$detached" || return 0
        begin_lock_matches && begin_directory_matches "$detached" "$identity" || return 0
        begin_remove_directory "$detached" "$identity" "$name" || return 0
        begin_lock_matches || return 0
    done
    [ ! -e "$lock_detached" ] && [ ! -L "$lock_detached" ] || return 0
    begin_lock_matches || return 0
    mv -T -n -- "$lock" "$lock_detached" || return 0
    if ! begin_remove_directory "$lock_detached" "$begin_lock_identity" lock; then
        mv -T -n -- "$lock_detached" "$lock" || true
        return 0
    fi
    echo 'Released the failed initialization transaction and its owned lock.' >&2

}

begin() {
    if [ "$#" -lt 6 ]; then
        echo "usage: ... begin <app> <release> <commit> <lock-seconds> <retain> <failure-policy> <initial-live-commit> <path>..." >&2
        exit 2
    fi
    local commit=$1 lock_seconds=$2 retain=$3 failure_policy=$4 initial_live_commit=$5 legacy_commit_temp layout=release-symlink previous_release previous_commit
    shift 5
    case ${1:-} in
        stable-directory | release-symlink) layout=$1; shift ;;
    esac
    [[ $commit =~ ^[0-9A-Fa-f]{7,64}$ ]] || { echo "::error::Source commit must be a 7-64 digit hexadecimal revision." >&2; exit 2; }
    [[ $lock_seconds =~ ^[1-9][0-9]*$ ]] || { echo "::error::deploy-lock-timeout must be positive seconds." >&2; exit 2; }
    if [[ ! $retain =~ ^[0-9]+$ ]] || { [ "$retain" != 0 ] && [ "$retain" -lt 2 ]; }; then echo "::error::retain-releases must be 0 or at least 2." >&2; exit 2; fi
    case $failure_policy in maintenance | rollback) ;; *) echo "::error::failure-policy must be maintenance or rollback." >&2; exit 2 ;; esac
    if [ -n "$initial_live_commit" ] && [[ ! $initial_live_commit =~ ^[0-9A-Fa-f]{7,64}$ ]]; then
        echo "::error::initial-live-commit must be empty or a 7-64 digit hexadecimal revision." >&2
        exit 2
    fi
    [ "$#" -gt 0 ] || { echo "::error::Atomic deployments require at least one persistent path." >&2; exit 2; }
    printf '%s\n' "$@" | assert_no_overlaps

    ensure_real_dir "$HOME/.deployments"
    ensure_real_dir "$control"
    ensure_real_dir "$releases"
    ensure_real_dir "$shared"
    ensure_real_dir "$state_root"
    ensure_real_dir "$recovery_root"

    if [ -L "$control/generation" ] || { [ -e "$control/generation" ] && [ ! -f "$control/generation" ]; }; then
        echo '::error::Deployment generation must be a regular control file.' >&2; exit 1
    fi

    # EXIT traps run after Bash unwinds function locals, so the identities and
    # creation flags intentionally live for the lifetime of this invocation.
    begin_root_identity=$(stat -c '%d:%i' -- "$HOME/.deployments")
    begin_control_identity=$(stat -c '%d:%i' -- "$control")
    begin_releases_identity=$(stat -c '%d:%i' -- "$releases")
    begin_state_identity=$(stat -c '%d:%i' -- "$state_root")
    local now evidence transaction_destination=$transaction original_directory=$PWD
    now=$(date +%s)
    for evidence in "$control"/.begin-cleanup-* "$releases"/.begin-cleanup-* "$state_root"/.begin-cleanup-*; do
        if [ -e "$evidence" ] || [ -L "$evidence" ]; then
            echo '::error::Uncertain initialization evidence requires deliberate recovery.' >&2
            exit 1
        fi
    done
    begin_lock_identity='' begin_lock_source='' begin_transaction_identity='' begin_candidate_identity=''
    begin_transaction_created=false begin_candidate_created=false
    begin_transaction_path=$transaction begin_candidate_path=$candidate
    declare -gA begin_owned_lock_metadata=() begin_owned_metadata=()
    # Keep errexit active in the initialization body; a conditional function call
    # would suppress it inside write_value and could conceal failed writes.
    trap 'cleanup_begin "$?"' EXIT
    # Prepare a randomized private directory and full exclusive owner before
    # publishing it. The canonical path can never supply an adopted identity.
    begin_lock_source=$(mktemp -d "$control/.begin-cleanup-acquire.XXXXXXXX")
    begin_lock_identity=$(stat -c '%d:%i' -- "$begin_lock_source")
    cd -P -- "$begin_lock_source"
    begin_ancestors_match && begin_directory_matches . "$begin_lock_identity" || exit 1
    begin_metadata_root=$begin_lock_source begin_metadata_kind=lock
    begin_write_value owner "$release_id"
    begin_write_value started "$now"
    begin_write_value requested-timeout "$lock_seconds"
    begin_metadata_inventory "$begin_lock_source" "$begin_lock_identity" lock || exit 1
    mv -T -n -- "$begin_lock_source" "$lock"
    begin_lock_matches || {
        echo "::error::Another deployment owns $app_name's remote lock or replaced its publication; automatic stale takeover is intentionally disabled." >&2
        exit 1
    }
    # A waiter may have scanned before a failed cleanup exposed evidence.
    for evidence in "$control"/.begin-cleanup-* "$releases"/.begin-cleanup-* "$state_root"/.begin-cleanup-*; do
        if [ -e "$evidence" ] || [ -L "$evidence" ]; then
            echo '::error::Initialization evidence appeared before lock publication.' >&2
            exit 1
        fi
    done
    # Preserve evidence of every newer writer after its transaction is finalized.
    # Post-unlock diagnostics can then distinguish legitimate supersession from drift.
    local generation_temp='' generation_temp_identity=''
    if ! {
        generation_temp=$(mktemp "$control/.generation.XXXXXX") \
            && generation_temp_identity=$(stat -c '%d:%i' -- "$generation_temp") \
            && printf '%s\n' "$release_id" >"$generation_temp" \
            && chmod 600 "$generation_temp" \
            && mv -T -- "$generation_temp" "$control/generation"
    }; then
        if [ -n "$generation_temp" ] && begin_lock_matches \
            && [ -f "$generation_temp" ] && [ ! -L "$generation_temp" ] \
            && [ "$(stat -c '%d:%i' -- "$generation_temp")" = "$generation_temp_identity" ]; then
            rm -f -- "$generation_temp"
        fi
        echo '::error::Could not publish deployment generation.' >&2
        exit 1
    fi

    if [ -e "$transaction" ] || [ -L "$transaction" ] || [ -e "$candidate" ] || [ -L "$candidate" ]; then
        echo "::error::Release '$release_id' already exists; use a unique run attempt." >&2
        exit 1
    fi
    # Capture each unique private source before exposing a canonical release
    # name, so another writer's canonical directory cannot supply its identity.
    begin_transaction_path="$state_root/${begin_lock_source##*/}-transaction"
    begin_transaction_created=true
    mkdir -- "$begin_transaction_path"
    begin_transaction_identity=$(stat -c '%d:%i' -- "$begin_transaction_path")
    chmod 700 -- "$begin_transaction_path"
    begin_lock_matches && begin_directory_matches "$begin_transaction_path" "$begin_transaction_identity" || exit 1
    begin_candidate_path="$releases/${begin_lock_source##*/}-candidate"
    begin_candidate_created=true
    mkdir -- "$begin_candidate_path"
    begin_candidate_identity=$(stat -c '%d:%i' -- "$begin_candidate_path")
    chmod 755 -- "$begin_candidate_path"
    begin_lock_matches && begin_directory_matches "$begin_candidate_path" "$begin_candidate_identity" || exit 1
    cd -P -- "$begin_transaction_path"
    begin_lock_matches && begin_directory_matches . "$begin_transaction_identity" || exit 1
    transaction=$begin_transaction_path
    begin_metadata_root=$begin_transaction_path begin_metadata_kind=transaction
    begin_write_value persistent-paths "$@"
    begin_write_value commit "$commit"
    begin_write_value retain "$retain"
    begin_write_value failure_policy "$failure_policy"
    begin_write_value initial_live_commit "$initial_live_commit"
    begin_write_value layout "$layout"
    begin_write_value risk_started false
    begin_write_value recovery_required false
    begin_write_value activated false
    begin_write_value committed false
    begin_write_value previous_was_maintenance false
    begin_write_value phase begun

    local selected
    selected=$(selected_target)
    case $selected in
        none) begin_write_value previous_target "$selected" ;;
        legacy)
            if [ -z "$initial_live_commit" ]; then
                echo "::error::initial-live-commit is required when converting an existing in-place deployment." >&2
                exit 1
            fi
            if [ -L "$control/legacy-live-commit" ] || { [ -e "$control/legacy-live-commit" ] && [ ! -f "$control/legacy-live-commit" ]; }; then
                echo "::error::The trusted legacy commit record has an unsafe type." >&2
                exit 1
            fi
            legacy_commit_temp=$(mktemp "$control/.legacy-live-commit.XXXXXX")
            printf '%s\n' "$initial_live_commit" >"$legacy_commit_temp"
            chmod 600 "$legacy_commit_temp"
            mv -f "$legacy_commit_temp" "$control/legacy-live-commit"
            begin_write_value previous_target "$selected" ;;
        stable)
            if [ "$layout" != stable-directory ]; then
                echo "::error::A managed real stable directory requires atomic-layout stable-directory." >&2
                exit 1
            fi
            previous_release=$(metadata_value "$stable" release || true)
            previous_commit=$(metadata_value "$stable" commit || true)
            plain_name "$previous_release" || { echo "::error::Managed real directory has invalid release metadata." >&2; exit 1; }
            [[ $previous_commit =~ ^[0-9A-Fa-f]{7,64}$ ]] || { echo "::error::Managed real directory has invalid commit metadata." >&2; exit 1; }
            begin_write_value previous_release "$previous_release"
            begin_write_value previous_commit "$previous_commit"
            begin_write_value previous_target "$selected" ;;
        invalid) echo "::error::~/$app_name is neither absent, a Laravel app, nor a managed release symlink." >&2; exit 1 ;;
        *) validate_release_target "$selected" || { echo "::error::Stable symlink target '$selected' is outside the managed release tree." >&2; exit 1; }; begin_write_value previous_target "$selected" ;;
    esac
    begin_lock_matches && begin_metadata_inventory "$begin_transaction_path" "$begin_transaction_identity" transaction || exit 1
    mv -T -n -- "$begin_transaction_path" "$transaction_destination"
    begin_directory_matches "$transaction_destination" "$begin_transaction_identity"
    begin_transaction_path=$transaction_destination
    transaction=$transaction_destination
    begin_lock_matches || exit 1
    # Candidate remains empty; no metadata writes follow its publication.
    if ! (cd -P -- "$begin_candidate_path" && shopt -s nullglob dotglob && entries=(./*) && [ "${#entries[@]}" -eq 0 ]); then exit 1; fi
    mv -T -n -- "$begin_candidate_path" "$candidate"
    begin_directory_matches "$candidate" "$begin_candidate_identity"
    begin_candidate_path=$candidate
    begin_lock_matches || exit 1
    cd -P -- "$original_directory"
    trap - EXIT
    echo "Started atomic release $release_id for $app_name; previous selection: $selected."
}

link_persistent_path() {
    local app_root=$1 path=$2 replace_source=${3:-false} destination source source_real destination_real
    destination="$shared/$path"
    source="$app_root/$path"
    ensure_safe_ancestors "$shared" "$path" true
    ensure_safe_ancestors "$app_root" "$path" true
    [ ! -L "$destination" ] || { echo "::error::Shared persistent path '$destination' must not be a symlink." >&2; return 1; }
    if [ -L "$source" ]; then
        source_real=$(readlink -f "$source" || true)
        destination_real=$(readlink -f "$destination" || true)
        if [ -z "$source_real" ] || [ -z "$destination_real" ] || [ "$source_real" != "$destination_real" ]; then
            echo "::error::Persistent path '$source' is dangling or points outside its existing managed shared path." >&2
            return 1
        fi
        return 0
    fi
    if [ ! -e "$destination" ]; then
        if [ -e "$source" ]; then mv -T "$source" "$destination"; else return 3; fi
    elif [ -e "$source" ] && [ "$replace_source" != true ]; then
        echo "::error::Both '$source' and '$destination' exist; refusing to choose or delete either persistent copy." >&2
        return 1
    fi
    if [ -L "$destination" ] || { [ ! -d "$destination" ] && [ ! -f "$destination" ]; }; then
        echo "::error::Shared persistent path '$destination' is not a real file or directory." >&2
        return 1
    fi
    if [ -d "$source" ] && [ ! -L "$source" ]; then rm -rf "$source"
    elif [ -f "$source" ] && [ ! -L "$source" ]; then rm -f "$source"
    elif [ -e "$source" ] || [ -L "$source" ]; then echo "::error::Cannot safely replace persistent path '$source'." >&2; return 1
    fi
    ln -s "$destination" "$source"
}

quiesce() {
    if [ "$#" -lt 1 ] || [ "$#" -gt 3 ]; then
        echo "usage: ... quiesce <app> <release> <php> [memory-limit] [cron-gate]" >&2
        exit 2
    fi
    local php=$1 memory=${2:-} gate=${3:-} previous root state=0
    validate_memory_limit "$memory"
    if [ -n "$gate" ] && ! validate_cron_gate "$gate"; then
        echo "::error::The cron gate must be a plain account-home path outside the application and .deployments." >&2
        exit 2
    fi
    require_owner
    case $(cat "$transaction/phase") in preflight | prepared) ;; *) echo "::error::Read-only preflight must pass before quiescing." >&2; exit 1 ;; esac
    if [ -n "$gate" ]; then
        if read_value cron_gate && [ "$REPLY" != "$gate" ]; then
            echo "::error::This transaction already records a different cron gate." >&2
            exit 1
        fi
        write_value cron_gate "$gate"
    fi
    read_value previous_target; previous=$REPLY
    prove_previous_identity "$previous" || { echo "::error::Selected real-directory identity changed before quiescence." >&2; exit 1; }
    if [ "$previous" != none ]; then
        root=$(root_for_target "$previous") || { echo "::error::The selected application root is invalid." >&2; exit 1; }
        maintenance_state "$php" "$root" "$memory" || state=$?
        case $state in
            0) echo "::error::The selected application is already in maintenance; refusing to change intentional operator state." >&2; exit 1 ;;
            1) ;;
            *) echo "::error::Could not determine the selected application's maintenance state." >&2; exit 1 ;;
        esac
    fi
    write_value previous_was_maintenance false
    # Durable recovery intent precedes the first cron or application mutation.
    write_value recovery_required true
    write_value phase quiescing
    pause_cron
    write_value phase cron_paused
    if [ "$previous" != none ]; then
        artisan_mode "$php" "$root" down "$memory"
        require_maintenance "$php" "$root" "$memory"
    fi
    write_value phase quiesced
    echo "Quiesced $previous: application cron is paused and selected code is in maintenance."
    if [ -n "$gate" ]; then echo "Cron gate ~/$gate was $(cat "$transaction/cron_gate_state") and is now absent."; fi
}

prepare() {
    if [ "$#" -lt 1 ] || [ "$#" -gt 2 ]; then
        echo "usage: ... prepare <app> <release> <php> [memory-limit]" >&2
        exit 2
    fi
    local php=$1 memory=${2:-} previous previous_root legacy_id legacy_target legacy_root path candidate_path converted=false status source_real destination_real layout previous_release previous_commit initial_commit
    validate_memory_limit "$memory"
    require_owner
    [ -f "$candidate/artisan" ] || { echo "::error::Candidate release has no artisan file after upload." >&2; exit 1; }
    case $(cat "$transaction/phase") in preflight | quiesced) ;; *) echo "::error::Candidate is not ready for preparation." >&2; exit 1 ;; esac
    read_value previous_target; previous=$REPLY
    prove_previous_identity "$previous" || { echo "::error::Selected real-directory identity changed before preparation." >&2; exit 1; }
    transaction_layout || { echo "::error::Transaction has an invalid atomic layout." >&2; exit 1; }
    layout=$REPLY
    if { [ "$previous" = legacy ] || { [ "$layout" = stable-directory ] && [ "$previous" != stable ] && [ "$previous" != none ]; }; } && [ "$(cat "$transaction/recovery_required")" != true ]; then
        echo "::error::Legacy conversion must be quiesced before persistent paths move." >&2
        exit 1
    fi

    if [ "$previous" = legacy ]; then
        [ "$(selected_target)" = legacy ] || { echo "::error::Stable selection changed before legacy conversion." >&2; exit 1; }
        require_maintenance "$php" "$stable" "$memory"
        legacy_id="legacy-$(date -u +%Y%m%dT%H%M%SZ)-${release_id}"
        legacy_target=".deployments/$app_name/releases/$legacy_id"
        legacy_root="$HOME/$legacy_target"
        [ ! -e "$legacy_root" ] || { echo "::error::Legacy release target already exists." >&2; exit 1; }
        write_value conversion_target "$legacy_target"
        write_value phase converting
        while IFS= read -r path || [ -n "$path" ]; do
            [ -n "$path" ] || continue
            status=0; link_persistent_path "$stable" "$path" false || status=$?
            [ "$status" -eq 0 ] || [ "$status" -eq 3 ] || exit "$status"
        done <"$transaction/persistent-paths"
        read_value initial_live_commit; initial_commit=$REPLY
        write_value previous_release "$legacy_id"
        write_value previous_commit "$initial_commit"
        if [ "$layout" = stable-directory ]; then
            write_release_metadata "$stable" "$legacy_id" "$initial_commit"
            converted=true
            write_value previous_target stable
            previous=stable
            echo "Adopted legacy ~/$app_name as managed real directory $legacy_id in maintenance."
        else
            mv -T "$stable" "$legacy_root"
            write_release_metadata "$legacy_root" "$legacy_id" "$initial_commit"
            ln -s "$legacy_target" "$stable"
            converted=true
            write_value previous_target "$legacy_target"
            previous=$legacy_target
            echo "Converted legacy ~/$app_name while keeping $legacy_id selected in maintenance."
        fi
    elif [ "$layout" = stable-directory ] && [ "$previous" != stable ] && [ "$previous" != none ]; then
        # Migrate a serving v2.0 symlink deployment to the cPanel-compatible
        # real-directory layout while it is quiesced. Durable state is written
        # before each rename boundary so finalize can complete the conversion.
        previous_root=$(root_for_target "$previous") || { echo "::error::Managed symlink target is invalid." >&2; exit 1; }
        require_maintenance "$php" "$previous_root" "$memory"
        previous_release=$(metadata_value "$previous_root" release || true)
        previous_commit=$(metadata_value "$previous_root" commit || true)
        [ "$previous_release" = "${previous##*/}" ] || { echo "::error::Managed symlink metadata does not match its release target." >&2; exit 1; }
        [[ $previous_commit =~ ^[0-9A-Fa-f]{7,64}$ ]] || { echo "::error::Managed symlink release has invalid commit metadata." >&2; exit 1; }
        write_value conversion_target "$previous"
        write_value conversion_release "$previous_release"
        write_value conversion_commit "$previous_commit"
        write_value phase converting_symlink
        rm "$stable"
        write_value phase symlink_removed
        mv -T "$previous_root" "$stable"
        [ "$(metadata_value "$stable" release || true)" = "$previous_release" ] || { echo "::error::Moved release identity is not selected at the real stable path." >&2; exit 1; }
        [ "$(metadata_value "$stable" commit || true)" = "$previous_commit" ] || { echo "::error::Moved release commit is not selected at the real stable path." >&2; exit 1; }
        write_value previous_release "$previous_release"
        write_value previous_commit "$previous_commit"
        write_value previous_target stable
        previous=stable
        converted=true
        echo "Migrated the managed symlink deployment to real directory ~/$app_name in maintenance."
    elif [ "$previous" != none ]; then
        legacy_root=$(root_for_target "$previous") || { echo "::error::Selected release root is invalid." >&2; exit 1; }
        if [ "$layout" = release-symlink ]; then
            previous_release=$(metadata_value "$legacy_root" release || true)
            previous_commit=$(metadata_value "$legacy_root" commit || true)
            [ "$previous_release" = "${previous##*/}" ] || { echo "::error::Prior symlink release identity is invalid." >&2; exit 1; }
            [[ $previous_commit =~ ^[0-9A-Fa-f]{7,64}$ ]] || { echo "::error::Prior symlink commit identity is invalid." >&2; exit 1; }
            write_value previous_release "$previous_release"
            write_value previous_commit "$previous_commit"
        fi
        while IFS= read -r path || [ -n "$path" ]; do
            [ -n "$path" ] || continue
            ensure_safe_ancestors "$legacy_root" "$path" false
            ensure_safe_ancestors "$shared" "$path" false
            source_real=$(readlink -f "$legacy_root/$path" || true)
            destination_real=$(readlink -f "$shared/$path" || true)
            if [ ! -L "$legacy_root/$path" ] || [ -z "$source_real" ] || [ -z "$destination_real" ] || [ "$source_real" != "$destination_real" ]; then
                echo "::error::Established release ${previous##*/} does not link '$path' to existing managed shared state." >&2
                exit 1
            fi
        done <"$transaction/persistent-paths"
    fi

    while IFS= read -r path || [ -n "$path" ]; do
        [ -n "$path" ] || continue
        if [ ! -e "$shared/$path" ]; then
            status=0; link_persistent_path "$candidate" "$path" true || status=$?
            if [ "$status" -eq 3 ]; then
                echo "::error::Persistent path '$path' is absent from both selected and candidate releases; its type will not be guessed." >&2
                exit 1
            elif [ "$status" -ne 0 ]; then exit "$status"; fi
        else
            candidate_path="$candidate/$path"
            ensure_safe_ancestors "$candidate" "$path" true
            ensure_safe_ancestors "$shared" "$path" false
            if [ -d "$candidate_path" ] && [ ! -L "$candidate_path" ]; then rm -rf "$candidate_path"; fi
            if [ -f "$candidate_path" ] && [ ! -L "$candidate_path" ]; then rm -f "$candidate_path"; fi
            if [ -e "$candidate_path" ] || [ -L "$candidate_path" ]; then echo "::error::Candidate persistent path '$path' cannot be replaced safely." >&2; exit 1; fi
            ln -s "$shared/$path" "$candidate_path"
        fi
    done <"$transaction/persistent-paths"

    if [ "$converted" = true ]; then
        legacy_root=$(root_for_target "$previous") || { echo "::error::Converted release root is invalid." >&2; exit 1; }
        while IFS= read -r path || [ -n "$path" ]; do [ -n "$path" ] && link_persistent_path "$legacy_root" "$path" false; done <"$transaction/persistent-paths"
    fi
    if [ "$previous" != none ]; then previous_root=$(root_for_target "$previous"); else previous_root=; fi
    if [ ! -f "$candidate/.env" ] && [ -n "$previous_root" ] && [ -f "$previous_root/.env" ]; then install -m 600 "$previous_root/.env" "$candidate/.env"; fi
    read_value commit
    write_release_metadata "$candidate" "$release_id" "$REPLY"
    write_value phase prepared
    echo "Prepared candidate $release_id; live selection remains $previous in maintenance."
}

risk() {
    if [ "$#" -lt 1 ] || [ "$#" -gt 2 ]; then
        echo "usage: ... risk <app> <release> <php> [memory-limit]" >&2
        exit 2
    fi
    local php=$1 memory=${2:-} previous previous_root current
    validate_memory_limit "$memory"
    require_owner
    case $(cat "$transaction/phase") in prepared | quiesced) ;; *) echo "::error::Candidate is not prepared and quiesced." >&2; exit 1 ;; esac
    if [ "$(cat "$transaction/recovery_required")" != true ] || [ "$(cat "$transaction/cron_paused")" != true ]; then
        echo "::error::Cannot enter the database-risk boundary before durable quiescence." >&2; exit 1
    fi
    read_value previous_target; previous=$REPLY
    prove_previous_identity "$previous" || { echo "::error::Selected real-directory identity changed before database risk." >&2; exit 1; }
    current=$(selected_target)
    [ "$current" = "$previous" ] || { echo "::error::Stable selection changed after quiescence." >&2; exit 1; }
    if [ "$previous" != none ]; then
        previous_root=$(root_for_target "$previous") || { echo "::error::Selected release root is invalid." >&2; exit 1; }
        require_maintenance "$php" "$previous_root" "$memory"
    fi
    # Record the irreversible boundary before the candidate command or any
    # subsequent hook is allowed to touch shared database state.
    write_value risk_started true
    write_value phase risk
    artisan_mode "$php" "$candidate" down "$memory"
    require_maintenance "$php" "$candidate" "$memory"
    echo "Database-risk boundary entered; selected and candidate code are in maintenance and application cron is paused."
}

activate() {
    if [ "$#" -lt 1 ] || [ "$#" -gt 2 ]; then
        echo "usage: ... activate <app> <release> <php> [memory-limit]" >&2
        exit 2
    fi
    local php=$1 memory=${2:-} previous previous_root current layout
    validate_memory_limit "$memory"
    require_owner
    [ "$(cat "$transaction/risk_started")" = true ] || { echo "::error::Cannot activate before the risk boundary." >&2; exit 1; }
    [ -f "$candidate/.deploy-release" ] || { echo "::error::Candidate release metadata is missing." >&2; exit 1; }
    read_value previous_target; previous=$REPLY
    prove_previous_identity "$previous" || { echo "::error::Selected real-directory identity changed before activation." >&2; exit 1; }
    current=$(selected_target)
    [ "$current" = "$previous" ] || { echo "::error::Stable selection changed before activation." >&2; exit 1; }
    if [ "$previous" != none ]; then
        previous_root=$(root_for_target "$previous") || { echo "::error::Selected release root is invalid." >&2; exit 1; }
        require_maintenance "$php" "$previous_root" "$memory"
    fi
    require_maintenance "$php" "$candidate" "$memory"
    write_value phase activating
    transaction_layout || { echo "::error::Transaction has an invalid atomic layout." >&2; exit 1; }
    layout=$REPLY
    if [ "$layout" = stable-directory ]; then
        switch_real_directory
    else
        switch_stable ".deployments/$app_name/releases/$release_id"
    fi
    write_value activated true
    write_value phase activated
    echo "Atomically selected release $release_id; it remains in maintenance until serve."
}

refresh_caches() {
    if [ "$#" -lt 3 ]; then
        echo "usage: ... refresh-caches <app> <release> <php> <memory-limit> <artisan-command>..." >&2
        exit 2
    fi
    local php=$1 memory=$2 live_root layout artisan_command
    local -a argv
    shift 2
    validate_memory_limit "$memory"
    require_owner
    [ "$(cat "$transaction/activated")" = true ] || { echo "::error::Candidate is not selected." >&2; exit 1; }
    [ "$(cat "$transaction/phase")" = activated ] || { echo "::error::Selected-release caches can only be refreshed immediately after activation." >&2; exit 1; }
    transaction_layout || { echo "::error::Transaction has an invalid atomic layout." >&2; exit 1; }
    layout=$REPLY
    [ "$layout" = stable-directory ] || { echo "::error::Selected-release cache refresh is only valid for stable-directory deployments." >&2; exit 1; }
    live_root=$(selected_candidate_root) || { echo "::error::Selected release is not the exact candidate before cache refresh." >&2; exit 1; }
    require_maintenance "$php" "$live_root" "$memory"
    for artisan_command in "$@"; do
        read -r -a argv <<<"$artisan_command"
        [ "${#argv[@]}" -gt 0 ] || { echo "::error::An empty Artisan cache command was supplied." >&2; exit 2; }
        echo "::group::artisan $artisan_command"
        (cd "$live_root" && run_php "$php" "$memory" artisan "${argv[@]}")
        echo "::endgroup::"
    done
    # Extra commands are trusted but may not escape the maintenance boundary.
    require_maintenance "$php" "$live_root" "$memory"
    write_value phase caches_refreshed
    echo "Rebuilt release caches from the final stable application path."
}

serve() {
    if [ "$#" -lt 1 ] || [ "$#" -gt 2 ]; then
        echo "usage: ... serve <app> <release> <php> [memory-limit]" >&2
        exit 2
    fi
    local php=$1 memory=${2:-} live_root layout phase
    validate_memory_limit "$memory"
    require_owner
    [ "$(cat "$transaction/activated")" = true ] || { echo "::error::Candidate is not selected." >&2; exit 1; }
    transaction_layout || { echo "::error::Transaction has an invalid atomic layout." >&2; exit 1; }
    layout=$REPLY
    read_value phase; phase=$REPLY
    if [ "$layout" = stable-directory ] && [ "$phase" != caches_refreshed ]; then
        echo "::error::Stable-directory caches were not rebuilt from the final selected path." >&2
        exit 1
    fi
    live_root=$(selected_candidate_root) || { echo "::error::Selected release is not the exact candidate before serve." >&2; exit 1; }
    # A trusted post-activation hook must leave the selected candidate down.
    # Re-prove that boundary immediately before the action's sole `artisan up`.
    require_maintenance "$php" "$live_root" "$memory"
    artisan_mode "$php" "$live_root" up "$memory"
    require_serving "$php" "$live_root" "$memory"
    write_value phase serving
    echo "Release $release_id is selected and serving; live verification may begin."
}

# Record the action's successful site health and application-specific proof
# after classifying the PHP probe as verified or inconclusive. Under failure-policy maintenance, a later read-only verification
# failure then leaves it serving rather than taking a healthy site down.
mark_healthy() {
    if [ "$#" -ne 0 ]; then
        echo "usage: ... mark-healthy <app> <release>" >&2
        exit 2
    fi
    require_owner
    [ "$(cat "$transaction/activated")" = true ] || { echo "::error::Candidate is not selected." >&2; exit 1; }
    read_value phase
    [ "$REPLY" = serving ] || { echo "::error::Only a serving candidate can be marked healthy." >&2; exit 1; }
    write_value served_healthy true
    echo "Release $release_id served and passed site health and application-specific verification."
}

# Withdraw the healthy mark: the web handler answered with the wrong runtime,
# which is a definitive failure, not a flaky one, so failure-policy applies.
unmark_healthy() {
    if [ "$#" -ne 0 ]; then
        echo "usage: ... unmark-healthy <app> <release>" >&2
        exit 2
    fi
    require_owner
    write_value served_healthy false
    echo "Release $release_id is no longer marked healthy; failure-policy applies."
}

commit_release() {
    if [ "$#" -lt 1 ] || [ "$#" -gt 2 ]; then
        echo "usage: ... commit <app> <release> <php> [memory-limit]" >&2
        exit 2
    fi
    local php=$1 memory=${2:-} expected_commit recorded_commit live_root
    validate_memory_limit "$memory"
    require_owner
    [ "$(cat "$transaction/activated")" = true ] || { echo "::error::Candidate was not activated." >&2; exit 1; }
    [ "$(cat "$transaction/phase")" = serving ] || { echo "::error::Candidate has not completed the serving transition." >&2; exit 1; }
    live_root=$(selected_candidate_root) || { echo "::error::Candidate is no longer the exact selected release." >&2; exit 1; }
    read_value commit; expected_commit=$REPLY
    recorded_commit=$(sed -n 's/^commit=//p' "$live_root/.deploy-release" | head -1)
    [ "$recorded_commit" = "$expected_commit" ] || { echo "::error::Candidate commit metadata changed before commit." >&2; exit 1; }
    require_serving "$php" "$live_root" "$memory"
    write_value committed true
    write_value phase committed
    echo "Committed healthy release $release_id."
}

cleanup_releases() {
    local php=$1 memory=${2:-} retain live_target live_root previous inventory item name kept=0 pending=false
    read_value retain; retain=$REPLY
    live_target=$(selected_target)
    if [ "$retain" = 0 ]; then
        live_root=$(root_for_target "$live_target") || return 1
        if ! require_serving "$php" "$live_root" "$memory"; then
            echo 'Preserved inactive code because the selected application is not proven serving.'
            return 0
        fi
    fi
    read_value previous_target || REPLY=none
    previous=$REPLY
    inventory=$(find "$releases" -mindepth 1 -maxdepth 1 -type d -printf '%T@ %f\n' | sort -nr) || {
        echo "::error::Could not inventory retained releases." >&2
        return 1
    }
    while IFS= read -r item; do
        name=${item#* }
        plain_name "$name" || continue
        if [ -d "$state_root/$name" ] && [ "$(cat "$state_root/$name/phase" 2>/dev/null || true)" != finalized ]; then pending=true; else pending=false; fi
        # This runs only after finalization has proved the selected serving/recovery state.
        # A zero history budget still protects the live symlink target and every incomplete
        # transaction, but the completed transaction no longer needs its prior code copy.
        if [ "$name" = "${live_target##*/}" ] || [ "$pending" = true ] \
            || { [ "$retain" != 0 ] && [ "$name" = "${previous##*/}" ]; }; then
            kept=$((kept + 1))
        elif [ "$kept" -lt "$retain" ]; then
            kept=$((kept + 1))
        else
            rm -rf "${releases:?}/$name"
            echo "Removed old release $name."
        fi
    done <<<"$inventory"
}

release_lock() {
    local unlock="$control/.unlock-${release_id}-$$"
    if [ ! -f "$lock/owner" ] || [ "$(cat "$lock/owner")" != "$release_id" ]; then
        echo "::error::Refusing to release a lock no longer owned by '$release_id'." >&2
        return 1
    fi
    mv -T "$lock" "$unlock" || return 1
    if [ ! -f "$unlock/owner" ] || [ "$(cat "$unlock/owner")" != "$release_id" ]; then
        echo "::error::Lock ownership changed during release." >&2
        return 1
    fi
    rm -rf "$unlock"
}

restore_cron_command() {
    [ "$#" -eq 0 ] || { echo "usage: ... restore-cron <app> <release>" >&2; exit 2; }
    require_owner
    restore_cron
    echo "Restored the application's pre-deployment cron lines."
}

preserve_cron_recovery() {
    local destination="$recovery_root/$release_id.cron" temporary
    [ -f "$transaction/cron-owned" ] || return 0
    preserve_cron_gate_recovery || return 1
    if [ -L "$destination" ]; then
        echo "::error::Cron recovery path '$destination' has an unsafe type." >&2
        return 1
    fi
    if [ -e "$destination" ] && [ ! -f "$destination" ]; then
        echo "::error::Cron recovery path '$destination' has an unsafe type." >&2
        return 1
    fi
    temporary=$(mktemp "$recovery_root/.${release_id}.cron.XXXXXX")
    cp "$transaction/cron-owned" "$temporary"
    chmod 600 "$temporary"
    mv -f "$temporary" "$destination"
    echo "Preserved paused application cron for manual recovery at '$destination'."
}

preserve_cron_gate_recovery() {
    local destination="$recovery_root/$release_id.cron-gate" temporary gate
    read_value cron_gate || return 0
    gate=$REPLY
    [ "$(cat "$transaction/cron_gate_state" 2>/dev/null || true)" = present ] || return 0
    if [ -L "$destination" ] || { [ -e "$destination" ] && [ ! -f "$destination" ]; }; then
        echo "::error::Cron gate recovery path '$destination' has an unsafe type." >&2
        return 1
    fi
    temporary=$(mktemp "$recovery_root/.${release_id}.cron-gate.XXXXXX")
    cp -- "$transaction/cron-gate-original" "$temporary"
    chmod 600 "$temporary"
    mv -f "$temporary" "$destination"
    echo "Cron gate ~/$gate stays removed while this release is in maintenance; its original is preserved at '$destination'."
}

repair_previous_persistence() {
    local root=$1 path source destination source_real destination_real original
    while IFS= read -r path || [ -n "$path" ]; do
        [ -n "$path" ] || continue
        source="$root/$path"
        destination="$shared/$path"
        original=$(awk -F '\t' -v wanted="$path" '$1 == wanted { print $2; exit }' "$transaction/persistent-original")
        case $original in present | absent) ;; *) echo "::error::Missing preflight inventory for persistent path '$path'." >&2; return 1 ;; esac
        ensure_safe_ancestors "$root" "$path" true
        ensure_safe_ancestors "$shared" "$path" false
        [ ! -L "$destination" ] || { echo "::error::Shared recovery path '$destination' is a symlink." >&2; return 1; }
        if [ -L "$source" ]; then
            source_real=$(readlink -f "$source" || true)
            destination_real=$(readlink -f "$destination" || true)
            if [ -z "$source_real" ] || [ -z "$destination_real" ] || [ "$source_real" != "$destination_real" ]; then
                echo "::error::Persistent recovery symlink '$source' is dangling or unmanaged." >&2
                return 1
            fi
        elif [ -e "$source" ]; then
            if [ -e "$destination" ]; then
                echo "::error::Both '$source' and '$destination' exist during persistence recovery." >&2
                return 1
            fi
            if [ ! -d "$source" ] && [ ! -f "$source" ]; then
                echo "::error::Persistent recovery source '$source' has an unsupported type." >&2
                return 1
            fi
        elif [ -d "$destination" ] || [ -f "$destination" ]; then
            ln -s "$destination" "$source"
            echo "Repaired persistent link '$source' after interrupted conversion."
        elif [ "$original" = absent ]; then
            :
        else
            echo "::error::Persistent path '$path' is absent from both old and shared state during recovery." >&2
            return 1
        fi
    done <"$transaction/persistent-paths"
}

restore_real_previous() {
    local current current_release current_commit prior=none prior_release='' prior_commit=''
    if read_value activation_previous_target; then prior=$REPLY; fi
    if read_value activation_previous_release; then prior_release=$REPLY; fi
    if read_value previous_commit; then prior_commit=$REPLY; fi
    current=$(selected_target)
    if [ "$current" = stable ]; then
        current_release=$(metadata_value "$stable" release || true)
        current_commit=$(metadata_value "$stable" commit || true)
        if [ "$current_release" = "$release_id" ]; then
            if [ -e "$candidate" ] || [ -L "$candidate" ]; then
                echo "::error::Candidate retention path already exists during rollback." >&2
                return 1
            fi
            write_value phase rollback_before_candidate_rename
            mv -T "$stable" "$candidate"
            [ "$(metadata_value "$candidate" release || true)" = "$release_id" ] || { echo "::error::Candidate identity was not retained during rollback." >&2; return 1; }
            write_value phase rollback_after_candidate_rename
            current=none
        elif [ "$prior" != none ] && [ -n "$prior_release" ] && [ -n "$prior_commit" ] \
            && [ "$current_release" = "$prior_release" ] && [ "$current_commit" = "$prior_commit" ]; then
            return 0
        elif [ "$prior" = none ] && [ "$current_release" != "$release_id" ]; then
            # Activation did not reach the first rename; the exact prior real
            # directory is still selected.
            prove_previous_identity stable || return 1
            return 0
        else
            echo "::error::Unexpected real directory is selected during rollback." >&2
            return 1
        fi
    fi
    if [ "$current" = none ] && [ "$prior" != none ]; then
        validate_release_target "$prior" || { echo "::error::Prior release target is invalid during rollback." >&2; return 1; }
        write_value phase rollback_before_prior_rename
        mv -T "$HOME/$prior" "$stable"
        [ "$(metadata_value "$stable" release || true)" = "$prior_release" ] || { echo "::error::Prior release identity was not restored during rollback." >&2; return 1; }
        [ "$(metadata_value "$stable" commit || true)" = "$prior_commit" ] || { echo "::error::Prior release commit was not restored during rollback." >&2; return 1; }
        write_value previous_target stable
        write_value phase rollback_after_prior_rename
        return 0
    fi
    [ "$prior" = none ] && [ "$current" = none ]
}

finalize() {
    if [ "$#" -lt 1 ] || [ "$#" -gt 2 ]; then
        echo "usage: ... finalize <app> <release> <php> [memory-limit]" >&2
        exit 2
    fi
    local php=$1 memory=${2:-} committed=false risk_started=false recovery_required=false policy=maintenance previous=none current current_root recovery_status=0 conversion_target='' conversion_release='' conversion_commit='' layout=release-symlink live_root phase='' served_healthy=false left_serving=false
    validate_memory_limit "$memory"
    if [ ! -d "$transaction" ]; then
        if [ -f "$lock/owner" ] && [ "$(cat "$lock/owner")" = "$release_id" ]; then release_lock || true; fi
        report_status "$php" "$memory"
        return 0
    fi
    if [ ! -f "$lock/owner" ] || [ "$(cat "$lock/owner")" != "$release_id" ]; then
        echo "::warning::Transaction $release_id does not own the current lock; recovery was not attempted." >&2
        report_status "$php" "$memory"
        return 0
    fi
    read_value committed && committed=$REPLY
    read_value risk_started && risk_started=$REPLY
    read_value recovery_required && recovery_required=$REPLY
    read_value failure_policy && policy=$REPLY
    read_value previous_target && previous=$REPLY
    transaction_layout && layout=$REPLY
    read_value phase && phase=$REPLY
    read_value served_healthy && served_healthy=$REPLY
    read_value left_serving && left_serving=$REPLY

    # The action marks only after exact serving identity, site health and
    # application-specific proof, plus a verified/disabled/inconclusive PHP
    # classification. Such a candidate can survive a later read-only failure.
    # Maintenance still applies before that proof. Rollback keeps its meaning.
    #
    # The decision is durable (left_serving) before anything else is written, so
    # a finalizer retried after phase=finalized, or after a failed cleanup that
    # kept the lock, still recognizes it instead of taking the release down.
    if [ "$committed" != true ] && [ "$risk_started" = true ] && [ "$policy" = maintenance ] \
        && { { [ "$served_healthy" = true ] && [ "$phase" = serving ]; } || [ "$left_serving" = true ]; }; then
        live_root=$(selected_candidate_root || true)
        if [ -n "$live_root" ] && require_serving "$php" "$live_root" "$memory" >/dev/null 2>&1; then
            write_value left_serving true
            echo "::error::Deployment failed after release $release_id was serving and healthy; it was left serving and was not committed. Investigate the failing check."
            committed=left-serving
        else
            echo "::warning::The healthy-marked candidate no longer proves serving; applying failure-policy maintenance." >&2
        fi
    fi

    if [ "$committed" = left-serving ]; then
        :
    elif [ "$committed" = true ]; then
        live_root=$(selected_candidate_root || true)
        [ -n "$live_root" ] || recovery_status=1
        if [ "$recovery_status" -eq 0 ]; then require_serving "$php" "$live_root" "$memory" || recovery_status=1; fi
        if [ "$recovery_status" -ne 0 ]; then echo "::error::Committed release no longer proves the exact selected, serving candidate." >&2; fi
    elif [ "$risk_started" = true ]; then
        if [ "$policy" = rollback ] && [ "$previous" != none ]; then
            if [ "$layout" = stable-directory ]; then
                current=$(selected_target)
                if [ "$current" = stable ] && [ "$(metadata_value "$stable" release || true)" = "$release_id" ]; then
                    quiesce_rollback_candidate "$php" "$stable" "$memory" "$previous" || recovery_status=1
                fi
                if [ "$recovery_status" -eq 0 ]; then restore_real_previous || recovery_status=1; fi
                current=$(selected_target)
                if [ "$recovery_status" -eq 0 ] && [ "$current" = stable ]; then
                    artisan_mode "$php" "$stable" up "$memory" || recovery_status=1
                    if [ "$recovery_status" -eq 0 ]; then require_serving "$php" "$stable" "$memory" || recovery_status=1; fi
                    if [ "$recovery_status" -eq 0 ]; then restore_cron || recovery_status=1; fi
                else
                    echo "::error::Rollback did not prove that the prior real directory is selected; refusing artisan up." >&2
                    recovery_status=1
                fi
                if [ "$recovery_status" -eq 0 ]; then echo "Rolled back selection to the retained prior real directory; database changes were not rolled back."; fi
            else
            current=$(selected_target)
            if [ "$current" = ".deployments/$app_name/releases/$release_id" ]; then
                quiesce_rollback_candidate "$php" "$candidate" "$memory" "$previous" || recovery_status=1
                if [ "$recovery_status" -eq 0 ]; then switch_stable "$previous" || recovery_status=1; fi
            fi
            current=$(selected_target)
            if [ "$recovery_status" -eq 0 ] && [ "$current" = "$previous" ]; then
                if [ "$recovery_status" -eq 0 ]; then artisan_mode "$php" "$HOME/$previous" up "$memory" || recovery_status=1; fi
                if [ "$recovery_status" -eq 0 ]; then require_serving "$php" "$HOME/$previous" "$memory" || recovery_status=1; fi
                if [ "$recovery_status" -eq 0 ]; then restore_cron || recovery_status=1; fi
            else
                echo "::error::Rollback did not prove that the prior release is selected; refusing artisan up." >&2
                recovery_status=1
            fi
            if [ "$recovery_status" -eq 0 ]; then echo "Rolled back selection to ${previous##*/}; database changes were not rolled back."; fi
            fi
        else
            current=$(selected_target)
            if [ "$layout" = stable-directory ] && [ "$current" = none ] \
                && { [ "$phase" = activating_before_prior_rename ] || [ "$phase" = activating_after_prior_rename ]; }; then
                # Activation lost power between its two rename boundaries. The
                # database-risk boundary has passed, so finish selecting the
                # exact candidate but keep it in maintenance.
                if [ "$phase" = activating_before_prior_rename ]; then
                    if read_value activation_previous_target && [ "$REPLY" != none ] && validate_release_target "$REPLY"; then
                        [ -d "$HOME/$REPLY" ] && [ ! -L "$HOME/$REPLY" ] || recovery_status=1
                        if [ "$recovery_status" -eq 0 ]; then write_value previous_target "$REPLY"; fi
                    fi
                fi
                [ -d "$candidate" ] && [ ! -L "$candidate" ] || recovery_status=1
                if [ "$recovery_status" -eq 0 ]; then
                    mv -T "$candidate" "$stable" || recovery_status=1
                    if [ "$recovery_status" -eq 0 ]; then selected_candidate_root >/dev/null || recovery_status=1; fi
                    current=$(selected_target)
                fi
            fi
            if [ "$current" != none ] && [ "$current" != invalid ]; then
                current_root=$(root_for_target "$current" || true)
                [ -n "$current_root" ] || recovery_status=1
                if [ "$recovery_status" -eq 0 ]; then artisan_mode "$php" "$current_root" down "$memory" || recovery_status=1; fi
                if [ "$recovery_status" -eq 0 ]; then require_maintenance "$php" "$current_root" "$memory" || recovery_status=1; fi
            fi
            pause_cron || { echo "::error::Could not keep application cron paused." >&2; recovery_status=1; }
            if [ "$recovery_status" -eq 0 ]; then preserve_cron_recovery || recovery_status=1; fi
            echo "Deployment failed after the risk boundary; selected code remains in maintenance."
            if [ "$previous" != none ] && [ "$layout" = release-symlink ]; then
                echo "After confirming schema compatibility, restore with: ln -sfn '$previous' '$stable' && cd '$stable' && '$php' artisan up"
            fi
        fi
    elif [ "$recovery_required" = true ]; then
        # No database-mutating phase began. Restore the exact old selection and
        # serving/cron state, including an interrupted first conversion.
        current=$(selected_target)
        if [ "$previous" = legacy ]; then
            if read_value conversion_target; then conversion_target=$REPLY; fi
            if [ -n "$conversion_target" ] && validate_release_target "$conversion_target"; then
                read_value initial_live_commit
                write_release_metadata "$HOME/$conversion_target" "${conversion_target##*/}" "$REPLY" || recovery_status=1
            fi
            if [ "$current" = none ] && [ -n "$conversion_target" ] && [ "$recovery_status" -eq 0 ]; then
                ln -s "$conversion_target" "$stable" || recovery_status=1
                if [ "$recovery_status" -eq 0 ]; then
                    previous=$conversion_target
                    write_value previous_target "$previous"
                fi
            elif [ "$current" != legacy ]; then
                previous=$current
            fi
        fi
        current=$(selected_target)
        if [ "$layout" = stable-directory ] \
            && { [ "$phase" = converting_symlink ] || [ "$phase" = symlink_removed ]; } \
            && { [ "$current" = none ] || [ "$current" = stable ]; }; then
            if read_value conversion_target; then conversion_target=$REPLY; fi
            if read_value conversion_release; then conversion_release=$REPLY; fi
            if read_value conversion_commit; then conversion_commit=$REPLY; fi
            if [ -n "$conversion_target" ] && validate_release_target_name "$conversion_target" \
                && [ "$conversion_release" = "${conversion_target##*/}" ] \
                && [[ $conversion_commit =~ ^[0-9A-Fa-f]{7,64}$ ]]; then
                if [ "$current" = none ]; then
                    validate_release_target "$conversion_target" || recovery_status=1
                    if [ "$recovery_status" -eq 0 ]; then mv -T "$HOME/$conversion_target" "$stable" || recovery_status=1; fi
                else
                    [ "$(metadata_value "$stable" release || true)" = "$conversion_release" ] || recovery_status=1
                    [ "$(metadata_value "$stable" commit || true)" = "$conversion_commit" ] || recovery_status=1
                fi
                if [ "$recovery_status" -eq 0 ]; then
                    previous=stable
                    write_value previous_release "$conversion_release"
                    write_value previous_commit "$conversion_commit"
                    write_value previous_target stable
                fi
            else
                echo "::error::Interrupted symlink conversion has no valid exact release identity." >&2
                recovery_status=1
            fi
        fi
        current=$(selected_target)
        if [ "$previous" != none ]; then
            [ "$current" = "$previous" ] || { echo "::error::Pre-risk recovery could not prove the prior selection." >&2; recovery_status=1; }
            if [ "$recovery_status" -eq 0 ]; then prove_previous_identity "$current" || recovery_status=1; fi
            if [ "$recovery_status" -eq 0 ]; then
                current_root=$(root_for_target "$current" || true)
                [ -n "$current_root" ] || recovery_status=1
                if [ "$recovery_status" -eq 0 ]; then repair_previous_persistence "$current_root" || recovery_status=1; fi
            fi
            if [ "$recovery_status" -eq 0 ]; then
                artisan_mode "$php" "$current_root" up "$memory" || recovery_status=1
                if [ "$recovery_status" -eq 0 ]; then
                    require_serving "$php" "$current_root" "$memory" || recovery_status=1
                fi
            fi
        fi
        if [ "$recovery_status" -eq 0 ]; then restore_cron || recovery_status=1; fi
        if [ "$recovery_status" -eq 0 ]; then echo "Recovered the pre-risk serving and cron state."; fi
    fi

    report_status "$php" "$memory" || recovery_status=1
    if [ "$recovery_status" -eq 0 ]; then
        write_value phase finalized
        cleanup_releases "$php" "$memory" || recovery_status=$?
    fi
    if [ "$recovery_status" -eq 0 ]; then rm -rf "$transaction" || recovery_status=$?; fi
    if [ "$recovery_status" -eq 0 ]; then release_lock || recovery_status=$?; fi
    if [ "$recovery_status" -ne 0 ]; then echo "::error::Recovery is incomplete; the transaction and lock remain for manual inspection." >&2; fi
    return "$recovery_status"
}

case $command in
    begin) begin "$@" ;;
    capacity) capacity "$@" ;;
    preflight) preflight "$@" ;;
    quiesce) quiesce "$@" ;;
    prepare) prepare "$@" ;;
    risk) risk "$@" ;;
    activate) activate "$@" ;;
    refresh-caches) refresh_caches "$@" ;;
    serve) serve "$@" ;;
    restore-cron) restore_cron_command "$@" ;;
    mark-healthy) mark_healthy "$@" ;;
    unmark-healthy) unmark_healthy "$@" ;;
    commit) commit_release "$@" ;;
    finalize) finalize "$@" ;;
    status) [ "$#" -le 2 ] || exit 2; report_status "${1:-}" "${2:-}" ;;
    *) echo "::error::Unknown atomic release command '$command'." >&2; exit 2 ;;
esac
