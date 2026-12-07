#!/usr/bin/env bash
# Static phase-order and v2-interface contract for the composite action.
# shellcheck disable=SC2016
set -uo pipefail

here=$(cd "$(dirname "$0")/.." && pwd)
action="$here/action.yml"
fails=0

check() {
    local name=$1
    shift
    if "$@"; then echo "ok   - $name"; else echo "FAIL - $name"; fails=$((fails + 1)); fi
}

line_of() {
    local text=$1
    { grep -nFx -- "    - $text" "$action" || grep -nFx -- "      $text" "$action"; } | head -1 | cut -d: -f1
}

atomic_default=$(awk '$1 == "deployment-mode:" { found=1 } found && $1 == "default:" { print $2; exit }' "$action")
check "v2 defaults to atomic deployment" test "$atomic_default" = atomic
layout_default=$(awk '$1 == "atomic-layout:" { found=1 } found && $1 == "default:" { print $2; exit }' "$action")
check "atomic deployment defaults to a cPanel-compatible real stable directory" test "$layout_default" = stable-directory
# 2026-10-05: a proxy rule challenging the runner's location answered the health check and the
# PHP probe with its own HTML 200. Both now ask the host's own web server, and health needs text.
health_expect_default=$(awk '$1 == "health-expect:" { found=1 } found && $1 == "default:" { $1=""; sub(/^ /, ""); print; exit }' "$action")
check "health requires Laravel's /up text by default" test "$health_expect_default" = 'Application up'
check "the health check is fetched from the origin, not through the proxy" grep -Fq 'scripts/origin-fetch.sh" >"$raw"' "$action"
check "the health check no longer curls the public URL from the runner" bash -c '! sed -n "/- id: site-health/,/- id: atomic-live-status/p" "$1" | sed "/^[[:space:]]*#/d" | grep -Eq "(^|[;&[:space:]])curl[[:space:]]"' _ "$action"
check "the health text is matched in a file, not at the end of a pipe" grep -Fq 'grep -Fq -- "$HEALTH_EXPECT" "$body"' "$action"
check "the web PHP probe is fetched from the origin" grep -Fq 'origin-fetch.sh' "$here/scripts/verify-web-php.sh"
profile_default=$(awk '$1 == "host-profile:" { found=1 } found && $1 == "default:" { print $2; exit }' "$action")
check "existing callers keep the cPanel host profile by default" test "$profile_default" = cpanel
check "profile defaults are resolved in one step and read from its outputs" bash -c '! grep -Eq "inputs\.(install-cron|set-php-handler|verify-web-php) ==" "$1"' _ "$action"
check "legacy in-place mode remains an explicit branch" grep -Fq "inputs.deployment-mode == 'in-place'" "$action"
check "the selected atomic layout is persisted with the remote transaction" grep -Fq '"$ATOMIC_LAYOUT" "${paths[@]}"' "$action"

recovery=$(line_of 'name: Finalize an explicitly selected interrupted transaction')
begin=$(line_of 'name: Start the remote atomic transaction')
capacity=$(line_of 'name: Verify remote capacity before atomic upload')
upload=$(line_of 'name: Upload the atomic candidate')
preflight=$(line_of 'name: Preflight the atomic conversion and host capacity')
app_preflight=$(line_of 'name: Check application prerequisites before atomic mutation')
conversion_quiesce=$(line_of 'name: Quiesce the selected atomic deployment')
existing_audit=$(line_of 'name: Audit existing operational state before quiescence')
conversion_drain=$(line_of 'name: Drain processes before persistent conversion')
prepare=$(line_of 'name: Prepare shared runtime paths and the atomic candidate')
versioned_quiesce=$(line_of 'name: Quiesce an already-versioned atomic deployment')
versioned_drain=$(line_of 'name: Drain processes before the atomic risk boundary')
risk=$(line_of 'name: Enter the atomic database-risk boundary')
pre_migrate=$(line_of 'name: Run the pre-migrate script')
migrate=$(line_of 'name: Clear config and migrate')
verify_migrations=$(line_of 'name: Verify migrations completed')
verify_provider_migrations=$(line_of 'name: Verify embedded auth-manager migrations completed')
candidate_cache=$(line_of 'name: Cache config and run extra Artisan commands')
post_deploy=$(line_of 'name: Run the post-deploy script')
pre_activate=$(line_of 'name: Run atomic pre-activation checks')
activate=$(line_of 'name: Atomically select the candidate')
stable_cache=$(line_of 'name: Rebuild caches from the stable atomic path')
webroot=$(line_of "name: Ensure the atomic deployment's stable webroot symlink")
cron=$(line_of "name: Install the atomic deployment's cron lines")
post_activate=$(line_of 'name: Run the atomic post-activation script')
serve=$(line_of 'name: Bring the selected atomic release online')
candidate_audit=$(line_of 'name: Audit candidate operational state')
selected_audit=$(line_of 'name: Audit selected operational state before serving')
verification=$(line_of 'name: Run atomic application-specific live verification')
commit=$(line_of 'name: Commit the verified atomic release')
finalize=$(line_of 'name: Recover, unlock and report the atomic deployment')

