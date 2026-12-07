#!/usr/bin/env python3
"""Run the whole composite action, step by step, against a recording SSH and rsync.

Every step's condition, environment and shell body comes from action.yml; only the
transport is synthetic. The recorded plan is every remote command line, the script fed
on its standard input, every rsync invocation, and the final public/.htaccess.

1. host-profile cpanel (the default) must produce exactly the plan recorded from v2.7.0
   in scripts/fixtures/cpanel-plans.json, for fresh, existing, first-conversion and
   in-place deployments. Regenerate that file only for a deliberate cPanel change:
     git archive <ref> | tar -x -C <dir> && python3 scripts/test-host-profile.py --write <dir>
2. host-profile linux must resolve its own defaults and send what a plain Linux host needs.
3. Invalid profile combinations must fail before any SSH connection.
"""
import ast
import hashlib
import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import sys
import tempfile

REPO = Path(__file__).resolve().parent.parent
GOLDEN = REPO / 'scripts/fixtures/cpanel-plans.json'
COMMIT = '0123456789abcdef0123456789abcdef01234567'
RELEASE = COMMIT[:12] + '-123-1'
REF = re.compile(r'\b(?:inputs|steps|github)(?:\.[A-Za-z0-9_-]+)+')
HTACCESS = '<IfModule mod_rewrite.c>\n    RewriteEngine On\n</IfModule>\n'
HOOKS = {
    'preflight-script': 'hooks/preflight.sh', 'quiesce-script': 'hooks/quiesce.sh',
    'pre-migrate-script': 'hooks/pre-migrate.sh', 'post-deploy-script': 'hooks/post-deploy.sh',
    'pre-activate-script': 'hooks/pre-activate.sh', 'post-activate-script': 'hooks/post-activate.sh',
}
FULL = {
    **HOOKS,
    'verification-script': 'hooks/verify.sh', 'post-finalize-script': 'hooks/finalized.sh',
    'operational-audit': 'true', 'runtime-audit': 'true', 'failure-policy': 'rollback',
    'artisan-memory-limit': '1G', 'health-path': '/up?token=abc', 'artisan-commands': 'view:clear',
    'passport-key-directory': 'storage/app/private/oauth', 'install-cron': 'false',
}
# name -> (input changes, preflight conversion_required, preflight existing_release)
CPANEL_SCENARIOS = {
    'atomic-fresh-defaults': ({}, 'false', 'false'),
    'atomic-existing-full': (FULL, 'false', 'true'),
    'atomic-first-conversion': ({'quiesce-script': 'hooks/quiesce.sh', 'install-cron': 'true',
                                 'webroot-symlink': 'example.test'}, 'true', 'true'),
    'in-place-defaults': ({'deployment-mode': 'in-place'}, 'false', 'false'),
    'in-place-migrations-first': ({'deployment-mode': 'in-place', 'migration-order': 'before-upload',
                                   'pre-migrate-script': 'hooks/pre-migrate.sh',
                                   'verification-script': 'hooks/verify.sh'}, 'false', 'false'),
}

SSH = r'''#!/usr/bin/env python3
import hashlib, json, os, shlex, sys
argv = sys.argv[1:]
data = b'' if sys.stdin is None else sys.stdin.buffer.read()
names = json.loads(open(os.environ['FAKE_SCRIPTS']).read())
digest = hashlib.sha256(data).hexdigest()
name = names.get(digest, ('stdin:' + digest[:16]) if data else '')
with open(os.environ['FAKE_LOG'], 'a') as log:
    log.write(json.dumps({'step': os.environ['FAKE_STEP'], 'ssh': argv, 'stdin': name}) + '\n')
command = argv[-1]
words = shlex.split(command)[4:] if command.startswith('nohup bash -s -- ') else []
text = data.decode('utf-8', 'replace')
out = ''
if name == 'atomic-release.sh' and words:
    if words[0] == 'preflight':
        out = 'conversion_required=%s\nexisting_release=%s\n' % (os.environ['FAKE_CONVERSION'], os.environ['FAKE_EXISTING'])
    elif words[0] in ('status', 'finalize'):
        out = 'live_release=%s\nlive_commit=%s\nlive_state=serving\n' % (words[2], os.environ['FAKE_COMMIT'])
elif name == 'origin-fetch.sh':
    if '_deploy-php-check-' in words[1]:
        out = '8.5|1024M|fpm-fcgi\nORIGIN-META 200|text/plain\n'
    else:
        out = 'Application up\nORIGIN-META 200|text/html\n'
elif name == 'operational-audit.sh' and words and words[-1] == 'generation':
    out = 'runtime-audit generation=current\n'
elif 'echo invalid-candidate' in text:
    out = 'ready\n'
elif 'echo not-a-directory' in text:
    out = 'app\n'
elif 'echo migration-alias' in text:
    out = 'app\n'
sys.stdout.write(out)
'''
RSYNC = r'''#!/usr/bin/env python3
import json, os, sys
with open(os.environ['FAKE_LOG'], 'a') as log:
    log.write(json.dumps({'step': os.environ['FAKE_STEP'], 'rsync': sys.argv[1:]}) + '\n')
'''
VERIFY = '''#!/usr/bin/env bash
env | grep -E '^DEPLOY_(HOST_PROFILE|INSTALL_CRON|CRON_GATE_FILE)=' | sort >>"$FAKE_HOOK_ENV" || true
'''


