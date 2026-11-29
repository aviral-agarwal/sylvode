#!/usr/bin/env bash
# Podman/Docker-agnostic launcher. Does NOT modify scripts/start.sh.
# Reuses start.sh only for config generation + validation (provider-agnostic),
# then runs the real container commands with the detected engine.
#
# The backend is compiled inside a container (docker-compose.launcher.yml points at the
# multi-stage Dockerfile), so the host's Rust toolchain and glibc no longer decide whether the
# packaged binaries can run. An existing application container is replaced only when the image it
# was created from differs from the selected local image ID.
#
# Usage: scripts/start-podman.sh [--frontend-only | --backend-only] [--no-build] [--pull]
#        scripts/start-podman.sh --check-config
set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$PROJECT_ROOT"

usage() {
  cat <<'EOF'
Usage: scripts/start-podman.sh [options]

Builds the selected application images inside containers, then creates, starts, keeps or replaces
application containers based on image IDs. PostgreSQL is kept running and its data preserved.

Backend deployment is gated: PostgreSQL must accept TCP connections, then a one-shot `migrate`
service applies and verifies the schema before any API, worker or MCP container is created or
replaced. A migration failure stops the deployment and leaves existing data untouched.

  (no option)       Build and deploy API, worker, MCP server and frontend.
  --frontend-only   Build and deploy only the frontend. Requires a healthy API.
  --backend-only    Build and deploy only API, worker and MCP server. Requires PostgreSQL, and
                    applies migrations before deploying.
  --no-build        Do not build; use the application images already in local storage.
  --pull            Pull base images before building.
  --check-config    Generate any missing configuration, validate it, and exit.
  -h, --help        Show this help.

Examples:
  bash scripts/start-podman.sh
  bash scripts/start-podman.sh --frontend-only
  bash scripts/start-podman.sh --backend-only --no-build
EOF
}

DO_BUILD=1
PULL=0
CHECK_CONFIG=0
FRONTEND_ONLY=0
BACKEND_ONLY=0
for arg in "$@"; do
  case "$arg" in
    --check-config) CHECK_CONFIG=1 ;;
    --pull) PULL=1 ;;
    --no-build) DO_BUILD=0 ;;
    --frontend-only) FRONTEND_ONLY=1 ;;
    --backend-only) BACKEND_ONLY=1 ;;
    -h | --help) usage; exit 0 ;;
    *) echo "Unknown argument: $arg" >&2; usage >&2; exit 2 ;;
  esac
done
if [ "$CHECK_CONFIG" = 1 ] && { [ "$PULL" = 1 ] || [ "$DO_BUILD" = 0 ] ||
  [ "$FRONTEND_ONLY" = 1 ] || [ "$BACKEND_ONLY" = 1 ]; }; then
  echo "--check-config cannot be combined with deployment options" >&2
  usage >&2
  exit 2
fi
if [ "$PULL" = 1 ] && [ "$DO_BUILD" = 0 ]; then
  echo "--pull cannot be combined with --no-build" >&2
  usage >&2
  exit 2
fi
if [ "$FRONTEND_ONLY" = 1 ] && [ "$BACKEND_ONLY" = 1 ]; then
  echo "--frontend-only and --backend-only cannot be combined" >&2
  usage >&2
  exit 2
fi
SCOPE=all
if [ "$FRONTEND_ONLY" = 1 ]; then SCOPE=frontend; fi
if [ "$BACKEND_ONLY" = 1 ]; then SCOPE=backend; fi

# Configuration checks also work on hosts without a container engine.
if [ "$CHECK_CONFIG" = 1 ]; then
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
echo "🐳 engine: $ENGINE"

# ---------- config (reuse upstream, provider-agnostic) ----------
bash scripts/start.sh --check-config

LAUNCHER_OVERRIDE=${SYLVODE_LAUNCHER_OVERRIDE:-$PROJECT_ROOT/docker-compose.launcher.yml}
[ -r "$LAUNCHER_OVERRIDE" ] || {
  echo "❌ compose override not readable: $LAUNCHER_OVERRIDE" >&2
  exit 1
}
compose() { "${COMPOSE[@]}" -f docker-compose.yml -f "$LAUNCHER_OVERRIDE" "$@"; }