check "read-only preflight precedes first-conversion mutation" test "$begin" -lt "$preflight" -a "$preflight" -lt "$prepare"
check "application preflight precedes both quiescence paths and database risk" test "$preflight" -lt "$app_preflight" -a "$app_preflight" -lt "$conversion_quiesce" -a "$app_preflight" -lt "$versioned_quiesce" -a "$app_preflight" -lt "$risk"
check "optional application preflight is atomic-only" grep -Fq "if: inputs.deployment-mode == 'atomic' && inputs.preflight-script != ''" "$action"
check "explicit interrupted-transaction recovery precedes a new transaction" test "$recovery" -lt "$begin"
check "explicit recovery must prove serving before a new transaction" grep -Fq 'Interrupted transaction finalized without proving that the selected application is serving' "$action"
check "capacity is enforced before candidate upload" test "$begin" -lt "$capacity" -a "$capacity" -lt "$upload"
check "legacy worker drain precedes first-conversion mutation" test "$preflight" -lt "$conversion_quiesce" -a "$conversion_quiesce" -lt "$conversion_drain" -a "$conversion_drain" -lt "$prepare"
check "versioned worker drain precedes durable risk and migration" test "$prepare" -lt "$versioned_quiesce" -a "$versioned_quiesce" -lt "$versioned_drain" -a "$versioned_drain" -lt "$risk" -a "$risk" -lt "$pre_migrate" -a "$pre_migrate" -lt "$migrate"
check "embedded auth-manager migrations are verified inside the risk boundary, before candidate checks and selection" test "$risk" -lt "$migrate" -a "$migrate" -lt "$verify_migrations" -a "$verify_migrations" -lt "$verify_provider_migrations" -a "$verify_provider_migrations" -lt "$candidate_cache" -a "$verify_provider_migrations" -lt "$post_deploy" -a "$verify_provider_migrations" -lt "$activate"
auth_manager_default=$(awk '$1 == "run-auth-manager-migrations:" { found=1 } found && $1 == "default:" { print $2; exit }' "$action")
check "embedded auth-manager migrations are opt-in" test "$auth_manager_default" = "'false'"
check "embedded auth-manager migrations run in the host's migration invocation" grep -Fq 'commands+=("auth-manager:migrate --force --no-interaction")' "$action"
check "embedded auth-manager migrations refuse the previous-release migration order" grep -Fq "run-auth-manager-migrations requires migration-order 'after-upload'." "$action"
check "candidate-path caching is disabled only for real stable-directory activation" grep -Fq "if: inputs.deployment-mode != 'atomic' || inputs.atomic-layout != 'stable-directory'" "$action"
check "release-symlink and in-place caching retain their pre-activation order" test "$migrate" -lt "$candidate_cache" -a "$candidate_cache" -lt "$post_deploy"
check "candidate post-deploy checks gate activation" test "$post_deploy" -lt "$pre_activate" -a "$pre_activate" -lt "$activate"
check "operational candidate audit gates selection after candidate hooks" test "$pre_activate" -lt "$candidate_audit" -a "$candidate_audit" -lt "$activate"
check "selected operational audit follows stable hooks and precedes serving" test "$post_activate" -lt "$selected_audit" -a "$selected_audit" -lt "$serve"
audit_default=$(awk '$1 == "operational-audit:" { found=1 } found && $1 == "default:" { print $2; exit }' "$action")
check "operational audit preserves existing deployment defaults" test "$audit_default" = "'false'"
check "all audit transports have an independent bounded SSH deadline" test "$(grep -c 'timeout --kill-after=5s 60s ssh -o BatchMode=yes' "$action")" -eq 5
check "existing operational audit rejects drift before quiescence or persistent conversion" test "$preflight" -lt "$existing_audit" -a "$existing_audit" -lt "$conversion_quiesce"
check "fresh installations skip the existing-state audit" grep -Fq "inputs.operational-audit == 'true' && steps.atomic-preflight.outputs.existing_release == 'true'" "$action"
check "stable-directory caches are rebuilt after selection and before stable-path hooks" test "$activate" -lt "$stable_cache" -a "$stable_cache" -lt "$webroot"
check "stable-directory cache rebuild is limited to its layout" grep -Fq "if: inputs.deployment-mode == 'atomic' && inputs.atomic-layout == 'stable-directory'" "$action"
check "cache rebuild runs through the guarded atomic state machine" grep -Fq 'refresh-caches "$DEPLOY_DIR" "$RELEASE_ID"' "$action"
check "the atomic state machine refuses to serve before final-path caches exist" grep -Fq 'Stable-directory caches were not rebuilt from the final selected path.' "$here/scripts/atomic-release.sh"
check "stable hooks finish down and cron starts only after serving proof" test "$stable_cache" -lt "$webroot" -a "$webroot" -lt "$post_activate" -a "$post_activate" -lt "$serve" -a "$serve" -lt "$cron" -a "$cron" -lt "$verification"
health=$(line_of 'name: Verify site health')
status=$(line_of 'name: Read the selected atomic release status')
probe=$(line_of "name: Verify the web handler's PHP version and memory limit")
mark=$(line_of 'name: Record that the selected atomic release served healthily')
inplace_verification=$(line_of 'name: Run application-specific live verification')
check "atomic application proof precedes PHP classification and healthy recording" test "$health" -lt "$status" -a "$status" -lt "$verification" -a "$verification" -lt "$probe" -a "$probe" -lt "$mark"
check "in-place application verification retains its after-PHP timing" test "$probe" -lt "$inplace_verification"
check "normal healthy marker requires successful health and nonempty successful app verification" grep -Fq "inputs.verification-script != '' && steps.site-health.outcome == 'success' && steps.atomic-live-verification.outcome == 'success'" "$action"
check "live verification gates commit" test "$serve" -lt "$verification" -a "$verification" -lt "$commit"
check "pre-verification status requires the exact serving candidate" grep -Fq 'Selected atomic release is not the exact serving candidate' "$action"
check "commit rechecks Laravel serving state" grep -Fq 'commit "$DEPLOY_DIR" "$RELEASE_ID" "$PHP_BINARY"' "$action"
check "the recovery finalizer follows the healthy commit" test "$commit" -lt "$finalize"
check "finalizer uses always()" grep -Fq "if: always() && inputs.deployment-mode == 'atomic'" "$action"
check "nonzero recovery output is captured before status propagation" grep -Fq 'output=$(ssh "$TARGET"' "$action"
check "Passport keys must be covered by persistent state" grep -Fq 'passport-key-directory must be inside a declared persistent-path' "$action"
check "existing apps require an explicit quiescence policy" grep -Fq 'Existing atomic deployments require quiesce-script' "$action"
check "fresh installs never invoke the app quiesce hook" grep -Fq "steps.atomic-preflight.outputs.existing_release == 'true' && inputs.quiesce-script != ''" "$action"
check "unmanaged cron has an explicit restoration phase" grep -Fq 'name: Restore unmanaged atomic cron lines' "$action"
check "candidate and live release outputs are exposed" grep -Fq 'live-state:' "$action"
check "remote deployment scripts never require process substitution" bash \
    "$here/scripts/assert-no-process-substitution.sh" \
    "$here/scripts/atomic-release.sh" "$here/scripts/operational-audit.sh" \
    "$here/scripts/remote-artisan.sh" "$here/scripts/assert-no-pending-migrations.sh" \
    "$here/scripts/configure-env.sh" "$here/scripts/ensure-passport-keys.sh" \
    "$here/scripts/ensure-webroot-symlink.sh" "$here/scripts/install-branding.sh" \
    "$here/scripts/install-cron.sh" "$here/scripts/origin-fetch.sh" "$here/scripts/recover-orphan-remote.sh" \
    "$here/scripts/validate-recover-orphan-inputs.sh"
