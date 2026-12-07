#!/usr/bin/env bash
# The atomic state machine pauses a host-managed cron gate (a marker file the host's own
# cron wrappers require) exactly as it pauses the application's crontab lines.
# Check helpers are called only through check(), which older ShellCheck reports as SC2317.
# shellcheck disable=SC2016,SC2317,SC2329
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
script="$here/atomic-release.sh"
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
original_path=$PATH
fails=0
gate=.config/app/cron-enabled

check() {
    local name=$1
    shift
    if "$@"; then echo "ok   - $name"; else echo "FAIL - $name"; fails=$((fails + 1)); fi
}

setup() {
    root=$(mktemp -d "$scratch/case.XXXXXX")
    export HOME="$root/home"
    mkdir -p "$HOME/.config/app" "$root/bin"
    export CRONTAB_FILE="$root/crontab" FAIL_MIGRATION=false
    cat >"$root/bin/crontab" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = -l ]; then
    [ -f "$CRONTAB_FILE" ] || { echo 'no crontab for tester' >&2; exit 1; }
    cat "$CRONTAB_FILE"
else
    cp "$1" "$CRONTAB_FILE"
fi
SH
    cat >"$root/bin/php" <<'SH'
#!/usr/bin/env bash
while [ "${1:-}" = -d ]; do shift 2; done
[ "${1:-}" = artisan ] && shift
case ${1:-} in
    -r) [ -f storage/framework/down ] ;;
    down) mkdir -p storage/framework; : >storage/framework/down ;;
    up) rm -f storage/framework/down ;;
esac
SH
    chmod +x "$root/bin/crontab" "$root/bin/php"
    export PATH="$root/bin:$original_path"
    php="$root/bin/php"
    commit=0123456789abcdef0123456789abcdef01234567
    # The host's wrapper line never names the application directory, so only the gate pauses it.
    printf '* * * * * /usr/local/libexec/app-cron scheduler # JOB:host-scheduler\n' >"$CRONTAB_FILE"
    cp "$CRONTAB_FILE" "$root/original-crontab"
    mkdir -p "$HOME/app/storage/framework" "$HOME/app/public" "$HOME/app/vendor" "$HOME/app/bootstrap"
    : >"$HOME/app/artisan"; : >"$HOME/app/vendor/autoload.php"; : >"$HOME/app/bootstrap/app.php"
}

with_marker() {
    printf 'approved by operator\n' >"$HOME/$gate"
    chmod 640 "$HOME/$gate"
    cp -p "$HOME/$gate" "$root/original-marker"
}

marker_restored() {
    [ -f "$HOME/$gate" ] && [ ! -L "$HOME/$gate" ] && cmp -s "$HOME/$gate" "$root/original-marker" \
        && [ "$(stat -c %a "$HOME/$gate")" = 640 ]
}

marker_absent() { [ ! -e "$HOME/$gate" ] && [ ! -L "$HOME/$gate" ]; }

start() {
    local release=$1 policy=${2:-maintenance}
    bash "$script" begin app "$release" "$commit" 7200 3 "$policy" "$commit" storage >/dev/null
    candidate="$HOME/.deployments/app/releases/$release"
    mkdir -p "$candidate/storage/framework" "$candidate/public" "$candidate/vendor" "$candidate/bootstrap"
    : >"$candidate/artisan"; : >"$candidate/vendor/autoload.php"; : >"$candidate/bootstrap/app.php"
    bash "$script" preflight app "$release" '' >/dev/null
}

through_risk() {
    local release=$1
    bash "$script" quiesce app "$release" "$php" '' "$gate" >"$root/quiesce.out" || return 1
    bash "$script" prepare app "$release" "$php" >/dev/null && bash "$script" risk app "$release" "$php" >/dev/null
}

