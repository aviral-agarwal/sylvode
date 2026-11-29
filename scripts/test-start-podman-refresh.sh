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

images = {service: f'localhost/{project}-{service}:latest'
          for service in ('api', 'worker', 'mcp-server', 'frontend')}

with tempfile.TemporaryDirectory(prefix=project + '-') as tmp:
    repo = Path(tmp)
    (repo / 'scripts/lib').mkdir(parents=True)
    (repo / 'bin').mkdir()
    (repo / 'uploads').mkdir()
    shutil.copy2(root / 'scripts/start-podman.sh', repo / 'scripts')
    shutil.copy2(root / 'scripts/lib/sylvode_env.sh', repo / 'scripts/lib')
    # The real config generator has its own tests; this fixture supplies all configuration.
    (repo / 'scripts/start.sh').write_text('exit 0\n')
    (repo / 'override.yml').write_text('services: {}\n')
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
    env.update(COMPOSE_PROJECT_NAME=project, PATH=str(repo / 'bin') + os.pathsep + os.environ['PATH'],
               SYLVODE_LAUNCHER_OVERRIDE=str(repo / 'override.yml'),
               SYLVODE_API_IMAGE=images['api'], SYLVODE_WORKER_IMAGE=images['worker'],
               SYLVODE_MCP_IMAGE=images['mcp-server'], SYLVODE_FRONTEND_IMAGE=images['frontend'])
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
    image: {images[service]}
    build: .
    depends_on:
      - postgres
'''
        if service == 'api':
            compose += '    volumes:\n      - ./uploads:/uploads\n'
        if service != 'worker':
            index = {'api': 0, 'mcp-server': 1, 'frontend': 2}[service]
            compose += f'    ports:\n      - "127.0.0.1:{ports[index]}:80"\n'
    # The launcher's deployment gate runs this one-shot service before any application container.
    # The disposable fixture has no schema to change, so succeeding immediately is the contract
    # under test: the launcher must run it, wait for it, and then deploy.
    compose += f'''  migrate:
    image: {images['api']}
    build: .
    command: ["/bin/sh", "-c", "exit 0"]
    depends_on:
      - postgres
