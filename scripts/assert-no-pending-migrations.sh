#!/usr/bin/env bash
#
# Fail unless Laravel reports that every discovered migration has run.
#
# Runs ON THE HOST after `artisan migrate --force`:
#
#   bash -s -- <app-dir> <php> <memory-limit> [auth-manager] < scripts/assert-no-pending-migrations.sh
#
# With the literal fourth argument `auth-manager`, it checks an embedded bherila/auth-manager's
# own migrations repository (`artisan auth-manager:migrate --status`) instead of the host's.
set -euo pipefail

if [ "$#" -ne 3 ] && { [ "$#" -ne 4 ] || [ "$4" != auth-manager ]; }; then
    echo "usage: assert-no-pending-migrations.sh <app-dir> <php> <memory-limit> [auth-manager]" >&2
    exit 2
fi

app_dir=$1
php=$2
memory_limit=$3
scope=${4:-host}
deploy_home=${DEPLOY_HOME:-$HOME}

case $app_dir in
    '' | . | .. | /* | *..* | *[!A-Za-z0-9._/-]*) echo "::error::The application path is unsafe." >&2; exit 2 ;;
    .deployments/*/releases/*)
        IFS=/ read -r prefix managed_app releases_component managed_release extra <<<"$app_dir"
        if [ "$prefix" != .deployments ] || [ "$releases_component" != releases ] || [ -n "$extra" ]; then
            echo "::error::The managed release path is malformed." >&2; exit 2
        fi
        case "$managed_app:$managed_release" in *[!A-Za-z0-9._:-]* | :* | *:) echo "::error::The managed release path is malformed." >&2; exit 2 ;; esac ;;
    .* | */*) echo "::error::The application path must be a plain account-home name or a managed release." >&2; exit 2 ;;
esac

case $php in
    /*) ;;
    *)
        echo "::error::PHP binary must be an absolute path, not '$php'." >&2
        exit 2 ;;
esac
if [[ ! $memory_limit =~ ^([1-9][0-9]*[KMGkmg]|-1)?$ ]]; then
    echo "::error::PHP memory limit must be empty, -1, or a positive K/M/G value." >&2
    exit 2
fi

if [ ! -x "$php" ]; then
    echo "::error::PHP binary '$php' is not executable on this host." >&2
    exit 1
fi

cd "$deploy_home/$app_dir"

if [ ! -f artisan ]; then
    echo "::error::~/$app_dir has no artisan file." >&2
    exit 1
fi

if [ "$scope" = auth-manager ]; then
    # The provider's status command lists every migration; only Pending rows fail.
    status_command=(auth-manager:migrate --status --no-ansi)
    label='auth-manager '
    pending_message='Auth-manager migrations remain pending after auth-manager:migrate completed.'
else
    status_command=(migrate:status --pending --no-ansi)
    label=''
    pending_message='Migrations remain pending after migrate completed.'
fi
if [ -n "$memory_limit" ]; then
    status=$("$php" -d "memory_limit=$memory_limit" artisan "${status_command[@]}" 2>&1) || result=$?
else
    status=$("$php" artisan "${status_command[@]}" 2>&1) || result=$?
fi
if [ "${result:-0}" -ne 0 ]; then
    printf '%s\n' "$status" >&2
    echo "::error::Could not read ${label}migration status after migrate completed." >&2
    exit 1
fi

if printf '%s\n' "$status" | grep -Eq '(^|[[:space:]])Pending[[:space:]]*$'; then
    printf '%s\n' "$status" >&2
    echo "::error::$pending_message" >&2
    exit 1
fi

echo "No pending ${label}migrations remain."