# A healthy deployment removes the gate for the whole transaction and restores it exactly.
setup; with_marker; start healthy
bash "$script" quiesce app healthy "$php" '' "$gate" >"$root/quiesce.out"
check "quiesce removes a present cron gate" marker_absent
check "quiesce reports the gate it paused" grep -Fq "Cron gate ~/$gate was present and is now absent." "$root/quiesce.out"
check "the wrapper's crontab line is left alone" cmp -s "$CRONTAB_FILE" "$root/original-crontab"
bash "$script" prepare app healthy "$php" >/dev/null; bash "$script" risk app healthy "$php" >/dev/null
bash "$script" activate app healthy "$php" >/dev/null
check "the gate stays absent through migration and activation" marker_absent
bash "$script" serve app healthy "$php" >/dev/null
check "serving alone does not restore the gate" marker_absent
bash "$script" restore-cron app healthy >/dev/null
check "restore-cron restores the exact gate, content and mode" marker_restored
bash "$script" commit app healthy "$php" >/dev/null; bash "$script" finalize app healthy "$php" >/dev/null
check "a committed deployment keeps the restored gate" marker_restored
check "the finalized transaction is removed" test ! -e "$HOME/.deployments/app/state/healthy"

# An absent gate is recorded as absent and never created.
setup; start fresh-gate
bash "$script" quiesce app fresh-gate "$php" '' "$gate" >"$root/quiesce.out"
check "quiesce records an absent gate" grep -Fq "Cron gate ~/$gate was absent and is now absent." "$root/quiesce.out"
bash "$script" prepare app fresh-gate "$php" >/dev/null; bash "$script" risk app fresh-gate "$php" >/dev/null
bash "$script" activate app fresh-gate "$php" >/dev/null; bash "$script" serve app fresh-gate "$php" >/dev/null
bash "$script" restore-cron app fresh-gate >/dev/null
bash "$script" commit app fresh-gate "$php" >/dev/null; bash "$script" finalize app fresh-gate "$php" >/dev/null
check "an absent gate is never created" marker_absent

# A failure before the database-risk boundary restores the gate with the old release.
setup; with_marker; start pre-risk
bash "$script" quiesce app pre-risk "$php" '' "$gate" >/dev/null
bash "$script" finalize app pre-risk "$php" >/dev/null
check "pre-risk recovery restores the gate" marker_restored
check "pre-risk recovery serves the old release" test ! -e "$HOME/app/storage/framework/down"

# A failure after the risk boundary keeps the gate removed with the release in maintenance,
# and preserves the original beside the paused crontab lines for manual recovery.
setup; with_marker; start failed-migration
through_risk failed-migration
bash "$script" finalize app failed-migration "$php" >"$root/finalize.out"
check "maintenance after a risky failure keeps the gate removed" marker_absent
check "the original gate is preserved for recovery" cmp -s "$HOME/.deployments/app/recovery/failed-migration.cron-gate" "$root/original-marker"
check "the preserved gate is private" test "$(stat -c %a "$HOME/.deployments/app/recovery/failed-migration.cron-gate")" = 600
check "the finalizer names the preserved gate" grep -Fq "failed-migration.cron-gate" "$root/finalize.out"

# Rollback restores the prior release and its gate.
setup; with_marker; start rolled-back rollback
through_risk rolled-back
bash "$script" activate app rolled-back "$php" >/dev/null
bash "$script" finalize app rolled-back "$php" >/dev/null
check "rollback restores the gate" marker_restored

# A verification failure after cron was restored pauses the gate again.
setup; with_marker; start live-check-failure
through_risk live-check-failure
bash "$script" activate app live-check-failure "$php" >/dev/null; bash "$script" serve app live-check-failure "$php" >/dev/null
bash "$script" restore-cron app live-check-failure >/dev/null
check "the gate returns once serving is proven" marker_restored
bash "$script" finalize app live-check-failure "$php" >/dev/null
check "a later verification failure removes the gate again" marker_absent
check "the re-paused gate is preserved for recovery" cmp -s "$HOME/.deployments/app/recovery/live-check-failure.cron-gate" "$root/original-marker"

