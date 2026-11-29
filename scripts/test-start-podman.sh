#!/usr/bin/env bash
# Exercise launcher control flow in temporary repositories, without starting containers.
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
python3 - "$ROOT_DIR" <<'PY'
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

root = Path(sys.argv[1])
DEFAULT_IMAGES = {
    'api': 'localhost/sylvode_api:latest',
    'worker': 'localhost/sylvode_worker:latest',
    'mcp-server': 'localhost/sylvode_mcp-server:latest',
    'frontend': 'localhost/sylvode_frontend:latest',
    'postgres': 'postgres:18',
}
mock = r'''
import hashlib, json, os, sys
from pathlib import Path

name = Path(sys.argv[0]).name
args = sys.argv[1:]
log_path = os.environ['MOCK_LOG']
with open(log_path, 'a') as log:
    log.write(name + ' ' + ' '.join(args) + '\n')

state_path = Path(os.environ['MOCK_STATE'])
generation = os.environ.get('MOCK_IMAGE_GENERATION', '0')
images = {
    'api': os.environ.get('SYLVODE_API_IMAGE', 'localhost/sylvode_api:latest'),
    'worker': os.environ.get('SYLVODE_WORKER_IMAGE', 'localhost/sylvode_worker:latest'),
    'mcp-server': os.environ.get('SYLVODE_MCP_IMAGE', 'localhost/sylvode_mcp-server:latest'),
    'frontend': os.environ.get('SYLVODE_FRONTEND_IMAGE', 'localhost/sylvode_frontend:latest'),
    'postgres': 'postgres:18',
}
reverse = {v: k for k, v in images.items()}

def load():
    if state_path.exists():
        return json.loads(state_path.read_text())
    return {'next': 1, 'containers': {}}

def save(state):
    state_path.write_text(json.dumps(state))

def image_id(ref, gen=None):
    gen = generation if gen is None else gen
    return 'sha256:' + hashlib.sha256((ref + '|' + gen).encode()).hexdigest()

def service_for_cid(state, cid):
    for service, container in state['containers'].items():
        if container['id'] == cid:
            return service
    return None

def compose_parts(argv):
    i = 0
    while i < len(argv):
        token = argv[i]
        if token in ('-f', '--file', '-p', '--project-name', '--env-file'):
            i += 2
            continue
        if token.startswith('-'):
            i += 1
            continue
        return token, argv[i + 1:]
    return None, []

def trailing(args):
    return [a for a in args if not a.startswith('-')]

def do_compose(command, rest):
    state = load()
    if command == 'version':
        sys.exit(int(os.environ.get('MOCK_NO_COMPOSE', '0')))
    if command == 'build':
        sys.exit(int(os.environ.get('MOCK_IMAGE_BUILD_FAIL', '0')))
    if command == 'pull':
        sys.exit(0)
    if command == 'up':
        services = trailing(rest)
        service = services[-1] if services else None
        if service is None:
            sys.exit(0)
        force = '--force-recreate' in rest
        if service not in state['containers']:
            health = 'none' if service == 'worker' else 'healthy'
            state['containers'][service] = {
                'id': 'c' + str(state['next']), 'image': image_id(images[service]),
                'status': 'running', 'health': health}
            state['next'] += 1
        elif force:
            state['containers'][service]['id'] = 'c' + str(state['next'])
            state['next'] += 1
            state['containers'][service]['image'] = image_id(images[service])
            state['containers'][service]['status'] = 'running'
        else:
            state['containers'][service]['status'] = 'running'
        if service == 'postgres' and os.environ.get('MOCK_POSTGRES_EXIT', '0') == '1':
            state['containers'][service]['status'] = 'exited'
        save(state)
        sys.exit(0)
    if command == 'run':
        services = trailing(rest)
        if 'migrate' in services and os.environ.get('MOCK_MIGRATE_FAIL', '0') == '1':
            sys.exit(1)
        sys.exit(0)
    if command == 'exec':
        sys.exit(int(os.environ.get('MOCK_POSTGRES_FAIL', '0')))
    if command in ('ps', 'logs', 'down'):
        sys.exit(0)
    sys.exit(0)

if name in ('docker', 'podman'):
    if args == ['info']:
        sys.exit(0 if os.environ.get('MOCK_ENGINE', 'docker') == name else 1)
    if args[:1] == ['compose']:
        command, rest = compose_parts(args[1:])
        do_compose(command, rest)
    if args[:2] == ['image', 'inspect']:
        ref = args[2]
        if ref in os.environ.get('MOCK_MISSING_IMAGES', '').split(','):
            sys.exit(1)
        print(image_id(ref))
        sys.exit(0)
    if args[:1] == ['ps']:
        service = None
        for i, token in enumerate(args):
            if token.startswith('label=com.docker.compose.service='):
                service = token.split('label=com.docker.compose.service=', 1)[1]
        state = load()
        if service in state['containers']:
            print(state['containers'][service]['id'])
        sys.exit(0)
    if args[:1] == ['inspect']:
        cid = args[1]
        fmt = args[-1]
        state = load()
        service = service_for_cid(state, cid)
        if service is None:
            sys.exit(1)
        container = state['containers'][service]
        if 'State.Health' in fmt:
            print(container.get('health', 'none'))
        elif 'State.Status' in fmt:
            print(container.get('status', 'running'))
        elif '.Image' in fmt:
            print(container['image'])
        sys.exit(0)
    if args[:1] == ['run']:
        ref = None
        for token in args:
            if token in reverse:
                ref = token
        service = reverse.get(ref)
        if service in os.environ.get('MOCK_VALIDATE_FAIL', '').split(','):
            sys.exit(1)
        sys.exit(0)
    sys.exit(0)

if name == 'podman-compose':
    command, rest = compose_parts(args)
    do_compose(command, rest)

if name == 'curl':
    url = args[-1]
    failed = os.environ.get('MOCK_CURL_FAIL', '')
    sys.exit(1 if failed and failed in url else 0)
if name == 'cargo':
    sys.exit(99)
sys.exit(0)
'''