check "remote upload heredocs never require process substitution" bash \
    "$here/scripts/assert-no-process-substitution.sh" --heredoc REMOTE \
    "$here/scripts/rsync-deploy.sh" "$here/scripts/rsync-migrations.sh" \
    "$here/scripts/rsync-atomic-release.sh" "$here/scripts/run-recover-orphan.sh"

runtime=$(line_of 'name: Audit canonical selected runtime paths')
final_runtime=$(line_of 'name: Audit finalized runtime and transaction state')
final_hook=$(line_of 'name: Run read-only post-finalizer diagnostics')
check "canonical runtime audit gates serving after hooks" test "$post_activate" -lt "$runtime" -a "$runtime" -lt "$serve"
check "read-only finalized audit and hook run after unlocking" test "$finalize" -lt "$final_runtime" -a "$final_runtime" -lt "$final_hook"
check "finalizer diagnostic receives final status" grep -Fq 'DEPLOY_LIVE_COMMIT: ${{ steps.atomic-finalize.outputs.live_commit }}' "$action"
check "finalized audits require successful finalization" grep -Fq "steps.atomic-finalize.outcome == 'success'" "$action"

post_finalize_validation=$(grep -nF 'verification-script post-finalize-script; do' "$action" | head -1 | cut -d: -f1)
check "missing post-finalizer scripts fail before acquiring the production lock" test "$post_finalize_validation" -lt "$begin"
check "post-finalizer diagnostics use the bounded retry runner" grep -Fq 'bash "$GITHUB_ACTION_PATH/scripts/run-post-finalize-hook.sh"' "$action"
# 2026-10-27: a host-side SIGHUP killed an executed import mid-run while the SSH connection
# was still alive, stranding a site after the risk boundary. Every deploy-path remote shell
# starts with SIGHUP ignored, which its PHP children and the application's hooks inherit.
# Orphan recovery is excluded: its remote script traps HUP to restore state on purpose.
deploy_path_remote_files=("$action" "$here"/scripts/*.sh)
check "deploy-path remote shells are started under nohup" bash -c '
    sites=$(grep -h -c "\"nohup bash -s" "$@" | awk "{ s += \$1 } END { print s }")
    [ "$sites" -ge 40 ] && ! grep -n "\"bash -s" "$@" | grep -v "/scripts/test-"
' _ "${deploy_path_remote_files[@]}"
echo "failures: $fails"
exit "$fails"