def load_steps(action_text):
    result = []
    for block in re.split(r'(?=^    - (?:id|name):)', action_text, flags=re.M):
        name = re.search(r'^\s+(?:- )?name: (.+)$', block, re.M)
        if not name:
            continue
        identity = re.search(r'^    - id: (.+)$', block, re.M)
        condition = re.search(r'^      if: (.+)$', block, re.M)
        environment = {}
        match = re.search(r'^      env:\n((?:^        .*\n|^          .*\n)+)', block, re.M)
        if match:
            key = None
            for line in match[1].splitlines():
                if line.startswith('          '):
                    environment[key] += ' ' + line.strip()
                else:
                    key, value = line.strip().split(': ', 1)
                    environment[key] = '' if value == '>-' else value
        match = re.search(r'^      run: (.*)\n', block, re.M)
        assert match, name[1]
        body = match[1]
        if body == '|':
            body = '\n'.join(line[8:] for line in block[match.end():].splitlines())
        result.append(dict(name=name[1], id=identity[1] if identity else None,
                           condition=condition[1] if condition else 'true', env=environment, body=body))
    return result


def defaults(action_text):
    context = {'github.sha': COMMIT, 'github.run_id': '123', 'github.run_attempt': '1'}
    header = action_text.split('\nruns:', 1)[0].split('\ninputs:', 1)[1].split('\noutputs:', 1)[0]
    for block in re.split(r'(?=^  [a-z][a-z0-9-]*:)', header, flags=re.M):
        name = re.match(r'^  ([a-z][a-z0-9-]*):', block)
        if not name:
            continue
        value = re.search(r'^    default: (.*)$', block, re.M)
        text = value[1] if value else ''
        if text.startswith(('"', "'")):
            text = ast.literal_eval(text)
        if text == '|':
            text = '\n'.join(line[6:] for line in block[value.end():].splitlines() if line.startswith('      '))
        context['inputs.' + name[1]] = text
    context.update({'inputs.deploy-dir': 'app', 'inputs.site-url': 'https://site.example.test',
                    'inputs.ssh-host': 'example.test', 'inputs.ssh-username': 'deploy',
                    'inputs.ssh-private-key': 'not-a-key', 'inputs.ssh-known-hosts': 'example.test ssh-ed25519 AAAA'})
    return context


def expression(value, context, success):
    value = value.replace('&&', ' and ').replace('||', ' or ')
    value = value.replace('always()', 'True').replace('success()', str(success))
    if value.strip() == 'true':
        return True
    return eval(REF.sub(lambda m: f'lookup({m[0]!r})', value), {'__builtins__': {}},
                {'lookup': lambda key: context.get(key, ''), 'format': lambda f, *a: f.format(*a)})


def render(value, context, success):
    def one(match):
        result = expression(match[1], context, success)
        return {True: 'true', False: 'false'}.get(result, str(result)) if isinstance(result, bool) else str(result)
    return re.sub(r'\$\{\{\s*(.*?)\s*\}\}', one, value)