'''
    compose += 'volumes:\n  pgdata: {}\n'
    (repo / 'docker-compose.yml').write_text(compose)
    dockerfile = ('FROM docker.io/library/nginx:alpine\n'
                  'COPY version /usr/share/nginx/html/health\n'
                  'COPY version /usr/share/nginx/html/index.html\n'
                  'RUN mkdir -p /app && printf \'#!/bin/sh\\nexit 0\\n\' > /app/api && '
                  'cp /app/api /app/worker && cp /app/api /app/mcp-server && '
                  'cp /app/api /app/collab-isolated-apply-worker && chmod +x /app/*\n')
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

    def launch(*args, expect_success=True):
        result = subprocess.run(['bash', 'scripts/start-podman.sh', *args], cwd=repo,
                                env=env, text=True, capture_output=True, timeout=600)
        if (result.returncode == 0) != expect_success:
            raise AssertionError(result.stdout + result.stderr)
        return result.stdout + result.stderr

    def image_id(service):
        return json.loads(command([podman, 'image', 'inspect', images[service]],
                                  capture_output=True).stdout)[0]['Id']

    def check_images(state):
        for service in images:
            assert state[service]['Image'] == image_id(service), service + ' does not use the current image'
        for port, route in zip(ports, ('/health', '/health', '/')):
            with urllib.request.urlopen(f'http://127.0.0.1:{port}{route}', timeout=5) as response:
                yield response.read().strip()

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
        assert all(v == b'version-A' for v in check_images(first))
        print('PASS: first startup builds and starts every service', flush=True)

        launch('--no-build')
        second = containers()
        for service in first:
            assert first[service]['Id'] == second[service]['Id'], service + ' was replaced without an image change'
            assert first[service]['State']['StartedAt'] == second[service]['State']['StartedAt']
        assert sql('SELECT value FROM refresh_marker') == 'kept'
        print('PASS: unchanged image IDs keep every container running', flush=True)

        (repo / 'version').write_text('version-B\n')
        launch()
        third = containers()
        assert third['postgres']['Id'] == second['postgres']['Id'], 'PostgreSQL was replaced'
        assert third['postgres']['State']['StartedAt'] == second['postgres']['State']['StartedAt'], 'PostgreSQL restarted'
        for service in ('api', 'worker', 'mcp-server', 'frontend'):
            assert third[service]['Id'] != second[service]['Id'], service + ' was not replaced'
            assert second[service]['Image'] != third[service]['Image'], service + ' kept its old image'
        assert all(v == b'version-B' for v in check_images(third))
        assert sql('SELECT value FROM refresh_marker') == 'kept'
        assert command([podman, 'exec', third['api']['Id'], 'cat', '/uploads/marker'],
                       capture_output=True).stdout.strip() == 'upload-kept'
        print('PASS: new images replace application containers; PostgreSQL and uploads preserved', flush=True)

        (repo / 'version').write_text('version-C\n')
        launch('--frontend-only')
        fourth = containers()
        for service in ('api', 'worker', 'mcp-server', 'postgres'):
            assert fourth[service]['Id'] == third[service]['Id'], service + ' changed during a frontend-only update'
        assert fourth['frontend']['Id'] != third['frontend']['Id'], 'frontend was not replaced'
        with urllib.request.urlopen(f'http://127.0.0.1:{ports[2]}/', timeout=5) as response:
            assert response.read().strip() == b'version-C'
        print('PASS: frontend-only update leaves backend containers untouched', flush=True)

        (repo / 'version').write_text('version-D\n')
        launch('--backend-only')
        fifth = containers()
        assert fifth['frontend']['Id'] == fourth['frontend']['Id'], 'frontend changed during a backend-only update'
        for service in ('api', 'worker', 'mcp-server'):
            assert fifth[service]['Id'] != fourth[service]['Id'], service + ' was not replaced'
            assert fifth[service]['Image'] == image_id(service)
        for port, route in zip(ports[:2], ('/health', '/health')):
            with urllib.request.urlopen(f'http://127.0.0.1:{port}{route}', timeout=5) as response:
                assert response.read().strip() == b'version-D'
        print('PASS: backend-only update leaves the frontend untouched', flush=True)

        command([podman, 'stop', fifth['frontend']['Id']])
        launch('--frontend-only', '--no-build')
        sixth = containers()
        assert sixth['frontend']['Id'] == fifth['frontend']['Id'], 'frontend was replaced instead of started'
        assert sixth['frontend']['State']['Running']
        print('PASS: stopped container with an unchanged image is started, not replaced', flush=True)

        # A Compose configuration change without an image change must not replace the container.
        (repo / 'docker-compose.yml').write_text(
            compose.replace('    image: ' + images['api'],
                            '    image: ' + images['api'] + '\n    environment:\n      REFRESH_TEST: changed'))
        launch('--no-build')
        seventh = containers()
        for service in sixth:
            assert seventh[service]['Id'] == sixth[service]['Id'], service + ' was replaced for a configuration change'
        print('PASS: configuration changes do not recreate containers with the same image', flush=True)

        (repo / 'Dockerfile').write_text(dockerfile + 'RUN exit 1\n')
        launch(expect_success=False)
        after_failure = containers()
        for service in seventh:
            assert seventh[service]['Id'] == after_failure[service]['Id']
            assert after_failure[service]['State']['Running']
        print('PASS: a failed image build leaves every current container running', flush=True)

        bad = dockerfile.replace("printf '#!/bin/sh\\nexit 0\\n'", "printf '#!/bin/sh\\nexit 1\\n'")
        (repo / 'Dockerfile').write_text(bad)
        launch('--backend-only', expect_success=False)
        after_bad = containers()
        for service in after_failure:
            assert after_failure[service]['Id'] == after_bad[service]['Id']
            assert after_bad[service]['State']['Running']
        print('PASS: a failed executable check leaves every current container running', flush=True)
    finally:
        # `--rm` already removed the one-shot migrate container, and podman-compose can still
        # report it as missing during teardown; the cleanup itself must remain best effort.
        subprocess.run([provider, '-p', project, 'down', '--volumes'],
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)
        for image in images.values():
            subprocess.run([podman, 'rmi', '--ignore', '--force', image],
                           stdout=subprocess.DEVNULL, check=False)
PY
