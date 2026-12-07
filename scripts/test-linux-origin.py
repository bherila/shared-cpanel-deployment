#!/usr/bin/env python3
"""Real curl against a loopback, nginx-like origin, as on a plain Linux host.

The fixture server answers only for its server_name (any other Host is dropped without a
response, like nginx's `return 444` default server), routes /up to the application, and
either passes every PHP file under public/ to "PHP-FPM" or, like Laravel's recommended
vhost, only index.php. It listens on plain HTTP (a loopback vhost behind a tunnel) and on
TLS with a self-signed certificate, recording the SNI name it was asked for.
"""
import http.server
import os
from pathlib import Path
import shutil
import ssl
import subprocess
import tempfile
import threading

HERE = Path(__file__).resolve().parent
SITE = 'site.example.test'
REQUESTS = []


class NginxLike(http.server.BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    docroot = None
    php_files = False
    memory = '1G'

    def log_message(self, *args):
        pass

    def reply(self, status, body, content_type):
        data = body.encode()
        self.send_response(status)
        self.send_header('Content-Type', content_type)
        self.send_header('Content-Length', str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        host = (self.headers.get('Host') or '').split(':')[0]
        path = self.path.split('?', 1)[0]
        exists = path.endswith('.php') and (self.docroot / path.lstrip('/')).is_file()
        REQUESTS.append(dict(host=host, path=self.path, existed=exists))
        if host != SITE:
            self.close_connection = True  # nginx `return 444`: no response at all
            return
        if path == '/up':
            self.reply(200, '<!DOCTYPE html><title>Up</title>Application up', 'text/html')
        elif path.endswith('.php') and path != '/index.php':
            if self.php_files and exists:
                self.reply(200, '8.5|%s|fpm-fcgi' % self.memory, 'text/plain')
            else:
                self.reply(404, '<html><title>404 Not Found</title></html>', 'text/html')
        else:
            self.reply(404, '<html><title>Not Found</title></html>', 'text/html')


def executable(path, body):
    path.write_text('#!/usr/bin/env bash\n' + body)
    path.chmod(0o700)


with tempfile.TemporaryDirectory(prefix='linux-origin-') as directory:
    root = Path(directory)
    home, binaries = root / 'home', root / 'bin'
    docroot = home / 'app/public'
    docroot.mkdir(parents=True)
    binaries.mkdir()
    NginxLike.docroot = docroot
    subprocess.run(['openssl', 'req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-keyout', str(root / 'key.pem'),
                    '-out', str(root / 'cert.pem'), '-days', '1', '-subj', '/CN=origin.invalid'],
                   check=True, capture_output=True)
    plain = http.server.ThreadingHTTPServer(('127.0.0.1', 0), NginxLike)
    secure = http.server.ThreadingHTTPServer(('127.0.0.1', 0), NginxLike)
    names = []
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(root / 'cert.pem', root / 'key.pem')
    context.sni_callback = lambda sock, name, ctx: names.append(name)
    secure.socket = context.wrap_socket(secure.socket, server_side=True)
    for server in (plain, secure):
        threading.Thread(target=server.serve_forever, daemon=True).start()
    http_origin = 'http://127.0.0.1:%d' % plain.server_port
    https_origin = 'https://127.0.0.1:%d' % secure.server_port
    # Discovery must never run when an origin is named; fail loudly if it does.
    for name in ('uapi', 'hostname'):
        executable(binaries / name, 'echo discovered >>"$HOME/discovered"\nexit 1\n')
    # The host runs the remote half: execute the SSH command locally, as the account.
    executable(binaries / 'ssh', 'exec bash -c "${!#}"\n')
    executable(binaries / 'sleep', 'exit 0\n')
    env = dict(os.environ, HOME=str(home), PATH=str(binaries) + ':' + os.environ['PATH'])

    def fetch(path, origin, expect=''):
        result = subprocess.run(['bash', str(HERE / 'origin-fetch.sh'), SITE, path, '5', expect, 'any', origin],
                                env=env, capture_output=True, text=True, timeout=30)
        assert result.returncode == 0, result.stderr
        body, _, meta = result.stdout.rstrip('\n').rpartition('\n')
        return body, meta

    try:
        body, meta = fetch('/up', http_origin, 'Application up')
        assert meta == 'ORIGIN-META 200|text/html' and 'Application up' in body, (body, meta)
        assert REQUESTS[-1]['host'] == SITE
        print('ok - plain HTTP loopback origin answers /up under the site name')

        body, meta = fetch('/up?token=abc', http_origin, 'Application up')
        assert meta == 'ORIGIN-META 200|text/html' and REQUESTS[-1]['path'] == '/up?token=abc', (meta, REQUESTS[-1])
        print('ok - a health query reaches the named origin')

        body, meta = fetch('/up', https_origin, 'Application up')
        assert meta == 'ORIGIN-META 200|text/html' and names[-1] == SITE, (meta, names)
        print('ok - TLS origin is asked for the site name over SNI; its certificate is not verified')

        result = subprocess.run(['bash', str(HERE / 'origin-fetch.sh'), 'other.example.test', '/up', '5', '', 'any',
                                 http_origin], env=env, capture_output=True, text=True, timeout=30)
        assert result.stdout.endswith('ORIGIN-META 000|\n'), result.stdout
        print('ok - a name the origin does not serve is no answer')

        def probe(php_files, memory='1G', minimum='1G'):
            NginxLike.php_files, NginxLike.memory = php_files, memory
            start = len(REQUESTS)
            result = subprocess.run(['bash', str(HERE / 'verify-web-php.sh'), 'fixture', 'app', 'https://' + SITE, '8.5',
                                     minimum], env=dict(env, HOST_PROFILE='linux', ORIGIN_URL=http_origin,
                                                        WEB_PHP_PROBE_WINDOW='8'),
                                    capture_output=True, text=True, timeout=60)
            assert not list(docroot.glob('_deploy-php-check-*')), 'the probe file was left behind'
            return result, REQUESTS[start:]

        result, seen = probe(php_files=True)
        assert result.returncode == 0 and 'Web handler: PHP 8.5, memory_limit=1G, SAPI fpm-fcgi.' in result.stdout, result
        assert len(seen) == 1 and seen[0]['existed'] and seen[0]['host'] == SITE, seen
        print('ok - a vhost that passes PHP files to FPM verifies through the named origin and cleans up')

        result, seen = probe(php_files=True, memory='128M')
        assert result.returncode == 3 and 'php_admin_value[memory_limit] = 1G' in result.stderr, result
        print('ok - a low FPM memory_limit is definitive and names the pool setting')

        result, seen = probe(php_files=False)
        assert result.returncode == 1 and 'set verify-web-php: false' in result.stderr, result
        assert seen and all(request['path'].startswith('/_deploy-php-check-') for request in seen), seen
        print('ok - an index.php-only vhost is inconclusive and says how to opt out')

        assert not (home / 'discovered').exists(), 'discovery ran despite an explicit origin'
        print('ok - no address discovery ran')
    finally:
        for server in (plain, secure):
            server.shutdown()
            server.server_close()
print('Linux loopback origin fixtures passed.')
