#!/usr/bin/env bash
# Podman/Docker-agnostic launcher. Does NOT modify scripts/start.sh.
# Reuses start.sh only for config generation + validation (provider-agnostic),
# then runs the real container commands with the detected engine.
#
# Usage: scripts/start-podman.sh [--check-config | --pull | --no-build]
set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$PROJECT_ROOT"
MODE="${1:-}"

usage() {
  echo "Usage: scripts/start-podman.sh [--check-config | --pull | --no-build]"
}
case "$MODE" in
  '' | --check-config | --pull | --no-build) ;;
  -h | --help) usage; exit 0 ;;
  *) echo "Unknown argument: $MODE" >&2; usage >&2; exit 2 ;;
esac
if (($# > 1)); then
  echo "Only one argument is accepted, got: $*" >&2
  usage >&2
  exit 2
fi

# Configuration checks also work on hosts without a container engine.
if [ "$MODE" = "--check-config" ]; then
  exec bash scripts/start.sh --check-config
fi

# ---------- engine detection ----------
if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
  ENGINE=docker
elif command -v podman >/dev/null 2>&1 && podman info >/dev/null 2>&1; then
  ENGINE=podman
else
  echo "❌ Neither docker nor podman is usable. Check: docker info / podman info" >&2
  exit 1
fi

if [ "$ENGINE" = docker ]; then
  docker compose version >/dev/null 2>&1 || { echo "❌ Docker Compose is not usable" >&2; exit 1; }
  COMPOSE=(docker compose)
elif command -v podman-compose >/dev/null 2>&1; then
  COMPOSE=(podman-compose)
elif podman compose version >/dev/null 2>&1; then
  COMPOSE=(podman compose)
else
  echo "❌ podman found but no compose provider (install podman-compose)" >&2
  exit 1
fi
compose() { "${COMPOSE[@]}" "$@"; }
echo "🐳 engine: $ENGINE"

# ---------- config (reuse upstream, provider-agnostic) ----------
bash scripts/start.sh --check-config

# start.sh runs in a child shell; read and export the same compose settings here.
# shellcheck source=scripts/lib/sylvode_env.sh
source "$PROJECT_ROOT/scripts/lib/sylvode_env.sh"
for setting in \
  'SYLVODE_BIND_HOST 127.0.0.1' 'SYLVODE_API_PORT 8081' \
  'SYLVODE_MCP_PORT 8090' 'SYLVODE_FRONTEND_PORT 3000' \
  'SYLVODE_RUNTIME_BASE ' 'SYLVODE_FRONTEND_DOCKERFILE Dockerfile'; do
  key=${setting%% *}
  sylvode_resolve_env_into "$key" .env "$key" "${setting#* }"
  export "${key?}"
done

# Match the runtime to host-built binaries unless a base image is configured.
if [ -z "$SYLVODE_RUNTIME_BASE" ] && [ -r /etc/os-release ]; then
  host_id=$(. /etc/os-release && echo "${ID:-}")
  host_codename=$(. /etc/os-release && echo "${VERSION_CODENAME:-}")
  if [ "$host_id" = debian ] && [ -n "$host_codename" ]; then
    export SYLVODE_RUNTIME_BASE="debian:${host_codename}-slim"
  fi
fi

probe_host=${SYLVODE_BIND_HOST#[}
probe_host=${probe_host%]}
case "$probe_host" in
  0.0.0.0) probe_host=127.0.0.1 ;;
  '::') probe_host='::1' ;;
esac
[[ "$probe_host" != *:* ]] || probe_host="[$probe_host]"
api_url="http://${probe_host}:${SYLVODE_API_PORT}"
mcp_url="http://${probe_host}:${SYLVODE_MCP_PORT}"
frontend_url="http://${probe_host}:${SYLVODE_FRONTEND_PORT}"

# ---------- build ----------
if [ "$MODE" != "--no-build" ]; then
  echo "🔨 Building release binaries..."
  cargo build --workspace --release
fi
for b in api collab-isolated-apply-worker worker mcp-server; do
  [ -x "target/release/$b" ] || { echo "❌ missing target/release/$b" >&2; exit 1; }
done

# ---------- build before replacing any running service ----------
[ "$MODE" = "--pull" ] && compose pull

compose build
# Do not let a changed compose hash recreate PostgreSQL during application updates.
compose up -d --no-build --no-deps --no-recreate postgres
for _ in $(seq 1 60); do
  compose exec -T postgres pg_isready -U openpr -d openpr >/dev/null 2>&1 && break
  sleep 2
done
compose exec -T postgres pg_isready -U openpr -d openpr >/dev/null 2>&1 \
  || { echo "❌ PostgreSQL not ready"; compose logs postgres | tail -30; exit 1; }
echo "✅ postgres ready"

# Podman Compose can keep an existing container after its image tag is rebuilt.
# Force replacement, but exclude dependencies so PostgreSQL stays running.
# Each service starts separately to avoid rebuilding a combined dependency graph.
echo "♻️  Replacing application containers with the built images..."
compose up -d --no-build --no-deps --force-recreate api
for _ in $(seq 1 60); do
  curl -fsS -m 5 "$api_url/health" >/dev/null 2>&1 && break
  sleep 2
done
curl -fsS -m 5 "$api_url/health" >/dev/null 2>&1 \
  || { echo "❌ API not healthy"; compose logs api | tail -40; exit 1; }
echo "✅ api healthy"

for service in worker mcp-server frontend; do
  compose up -d --no-build --no-deps --force-recreate "$service"
done

# ---------- final readiness ----------
echo "⏳ Waiting for all services..."
services_ready=0
for _ in $(seq 1 60); do
  if curl -fsS -m 5 "$api_url/health" >/dev/null 2>&1 &&
    curl -fsS -m 5 "$mcp_url/health" >/dev/null 2>&1 &&
    curl -fsS -m 5 -o /dev/null "$frontend_url/" 2>/dev/null; then
    services_ready=1
    break
  fi
  sleep 2
done
if [ "$services_ready" -ne 1 ]; then
  echo "❌ Timeout waiting for all services" >&2
  compose ps
  exit 1
fi

echo
echo "🎉 Services:"
echo "  Frontend: $frontend_url"
echo "  API:      $api_url"
echo "  MCP:      $mcp_url"
echo
compose ps