# start.sh runs in a child shell; read and export the same compose settings here.
# shellcheck source=scripts/lib/sylvode_env.sh
source "$PROJECT_ROOT/scripts/lib/sylvode_env.sh"
for setting in \
  'SYLVODE_BIND_HOST 127.0.0.1' 'SYLVODE_API_PORT 8081' \
  'SYLVODE_MCP_PORT 8090' 'SYLVODE_FRONTEND_PORT 3000' \
  'SYLVODE_API_IMAGE localhost/sylvode_api:latest' \
  'SYLVODE_WORKER_IMAGE localhost/sylvode_worker:latest' \
  'SYLVODE_MCP_IMAGE localhost/sylvode_mcp-server:latest' \
  'SYLVODE_FRONTEND_IMAGE localhost/sylvode_frontend:latest'; do
  key=${setting%% *}
  sylvode_resolve_env_into "$key" .env "$key" "${setting#* }"
  export "${key?}"
done

project_name=${COMPOSE_PROJECT_NAME:-$(basename "$PROJECT_ROOT")}
project_name=$(printf '%s' "$project_name" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9_-]//g; s/^[^a-z0-9]*//')
[ -n "$project_name" ] || project_name=sylvode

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

case "$SCOPE" in
  all) SERVICES=(api worker mcp-server frontend) ;;
  backend) SERVICES=(api worker mcp-server) ;;
  frontend) SERVICES=(frontend) ;;
esac
image_ref() {
  case "$1" in
    api) printf '%s' "$SYLVODE_API_IMAGE" ;;
    worker) printf '%s' "$SYLVODE_WORKER_IMAGE" ;;
    mcp-server) printf '%s' "$SYLVODE_MCP_IMAGE" ;;
    frontend) printf '%s' "$SYLVODE_FRONTEND_IMAGE" ;;
  esac
}

# ---------- engine helpers ----------
image_id() {
  "$ENGINE" image inspect "$1" --format '{{.Id}}' 2>/dev/null | head -n 1 | sed 's/^sha256://' || true
}
container_id_for() {
  "$ENGINE" ps -a \
    --filter "label=com.docker.compose.project=$project_name" \
    --filter "label=com.docker.compose.service=$1" \
    --format '{{.ID}}' 2>/dev/null | head -n 1 || true
}
container_image_id() {
  "$ENGINE" inspect "$1" --format '{{.Image}}' 2>/dev/null | head -n 1 | sed 's/^sha256://' || true
}
container_state() {
  "$ENGINE" inspect "$1" --format '{{.State.Status}}' 2>/dev/null | head -n 1 || true
}
container_health() {
  "$ENGINE" inspect "$1" \
    --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' 2>/dev/null | head -n 1 || true
}

wait_for_postgres() {
  local cid state attempt
  for attempt in $(seq 1 60); do
    # Explicit TCP: during first-time initialisation the image runs a temporary server that only
    # listens on the Unix socket, and a socket check would call that "ready" too early.
    if compose exec -T postgres pg_isready -h 127.0.0.1 -U openpr -d openpr >/dev/null 2>&1; then
      return 0
    fi
    cid=$(container_id_for postgres)
    if [ -n "$cid" ]; then
      state=$(container_state "$cid")
      case "$state" in
        exited | dead)
          echo "❌ PostgreSQL stopped during startup (state: $state)" >&2
          compose logs postgres | tail -40 >&2 || true
          return 1
          ;;
      esac
    fi
    sleep 2
  done
  echo "❌ PostgreSQL did not accept TCP connections within 120 seconds" >&2
  compose ps >&2 || true
  compose logs postgres | tail -40 >&2 || true
  return 1
}

wait_for_url() {
  local url=$1 label=$2 service=${3:-} cid state attempt
  for attempt in $(seq 1 60); do
    curl -fsS -m 5 "$url" >/dev/null 2>&1 && return 0
    if [ -n "$service" ]; then
      cid=$(container_id_for "$service")
      if [ -n "$cid" ]; then
        state=$(container_state "$cid")
        case "$state" in
          exited | dead)
            echo "❌ $label stopped during startup (state: $state)" >&2
            compose logs "$service" | tail -40 >&2 || true
            return 1
            ;;
        esac
      fi
    fi
    sleep 2
  done
  echo "❌ $label not ready at $url" >&2
  if [ -n "$service" ]; then
    compose logs "$service" | tail -40 >&2 || true
  fi
  return 1
}