def normalize(entry):
    def clean(text):
        text = re.sub(r'_deploy-php-check-[0-9a-f]{32}\.php', '_deploy-php-check-RANDOM.php', text)
        return re.sub(r'^(nohup bash -s -- capacity \S+ \S+ )[0-9]+', r'\1KIB', text)
    if 'ssh' in entry:
        entry['ssh'] = [clean(word) for word in entry['ssh']]
    return entry


def run(action_root, changes, conversion='false', existing='false', runner_env=None):
    """Run every step in order, as a runner would without continue-on-error."""
    action_text = (action_root / 'action.yml').read_text()
    with tempfile.TemporaryDirectory(prefix='host-profile-') as temporary:
        root = Path(temporary)
        checkout, home, binaries, runner = root / 'checkout', root / 'home', root / 'bin', root / 'runner'
        for directory in (checkout, home, binaries, runner):
            directory.mkdir()
        for path in ('app', 'bootstrap', 'config', 'database/migrations', 'public', 'resources', 'routes',
                     'storage', 'vendor', 'hooks'):
            (checkout / path).mkdir(parents=True)
            (checkout / path / '.keep').write_text(path + '\n')
        for path in ('artisan', 'composer.json', 'composer.lock'):
            (checkout / path).write_text(path + '\n')
        (checkout / 'public/.htaccess').write_text(HTACCESS)
        for path in set(HOOKS.values()) | {'hooks/finalized.sh'}:
            (checkout / path).write_text('#!/usr/bin/env bash\n# %s\nexit 0\n' % path)
        (checkout / 'hooks/verify.sh').write_text(VERIFY)
        names = {}
        for script in sorted((action_root / 'scripts').glob('*.sh')):
            names[hashlib.sha256(script.read_bytes()).hexdigest()] = script.name
        for path in sorted(checkout.glob('hooks/*.sh')):
            names[hashlib.sha256(path.read_bytes()).hexdigest()] = 'checkout/' + path.relative_to(checkout).as_posix()
        (root / 'names.json').write_text(json.dumps(names))
        for name, body in (('ssh', SSH), ('rsync', RSYNC), ('sleep', '#!/usr/bin/env bash\nexit 0\n')):
            (binaries / name).write_text(body)
            (binaries / name).chmod(0o700)
        log, hook_env = root / 'log.jsonl', root / 'hook-env'
        log.touch(); hook_env.touch()
        context = defaults(action_text)
        context.update({'inputs.' + key: value for key, value in changes.items()})
        environment = dict(os.environ, HOME=str(home), RUNNER_TEMP=str(runner), GITHUB_ACTION_PATH=str(action_root),
                           PATH=str(binaries) + ':' + os.environ['PATH'], FAKE_SCRIPTS=str(root / 'names.json'),
                           FAKE_LOG=str(log), FAKE_CONVERSION=conversion, FAKE_EXISTING=existing,
                           FAKE_COMMIT=COMMIT, FAKE_HOOK_ENV=str(hook_env), **(runner_env or {}))
        environment.pop('ORIGIN_URL', None); environment.pop('HOST_PROFILE', None)
        success, executed, failures = True, [], {}
        for step in load_steps(action_text):
            condition = step['condition']
            allowed = expression(condition, context, success)
            if 'always()' not in condition and 'success()' not in condition:
                allowed = success and allowed
            if not allowed:
                if step['id']:
                    context['steps.' + step['id'] + '.outcome'] = 'skipped'
                continue
            output = root / 'output'
            output.write_text('')
            env = dict(environment, GITHUB_OUTPUT=str(output), FAKE_STEP=step['name'])
            env.update({key: render(value, context, success) for key, value in step['env'].items()})
            result = subprocess.run(['bash', '-c', render(step['body'], context, success)], env=env, cwd=checkout,
                                    text=True, capture_output=True)
            if step['id']:
                for line in output.read_text().splitlines():
                    key, value = line.split('=', 1)
                    context['steps.' + step['id'] + '.outputs.' + key] = value
                context['steps.' + step['id'] + '.outcome'] = 'success' if result.returncode == 0 else 'failure'
            executed.append([step['name'], result.returncode])
            if result.returncode != 0:
                failures[step['name']] = (result.returncode, result.stdout[-2000:], result.stderr[-2000:])
                success = False
        calls = [normalize(json.loads(line)) for line in log.read_text().splitlines()]
        return dict(steps=executed, calls=calls, htaccess=(checkout / 'public/.htaccess').read_text(),
                    hook_env=hook_env.read_text(), failures=failures, context=context)