def seed_state(path, seed):
    state = {'next': 1, 'containers': {}}
    for service, options in seed.items():
        options = dict(options or {})
        gen = options.pop('gen', '0')
        status = options.pop('status', 'running')
        health = options.pop('health', 'none' if service == 'worker' else 'healthy')
        state['containers'][service] = {
            'id': 'c' + str(state['next']),
            'image': 'sha256:' + __import__('hashlib').sha256(
                (DEFAULT_IMAGES[service] + '|' + gen).encode()).hexdigest(),
            'status': status,
            'health': health,
        }
        state['next'] += 1
    path.write_text(json.dumps(state))

def run_case(name, args, *, engine='docker', standalone=False, env=None, env_file='',
             config_fail=False, seed=None, status=0):
    with tempfile.TemporaryDirectory(prefix='sylvode launcher ') as tmp:
        repo = Path(tmp)
        (repo / 'scripts/lib').mkdir(parents=True)
        (repo / 'bin').mkdir()
        shutil.copy2(root / 'scripts/start-podman.sh', repo / 'scripts')
        shutil.copy2(root / 'scripts/lib/sylvode_env.sh', repo / 'scripts/lib')
        (repo / 'scripts/start.sh').write_text(
            'echo "config $*" >> "$MOCK_LOG"\nexit ' + ('1' if config_fail else '0') + '\n')
        (repo / '.env').write_text(env_file)
        (repo / 'override.yml').write_text('services: {}\n')
        state = repo / 'state.json'
        seed_state(state, seed or {})
        for command in ('docker', 'podman', 'curl', 'sleep') + (
                ('podman-compose',) if standalone else ()):
            path = repo / 'bin' / command
            path.write_text('#!' + sys.executable + '\n' + mock)
            path.chmod(0o755)
        # Keep real container tools out of PATH, even if the host has them installed.
        for command in ('bash', 'dirname', 'grep', 'tail', 'cut', 'seq', 'tr', 'sed', 'head',
                        'basename', 'cat'):
            (repo / 'bin' / command).symlink_to(shutil.which(command))
        settings = {k: v for k, v in os.environ.items()
                    if not k.startswith(('SYLVODE_', 'MOCK_'))}
        settings.update(PATH=str(repo / 'bin'),
                        MOCK_LOG=str(repo / 'commands'), MOCK_STATE=str(state),
                        MOCK_ENGINE=engine,
                        SYLVODE_LAUNCHER_OVERRIDE=str(repo / 'override.yml'))
        settings.update(env or {})
        result = subprocess.run([shutil.which('bash'), str(repo / 'scripts/start-podman.sh'), *args],
                                env=settings, text=True, capture_output=True, timeout=60)
        log = (repo / 'commands').read_text() if (repo / 'commands').exists() else ''
        output = result.stdout + result.stderr
        assert result.returncode == status, (name, result.returncode, output, log)
        assert 'cargo' not in log.split(), ('launcher ran cargo', name, log)
        print('PASS:', name)
        return log, output

def tokens(log, prefix):
    return [line.split() for line in log.splitlines() if line.startswith(prefix)]

