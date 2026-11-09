#!/usr/bin/env bash

set -euo pipefail

ACTION="${1:-help}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PARTICIPANT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
PARTICIPANT_CONF_FILE="${PARTICIPANT_DIR}/participant.env"
PARTICIPANT_PASS_FILE="${PARTICIPANT_DIR}/config/.pass"
PROMETHEUS_DIR="${SCRIPT_DIR}"
PROMETHEUS_TEMPLATE_FILE="${PROMETHEUS_DIR}/prometheus-config.yml.template"
PROMETHEUS_RENDERED_FILE="${PROMETHEUS_DIR}/rendered/prometheus.yml"
WEB_RENDERED_FILE="${PROMETHEUS_DIR}/rendered/web.yml"

die() {
  echo "ERROR: $*"
  exit 1
}

print_help() {
  cat <<'EOF'
Usage:
  bash ./prometheus.sh <command>

Commands:
  up      Start Prometheus (renders config and basic auth)
  down    Stop Prometheus and remove its volume
  status  Show Prometheus container status
  logs    Show Prometheus logs
  help    Show this help
EOF
}

load_conf() {
  [[ -f "${PARTICIPANT_CONF_FILE}" ]] || die "Missing participant.env"
  source "${PARTICIPANT_CONF_FILE}"
  [[ ! -f "${PARTICIPANT_PASS_FILE}" ]] || source "${PARTICIPANT_PASS_FILE}"

  PARTICIPANT="${PARTICIPANT:-$(basename "${PARTICIPANT_DIR}")}"
  PARTICIPANT="$(printf '%s' "${PARTICIPANT}" | tr '[:upper:]' '[:lower:]')"
  COMPOSE_PROJECT_NAME="${PARTICIPANT}"
  PARTICIPANT_DID="${DID:-did:web:${BASE_URL}:${PARTICIPANT}}"

  PROMETHEUS_ADMIN_USER="${PARTICIPANT}"
  PROMETHEUS_ADMIN_PASSWORD="${AUTH_KEY:-}"
}

public_query_url() {
  local scheme="http" port="${NGINX_HTTP_HOST_PORT:-9080}" authority="${BASE_URL}"
  local certs="${PARTICIPANT_DIR}/nginx/certs"
  if [[ -f "${certs}/tls.crt" && -f "${certs}/tls.key" && -f "${certs}/ca-bundle.crt" ]]; then
    scheme="https"
    port="${NGINX_HTTPS_HOST_PORT:-9443}"
  fi
  if [[ "${scheme}:${port}" != "http:80" && "${scheme}:${port}" != "https:443" ]]; then
    authority="${authority}:${port}"
  fi
  printf "%s://%s/%s/prometheus/api/v1/query" "${scheme}" "${authority}" "${PARTICIPANT}"
}

render_prometheus_config() {
  [[ -f "${PROMETHEUS_TEMPLATE_FILE}" ]] || die "Template not found: ${PROMETHEUS_TEMPLATE_FILE}"

  while IFS= read -r line || [[ -n "${line}" ]]; do
    local rendered="${line}"
    while [[ "${rendered}" =~ (\$\{[A-Za-z_][A-Za-z0-9_]*\}) ]]; do
      local placeholder="${BASH_REMATCH[1]}"
      local var_name="${placeholder:2:${#placeholder}-3}"
      local var_value="${!var_name:-}"
      rendered="${rendered//${placeholder}/${var_value}}"
    done
    rendered="${rendered//\\\$/\$}"
    printf '%s\n' "${rendered}"
  done < "${PROMETHEUS_TEMPLATE_FILE}" > "${PROMETHEUS_RENDERED_FILE}"
}

render_web_config() {
  local hash
  if command -v htpasswd >/dev/null 2>&1; then
    hash="$(htpasswd -nbBC 12 "" "${PROMETHEUS_ADMIN_PASSWORD}" | tr -d ':\n')"
  elif command -v python3 >/dev/null 2>&1 && python3 -c "import bcrypt" 2>/dev/null; then
    hash="$(PROMETHEUS_ADMIN_PASSWORD="${PROMETHEUS_ADMIN_PASSWORD}" python3 -c 'import bcrypt, os; print(bcrypt.hashpw(os.environ["PROMETHEUS_ADMIN_PASSWORD"].encode(), bcrypt.gensalt(12)).decode())')"
  elif docker info >/dev/null 2>&1; then
    # No local bcrypt tool. Docker is already a hard requirement here, so use it
    # instead of asking everyone to install apache2-utils or python3-bcrypt.
    hash="$(MSYS_NO_PATHCONV=1 docker run --rm httpd:2.4-alpine \
      htpasswd -nbBC 12 "" "${PROMETHEUS_ADMIN_PASSWORD}" | tr -d ':\n')"
  else
    die "Cannot generate bcrypt hash: no htpasswd, no python3-bcrypt, and Docker is not reachable."
  fi

  cat > "${WEB_RENDERED_FILE}" <<EOF
basic_auth_users:
  ${PROMETHEUS_ADMIN_USER}: ${hash}
EOF

}

compose() {
  set -a
  load_conf
  set +a
  docker compose --project-name "${COMPOSE_PROJECT_NAME}" -f "${SCRIPT_DIR}/prometheus.yml" "$@"
}

up() {
  set -a
  load_conf
  set +a
  [[ -f "${PARTICIPANT_PASS_FILE}" && -n "${PROMETHEUS_ADMIN_PASSWORD}" ]] \
    || die "Missing AUTH_KEY in config/.pass. Run bash ./setup.sh up first."
  [[ "${PARTICIPANT}" =~ ^[a-z0-9][a-z0-9-]*$ ]] \
    || die "PARTICIPANT must contain only lowercase letters, numbers, and dashes."
  mkdir -p "${PROMETHEUS_DIR}/rendered"
  render_prometheus_config
  render_web_config
  docker compose --project-name "${COMPOSE_PROJECT_NAME}" -f "${SCRIPT_DIR}/prometheus.yml" up -d
  MSYS_NO_PATHCONV=1 docker exec "${COMPOSE_PROJECT_NAME}_prometheus" promtool check config /etc/prometheus/prometheus.yml \
    || die "Rendered prometheus.yml failed promtool validation"
  # config.auto-reload/web.enable-lifecycle are off by default, so a re-render on an
  # already-running container needs an explicit reload signal.
  # Signal from inside the container on purpose: `docker kill` (even with a
  # non-terminating signal) flags the container as manually stopped, which
  # silently disables its restart policy until it is recreated.
  docker exec "${COMPOSE_PROJECT_NAME}_prometheus" kill -HUP 1 >/dev/null 2>&1 || true

  echo "Prometheus started. Query endpoint: $(public_query_url) (user: ${PARTICIPANT})"
}

down() {
  compose down -v 2>/dev/null || true
}

status() {
  compose ps
}

logs() {
  compose logs --tail=200 -f prometheus
}

case "${ACTION}" in
  help|-h|--help) print_help ;;
  up)     up ;;
  down)   down ;;
  status) status ;;
  logs)   logs ;;
  *)
    print_help
    exit 1
    ;;
esac