def plan(result):
    return dict(steps=result['steps'], calls=result['calls'], htaccess=result['htaccess'])


def cpanel_plans(action_root, extra=None):
    plans = {}
    for name, (changes, conversion, existing) in CPANEL_SCENARIOS.items():
        result = run(action_root, {**changes, **(extra or {})}, conversion, existing)
        assert not result['failures'], (name, result['failures'])
        plans[name] = plan(result)
    return plans


def remote(result, script):
    return [shlex.split(call['ssh'][-1])[4:] for call in result['calls'] if call.get('stdin') == script]


if len(sys.argv) == 3 and sys.argv[1] == '--write':
    GOLDEN.parent.mkdir(exist_ok=True)
    GOLDEN.write_text(json.dumps(cpanel_plans(Path(sys.argv[2]).resolve()), indent=1, sort_keys=True) + '\n')
    print('wrote', GOLDEN)
    sys.exit(0)
assert len(sys.argv) == 1, 'usage: test-host-profile.py [--write <v2-action-root>]'

# 1. The default profile, and an explicit cpanel, send exactly the v2.7.0 plan.
golden = json.loads(GOLDEN.read_text())
for label, extra in (('default', None), ('explicit host-profile cpanel', {'host-profile': 'cpanel'})):
    plans = cpanel_plans(REPO, extra)
    for name in CPANEL_SCENARIOS:
        if plans[name] != golden[name]:
            print(json.dumps(plans[name], indent=1, sort_keys=True))
            raise AssertionError(f'{label}: {name} differs from the recorded v2.7.0 cPanel plan')
        print(f'ok - {label}: {name} matches the v2.7.0 plan ({len(golden[name]["calls"])} remote calls)')
assert '<IfModule LiteSpeed>' in golden['atomic-fresh-defaults']['htaccess']
assert any(call.get('stdin') == 'install-cron.sh' for call in golden['atomic-fresh-defaults']['calls'])

# 2. A plain Linux host with host-managed, marker-gated cron.
LINUX = {'host-profile': 'linux', 'install-cron': 'false', 'cron-gate-file': '.config/app/cron-enabled',
         'origin-url': 'http://127.0.0.1:8080', **HOOKS, 'verification-script': 'hooks/verify.sh',
         'post-finalize-script': 'hooks/finalized.sh', 'operational-audit': 'true', 'runtime-audit': 'true',
         'failure-policy': 'rollback', 'artisan-memory-limit': '1G', 'web-memory-limit': '1G'}
result = run(REPO, LINUX, 'false', 'true')
assert not result['failures'], result['failures']
context = result['context']
assert context['steps.resolve.outputs.php'] == '/usr/bin/php'
assert (context['steps.resolve.outputs.set-php-handler'], context['steps.resolve.outputs.verify-web-php'],
        context['steps.resolve.outputs.install-cron']) == ('false', 'false', 'false')
assert result['htaccess'] == HTACCESS, 'linux writes neither a cPanel handler nor a LiteSpeed block'
names = [name for name, _ in result['steps']]
assert 'Set the web PHP handler in public/.htaccess' not in names
assert "Verify the web handler's PHP version and memory limit" not in names
assert 'Render and validate managed cron before deployment' not in names
assert not remote(result, 'install-cron.sh'), 'install-cron false never installs lines'
atomic = remote(result, 'atomic-release.sh')
assert ['quiesce', 'app', RELEASE, '/usr/bin/php', '1G', '.config/app/cron-enabled'] in atomic, atomic
assert ['restore-cron', 'app', RELEASE] in atomic
assert not any('ea-php' in word for call in result['calls'] for word in call.get('ssh', []))
for words in atomic:
    if words[0] in ('quiesce', 'prepare', 'risk', 'activate', 'serve', 'commit', 'finalize', 'status'):
        assert words[3] == '/usr/bin/php', words
assert remote(result, 'origin-fetch.sh') == [['site.example.test', '/up', '20', 'Application up', 'any',
                                               'http://127.0.0.1:8080']]