# Keep PostgreSQL running across application updates. A postgres image or configuration change is
# reported but never applied here: upgrading the database image is a separate, deliberate operation.
ensure_postgres() {
  local cid state
  cid=$(container_id_for postgres)
  if [ -z "$cid" ]; then
    echo "  postgres: creating container"
    compose up -d --no-build --no-deps --no-recreate postgres
  else
    state=$(container_state "$cid")
    if [ "$state" = running ]; then
      echo "  postgres: running — keeping container"
    else
      echo "  postgres: $state — starting container"
      compose up -d --no-build --no-deps --no-recreate postgres
    fi
  fi
  wait_for_postgres
}

require_postgres() {
  local cid state
  cid=$(container_id_for postgres)
  if [ -z "$cid" ]; then
    echo "❌ PostgreSQL is not running. Run a full startup first: bash scripts/start-podman.sh" >&2
    exit 1
  fi
  state=$(container_state "$cid")
  if [ "$state" != running ]; then
    echo "❌ PostgreSQL is $state. Run a full startup first: bash scripts/start-podman.sh" >&2
    exit 1
  fi
  if ! compose exec -T postgres pg_isready -h 127.0.0.1 -U openpr -d openpr >/dev/null 2>&1; then
    echo "❌ PostgreSQL is not ready. Run a full startup first: bash scripts/start-podman.sh" >&2
    exit 1
  fi
}

# Apply the application schema as an explicit deployment stage. PostgreSQL must be reachable over
# TCP first; the one-shot container then runs the same migration runner the API embeds, exits, and
# only a zero exit status lets deployment continue.
run_migrations_step() {
  echo "🗃  Applying database migrations..."
  wait_for_postgres
  if ! compose run --rm --no-deps -T migrate; then
    echo "❌ Database migrations failed; application deployment stopped." >&2
    echo "   The database and already-applied migrations were not rolled back." >&2
    exit 1
  fi
  echo "✅ database migrations applied and verified"
}

require_api() {
  local cid state
  cid=$(container_id_for api)
  if [ -z "$cid" ]; then
    echo "❌ The API is not running. Run a full startup first: bash scripts/start-podman.sh" >&2
    exit 1
  fi
  state=$(container_state "$cid")
  if [ "$state" != running ] || ! curl -fsS -m 5 "$api_url/health" >/dev/null 2>&1; then
    echo "❌ The API is not healthy. Run a full startup first: bash scripts/start-podman.sh" >&2
    exit 1
  fi
}

deploy_app_service() {
  local service=$1 ref=$2 expected=$3 cid current state health
  cid=$(container_id_for "$service")
  if [ -z "$cid" ]; then
    echo "  $service: creating container"
    compose up -d --no-build --no-deps --no-recreate "$service"
  else
    current=$(container_image_id "$cid")
    if [ "$current" != "$expected" ]; then
      echo "  $service: image changed — replacing container"
      compose up -d --no-build --no-deps --force-recreate "$service"
    else
      state=$(container_state "$cid")
      if [ "$state" = running ]; then
        health=$(container_health "$cid")
        if [ "$health" = unhealthy ]; then
          echo "❌ $service is running but unhealthy with the selected image." >&2
          echo "   Not replacing it automatically; inspect: compose logs $service" >&2
          compose logs "$service" | tail -30 >&2 || true
          exit 1
        fi
        echo "  $service: same image, running — keeping container"
      else
        echo "  $service: same image, $state — starting container"
        compose up -d --no-build --no-deps --no-recreate "$service"
      fi
    fi
  fi

  cid=$(container_id_for "$service")
  if [ -z "$cid" ] || [ "$(container_image_id "$cid")" != "$expected" ]; then
    echo "❌ $service did not end up on the selected image ($ref)" >&2
    exit 1
  fi
}

# ---------- preflight ----------
declare -A IMAGE_REF IMAGE_ID
for service in "${SERVICES[@]}"; do
  ref=$(image_ref "$service")
  IMAGE_REF[$service]=$ref
  if ! "$ENGINE" image inspect "$ref" >/dev/null 2>&1; then
    if [ "$DO_BUILD" = 1 ]; then
      : # built below
    else
      echo "❌ image not found locally: $ref" >&2
      echo "   Run without --no-build to build it." >&2
      exit 1
    fi
  fi
done

# ---------- dependency checks (before any build work) ----------
case "$SCOPE" in
  backend) require_postgres ;;
  frontend) require_api ;;
