#!/usr/bin/env bash
# Exercise launcher control flow in temporary repositories, without starting containers.
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
python3 - "$ROOT_DIR" <<'PY'
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

root = Path(sys.argv[1])
mock = r'''
import os, sys
from pathlib import Path
name = Path(sys.argv[0]).name
args = sys.argv[1:]
with open(os.environ['MOCK_LOG'], 'a') as log:
    log.write(name + ' ' + ' '.join(args) + '\n')
if name in ('docker', 'podman') and args == ['info']:
    sys.exit(0 if os.environ.get('MOCK_ENGINE', 'docker') == name else 1)
if args == ['compose', 'version']:
    sys.exit(int(os.environ.get('MOCK_NO_COMPOSE', '0')))
if 'pg_isready' in args:
    sys.exit(int(os.environ.get('MOCK_POSTGRES_FAIL', '0')))
if name == 'curl':
    url = args[-1]
    failed = os.environ.get('MOCK_CURL_FAIL', '')
    sys.exit(1 if failed and failed in url else 0)
if name == 'cargo':
    sys.exit(int(os.environ.get('MOCK_BUILD_FAIL', '0')))
if args == ['compose', 'build'] or (name == 'podman-compose' and args == ['build']):
    sys.exit(int(os.environ.get('MOCK_IMAGE_BUILD_FAIL', '0')))
'''

def run_case(name, args, *, engine='docker', standalone=False, env=None,
             env_file='', missing=False, status=0, config_fail=False):
    with tempfile.TemporaryDirectory(prefix='sylvode launcher ') as tmp:
        repo = Path(tmp)
        (repo / 'scripts/lib').mkdir(parents=True)
        (repo / 'bin').mkdir()
        (repo / 'target/release').mkdir(parents=True)
        shutil.copy2(root / 'scripts/start-podman.sh', repo / 'scripts')
        shutil.copy2(root / 'scripts/lib/sylvode_env.sh', repo / 'scripts/lib')
        (repo / 'scripts/start.sh').write_text(
            'echo "config $*" >> "$MOCK_LOG"\nexit ' + ('1' if config_fail else '0') + '\n')
        (repo / '.env').write_text(env_file)
        for binary in ('api', 'collab-isolated-apply-worker', 'worker', 'mcp-server'):
            if not missing or binary != 'api':
                path = repo / 'target/release' / binary
                path.write_text('')
                path.chmod(0o755)
        for command in ('docker', 'podman', 'curl', 'cargo', 'sleep') + (
                ('podman-compose',) if standalone else ()):
            path = repo / 'bin' / command
            path.write_text('#!' + sys.executable + '\n' + mock)
            path.chmod(0o755)
        # Keep real container tools out of PATH, even if the host has them installed.
        for command in ('bash', 'dirname', 'grep', 'tail', 'cut', 'seq'):
            (repo / 'bin' / command).symlink_to(shutil.which(command))
        settings = {k: v for k, v in os.environ.items()
                    if not k.startswith(('SYLVODE_', 'MOCK_'))}
        settings.update(PATH=str(repo / 'bin'),
                        MOCK_LOG=str(repo / 'commands'), MOCK_ENGINE=engine)
        settings.update(env or {})
        result = subprocess.run([shutil.which('bash'), str(repo / 'scripts/start-podman.sh'), *args],
                                env=settings, text=True, capture_output=True, timeout=30)
        log = (repo / 'commands').read_text() if (repo / 'commands').exists() else ''
        assert result.returncode == status, (name, result.returncode, result.stdout, result.stderr, log)
        print('PASS:', name)
        return log, result.stdout + result.stderr

log, _ = run_case('config check without an engine', ['--check-config'], engine='none')
assert log == 'config --check-config\n'
log, _ = run_case('help without an engine', ['--help'], engine='none')
assert not log
log, _ = run_case('unknown option rejected', ['--bad'], status=2)
assert not log
log, _ = run_case('multiple options rejected', ['--pull', '--no-build'], status=2)
assert not log
log, _ = run_case('no usable engine', [], engine='none', status=1)
assert 'cargo' not in log and 'config' not in log, log
log, _ = run_case('no compose provider', [], engine='podman',
                  env={'MOCK_NO_COMPOSE': '1'}, status=1)
assert 'cargo' not in log and 'config' not in log, log
log, _ = run_case('failed config stops startup', [], config_fail=True, status=1)
assert 'cargo' not in log and ' up ' not in log

for engine, standalone, provider in [('docker', False, 'docker compose'),
                                      ('podman', True, 'podman-compose'),
                                      ('podman', False, 'podman compose')]:
    log, output = run_case(provider + ' startup', [], engine=engine, standalone=standalone)
    commands = [line for line in log.splitlines() if line.startswith(provider + ' ')
                and not line.endswith(' version') and 'pg_isready' not in line]
    assert commands == [provider + ' build',
                        provider + ' up -d --no-build --no-deps --no-recreate postgres',
                        *[provider + ' up -d --no-build --no-deps --force-recreate ' + service
                          for service in ('api', 'worker', 'mcp-server', 'frontend')],
                        provider + ' ps'], commands
    assert 'cargo build --workspace --release' in log
    assert '🎉 Services:' in output

log, _ = run_case('no-build skips cargo', ['--no-build'])
assert 'cargo' not in log
log, _ = run_case('pull precedes image build', ['--pull'])
assert log.index('docker compose pull') < log.index('docker compose build')
log, _ = run_case('missing binary stops startup', ['--no-build'], missing=True, status=1)
assert ' up ' not in log
log, _ = run_case('failed build stops startup', [], env={'MOCK_BUILD_FAIL': '1'}, status=1)
assert ' up ' not in log
log, _ = run_case('failed image build leaves running containers alone', ['--no-build'],
                  env={'MOCK_IMAGE_BUILD_FAIL': '1'}, status=1)
assert ' up ' not in log and 'force-recreate' not in log
log, _ = run_case('postgres timeout stops dependent services', ['--no-build'],
                  env={'MOCK_POSTGRES_FAIL': '1'}, status=1)
assert '--force-recreate api' not in log
log, _ = run_case('API timeout stops dependent services', ['--no-build'],
                  env={'MOCK_CURL_FAIL': ':8081/'}, status=1)
assert '--force-recreate worker' not in log
for port in ('8090', '3000'):
    log, output = run_case('final readiness failure on port ' + port, ['--no-build'],
                           env={'MOCK_CURL_FAIL': ':' + port + '/'}, status=1)
    assert '🎉 Services:' not in output

log, output = run_case('configured ports and environment precedence', ['--no-build'],
                       env_file='SYLVODE_BIND_HOST=0.0.0.0\nSYLVODE_API_PORT=18081\n'
                                'SYLVODE_MCP_PORT=18090\nSYLVODE_FRONTEND_PORT=13000\n',
                       env={'SYLVODE_FRONTEND_PORT': '14000'})
for endpoint in ('127.0.0.1:18081/health', '127.0.0.1:18090/health', '127.0.0.1:14000/'):
    assert endpoint in log, log
assert '13000' not in log
for host, expected in [('::', '[::1]'), ('[::1]', '[::1]'), ('192.0.2.1', '192.0.2.1')]:
    log, _ = run_case('probe address ' + host, ['--no-build'], env={'SYLVODE_BIND_HOST': host})
    assert 'http://' + expected + ':8081/health' in log

print('All launcher checks passed; no containers were started.')
PY