assert result['hook_env'].count('DEPLOY_HOST_PROFILE=linux') == 1, result['hook_env']
assert 'DEPLOY_INSTALL_CRON=false' in result['hook_env']
assert 'DEPLOY_CRON_GATE_FILE=.config/app/cron-enabled' in result['hook_env']
print('ok - linux: /usr/bin/php, no .htaccess, no probe, gate passed to quiesce, health from the named origin')

# Opting back into the probe sends it to the same origin, with nginx/PHP-FPM wording available.
result = run(REPO, {'host-profile': 'linux', 'install-cron': 'false', 'verify-web-php': 'true',
                    'origin-url': 'https://127.0.0.1', 'php-binary': '/opt/php85/bin/php'})
assert not result['failures'], result['failures']
probes = remote(result, 'origin-fetch.sh')
assert probes[1][1].startswith('/_deploy-php-check-') and probes[1][3:] == ['', 'php-runtime', 'https://127.0.0.1'], probes
assert all(words[3] == '/opt/php85/bin/php' for words in remote(result, 'atomic-release.sh')
           if words[0] in ('quiesce', 'prepare', 'risk', 'activate', 'serve', 'commit', 'finalize'))
print('ok - linux: explicit verify-web-php probes the named origin; explicit php-binary wins')

# Action-managed cron stays available on a plain host with a crontab.
result = run(REPO, {'host-profile': 'linux', 'install-cron': 'true'})
assert not result['failures'], result['failures']
lines = remote(result, 'install-cron.sh')
assert lines and lines[0][1] == ('* * * * * cd "$HOME/app" && /usr/bin/php -d memory_limit=1G artisan '
                                 'schedule:run > /dev/null 2>&1 # JOB:app-scheduler'), lines
print('ok - linux: install-cron true manages crontab lines with /usr/bin/php')

# The origin override is profile-independent; on cPanel it only changes where checks connect.
result = run(REPO, {'origin-url': 'https://203.0.113.10:8443/'})
assert not result['failures'], result['failures']
assert [words[4:] for words in remote(result, 'origin-fetch.sh')] == [['any', 'https://203.0.113.10:8443/'],
                                                                      ['php-runtime', 'https://203.0.113.10:8443/']]
print('ok - cpanel: origin-url reaches both the health check and the PHP probe')

# 3. Refusals happen in input resolution, before any SSH connection or remote state.
for label, changes in (
        ('unknown host profile', {'host-profile': 'plesk'}),
        ('linux without an explicit install-cron', {'host-profile': 'linux'}),
        ('linux with the cPanel handler', {'host-profile': 'linux', 'install-cron': 'false', 'set-php-handler': 'true'}),
        ('non-boolean install-cron', {'install-cron': 'yes'}),
        ('non-boolean verify-web-php', {'host-profile': 'linux', 'install-cron': 'false', 'verify-web-php': 'on'}),
        ('cron gate with managed cron', {'cron-gate-file': '.config/app/cron-enabled'}),
        ('cron gate in place', {'deployment-mode': 'in-place', 'install-cron': 'false', 'cron-gate-file': '.config/x'}),
        ('cron gate inside the application', {'install-cron': 'false', 'cron-gate-file': 'app/cron-enabled'}),
        ('cron gate inside deployment state', {'install-cron': 'false', 'cron-gate-file': '.deployments/app/x'}),
        ('cron gate escaping home', {'install-cron': 'false', 'cron-gate-file': '.config/../../etc/x'}),
        ('absolute cron gate', {'install-cron': 'false', 'cron-gate-file': '/etc/cron-enabled'}),
        ('origin host name', {'origin-url': 'http://localhost:8080'}),
        ('origin with a path', {'origin-url': 'http://127.0.0.1/up'}),
        ('origin scheme', {'origin-url': 'ftp://127.0.0.1'}),
        ('origin port zero', {'origin-url': 'http://127.0.0.1:0'}),
        ('origin port range', {'origin-url': 'http://127.0.0.1:65536'}),
        ('origin IPv6', {'origin-url': 'http://[::1]:80'})):
    result = run(REPO, changes)
    assert result['steps'][0] == ['Resolve and validate inputs', 2], (label, result['steps'][:2], result['failures'])
    assert not result['calls'], (label, result['calls'])
    print('ok - refused before SSH: ' + label)
print('Host profile composite plans passed.')
