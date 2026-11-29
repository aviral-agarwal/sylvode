#!/usr/bin/env bash
# Real Podman integration test in a disposable Compose project, not the application stack.
# Requires Podman, podman-compose, Python 3, curl, and the nginx:alpine/postgres:18 images.
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
python3 - "$ROOT_DIR" <<'PY'
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tempfile
import urllib.request
import uuid

root = Path(sys.argv[1])
project = 'sylvode-refresh-test-' + uuid.uuid4().hex[:10]
podman = shutil.which('podman')
provider = shutil.which('podman-compose')
assert podman and provider, 'Podman and podman-compose are required'
subprocess.run([podman, 'info'], check=True, stdout=subprocess.DEVNULL)

with tempfile.TemporaryDirectory(prefix=project + '-') as tmp:
    repo = Path(tmp)
    (repo / 'scripts/lib').mkdir(parents=True)
    (repo / 'target/release').mkdir(parents=True)
    (repo / 'bin').mkdir()
    (repo / 'uploads').mkdir()
    shutil.copy2(root / 'scripts/start-podman.sh', repo / 'scripts')
    shutil.copy2(root / 'scripts/lib/sylvode_env.sh', repo / 'scripts/lib')
    # The real config generator has its own tests; this fixture supplies all configuration.
    (repo / 'scripts/start.sh').write_text('exit 0\n')
    for binary in ('api', 'collab-isolated-apply-worker', 'worker', 'mcp-server'):
        path = repo / 'target/release' / binary
        path.write_text('')
        path.chmod(0o755)
    # Exercise the Podman path even if Docker is also installed.
    (repo / 'bin/docker').write_text('#!/bin/sh\nexit 1\n')
    (repo / 'bin/docker').chmod(0o755)
    ports = []
    sockets = []
    for _ in range(3):
        sock = socket.socket()
        sock.bind(('127.0.0.1', 0))
        ports.append(sock.getsockname()[1])
        sockets.append(sock)
    env = {k: v for k, v in os.environ.items()
           if not k.startswith(('SYLVODE_', 'COMPOSE_', 'PODMAN_COMPOSE_'))}
    env.update(COMPOSE_PROJECT_NAME=project, PATH=str(repo / 'bin') + os.pathsep + os.environ['PATH'])
    (repo / '.env').write_text(
        f'SYLVODE_API_PORT={ports[0]}\nSYLVODE_MCP_PORT={ports[1]}\n'
        f'SYLVODE_FRONTEND_PORT={ports[2]}\nSYLVODE_BIND_HOST=127.0.0.1\n')
    compose = '''services:
  postgres:
    image: docker.io/library/postgres:18
    environment:
      POSTGRES_USER: openpr
      POSTGRES_DB: openpr
      POSTGRES_PASSWORD: isolated_test_password
    volumes:
      - pgdata:/var/lib/postgresql
'''
    for service in ('api', 'worker', 'mcp-server', 'frontend'):
        compose += f'''  {service}:
    image: localhost/{project}-{service}:latest
    build: .
    depends_on:
      - postgres
'''
        if service == 'api':
            compose += '    volumes:\n      - ./uploads:/uploads\n'
        if service != 'worker':
            index = {'api': 0, 'mcp-server': 1, 'frontend': 2}[service]
            compose += f'    ports:\n      - "127.0.0.1:{ports[index]}:80"\n'
    compose += 'volumes:\n  pgdata: {}\n'
    (repo / 'docker-compose.yml').write_text(compose)
    dockerfile = ('FROM docker.io/library/nginx:alpine\n'
                  'COPY version /usr/share/nginx/html/health\n'
                  'COPY version /usr/share/nginx/html/index.html\n')
    (repo / 'Dockerfile').write_text(dockerfile)

    def command(args, **kwargs):
        return subprocess.run(args, cwd=repo, env=env, text=True, check=True, **kwargs)

    def containers():
        ids = command([podman, 'ps', '-aq', '--filter',
                       'label=com.docker.compose.project=' + project], capture_output=True).stdout.split()
        details = json.loads(command([podman, 'inspect', *ids], capture_output=True).stdout)
        return {c['Config']['Labels']['com.docker.compose.service']: c for c in details}

    def sql(statement):
        postgres = containers()['postgres']['Id']
        return command([podman, 'exec', postgres, 'psql', '-U', 'openpr', '-d', 'openpr',
                        '-Atc', statement], capture_output=True).stdout.strip()

    def launch(expect_success=True):
        result = subprocess.run(['bash', 'scripts/start-podman.sh', '--no-build'], cwd=repo,
                                env=env, text=True, capture_output=True, timeout=240)
        if (result.returncode == 0) != expect_success:
            raise AssertionError(result.stdout + result.stderr)

    for sock in sockets:
        sock.close()
    try:
        (repo / 'version').write_text('version-A\n')
        launch()
        first = containers()
        assert len(first) == 5
        sql('CREATE TABLE refresh_marker (value text); INSERT INTO refresh_marker VALUES (\'kept\');')
        command([podman, 'exec', first['api']['Id'], 'sh', '-c',
                 'echo upload-kept > /uploads/marker'])
        print('PASS: first startup', flush=True)

        (repo / 'version').write_text('version-B\n')
        launch()
        second = containers()
        assert first['postgres']['Id'] == second['postgres']['Id'], 'PostgreSQL was replaced'
        assert first['postgres']['State']['StartedAt'] == second['postgres']['State']['StartedAt'], 'PostgreSQL restarted'
        for service in ('api', 'worker', 'mcp-server', 'frontend'):
            assert first[service]['Id'] != second[service]['Id'], service + ' was not replaced'
            assert first[service]['Image'] != second[service]['Image'], service + ' kept its old image'
            image = json.loads(command([podman, 'image', 'inspect', second[service]['ImageName']],
                                       capture_output=True).stdout)[0]
            assert second[service]['Image'] == image['Id'], service + ' does not use the current image'
        for port, route in zip(ports, ('/health', '/health', '/')):
            with urllib.request.urlopen(f'http://127.0.0.1:{port}{route}', timeout=5) as response:
                assert response.read().strip() == b'version-B'
        assert sql('SELECT value FROM refresh_marker') == 'kept'
        assert command([podman, 'exec', second['api']['Id'], 'cat', '/uploads/marker'],
                       capture_output=True).stdout.strip() == 'upload-kept'
        print('PASS: new containers use new images; PostgreSQL and uploads preserved', flush=True)

        # A Compose configuration change must not cause a PostgreSQL restart either.
        (repo / 'docker-compose.yml').write_text(compose.replace('    build: .',
            '    build: .\n    environment:\n      REFRESH_TEST: changed'))
        launch()
        third = containers()
        assert third['postgres']['Id'] == second['postgres']['Id']
        assert third['postgres']['State']['StartedAt'] == second['postgres']['State']['StartedAt']
        assert sql('SELECT value FROM refresh_marker') == 'kept'
        print('PASS: Compose configuration changes preserve PostgreSQL', flush=True)

        (repo / 'Dockerfile').write_text(dockerfile + 'RUN exit 1\n')
        launch(expect_success=False)
        after_failure = containers()
        for service in third:
            assert third[service]['Id'] == after_failure[service]['Id']
            assert after_failure[service]['State']['Running']
        print('PASS: failed image build leaves all current containers running', flush=True)
    finally:
        command([provider, '-p', project, 'down', '--volumes'], stdout=subprocess.DEVNULL)
        for service in ('api', 'worker', 'mcp-server', 'frontend'):
            subprocess.run([podman, 'rmi', '--ignore', f'localhost/{project}-{service}:latest'],
                           stdout=subprocess.DEVNULL, check=True)
PY
