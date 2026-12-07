# shared-cpanel-deployment

One GitHub Action that deploys a Laravel application to versioned releases on a **shared cPanel
account**: several applications, one account home, one crontab. The default validates a candidate
before a failure-safe same-filesystem directory activation and preserves the previously selected code. Every step that
touches shared state is scoped to this application: its release tree, stable path, crontab lines and
runtime data.

It replaces the deploy YAML that each application used to carry, and the lessons those copies learned
the hard way are built in rather than remembered.

The same action deploys to a **plain Linux account** (its own web server and PHP-FPM pool, no cPanel
tools) with `host-profile: linux`; see [Plain Linux host](#plain-linux-host).

Atomic-mode framework probes are CI-tested against Laravel 12 and 13. Those are the supported Laravel
majors for the versioned release state machine; older applications should remain pinned to a compatible
action revision or use the explicit in-place escape hatch until upgraded.

## Usage

```yaml
deploy:
  runs-on: ubuntu-24.04-arm
  needs: test
  environment: prod
  steps:
    - uses: actions/checkout@<sha> # v7
      with:
        persist-credentials: false
    - uses: shivammathur/setup-php@<sha> # v2
      with:
        php-version: '8.5'
    - run: composer install --no-dev --no-interaction --prefer-dist --optimize-autoloader
    - uses: pnpm/action-setup@<sha> # v6
    - run: pnpm install --frozen-lockfile && pnpm run build

    - uses: bherila/shared-cpanel-deployment@<full commit sha> # v2
      with:
        ssh-host: ${{ secrets.SSH_HOST }}
        ssh-username: ${{ secrets.SSH_USERNAME }}
        ssh-private-key: ${{ secrets.SSH_PRIVATE_KEY }}
        ssh-known-hosts: ${{ secrets.SSH_KNOWN_HOSTS }}
        deploy-dir: example-laravel
        site-url: https://example.bherila.net
```

That is a complete atomic deploy. With the defaults it:

1. writes the key and **pinned** host key for one SSH alias (nothing else in `~/.ssh/config` changes);
2. adds cPanel's `ea-php85` handler and a LiteSpeed `php_value memory_limit 1024M` to `public/.htaccess`,
   unless the file already sets them;
3. acquires an application-scoped remote lock, enforces upload headroom, and uploads into
   `~/.deployments/example-laravel/releases/<release-id>`;
4. preflights the stable path, persistent data, webroot, filesystem and disk/quota information before
   changing the legacy layout;
5. quiesces a legacy deployment before its one-time runtime-data move, shares `storage`, copies the
   live `.env` forward into the candidate, and checks non-empty `APP_KEY`, `APP_ENV` and `APP_URL`;
6. pauses this application's cron, puts the old selected release in maintenance, runs candidate
   migrations, confirms none remain pending, and runs candidate checks;
7. retains the old real application directory, renames the candidate into its stable place, rebuilds
   Laravel caches from that final path, and runs post-activation work while maintenance remains enabled;
8. brings the candidate up, proves it serves, then installs/restores cron and verifies HTTP, PHP and
   any application verification script before committing
   the release and cleans old releases;
9. always reports which release and commit are selected and whether they are serving or in maintenance.

Pin the action to a full commit SHA. The job holds a key that reaches every application on the account.
Every pre-v2 consumer is SHA-pinned, so moving to v2 is a deliberate layout migration rather than an
implicit behavior change.

## Inputs

| Input | Default | |
|---|---|---|
| **Connection** | | |
| `ssh-host`, `ssh-username`, `ssh-private-key`, `ssh-known-hosts` | required | Host keys are never trusted on first use. |
| `host-profile` | `cpanel` | `cpanel` or `linux`. The profile only changes defaults, resolved in one place: `php-binary`, `set-php-handler`, `verify-web-php` and `install-cron`, plus whether `public/.htaccess` is touched. See [Plain Linux host](#plain-linux-host). |
| `ssh-alias` | `cpanel-deploy` | Returned as the `ssh-target` output for your own steps. Every call through the alias shares one multiplexed connection (`ControlMaster auto`, `ControlPersist 15m`), so a deploy authenticates once instead of tripping a host's per-source connection-rate limit partway through. |
| **Application** | | |
| `deploy-dir` | required | Plain directory name under the account home. Never a webroot. |
| `site-url` | required | https URL whose host names the site for the health and PHP checks. Each origin request has one deadline covering SSH, local address discovery and HTTP. Both are fetched from the host's own web server under that name (`curl --resolve` to its own addresses, over SSH), not through any proxy or CDN in front of it, so a proxy rule that challenges the runner's location cannot answer for the application. |
| `php-version` | `8.5` | Web handler, CLI binary and the PHP check. |
| `php-binary` | `/opt/cpanel/ea-php85/root/usr/bin/php` | Derived from `php-version`. cPanel's default `php` is older. `host-profile: linux` defaults to `/usr/bin/php`. |
| `deployment-mode` | `atomic` | Safe v2 versioned releases. `in-place` is the explicit v1 escape hatch. |
| `atomic-layout` | `stable-directory` | Keeps `~/<deploy-dir>` real for cPanel/LiteSpeed. `release-symlink` is the v2.0 compatibility layout for proven hosts. |
| `persistent-paths` | `storage` | Runtime files or directories shared by atomic releases; declare every server-authoritative path. |
| `retain-releases` | `3` | Minimum 2, or `0` to remove inactive code after verified finalization. Selected code and incomplete transactions are always protected. |
| `deploy-lock-timeout` | `21600` | Diagnostic expected duration stored with the lock. v2 never takes over an aged lock automatically. |
| `recovery-release-id` | empty | Explicitly finalize that interrupted transaction before a new deploy, proceeding only after the selected application is proven serving. |
| `failure-policy` | `maintenance` | `rollback` opts into serving prior code after DB changes and requires expand/contract compatibility. |
| `initial-live-commit` | — | Exact revision required for the first conversion of an existing in-place app. |
| **Upload** | | |
| `paths` | the standard Laravel tree | Newline-separated, relative to the checkout. |
| `excludes` | — | Extra rsync excludes, e.g. an application data directory under `storage/app`. |
| `keep-runtime-storage` | `true` | In-place mode only. Atomic mode shares `persistent-paths`. |
| `set-php-handler` | `true` (cpanel) | `host-profile: linux` never writes `.htaccess` and refuses `true`. |
| `web-memory-limit` | `1024M` | Empty leaves `.htaccess` alone (the PHP check then requires 128M). With `host-profile: linux` it is only the PHP check's minimum; set the pool's `memory_limit` on the host. |
| `webroot-symlink` | — | e.g. `ucadmin.example.com` → `<deploy-dir>/public`. A real directory there fails; it is never deleted. |
| **.env** | | |
| `env-source` | — | File under the account home installed as `.env` (600) each deploy, e.g. `.config/svc/deployment.env`. |
| `app-env`, `app-url`, `app-debug` | — | Set these keys when given; empty leaves them alone. |
| `env-values` | — | `KEY=value` lines to set. **Not for secrets**: use `env-source`. |
| `required-env-keys` | `APP_KEY` `APP_ENV` `APP_URL` | The deploy stops before migrating if any is missing or empty. |
| `env-assert` | — | Exact `KEY=value` lines that must be present after `.env` updates, for deployment-profile and similar boundaries. |
| **Persistent runtime files** | | |
| `passport-key-directory` | — | Relative path containing Passport's two OAuth keys. Atomic mode requires it to be covered by `persistent-paths`. |
| `branding-source` | — | Private directory below `~/.config/` copied into `public/branding` after upload. Empty skips branding. |
| `branding-files` | four standard files | Plain names required in the source and copied atomically. |
| **Artisan** | | |
| `run-migrations` | `true` | `migrate --force`, followed by an assertion that none remain pending. |
| `run-auth-manager-migrations` | `false` | For a host embedding `bherila/auth-manager`: `auth-manager:migrate --force --no-interaction` right after the host's `migrate`, in the same Artisan invocation and path, then an assertion that no provider migration remains pending. Independent of `run-migrations`. Refuses `migration-order: before-upload`. See [Embedded auth-manager](#embedded-auth-manager). |
| `runtime-audit` | `false` | Atomic stable-directory only: read-only canonical cached paths and persistent database audit after final-path hooks, and again after finalization with serving/lock/inventory checks. Missing runtime leaves fail; nothing is provisioned. |
| `post-finalize-script` | — | Runner-side read-only diagnostic after successful atomic finalization, with finalizer `DEPLOY_*` status. |
| `operational-audit` | `false` | Atomic only: independent pending-migration assertion and read-only configured queue/failed-job aggregate reporting before selection and again before serving. |
| `migration-order` | `after-upload` | In-place compatibility only. Atomic mode always migrates the candidate and rejects `before-upload`. |
| `artisan-memory-limit` | — | Optional K/M/G CLI limit. Positive finite values must fit signed 64-bit bytes. `-1` remains supported when both optional audits are disabled; audits reject it before SSH. |
| `artisan-commands` | — | Extra invocations after `config:cache`, e.g. `view:clear`. |
| `preflight-script` | — | Atomic-only, read-only host prerequisite checks after built-in preflight and before either quiescence path, persistent conversion or DB risk. Gets `<candidate-path> <php> <stable-path>`; candidate environment/shared paths are not prepared yet. Empty preserves existing behavior. |
| `quiesce-script` | — | After cron pause/old-code maintenance and before conversion or DB risk; wait for running workers here. Gets `<candidate-path> <php> <stable-path>`. |
| `allow-unverified-quiescence` | `false` | Explicit assertion that an existing app owns no process requiring drain. Fresh installs skip this requirement. |
| `pre-migrate-script` | — | Immediately after the durable DB-risk marker, before migration. Gets `<candidate-path> <php> <stable-path>`. |
| `post-deploy-script` | — | Atomic candidate validation before selection. In-place retains v1 after-cron timing. Same arguments. |
| `pre-activate-script` | — | Final atomic candidate check. Gets `<candidate-path> <php> <stable-path>`. |
| `post-activate-script` | — | Stable-path work after selection and before `artisan up`. It must leave Laravel down and must not start cron/workers. Gets `<stable-path> <php> <candidate-path>`. |
| **Cron** | | |
| `install-cron` | `true` (cpanel) | `host-profile: linux` requires an explicit `true` or `false`. `false` installs nothing; atomic mode still pauses this application's own crontab lines (and `cron-gate-file`) around the release change and restores them afterwards. |
| `cron-gate-file` | — | Account-home path of a marker file that host-managed cron wrappers require, e.g. `.config/example/cron-enabled`. Atomic mode removes it while cron is paused and restores the original; an absent marker is never created. Requires `install-cron: false`. |
| `cron-memory-limit` | `1G` | Applied to every managed Artisan scheduler and worker line that does not set an explicit limit. The cPanel CLI default is 128M. |
| `scheduler-log` | `/dev/null` | Or a path inside the application, e.g. `storage/logs/scheduler.log` (appended). |
| `cron-lines` | the scheduler line | Replaces the default. Each must `cd "$HOME/<deploy-dir>"` and end in `# JOB:<id>`. Artisan lines inherit `cron-memory-limit`. |
| `extra-cron-lines` | — | Added alongside the scheduler line, same rules. Use this for queue workers; they inherit `cron-memory-limit` too. |
| **Verification** | | |
| `operational-audit` | `false` | Bounded read-only migration and aggregate queue audits; backlog need not be empty. |
| `runtime-audit` | `false` | Canonical runtime paths before serving and serving/lock/inventory/database proof after finalization; atomic stable-directory only. |
| `post-finalize-script` | — | Runner-side read-only diagnostic after successful finalization, with finalizer `DEPLOY_*` status. |
| `health-path` | `/up` | Empty skips. Without `origin-url`, paths with a query are fetched only from the domain’s cPanel binding; missing bindings fail without sending credentials to fallback vhosts. Query values are omitted from health logs. |
| `health-expect` | `Application up` | Complete origin response bodies are limited to 256 KiB; PHP runtime records are limited to 512 bytes. Text the health body must contain; empty accepts any 2xx. A proxy's challenge or error page is a 2xx too, so keep it set. |
| `origin-url` | — | `http(s)://<IPv4>[:port]` where the host's own web server answers for `site-url`, e.g. `http://127.0.0.1:8080`. When set, the health check and PHP probe connect only there (`curl --connect-to`), keeping `site-url`'s host name in the request and TLS SNI; no address is discovered, and a health query may be sent there. |
| `verify-web-php` | `true` (cpanel), `false` (linux) | The probe is a temporary PHP file under `public/`, so the vhost must execute PHP files there. The fetch retry budget is 75 seconds including SSH and host discovery. Probe creation and cleanup each have a separate 20-second SSH bound. Complete wrong-runtime responses fail definitively; HTML from another host address is skipped. |
| `verification-script` | — | Runner-side live checks after `artisan up`, with deployment details in `DEPLOY_*`, including `DEPLOY_HOST_PROFILE`, `DEPLOY_INSTALL_CRON` and `DEPLOY_CRON_GATE_FILE` so a verifier can skip crontab expectations the host owns. |

Configured hook files must exist and be readable in the checkout before SSH setup.
When cron installation is enabled, the action renders and validates the complete managed
cron lines on the runner before any remote transaction. Both deployment modes install
those same digest-checked bytes; disabled cron ignores its unused rendering inputs.

Outputs: `ssh-target`, `php-binary`, `release-id`, `live-release`, `live-commit` and `live-state`.

The web PHP check requires the temporary probe's exact runtime response. Fetch failures and
malformed responses (including HTTP 200 HTML pages from routing or intermediary errors) get up to eight
attempts with backoff under one 75-second deadline and a maximum 20 seconds per request. A valid response with
the wrong PHP version or insufficient memory fails immediately. Malformed-response diagnostics show
the HTTP status and MIME type, never the response body; check document-root and proxy routing if the
probe never returns its fields. The temporary remote probe and local response file are removed on exit.

## Atomic release contract

The stable path and cron working directory do not change. By default the path is a real directory,
because some cPanel/LiteSpeed vhosts return a host-level 404 when an application-directory ancestor is
a symlink:

```text
~/example-laravel/                         # selected release; always a real directory when present
~/.deployments/example-laravel/
  releases/<candidate-release-id>/         # before activation
  releases/<retained-prior-release-id>/    # after activation
  shared/storage/
  state/<incomplete-release-id>/
  deploy.lock/
```

The release id contains the source revision, GitHub run id and attempt. Each release also has a
`.deploy-release` metadata file. Final status resolves the real stable directory or compatibility symlink and metadata; it does
not assume that the attempted candidate became live. `live-state` distinguishes `serving`,
`maintenance`, `absent` and `unavailable`.

Before upload, the action compares local candidate size with remote free space and requires twice that
size plus a 256 MiB staging reserve. A reliably numeric account quota is enforced too; otherwise quota
is explicitly report-only while the filesystem gate remains mandatory. On first conversion, the
read-only preflight reports stable/webroot links, persistent types and symlinks, and filesystem devices.
The guarded conversion enters maintenance, pauses cron, drains workers, moves runtime data into
`shared`, and records exact metadata on the unchanged real directory. A candidate failure before the
database-risk boundary restores that same code. Activation is a guarded, recoverable two-rename
transition: it retains the real old directory under `releases/`, then moves the prepared candidate into
the stable name. It is not a single atomic directory exchange; the stable path is briefly absent between
the two same-filesystem renames while the application and its cron are quiesced. Durable state brackets
both boundaries: interruption before the first leaves old code selected down; interruption between them
completes exact candidate selection down; interruption after the second proves the selected candidate.

`atomic-layout: release-symlink` preserves the v2.0 selection mechanism only for hosts where the vhost
has been proven to follow a symlinked application-directory ancestor. A normal `stable-directory`
deployment also migrates an existing managed v2.0 symlink while quiesced: it removes only the proven
managed link and moves its exact target to the stable real path before database risk. If an operator
has already restored a real stable copy while retaining the same managed release as recovery evidence
(the SVC recovery shape), activation preserves that copy and retains the selected directory under a
unique transaction-scoped name; neither is overwritten.

`persistent-paths` accepts existing standalone regular files and directories. Neutral runtime files
such as `runtime/state.bin` and non-code public assets such as `public/ohif` may be declared. Laravel
code roots and entry points (`app`, `bootstrap`, `config`, `routes`, `resources`, `vendor`, public entry
points/builds, migrations, package/build manifests, Composer metadata and `artisan`) are refused. A
declared path absent from both the selected release and candidate is also refused: the action never
guesses whether it should create a file or directory. On later deployments the selected release must
already link every declaration to managed shared state; preparation validates this without a
maintenance blip and refuses unexpected repair or mutation.

Do not persist a lone SQLite file. SQLite may have adjacent `-wal`, `-shm`, or `-journal` sidecars, so
sharing only `database/database.sqlite` can lose committed data during activation or cleanup; `.sqlite`
paths are rejected. Before v2 conversion, quiesce every writer, checkpoint the database, relocate it
into a wholly persistent runtime directory (for example below `storage`), update `DB_DATABASE`, and
persist that directory. Do not share all of `database/`, because it contains release migrations.

`.env` is deliberately **not** shared. With no `env-source`, the selected release's private `.env` is
copied into the candidate before changes and checks. With `env-source`, that server-owned file is
installed into the candidate. Thus configuration changes cannot affect selected old code before
activation.

### Hook phases and paths

Hook paths are safe paths relative to `$HOME`, never arbitrary absolute paths:

- candidate: `.deployments/<deploy-dir>/releases/<release-id>`;
- stable: `<deploy-dir>`.

The atomic order is:

0. after upload and built-in read-only preflight, run `preflight-script <candidate> <php> <stable>`
   when configured, before any maintenance/cron pause or persistent conversion. The hook must be
   read-only and secret-safe: inspect prerequisite metadata, not configuration/key contents. A
   failure aborts before database risk; the unconditional finalizer releases the transaction lock.
   This hook is not run in in-place mode, and it cannot replace validation at the later use site;
1. for first conversion only, pause cron, put selected old code in maintenance, run
   `quiesce-script <candidate> <php> <stable>`, and convert persistent paths;
2. configure candidate environment, persistent Passport keys and branding;
3. for an already-versioned or fresh app, pause cron/old code now and run `quiesce-script`; first
   conversion remains quiesced from step 1;
4. persist the database-risk marker, then run `pre-migrate-script <candidate> <php> <stable>`;
5. migrate and assert no pending migrations on the candidate (then, with `run-auth-manager-migrations`,
   the embedded provider's migrations and their assertion); for `release-symlink`, cache config and
   run `artisan-commands` there as before;
6. run `post-deploy-script <candidate> <php> <stable>` and `pre-activate-script` with the same args;
7. re-prove old and candidate maintenance, retain old code and select the candidate with guarded
   same-filesystem renames; for `stable-directory`, rebuild config and run `artisan-commands` from the
   final stable path so Laravel never serves absolute paths cached under the staging release path;
   revalidate/create `webroot-symlink`, then run `post-activate-script <stable> <php> <candidate>` while
   maintenance remains;
8. run `artisan up`, prove Laravel is serving, and only then install or restore application cron;
9. run site health, prove the exact selected atomic identity, run `verification-script` on the runner,
   and then check web PHP. In-place mode retains its after-PHP application verification timing.

The runner verification environment includes `DEPLOY_SSH_TARGET`, `DEPLOY_PHP_BINARY`, `DEPLOY_DIR`,
`DEPLOY_STABLE_DIR`, `DEPLOY_CANDIDATE_DIR`, `DEPLOY_SITE_URL`, `DEPLOY_RELEASE_ID`,
`DEPLOY_SOURCE_COMMIT`, `DEPLOY_LIVE_RELEASE`, `DEPLOY_LIVE_COMMIT`, `DEPLOY_LIVE_STATE` and
`DEPLOYMENT_MODE`.

`post-activate-script` is a trusted maintenance-only hook. It must not call `artisan up`, install cron,
or start a scheduler or worker; the action re-proves maintenance when the hook returns. Express managed
scheduled work with `cron-lines` and `extra-cron-lines`, which are installed only after serving is proven.

Every remote step, including each hook, runs in a shell started as `nohup bash -s`. The shell
ignores SIGHUP, and so do the Artisan commands and processes it starts. A hangup signal sent on the
host therefore cannot kill a migration or an import midway and strand the site in maintenance.

That protection stops at two kinds of program:
- anything that installs its own SIGHUP handler, such as a PHP command using `pcntl_signal`;
- anything started through GNU `timeout`, which catches SIGHUP and resets it to its default action
  in the child it runs. The action's runtime audit runs its PHP as `timeout … nohup php` for this
  reason, and a hook that wraps long work in `timeout` should do the same.

A hook can no longer install a hangup handler of its own, because bash cannot trap a signal that was
ignored on entry. Orphan recovery is the exception: it still runs without `nohup`.

An existing app must provide `quiesce-script` by default. The five initial consumers use it to wait for
workers or assert that no app-owned PHP process remains. Set `allow-unverified-quiescence:true` only
when the application contract proves it never owns a scheduler, queue worker, or other long-running
process; the explicit acknowledgment is intentionally visible in review. Fresh installs need neither.

### Failure boundary

Failures before the database-risk boundary restore selected code and cron to serving state. Recovery
intent is persisted before either is first changed, including during one-time conversion. An app that
is already intentionally in Laravel maintenance is refused before mutation; v2 never silently brings
it up. Immediately before `pre-migrate-script`, the durable risk marker is written only after cron is
paused, old code is down, and the worker-drain hook passed. From that point until candidate activation
and `artisan up`, no release is intentionally served. A failed or partially applied migration under
the default `failure-policy: maintenance` leaves
the **old selected release** in maintenance. A failure after selection leaves the candidate selected in
maintenance, unless the action proved the exact serving candidate, passed configured `health-path`
and a nonempty application-specific `verification-script`, then classified web PHP as verified,
explicitly disabled, or inconclusive. HTTP 200 alone never grants this exception: the application
verifier must prove its public contract and fail on intermediary/error responses. An inconclusive
PHP probe after that application proof leaves the candidate serving, uncommitted and with its cron;
the run still fails. Missing/failed application verification, disabled health, probe usage errors,
and definitive wrong PHP/memory never grant preservation. No healthy marker is written before the
PHP classification, so even failed defensive revocation cannot turn a definitive mismatch into
an eligible inconclusive result. The exception applies only to `failure-policy: maintenance`;
`rollback` behaves as configured. The paused application cron lines are preserved privately under
`~/.deployments/<deploy-dir>/recovery/<release-id>.cron` for manual recovery, even after the deployment
transaction unlocks. Selection and service state are always reported separately.

`failure-policy: rollback` restores the retained prior directory (or prior stable symlink in the
compatibility layout), prior app cron lines and serving state.
If selected candidate code cannot bootstrap to enter maintenance, recovery can use the exact
retained prior release when both releases share the managed storage directory and that prior
release uses file-backed maintenance. It proves the retained identity before executing prior code,
keeps a pre-bootstrap maintenance response during restoration, then verifies prior code is serving.
It does not and cannot roll back the database. Use it only when every migration in the release follows
an expand/contract plan compatible with the prior code. Otherwise inspect the failure and schema before
performing a manual code rollback.

One app-scoped remote transaction is allowed at a time. Automatic age-based takeover is forbidden: a
long migration can outlive any lease, and overlapping it is unsafe. After proving the owning workflow
and remote processes have stopped, an operator must recover/remove an abandoned lock deliberately.
Every successfully finalized failure becomes retention-eligible; cleanup preserves the live release,
the prior release and genuinely incomplete transactions by default. Set `retain-releases: '0'` to
discard inactive code, including the prior release, after verified finalization. This does not remove
the rollback copy while a deployment is in progress, or any evidence after incomplete recovery.
With zero retained history, a later manual rollback requires a new deployment of an earlier commit.

Initialization prepares unique private lock, transaction and candidate directories before publishing
canonical names. Every owner/start/timeout and transaction record is built with exclusive, descriptor-bound
writes through its held private directory. Publication verifies each file inode and the exact regular
inventory; canonical names never supply adopted identities. Ownership checks read the owner through a
held directory and finish by rechecking its canonical inode. Metadata inventory records identities
observed after exclusive creation inside invocation-private 0700 directories. These checks assume
competing deploys respect those private directories; they cannot exclude arbitrary writes by other
processes with the same account credentials. Failures before upload
clean up only proven directories from this invocation. Cleanup detaches each directory inside its
original parent without allocating new directories or metadata files, then removes only metadata with
recorded creation identities through a working directory bound to its verified inode. Unknown entries
retain the blocker. The canonical lock remains held through all candidate/transaction cleanup; a second
evidence scan after acquisition refuses waiters whose initial scan preceded a cleanup failure. It never recursively deletes a pathname:
replacement releases, transaction payloads and owner records remain untouched. Final `rmdir` can only
remove an empty directory; POSIX does not offer an inode-conditional empty-directory removal.

Changed ancestors, replacement directories, an incomplete owner record, or failed cleanup retain the
lock and recovery evidence for deliberate inspection. An incomplete owner before publication remains
private; later `begin` refuses hidden `.begin-cleanup-*` evidence in control, releases or state until
it has been inspected and deliberately recovered. A persistent metadata-allocation failure does not
prevent cleanup when ownership is proven.

For an exact managed real stable directory left in file maintenance with no lock and
an empty transaction-state directory, the separate [orphan recovery action and runbook](recover-orphan/README.md)
provide an explicitly confirmed operation. Normal deployment continues refusing
intentional maintenance. Recovery keeps application cron paused, owns the canonical
lock through cache preparation and application serving verification, and can restore
the exact saved maintenance bytes without bootstrapping Laravel after interruption.

## What the guards refuse

**Upload.** Atomic mode (`scripts/rsync-atomic-release.sh`) only writes the exact empty candidate created
by the lock-owning transaction. In-place mode (`scripts/rsync-deploy.sh`) retains the v1 destination
guards. `--delete` removes whatever the upload does not contain, and the account home holds other
applications and cPanel's own directories.

- An empty, hidden, `.`/`..`, or non-plain `deploy-dir`, or one cPanel owns (`public_html`, `www`, `mail`,
  `etc`, `logs`, `tmp`, `ssl`…). Empty would make the destination the account home.
- Absolute upload paths, `..`, and paths missing from the checkout.
- A destination that is not **absent, empty, or already contains `artisan`**. It is inspected over SSH
  first, so a typo that names another application's directory, a symlink, or a file stops the deploy.
- `.env` is always excluded.

**Crontab** (`scripts/install-cron.sh`). Piping `crontab -l` into `crontab -` has replaced a whole account
crontab when the read came back empty under CageFS. So the installer takes a lock, reads to a file and
stops if the read fails, keeps a backup in `~/.crontab-backups/`, replaces only lines that run from this
application's directory or carry its job ids, installs from a file, and reads back. A hand-installed
legacy line for the application is replaced rather than left running beside the managed one.

**`.env`** (`scripts/configure-env.sh`). Changes are applied to a copy and installed only when something
changed, after the previous file is saved to `~/.env-backups/<deploy-dir>/` (outside the deploy
directory, where `--delete` would remove it). Atomic candidates use that same application-scoped
namespace, not a separate directory per release. Backup directories are mode 700 and files mode 600;
unique names prevent changes in the same second overwriting one another. After a successful change,
only the ten most recent helper-created backups for that application are retained, across releases.
Unrelated files, symlinks, and old release-local backup directories are left untouched; review those
legacy directories separately if migrating from an older action. Exact assertions fail before the
candidate `.env` is installed. Values are never printed.

**Persistent Passport and branding files.** Atomic mode refuses a Passport directory not covered by a
declared persistent path. Passport setup keeps an existing complete signing pair,
creates keys only when neither file exists, and refuses a half-present pair, then makes both files
0600; it boots the application only to create a missing pair. After config caching, inside the atomic
risk boundary and before activation, a verify step requires the uploaded application to build
Passport's authorization and resource servers, changing nothing. Passport
refuses a key file other users can read, and an application may load keys from somewhere other than
the declared directory; either would otherwise fail every token request after activation while `/up`
and unauthenticated MCP probes still pass. The failure names a fixed reason or the exception class,
never a host path. A configured branding
source must be a real directory below `~/.config/`; every named source must be a nonempty regular file.
Files are copied through same-directory temporary files into `public/branding`, and the private source
remains outside the guarded application upload.

**Webroot symlink** (`scripts/ensure-webroot-symlink.sh`). Creates or repoints a symlink; never removes
a real file or directory, which may be another domain's document root or its AutoSSL challenge files.

**Legacy migration-first deployments** (`deployment-mode: in-place`, `migration-order: before-upload`). The action accepts this only for
an existing Laravel deployment. It verifies that the application and migration directories are real,
uploads candidate migration files without `--delete`, installs the configured environment, runs the
pre-migrate hook and migrations against the previous release, and confirms none remain pending before
the main upload begins. Migrations used this way must remain compatible with the previous release.
`run-auth-manager-migrations` is refused with this order: the previous release's `vendor/` may not
contain the provider, or may carry its older migrations.

## Application-specific steps

Keep them in the application's repository and pass them as hooks, or run them in your own workflow steps
against the `ssh-target` output:

```yaml
    - id: deploy
      uses: bherila/shared-cpanel-deployment@<sha>
      with:
        # …
        env-source: .config/svc/deployment.env
        excludes: |
          svc-blobs
          /storage/app/private/oauth/
        quiesce-script: scripts/deploy/wait-for-workers.sh
    - run: ssh ${{ steps.deploy.outputs.ssh-target }} "cd ~/svc-laravel && …"
```

An existing identity provider that needs schema expansion before code, persistent Passport keys and
an optional private branding bundle can keep that policy declarative:

```yaml
    - uses: bherila/shared-cpanel-deployment@<sha>
      with:
        # connection, deploy-dir and site-url omitted
        env-source: .config/identity/deployment.env
        env-assert: AUTH_MANAGER_PROFILE=resource
        passport-key-directory: storage/app/private/oauth
        branding-source: ${{ vars.BRANDING_SOURCE }}
        excludes: |
          .db-credentials
          /public/branding/
```

### Embedded auth-manager

A host that installs `bherila/auth-manager` in embedded mode owns a second migrations repository: the
provider's tables live on the `auth-manager` connection, and the host's `php artisan migrate` never runs
them. Opt in, and every deploy runs the provider's migrations too:

```yaml
    - uses: bherila/shared-cpanel-deployment@<sha> # v2.7.0 or later
      with:
        # connection, deploy-dir and site-url omitted
        run-auth-manager-migrations: true
```

The action then runs `auth-manager:migrate --force --no-interaction` directly after the host's
`migrate --force`, in the same remote Artisan invocation: the same candidate path, PHP binary,
`artisan-memory-limit` and freshly cleared configuration. A failure stops the deploy at the first
failing command, exactly like a failed host migration. Afterwards `auth-manager:migrate --status` must
list no pending provider migration. Both run inside the atomic database-risk boundary, before
`post-deploy-script`, `pre-activate-script` and selection, so `failure-policy` applies to them as it does
to the host's migrations: `rollback` is safe only if the provider's migrations are also compatible with
the prior release. In in-place mode they run at the host migration's after-upload position.

The input is a fixed opt-in, not a probe: enable it only for hosts that always embed the provider. The
default `false` sends exactly the same commands as before.

Set `artisan-memory-limit: 1G` when the application exceeds the host's CLI default. The limit applies
to atomic maintenance/serving probes, lifecycle `down`/`up`, migration execution, the pending-migration
assertion, config caching, Passport key generation, and every command in `artisan-commands`.

Leave `BRANDING_SOURCE` empty for the application's default theme. When set, point it at a directory
such as `.config/identity/branding`; keep the canonical files there rather than inside the rsync target.

## Plain Linux host

`host-profile: linux` targets a Linux account that is not managed by cPanel: a web server such as nginx
in front of a PHP-FPM pool that runs as the account, a system PHP CLI, and the usual coreutils. The
atomic release machinery, persistent paths, hooks, audits, recovery and reporting are identical to
the cPanel profile; only host-specific defaults change, and they are resolved once in the action's
first step:

| | `cpanel` | `linux` |
|---|---|---|
| `php-binary` default | `/opt/cpanel/ea-php<ver>/root/usr/bin/php` | `/usr/bin/php` |
| `public/.htaccess` | cPanel handler and LiteSpeed `memory_limit` appended | never touched; `set-php-handler: true` is refused |
| `verify-web-php` default | `true` | `false` |
| `install-cron` default | `true` | none: say `true` or `false` |
| Error hints | cPanel handler, LiteSpeed `php_value` | PHP-FPM pool, `php_admin_value` |

`origin-url` and `cron-gate-file` work with either profile.

### Prerequisites

- The SSH user is the account that owns `~/<deploy-dir>` and `~/.deployments/<deploy-dir>`, and the
  PHP-FPM pool serving the site runs as (or can read) that account. The web server's document root is
  `~/<deploy-dir>/public`; with the default `stable-directory` layout that path never changes.
- `bash`, GNU coreutils (`stat -c`, `mv -T`, `timeout`), `flock`, `rsync`, `curl` and a `crontab`
  command for the account. Atomic mode always takes the crontab lock and pauses lines that
  `cd "$HOME/<deploy-dir>"`, even when `install-cron` is `false`.
- No sudo is needed. PHP-FPM is not reloaded: with `opcache.validate_timestamps=1` (the default) new
  code is picked up because files are replaced under the same path. If the pool disables timestamp
  validation, reload it from `post-activate-script`, which runs while the release is still in
  maintenance; that needs whatever reload permission the host grants the account.
- The health check needs a way to reach the vhost from the host itself. If the web server listens
  only on loopback, on plain HTTP behind a tunnel, or on an address `hostname -I` does not report,
  set `origin-url`.
- The web PHP probe needs a vhost that passes any `public/*.php` to PHP-FPM. A vhost that executes
  only `index.php` (Laravel's recommended configuration) returns 404 for the probe, so leave
  `verify-web-php` off there and prove the runtime with `preflight-script` and `verification-script`.

### Cron owned by the host

Some hosts install the account crontab themselves: one line per job calling a wrapper that exits
without doing anything unless a marker file such as `~/.config/<app>/cron-enabled` exists (and the
application is present). Use `install-cron: false` so the action never writes those lines, and
`cron-gate-file` so atomic deployments pause them: the marker is removed (and its bytes and mode kept in
the transaction) before maintenance, and put back exactly when cron would be restored. A failure that
leaves the release in maintenance keeps it removed and preserves the original as
`~/.deployments/<deploy-dir>/recovery/<release-id>.cron-gate`, next to any paused crontab lines. A
marker that was absent stays absent: deploying never enables cron. Wrapper lines that do not name
the application directory are not otherwise touched.

Verification hooks receive `DEPLOY_INSTALL_CRON=false` and `DEPLOY_CRON_GATE_FILE`, so checks that
expect managed `# JOB:` lines can assert the host's lines and gate instead.

### Inputs for a plain Linux host

```yaml
- uses: bherila/shared-cpanel-deployment@<full commit sha>
  with:
    host-profile: linux
    ssh-host: ${{ secrets.SSH_HOST }}
    ssh-username: ${{ secrets.SSH_USERNAME }}
    ssh-private-key: ${{ secrets.SSH_PRIVATE_KEY }}
    ssh-known-hosts: ${{ secrets.SSH_KNOWN_HOSTS }}
    deploy-dir: example-laravel
    site-url: https://app.example.test
    origin-url: http://127.0.0.1:80        # where the host's own web server answers
    php-version: '8.5'                     # php-binary defaults to /usr/bin/php
    env-source: .config/example/deployment.env
    install-cron: false                    # the host owns the crontab lines
    cron-gate-file: .config/example/cron-enabled
    web-memory-limit: 1G                   # only used if verify-web-php is turned on
    quiesce-script: scripts/deploy/quiesce.sh
    verification-script: scripts/deploy/verify-live.sh
```

### Migration checklist from cPanel

1. Prepare the host: account, document root `~/<deploy-dir>/public`, PHP-FPM pool with the
   `memory_limit` the application needs, `env-source` file, database and cache services, and the
   host's cron wrappers with their marker absent.
2. Pin the release that has `host-profile`, then add `host-profile: linux` and set `install-cron`
   explicitly. Remove `set-php-handler`; a `php-binary` pointing at `/opt/cpanel/...` must go too.
3. Point `ssh-*` secrets at the new account and its pinned host key.
4. Set `origin-url` if the vhost is not reachable over HTTPS on one of the host's own addresses.
5. Decide `verify-web-php` from the vhost configuration (see Prerequisites).
6. Move cron: either keep `install-cron: true` (the action writes `cd "$HOME/<deploy-dir>"` lines with
   `/usr/bin/php`), or use the host's wrappers with `install-cron: false` and `cron-gate-file`. Never
   both, or the scheduler runs twice. Update verifiers that read `crontab -l` to branch on
   `DEPLOY_INSTALL_CRON`.
7. A first deployment to an empty account is a fresh install: no `initial-live-commit`, no quiescence
   requirement. Data copied from the old host belongs in `persistent-paths` locations under
   `~/.deployments/<deploy-dir>/shared/` before that deployment.
8. Keep the old host's cron and writers stopped once the new host is authoritative, and create the
   cron marker only after that.
9. Orphan recovery (`recover-orphan`) has no profile: pass `php-binary: /usr/bin/php`, and remove the
   cron marker yourself first, because its `cron=paused` check reads only the crontab.

## Migrating an existing deploy job to v2

Before repinning, inventory every server-authoritative regular file and directory. Keep `storage` and
add all top-level application data to `persistent-paths`; do not assume an rsync `excludes` pattern is
a persistence declaration. Move candidate-safe validation to `post-deploy-script` or
`pre-activate-script`, stable-path activation/import work to `post-activate-script`, managed scheduled
work to `cron-lines` or `extra-cron-lines`, and live OAuth/MCP/HTTP checks to `verification-script`.
Use `quiesce-script` to wait for non-cancelling
old workers after maintenance and cron pause. Add non-cancelling workflow concurrency so two runs do
not compete before reaching the remote lock.

The initial rollout covers personal-site, SVC, PHR, Games and UC. auth-manager and e-sign remain on
their pinned v1 commits pending their own persistence and identity-profile reviews. Every rollout
should first use `failure-policy: maintenance`, verify the reported live release/commit and state, then
check migrations, cron/scheduler/workers, queues, OAuth/MCP where applicable, `/up`, PHP and memory.

The old checklist remains relevant for the explicit in-place escape hatch:

- Delete the `Append to .htaccess` step and `htaccess-append.txt`, or leave them: an existing handler for
  the same PHP is kept, and a handler for a different PHP fails the deploy rather than adding a second.
- Delete the SSH, rsync, artisan and cron steps. Move per-app rsync excludes to `excludes`.
- If the account crontab has a hand-installed line for the app, the first deploy replaces it with the
  tagged line; `~/.crontab-backups/` has the previous crontab.
- If an existing deploy ran `migrate` without `--force`, check `APP_ENV` first.

## Running the scripts outside the main action

Diagnostic or pilot jobs sometimes need this repository's scripts (`scripts/configure-ssh.sh`,
`scripts/operational-audit.sh`) or its files (tests that read `action.yml`). **Do not check this
repository out separately.** Dependabot updates the commit SHA in a `uses:` line but cannot update a
checkout `ref:`, so every bump leaves the checkout on the old commit and your diagnostics or tests
quietly run different tooling from what you deploy with. Use a sub-action instead: GitHub downloads the
whole repository at the pinned SHA, and Dependabot keeps that pin current like any other `uses:`.

`tooling` returns the absolute repository root at the pinned commit (it contains `action.yml` and
`scripts/`) and fails if that path does not:

```yaml
- id: tooling
  uses: bherila/shared-cpanel-deployment/tooling@<sha> # vX.Y.Z
- run: bash "${{ steps.tooling.outputs.path }}/scripts/operational-audit.sh" ...
```

The path is read-only by convention; never write into it.

`configure-ssh` runs `scripts/configure-ssh.sh` and leaves exactly the SSH alias, key, pinned
`known_hosts` and multiplexing settings the main action writes, so a job connects identically. All five
inputs are required and are passed through `env:`, never interpolated into a shell command. The alias
must not already exist in `~/.ssh/config`. The `target` output is the alias:

```yaml
- id: ssh
  uses: bherila/shared-cpanel-deployment/configure-ssh@<sha> # vX.Y.Z
  with:
    alias: pilot-deploy
    host: ${{ secrets.SSH_HOST }}
    username: ${{ secrets.SSH_USERNAME }}
    private-key: ${{ secrets.SSH_PRIVATE_KEY }}
    known-hosts: ${{ secrets.SSH_KNOWN_HOSTS }}
- run: ssh "${{ steps.ssh.outputs.target }}" true
```

To migrate, delete the second `actions/checkout` (with `repository:` and `ref:`) and replace its uses
with the two sub-actions above. Pin both with the same SHA as the main action.

## Optional operational audit and next release adoption

Enable `operational-audit: 'true'` on atomic deployments after pinning the next reviewed shared-action
release (do not move existing SHA pins implicitly). The default stays disabled for compatibility.
The action first audits an existing selected app under the owned deployment lock before quiescence,
persistent conversion or database risk (fresh installs skip this gate). Missing applicable tables or
existing migration drift therefore abort before taking a healthy old release down. It then audits
after migrations and candidate hooks, before selection,
and again from the selected final path after cache refresh and stable hooks, before `artisan up`.
It discovers pending migrations independently of `run-migrations`; even a no-migration deployment
must have no discovered pending migration. Framework migration discovery/repository connections are
honored; no migration is run by this audit.

Queue reporting honors the selected `queue.default` connection/driver, its configured database
connection/table, and the independent failed-job driver/database/table. Only aggregate database
`COUNT(*)` queries and migration metadata reads are issued: no payloads, queue names, connection names,
table names, credentials, or exception messages are emitted. Nonempty queues and failed-job history
are observations, **not a reason to fail deployment**. Missing applicable tables/configuration and SQL
errors fail closed. Laravel's query builder quotes configured identifiers, including hyphens, spaces,
leading digits and schema qualification; alias, wildcard and JSON-expression syntax is refused.
No table identifier is interpolated into raw SQL. Applications must separately define any backlog/error policy.

`sync`/`null`/`deferred`/`background` report `no-persistent-queue` with `not-counted`, never a misleading zero. External queue
drivers report `external`/`not-counted`; this is **not a health assertion or a completed count audit**.
Consumers using external queues/failed-job stores need an explicit application-specific read-only
count/health verifier. Database failed jobs are counted independently, including when the active queue is synchronous, deferred or background.
Unrecognized custom drivers fail closed rather than guessing applicability.

The host must provide an absolute coreutils `timeout` binary. PHP is bounded to 30 seconds with a
two-second TERM/KILL grace, finite configured memory (empty uses 256M; `-1` is refused), file-backed
input/output with an 8192-block file-size limit, and a single validated output line of at most 512 bytes.
Framework bootstrap is trusted application code; any captured stdout/stderr is withheld unless it
matches the fixed aggregate protocol. No descendant can keep an SSH pipe open through audit I/O.
Generated config is decoded using a bounded scalar-array grammar before bootstrap; executable cache
content and noncanonical numeric literals (including octal or overflowing integer spellings) are
rejected without execution. Canonical `var_export` integers and finite floats preserve both their
value and PHP type, including `PHP_INT_MIN` and signed floating-point zero. Laravel loads a private regenerated snapshot of those decoded
bytes, not the original cache file, preventing a validation/re-require race. No live cache is changed.
Selection follows Laravel 12/13 precedence: an existing externally selected or default cache
suppresses dotenv loading. When that initial path is absent, the framework's dotenv phase runs
once (including externally selected `APP_ENV` files), then the audit resolves any dotenv-only
`APP_CONFIG_CACHE`. Externally supplied cache paths retain precedence over dotenv. The captured
absence of an unchanged path is preserved, so a late-created original cache is never loaded.
A selected absent cache loads source configuration through a private absent path. A custom
pre-bound environment bootstrapper or a cache-path override that cannot be isolated fails closed.
The canonical `runtime-audit` remains stricter: it requires the selected real
`bootstrap/cache/config.php` under the stable directory and explicitly rejects custom cache paths.
Services, packages, routes and events cache paths are also frozen to private scratch paths before
application creation. Package/provider manifests are regenerated there from trusted candidate source
and Composer metadata; writable original bootstrap caches are never executed or changed.
Real-time facades preserve alias/container behavior but are regenerated from the trusted framework
stub in private scratch files after strict PHP namespace validation; original shared storage facade
cache PHP is never loaded. Existing registered alias callbacks are replaced without changing storage
or other runtime paths.
An unapplied stored schema dump also fails the migration assertion when the migration repository is
missing or empty, even if schema pruning removed every historical PHP migration. Detection mirrors
Laravel's default connection and `.dump`-before-`.sql` schema path selection without importing schema.

For personal-site, SVC, PHR, Games and UC adoption, enable this input explicitly and retain each
application's scheduler/worker, identity and OAuth/MCP assertions. Record aggregate outputs plus
the exact live commit/state on the normal deployment. Establish queue applicability rather than
inferring it from absence of a managed worker. UC remains paused until its owner authorizes rollout.

The real Laravel 12/13 integration deliberately creates a SQLite table then throws from a
nontransactional migration, **only inside an isolated temporary application/database**. It exercises
stable-directory finalization and proves exact prior metadata/real directory/storage containment,
maintenance, paused/recoverable cron, and preservation of the partially applied schema. This proves
code-selection safety, not availability or database rollback. Never deliberately fail a production
migration; incompatible schema risk correctly leaves the old selected code down.

## Development

```sh
shellcheck scripts/*.sh
bash scripts/test-atomic-release.sh
bash scripts/test-atomic-begin-cleanup.sh
python3 scripts/test-atomic-begin-waiter.py
bash scripts/test-action-contract.sh
python3 scripts/test-early-validation.py
bash scripts/test-no-process-substitution.sh
python3 scripts/test-live-verification.py
bash scripts/test-recover-orphan.sh
bash scripts/test-recover-orphan-contract.sh
bash scripts/test-install-cron.sh
bash scripts/test-prepare-cron-lines.sh
bash scripts/test-rsync-atomic-release.sh
bash scripts/test-rsync-deploy.sh
bash scripts/test-rsync-migrations.sh
bash scripts/test-htaccess.sh
bash scripts/test-verify-web-php.sh
bash scripts/test-origin-fetch.sh
python3 scripts/test-linux-origin.py
python3 scripts/test-host-profile.py
bash scripts/test-cron-gate.sh
bash scripts/test-configure-env.sh
bash scripts/test-assert-no-pending-migrations.sh
bash scripts/test-remote-artisan.sh
bash scripts/test-operational-audit.sh
bash scripts/test-ensure-passport-keys.sh
bash scripts/test-install-branding.sh
python3 scripts/test-sub-actions.py
```

`bash scripts/test-real-laravel-passport.sh '^13.0'` proves the Passport check against a real
skeleton with real Passport, including a refused 0644 key outside the declared directory.

The real Laravel 12/13 harness also runs the orphan recovery integration against its
temporary managed application, including actual local HTTP application identity,
generated cache isolation, direct rollback with broken bootstrap, and a later normal
deployment. Never run its deliberately failed migration scenario against production.

`python3 scripts/test-host-profile.py` runs every composite step against a recording SSH and rsync and
requires the cPanel profile to send exactly the plans recorded from v2.7.0 in
`scripts/fixtures/cpanel-plans.json` (remote command lines, the scripts fed to them, rsync arguments and
`public/.htaccess`). A deliberate cPanel change regenerates that file from the new tree, as the test's
docstring describes, and the diff shows exactly what callers will see change.

`python3 scripts/test-linux-origin.py` drives `origin-fetch.sh` and `verify-web-php.sh` with real curl
against a loopback nginx-like server (name-based vhost, plain HTTP and TLS, `index.php`-only and
PHP-file routing).

Release by tagging `vX.Y.Z`; callers pin the tag's commit SHA.

Remote shell scripts must avoid process substitution: CageFS hosts may not expose
`/dev/fd` to commands consuming the generated paths. The action contract checks the
remote deployment scripts with ShellCheck's parser for both input and output forms,
while allowing ordinary redirects, comparisons and quoted data. Check a new remote
helper with `bash scripts/assert-no-process-substitution.sh path/to/helper.sh` and
include that invocation in its contract harness. Runner upload helpers also contain
quoted remote shell heredocs; `--heredoc REMOTE` extracts and parses every named
body, refusing absent or incomplete payloads. Their actual SSH payloads have input,
output and read-loop mutation fixtures. This is a runner/CI check; it adds
no ShellCheck dependency to the remote host.

### Canonical runtime audit

Set `runtime-audit: true` for atomic `stable-directory` deployments. After final-path
cache refresh and post-activation hooks, the action validates the exact release/commit,
real stable/control/shared ancestors, declared persistent link targets, and the selected
`bootstrap/cache/config.php`. Cached PHP is decoded as bounded scalar data using the
operational audit's existing parser; it is never executed. View source paths must exist;
compiled views, file sessions, file-cache data/locks, and logging parents must be existing
canonical directories with the required runtime write access. Nested aliases, vanished
releases, path traversal, wrong kinds and symlink escapes fail with fixed key/root/type/reason
labels. Storage cache paths are classified as disk-relative; active local storage cache disks additionally
require a canonical existing root and data leaf. Explicit Monolog stdout/stderr/output
streams and `/dev/null` are typed separately from file targets.

The repeated audit after successful finalization also proves serving state, no
`deploy.lock`, an empty durable `state/` inventory, zero pending migrations and a persistent
database location (SQLite must be a real file under managed shared storage; remote database
names are checked without printing them). Queue diagnostics remain aggregate counts.
Neither audit creates missing runtime directories or consumes queued work. Any provisioning
must be a separate guarded operation. Both SSH (60s) and PHP (30s) have independent deadlines
and file-backed output limits. A post-finalizer diagnostic failure reports an unhealthy
workflow without mutating an already finalized serving release.
The read-only post-finalizer hook and its generation probes share a 120-second total
deadline. A failing hook is retried once only after proving the same generation and
an absent lock; any observed supersession ends the earlier diagnostic immediately.
Hooks must remain read-only and safe to repeat.

The same audit is reusable through a bounded SSH invocation of `scripts/operational-audit.sh`
with `<app> <absolute-php> <memory> <expected-release> <expected-commit> <persistent-paths>
<selected|finalized>`. Application-specific key and cron assertions belong in
`post-finalize-script`. Failed deployments still run the unconditional recovery finalizer;
success-only diagnostic steps never override recovery.

Post-finalizer diagnostics use a durable `generation` marker written under the
transaction lock at every `begin`. If another writer has started, finalized audits
report `generation=superseded` and the hook wrapper skips/reclassifies the diagnostic
instead of failing an earlier healthy deployment. The marker remains even if the
newer transaction restores the prior code and removes its lock/state. This preserves
read-only post-unlock checks without a race against legitimate next writers. Unlimited
lifecycle memory (`-1`) uses a bounded 256M limit for audits. SQLite stable-path and
relative configuration is resolved through declared managed persistent links; exact
declared persistent log-file links are accepted too.