# A marker the operator creates during the deployment is left alone by a successful
# restore, and when a later failure pauses cron again it is preserved rather than lost.
setup; start created-during
through_risk created-during
with_marker
bash "$script" activate app created-during "$php" >/dev/null; bash "$script" serve app created-during "$php" >/dev/null
bash "$script" restore-cron app created-during >/dev/null
check "restore leaves a marker created during the pause" marker_restored
bash "$script" finalize app created-during "$php" >/dev/null
check "a later failure pauses the new marker" marker_absent
check "the new marker is preserved for recovery" cmp -s "$HOME/.deployments/app/recovery/created-during.cron-gate" "$root/original-marker"

# A symlinked gate is refused, left in place, and the pre-risk finalizer recovers.
setup; start symlink-gate
printf 'elsewhere\n' >"$root/target"; ln -s "$root/target" "$HOME/$gate"
bash "$script" quiesce app symlink-gate "$php" '' "$gate" >/dev/null 2>&1
check "a symlinked gate fails quiescence" test "$?" -ne 0
check "a symlinked gate is never followed or removed" test -L "$HOME/$gate" -a "$(cat "$root/target")" = elsewhere
bash "$script" finalize app symlink-gate "$php" >/dev/null 2>&1
check "the refused quiescence recovers to serving" test ! -e "$HOME/app/storage/framework/down"

# A failed backup of the marker leaves the original in place and fails quiescence.
setup; with_marker; start backup-fails
cat >"$root/bin/cp" <<'SH'
#!/usr/bin/env bash
case "$*" in *cron-gate-original*) exit 1 ;; esac
exec /bin/cp "$@"
SH
chmod +x "$root/bin/cp"
bash "$script" quiesce app backup-fails "$php" '' "$gate" >/dev/null 2>&1
check "a failed marker backup fails quiescence" test "$?" -ne 0
check "a failed marker backup leaves the original marker" marker_restored
rm -f "$root/bin/cp"
bash "$script" finalize app backup-fails "$php" >/dev/null 2>&1
check "the refused quiescence after a failed backup recovers to serving" test ! -e "$HOME/app/storage/framework/down"

# A marker inside a symlinked directory is refused at removal, as restore would refuse it.
setup; start symlink-dir
mkdir -p "$root/elsewhere"; printf 'approved by operator\n' >"$root/elsewhere/cron-enabled"
rmdir "$HOME/.config/app"; ln -s "$root/elsewhere" "$HOME/.config/app"
bash "$script" quiesce app symlink-dir "$php" '' "$gate" >/dev/null 2>&1
check "a marker in a symlinked directory fails quiescence" test "$?" -ne 0
check "a marker in a symlinked directory is left in place" test -f "$root/elsewhere/cron-enabled"
bash "$script" finalize app symlink-dir "$php" >/dev/null 2>&1
check "the refused symlinked-directory quiescence recovers to serving" test ! -e "$HOME/app/storage/framework/down"

# Invalid gate paths are refused before any cron or application change.
for bad in ../outside /etc/cron-enabled app/cron-enabled .deployments/app/x .config/./x .config/../x 'with space'; do
    setup; with_marker; start invalid
    bash "$script" quiesce app invalid "$php" '' "$bad" >/dev/null 2>&1
    check "quiesce refuses cron gate '$bad'" test "$?" -eq 2
    check "refused gate '$bad' leaves the application serving" test ! -e "$HOME/app/storage/framework/down"
    check "refused gate '$bad' leaves the marker" marker_restored
done

# One transaction cannot switch gates.
setup; start two-gates
bash "$script" quiesce app two-gates "$php" '' "$gate" >/dev/null
printf 'prepared\n' >"$HOME/.deployments/app/state/two-gates/phase"
bash "$script" quiesce app two-gates "$php" '' .config/other >/dev/null 2>&1
check "a transaction refuses a different gate" test "$?" -ne 0

# Without a gate, quiescence records nothing new: cPanel transactions are unchanged.
setup; with_marker; start no-gate
bash "$script" quiesce app no-gate "$php" >/dev/null
check "no gate leaves the marker alone" marker_restored
check "no gate writes no gate state" test -z "$(find "$HOME/.deployments/app/state/no-gate" -mindepth 1 -name '*gate*' -print -quit)"
bash "$script" finalize app no-gate "$php" >/dev/null

echo "failures: $fails"
exit "$fails"