def compose_tokens(log, provider):
    lines = tokens(log, provider)
    return [line for line in lines if 'version' not in line]

log, _ = run_case('config check without an engine', ['--check-config'], engine='none')
assert log == 'config --check-config\n'
log, _ = run_case('help without an engine', ['--help'], engine='none')
assert not log
log, _ = run_case('unknown option rejected', ['--bad'], status=2)
assert not log
for conflicting in (['--frontend-only', '--backend-only'], ['--pull', '--no-build'],
                    ['--check-config', '--no-build'], ['--check-config', '--frontend-only']):
    log, _ = run_case('conflicting options rejected: ' + ' '.join(conflicting), conflicting, status=2)
    assert not log
log, _ = run_case('no usable engine', [], engine='none', status=1)
assert 'config' not in log
log, _ = run_case('no compose provider', [], engine='podman',
                  env={'MOCK_NO_COMPOSE': '1'}, status=1)
assert 'config' not in log
log, _ = run_case('failed config stops startup', [], config_fail=True, status=1)
assert ' up ' not in log and ' build ' not in log

for engine, standalone, provider in [('docker', False, 'docker compose'),
                                      ('podman', True, 'podman-compose'),
                                      ('podman', False, 'podman compose')]:
    log, output = run_case(provider + ' startup', [], engine=engine, standalone=standalone)
    lines = [line for line in compose_tokens(log, provider) if 'ps' not in line]
    build = [line for line in lines if 'build' in line]
    assert [line[-1] for line in build] == ['api', 'worker', 'mcp-server', 'frontend'], build
    ups = [line for line in lines if 'up' in line]
    assert ups[0][-2:] == ['--no-recreate', 'postgres'], ups
    assert [line[-1] for line in ups[1:]] == ['api', 'worker', 'mcp-server', 'frontend'], ups
    assert not any('--force-recreate' in line for line in ups), ups
    migrate = [line for line in lines if 'run' in line and line[-1] == 'migrate']
    assert migrate, lines
    assert lines.index(migrate[0]) < lines.index(ups[1]), lines
    assert 'database migrations applied and verified' in output
    assert '🎉 Services:' in output

log, _ = run_case('no-build skips image builds', ['--no-build'])
assert not any('build' in line for line in compose_tokens(log, 'docker compose'))
log, _ = run_case('missing local image stops before deployment', ['--no-build'],
                  env={'MOCK_MISSING_IMAGES': 'localhost/sylvode_worker:latest'}, status=1)
assert ' up ' not in log

log, output = run_case('same image running keeps the container', ['--no-build'],
                       seed={'postgres': {'status': 'running'},
                             'api': {'status': 'running'}, 'worker': {'status': 'running'},
                             'mcp-server': {'status': 'running'}, 'frontend': {'status': 'running'}})
assert 'same image, running — keeping container' in output
assert '--force-recreate' not in log

log, output = run_case('same image stopped starts the container', ['--backend-only', '--no-build'],
                       seed={'postgres': {'status': 'running'}, 'api': {'status': 'exited'},
                             'worker': {'status': 'running'}, 'mcp-server': {'status': 'running'}})
assert 'same image, exited — starting container' in output
assert '--force-recreate' not in log
assert any('--no-recreate' in line and line[-1] == 'api' for line in compose_tokens(log, 'docker compose'))

log, output = run_case('changed image replaces the container', ['--backend-only', '--no-build'],
                       seed={'postgres': {'status': 'running'}, 'api': {'status': 'running', 'gen': 'old'},
                             'worker': {'status': 'running'}, 'mcp-server': {'status': 'running'}})
assert 'image changed — replacing container' in output
assert any('--force-recreate' in line and line[-1] == 'api' for line in compose_tokens(log, 'docker compose'))
assert not any('--force-recreate' in line and line[-1] in ('worker', 'mcp-server')
               for line in compose_tokens(log, 'docker compose'))

log, output = run_case('unhealthy same image is reported, not replaced', ['--backend-only', '--no-build'],
                       seed={'postgres': {'status': 'running'},
                             'api': {'status': 'running', 'health': 'unhealthy'},
                             'worker': {'status': 'running'}, 'mcp-server': {'status': 'running'}},
                       status=1)
assert '--force-recreate' not in log
assert 'unhealthy' in output

log, output = run_case('frontend-only builds and deploys only the frontend',
                       ['--frontend-only', '--no-build'],
                       seed={'postgres': {'status': 'running'}, 'api': {'status': 'running'},
                             'worker': {'status': 'running'}, 'mcp-server': {'status': 'running'}})