esac

# ---------- build ----------
if [ "$DO_BUILD" = 1 ]; then
  if [ "$PULL" = 1 ]; then
    echo "📥 Refreshing base images..."
    compose pull postgres
  fi
  echo "🔨 Building: ${SERVICES[*]}"
  # Build one service at a time. A single multi-service build runs the Buildah steps in parallel,
  # which on a memory-constrained machine has produced a failing buildah working container and
  # aborted the whole deployment. Sequential builds are slower but reproduce reliably.
  if [ "$PULL" = 1 ]; then
    for service in "${SERVICES[@]}"; do
      compose build --pull "$service"
    done
  else
    for service in "${SERVICES[@]}"; do
      compose build "$service"
    done
  fi
fi

# Resolve every selected image before any container is touched.
for service in "${SERVICES[@]}"; do
  id=$(image_id "${IMAGE_REF[$service]}")
  if [ -z "$id" ]; then
    echo "❌ could not resolve image ID for ${IMAGE_REF[$service]}" >&2
    exit 1
  fi
  IMAGE_ID[$service]=$id
done

# ---------- backend executable check ----------
validate_backend_image() {
  local service=$1 ref=$2 command
  case "$service" in
    api) command='/app/api --help >/dev/null && test -x /app/collab-isolated-apply-worker' ;;
    worker) command='/app/worker --help >/dev/null' ;;
    mcp-server) command='/app/mcp-server --help >/dev/null' ;;
    *) return 0 ;;
  esac
  if ! "$ENGINE" run --rm --network none --entrypoint /bin/sh "$ref" -c "$command" >/dev/null 2>&1; then
    echo "❌ $service image cannot run its backend executable ($ref)." >&2
    echo "   The packaged binary is incompatible with the image or the build is incomplete." >&2
    exit 1
  fi
}
for service in "${SERVICES[@]}"; do
  [ "$service" = frontend ] || validate_backend_image "$service" "${IMAGE_REF[$service]}"
done

# ---------- deploy ----------
case "$SCOPE" in
  all)
    ensure_postgres
    run_migrations_step
    deploy_app_service api "${IMAGE_REF[api]}" "${IMAGE_ID[api]}"
    wait_for_url "$api_url/health" "API" api
    echo "✅ api healthy"
    deploy_app_service worker "${IMAGE_REF[worker]}" "${IMAGE_ID[worker]}"
    deploy_app_service mcp-server "${IMAGE_REF[mcp-server]}" "${IMAGE_ID[mcp-server]}"
    deploy_app_service frontend "${IMAGE_REF[frontend]}" "${IMAGE_ID[frontend]}"
    ;;
  backend)
    run_migrations_step
    deploy_app_service api "${IMAGE_REF[api]}" "${IMAGE_ID[api]}"
    wait_for_url "$api_url/health" "API" api
    echo "✅ api healthy"
    deploy_app_service worker "${IMAGE_REF[worker]}" "${IMAGE_ID[worker]}"
    deploy_app_service mcp-server "${IMAGE_REF[mcp-server]}" "${IMAGE_ID[mcp-server]}"
    ;;
  frontend)
    deploy_app_service frontend "${IMAGE_REF[frontend]}" "${IMAGE_ID[frontend]}"
    ;;
esac

# ---------- final readiness ----------
echo "⏳ Waiting for services..."
ready=0
for _ in $(seq 1 60); do
  if [ "$SCOPE" != frontend ] &&
    ! { curl -fsS -m 5 "$api_url/health" >/dev/null 2>&1 &&
      curl -fsS -m 5 "$mcp_url/health" >/dev/null 2>&1; }; then
    sleep 2
    continue
  fi
  if [ "$SCOPE" != backend ] &&
    ! curl -fsS -m 5 -o /dev/null "$frontend_url/" 2>/dev/null; then
    sleep 2
    continue
  fi
  ready=1
  break
done
if [ "$ready" -ne 1 ]; then
  echo "❌ Timeout waiting for all services" >&2
  compose ps
  exit 1
fi

echo
echo "🎉 Services:"
if [ "$SCOPE" != backend ]; then
  echo "  Frontend: $frontend_url"
fi
if [ "$SCOPE" != frontend ]; then
  echo "  API:      $api_url"
  echo "  MCP:      $mcp_url"
fi
echo
compose ps