ups = [line for line in compose_tokens(log, 'docker compose') if 'up' in line]
assert all(line[-1] == 'frontend' for line in ups), ups
assert not any('run' in line for line in compose_tokens(log, 'docker compose')), 'frontend-only must not migrate'
assert 'Frontend:' in output and 'API:' not in output

log, output = run_case('frontend-only requires a healthy API', ['--frontend-only'],
                       status=1)
assert ' up ' not in log
assert 'API is not running' in output or 'API is not healthy' in output

log, output = run_case('backend-only builds and deploys no frontend',
                       ['--backend-only', '--no-build'],
                       seed={'postgres': {'status': 'running'}, 'api': {'status': 'running'},
                             'worker': {'status': 'running'}, 'mcp-server': {'status': 'running'},
                             'frontend': {'status': 'running'}})
ups = [line for line in compose_tokens(log, 'docker compose') if 'up' in line]
assert not any(line[-1] == 'frontend' for line in ups), ups
migrate = [line for line in compose_tokens(log, 'docker compose') if 'run' in line and line[-1] == 'migrate']
assert migrate, 'backend-only must apply migrations'
assert 'API:' in output and 'Frontend:' not in output

log, output = run_case('backend-only requires PostgreSQL', ['--backend-only'], status=1)
assert ' up ' not in log and ' build ' not in log
assert 'PostgreSQL is not running' in output

log, output = run_case('migration failure stops before any application container', [],
                       env={'MOCK_MIGRATE_FAIL': '1'},
                       seed={'postgres': {'status': 'running'}}, status=1)
assert any(line[-1] == 'migrate' for line in compose_tokens(log, 'docker compose')), log
assert not any('up' in line and line[-1] in ('api', 'worker', 'mcp-server', 'frontend')
               for line in compose_tokens(log, 'docker compose')), log
assert 'Database migrations failed' in output

log, output = run_case('PostgreSQL stopping during startup is reported', [],
                       env={'MOCK_POSTGRES_FAIL': '1', 'MOCK_POSTGRES_EXIT': '1'},
                       status=1)
assert 'PostgreSQL stopped during startup' in output
assert not any(line[-1] == 'migrate' for line in compose_tokens(log, 'docker compose')), log
assert not any('up' in line and line[-1] in ('api', 'worker', 'mcp-server', 'frontend')
               for line in compose_tokens(log, 'docker compose')), log

log, output = run_case('failed image build leaves containers untouched', [],
                       env={'MOCK_IMAGE_BUILD_FAIL': '1'},
                       seed={'postgres': {'status': 'running'}, 'api': {'status': 'running'}},
                       status=1)
assert ' up ' not in log

log, output = run_case('failed executable validation leaves containers untouched',
                       ['--no-build'], env={'MOCK_VALIDATE_FAIL': 'api'},
                       seed={'postgres': {'status': 'running'}, 'api': {'status': 'running'}},
                       status=1)
assert ' up ' not in log
assert 'cannot run its backend executable' in output

log, _ = run_case('pull precedes the image build', ['--pull'])
lines = compose_tokens(log, 'docker compose')
pull_index = next(i for i, line in enumerate(lines) if 'pull' in line)
build_index = next(i for i, line in enumerate(lines) if 'build' in line)
assert pull_index < build_index
assert '--pull' in lines[build_index]

log, output = run_case('configured ports and environment precedence', ['--no-build'],
                       env_file='SYLVODE_BIND_HOST=0.0.0.0\nSYLVODE_API_PORT=18081\n'
                                'SYLVODE_MCP_PORT=18090\nSYLVODE_FRONTEND_PORT=13000\n',
                       env={'SYLVODE_FRONTEND_PORT': '14000'},
                       seed={'postgres': {'status': 'running'}})
for endpoint in ('127.0.0.1:18081/health', '127.0.0.1:18090/health', '127.0.0.1:14000/'):
    assert endpoint in log, log
assert '13000' not in log
for host, expected in [('::', '[::1]'), ('[::1]', '[::1]'), ('192.0.2.1', '192.0.2.1')]:
    log, _ = run_case('probe address ' + host, ['--no-build'],
                      env={'SYLVODE_BIND_HOST': host}, seed={'postgres': {'status': 'running'}})
    assert 'http://' + expected + ':8081/health' in log

log, _ = run_case('container lookup is scoped to the compose project', ['--no-build'],
                  seed={'postgres': {'status': 'running'}})
assert 'label=com.docker.compose.project=sylvode' in log

print('All launcher checks passed; no containers were started.')
PY
