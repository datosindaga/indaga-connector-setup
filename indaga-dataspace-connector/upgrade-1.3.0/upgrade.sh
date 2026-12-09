#!/bin/bash
# Upgrade of an Indaga participant to 1.3.0 (OAuth 2.0 alpha, connector 1.3.0 with Liquibase, EDC latest, Prometheus).
# Works from 1.0.x and from 1.1.x/1.2.x: the connector schema is migrated by Liquibase when the connector starts.
#
# Usage (as root, from the new version of the repo in /opt/.indaga-deploy):
#   bash upgrade.sh check       # read-only pre-flight, run it first
#   bash upgrade.sh backup      # DB dumps + config tarball + EDC copy + image tags (pre-1.3.0)
#   bash upgrade.sh pull        # pull every new image before touching anything
#   bash upgrade.sh oauth       # SQL 1.2.0 (if missing) + 2.0.0, image -> alpha, recreate auth   -> OAUTH OK
#   bash upgrade.sh connector   # properties + recreate connector (Liquibase migrates the schema)  -> CONNECTOR OK
#   bash upgrade.sh edc         # new setup.sh/edc.yml/env/nginx/observability, update-edc + reload,
#                               # Prometheus check and tenant FC/Prometheus URLs                    -> EDC OK
#   bash upgrade.sh verify      # read-only post-checks (images, DID, FC, Prometheus)
#   bash upgrade.sh all         # check, backup, pull, oauth, connector, edc, verify
#   bash upgrade.sh rollback [backup dir]   # restore DBs, config and previous images (ASSUME_YES=1 to skip the prompt)
#
# Every EDC participant under /opt/indaga-edc is backed up, upgraded, checked and rolled back; EDC_DIR=/opt/indaga-edc/<p>
# limits it to one. auth, connector and their DB are shared: one rollback point per machine.
# Paths follow the standard install; override them with env vars for custom installs.
# REGISTRY_USER/REGISTRY_TOKEN (deploy token) make 'pull' log in to registry.itg.es first.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SQL_DIR="${SCRIPT_DIR}/sql"
EDC_SRC="$(cd "${SCRIPT_DIR}/../../edc-connector/participant" && pwd)"

DEPLOY_DIR="${DEPLOY_DIR:-/opt/.indaga}"
CORE_YML="${CORE_YML:-${DEPLOY_DIR}/indaga-dataspace-connector-core.yml}"
DB_YML="${DB_YML:-${DEPLOY_DIR}/indaga-dataspace-connector-databases.yml}"
AUTH_DIR="${AUTH_DIR:-/opt/indaga-auth}"
CONN_DIR="${CONN_DIR:-/opt/indaga-dataspace-connector}"
# Every EDC participant of the machine, or only EDC_DIR when set. auth, connector and their DB are shared by all.
if [[ -n "${EDC_DIR:-}" ]]; then EDC_DIRS="${EDC_DIR}"; else EDC_DIRS="$(ls -d /opt/indaga-edc/*/setup.sh 2>/dev/null | xargs -r -n1 dirname || true)"; fi
EDC_DIR=""
PG_USER="${PG_USER:-indaga}"
PG_DB="${PG_DB:-indaga}"
AUTH_TAG="${AUTH_TAG:-alpha}"
REGISTRY="${REGISTRY:-registry.itg.es}"
BACKUP_ROOT="${BACKUP_ROOT:-/opt/.backups}"
LAST_BACKUP_FILE="${BACKUP_ROOT}/upgrade-1.3.0.last"
STARTUP_TIMEOUT="${STARTUP_TIMEOUT:-300}"

die() { echo "ERROR: $*" >&2; exit 1; }
step() { echo; echo "==> $*"; }

core() { docker compose -f "${CORE_YML}" "$@"; }
svc_container() { core ps -q "$1" 2>/dev/null; }
pg_container() { [[ -n "${PG_CONTAINER:-}" ]] && echo "${PG_CONTAINER}" || docker compose -f "${DB_YML}" ps -q postgres 2>/dev/null; }
pg() { docker exec -i "$(pg_container)" psql -U "${PG_USER}" -d "${PG_DB}" -v ON_ERROR_STOP=1 -q "$@"; }
pg_value() { pg -tA -c "$1" | tr -d '[:space:]'; }
pg_file() { echo "    psql < $(basename "$1")"; pg -1 < "$1"; }
table_exists() { [[ -n "$(pg_value "select to_regclass('$1')")" ]]; }
prop() { grep -m1 "^$2=" "$1" | cut -d= -f2-; }

edc_env() { (set -a; source "${EDC_DIR}/participant.env"; echo "${!1:-}"); }
edc_pass() { (source "${EDC_DIR}/config/.pass"; echo "${!1:-}"); }
# Same as setup.sh: PARTICIPANT from participant.env, or the folder name (the Indaga template has no PARTICIPANT line).
edc_project() { local p; p="$(edc_env PARTICIPANT)"; echo "${p:-$(basename "${EDC_DIR}")}" | tr '[:upper:]' '[:lower:]'; }
edc_services="controlplane dataplane identity-hub federated-catalog"
# Runs "$@" once per participant with EDC_DIR pointing to it (the edc_* helpers read EDC_DIR).
for_each_edc() {
  [[ -n "${EDC_DIRS}" ]] || die "No EDC participant under /opt/indaga-edc (set EDC_DIR=/opt/indaga-edc/<participant>)."
  local d
  for d in ${EDC_DIRS}; do EDC_DIR="${d}"; "$@"; done
}

# Scheme and port of the participant nginx, as setup.sh renders it (TLS only with the three cert files).
edc_scheme() { [[ -f "${EDC_DIR}/nginx/certs/tls.crt" && -f "${EDC_DIR}/nginx/certs/tls.key" && -f "${EDC_DIR}/nginx/certs/ca-bundle.crt" ]] && echo https || echo http; }
edc_port() {
  local p
  if [[ "$(edc_scheme)" == https ]]; then p="$(edc_env NGINX_HTTPS_HOST_PORT)"; echo "${p:-9443}"
  else p="$(edc_env NGINX_HTTP_HOST_PORT)"; echo "${p:-9080}"; fi
}
# Base URL of the participant nginx on this machine (the public one goes through the host proxy).
public_base() {
  local port; port="$(edc_port)"
  [[ "$(edc_scheme):${port}" =~ ^(https:443|http:80)$ ]] && port="" || port=":${port}"
  echo "$(edc_scheme)://$(edc_env BASE_URL)${port}/$(edc_project)"
}
# curl the participant nginx on this machine (no hairpin through the public DNS). Extra args go before the URL.
edc_curl() {
  local path="$1"; shift
  local host port; host="$(edc_env BASE_URL)"; port="$(edc_port)"
  curl -sk -m 15 --resolve "${host}:${port}:127.0.0.1" "$@" "$(edc_scheme)://${host}:${port}/$(edc_project)${path}"
}
did_key() { edc_curl /did.json | grep -o '"[xyn]" *: *"[^"]*"' || true; }

backup_dir() {
  local dir="${1:-}"
  [[ -n "${dir}" ]] || dir="$(cat "${LAST_BACKUP_FILE}" 2>/dev/null || true)"
  [[ -n "${dir}" && -d "${dir}" ]] || die "No backup found. Run 'bash upgrade.sh backup' first."
  echo "${dir}"
}

# Wait until a Quarkus service logs "started in" after $2 (RFC3339); fail if it does not within STARTUP_TIMEOUT.
wait_started() {
  local svc="$1" since="$2" waited=0
  echo "    waiting for ${svc} to start..."
  while (( waited < STARTUP_TIMEOUT )); do
    # Not grep -q: with pipefail, grep quitting early makes 'compose logs' fail on SIGPIPE.
    if core logs --since "${since}" "${svc}" 2>/dev/null | grep 'started in' > /dev/null; then
      return 0
    fi
    sleep 5; waited=$((waited + 5))
  done
  core logs --since "${since}" --tail 60 "${svc}" || true
  die "${svc} did not start in ${STARTUP_TIMEOUT}s. Check the logs above; to undo everything: bash upgrade.sh rollback"
}

check() {
  step "Pre-flight checks"
  [[ "$(id -u)" -eq 0 ]] || die "Run as root (sudo -i)."
  command -v docker >/dev/null || die "docker not found."
  docker compose version >/dev/null || die "docker compose v2 not found."
  # Amazon Linux 2023: jq is not in the base AMI (dnf install -y jq).
  for c in curl openssl tar gzip find jq; do command -v "${c}" >/dev/null || die "${c} not found."; done
  for f in "${CORE_YML}" "${DB_YML}" "${AUTH_DIR}/application.properties" "${CONN_DIR}/application.properties"; do
    [[ -f "${f}" ]] || die "Missing ${f} (set DEPLOY_DIR/CORE_YML/DB_YML/AUTH_DIR/CONN_DIR for custom installs)."
  done
  [[ -n "$(pg_container)" ]] || die "PostgreSQL container not running (${DB_YML})."
  [[ -n "$(svc_container auth)" && -n "$(svc_container connector)" ]] || die "auth/connector not running (${CORE_YML})."
  echo "    auth:      $(docker inspect -f '{{.Config.Image}}' "$(svc_container auth)")"
  echo "    connector: $(docker inspect -f '{{.Config.Image}}' "$(svc_container connector)")"
  # The federated catalog reads connector.contact with INDAGA_POSTGRES_PASSWORD; edc takes it from here.
  [[ -n "$(prop "${CONN_DIR}/application.properties" quarkus.datasource.password)" ]] \
    || die "quarkus.datasource.password not found in ${CONN_DIR}/application.properties."

  # minio/minio can no longer be pulled from Docker Hub: if the local image goes, MinIO cannot be recreated.
  local minio
  minio="$(grep -o 'image: *"\?[^"]*minio[^"]*' "${DB_YML}" | sed 's/image: *"\?//' | head -1)"
  if [[ "${minio}" == minio/minio* ]]; then
    echo "    WARNING: MinIO image ${minio} (Docker Hub, no longer pullable; local copy $(docker image inspect "${minio}" > /dev/null 2>&1 && echo present || echo MISSING))."
    echo "             Switch ${DB_YML} to ${REGISTRY}/public-projects/deploy/devops-deploy-repo/minio:latest after checking the version."
  fi

  for_each_edc check_edc

  local free
  mkdir -p "${BACKUP_ROOT}"
  free="$(df -Pm "${BACKUP_ROOT}" | awk 'NR==2 {print $4}')"
  echo "    free disk: ${free} MB"
  (( free > 2048 )) || die "Less than 2 GB free for backups."
  echo "CHECK OK"
}

check_edc() {
  [[ -f "${EDC_DIR}/participant.env" && -f "${EDC_DIR}/config/.pass" ]] \
    || die "EDC participant not found in ${EDC_DIR} (set EDC_DIR=/opt/indaga-edc/<participant>)."
  # setup.sh sources it: an unquoted value with spaces makes every command fail.
  bash -c 'set -e; source "$1"' _ "${EDC_DIR}/participant.env" > /dev/null 2>&1 \
    || die "${EDC_DIR}/participant.env does not load in bash (quote values with spaces): $(bash -c 'source "$1"' _ "${EDC_DIR}/participant.env" 2>&1 > /dev/null | head -1)"
  echo "    EDC:       ${EDC_DIR} (participant $(edc_project), $(public_base))"
  [[ -n "$(edc_pass AUTH_KEY)" ]] || die "AUTH_KEY missing in ${EDC_DIR}/config/.pass."
  local did kty
  did="$(edc_curl /did.json)" || true
  kty="$(echo "${did}" | grep -o '"kty" *: *"[A-Z]*"' | head -1 | grep -o '[A-Z]*"$' | tr -d '"')"
  [[ -n "${kty}" ]] || die "Could not read $(public_base)/did.json from the local nginx."
  echo "    DID key:   ${kty}"
}

backup() {
  local dir="${BACKUP_ROOT}/upgrade-1.3.0-$(date +%F-%H%M%S)"
  step "Backup in ${dir}"
  mkdir -p "${dir}"
  chmod 700 "${dir}"

  echo "    connector DB (${PG_DB}) -> flythings.dump"
  docker exec "$(pg_container)" pg_dump -U "${PG_USER}" -Fc "${PG_DB}" > "${dir}/flythings.dump"
  docker exec -i "$(pg_container)" pg_restore -l < "${dir}/flythings.dump" > /dev/null || die "Invalid dump ${dir}/flythings.dump"

  echo "    config -> opt.tgz"
  tar czf "${dir}/opt.tgz" -P "${DEPLOY_DIR}" "${AUTH_DIR}" "${CONN_DIR}"

  # A previous run already set the rollback point: what runs now may be upgraded already,
  # so this copy must not move the :pre-1.3.0 tags nor become the rollback point.
  local first point="${dir}"; first="$(cat "${LAST_BACKUP_FILE}" 2>/dev/null || true)"
  if [[ -n "${first}" && -f "${first}/images.txt" ]]; then
    point="${first}"
  else
    echo "    auth, connector images -> tagged :pre-1.3.0"
    tag_pre $(svc_container auth) $(svc_container connector) > "${dir}/images.txt"
  fi

  for_each_edc backup_edc "${dir}" "${point}"

  if [[ "${point}" != "${dir}" ]]; then
    echo "BACKUP OK: ${dir} (extra copy; rollback still goes to ${point})"
    return
  fi
  echo "${dir}" > "${LAST_BACKUP_FILE}"
  echo "BACKUP OK: ${dir}"
}

# Tags the running image of each container as :pre-1.3.0 and prints its reference.
tag_pre() {
  local c img
  for c in "$@"; do
    img="$(docker inspect -f '{{.Config.Image}}' "${c}")"
    docker tag "$(docker inspect -f '{{.Image}}' "${c}")" "${img%:*}:pre-1.3.0"
    echo "${img}"
  done
}

# EDC DB, folder, did.json and images of one participant in edc/<participant>/. A participant that is not in the
# rollback point yet (not upgraded by this script) goes into it, so it can be rolled back too.
backup_edc() {
  local dir="$1" point="$2" p target; p="$(edc_project)"
  target="${dir}/edc/${p}"
  [[ "${point}" != "${dir}" && ! -d "${point}/edc/${p}" ]] && target="${point}/edc/${p}"
  mkdir -p "${target}"
  echo "    EDC ${p} -> ${target}"
  docker exec "${p}_postgres" sh -c 'pg_dumpall -U "$POSTGRES_USER" --clean --if-exists' > "${target}/postgres.sql"
  [[ -s "${target}/postgres.sql" ]] || die "Empty EDC dump of ${p}."
  cp -a "${EDC_DIR}" "${target}/dir"
  edc_curl /did.json > "${target}/did.json"
  if [[ "${target}" == "${point}/edc/${p}" ]]; then
    tag_pre $(for s in ${edc_services}; do docker ps -q -f "name=^${p}_${s}$"; done) >> "${point}/images.txt"
  else
    echo "    EDC ${p}: images :pre-1.3.0 kept from the previous run"
  fi
}

pull() {
  step "Pulling new images"
  if [[ -n "${REGISTRY_USER:-}" && -n "${REGISTRY_TOKEN:-}" ]]; then
    printf '%s' "${REGISTRY_TOKEN}" | docker login "${REGISTRY}" -u "${REGISTRY_USER}" --password-stdin > /dev/null
  fi
  local auth_img
  auth_img="$(grep -o "${REGISTRY}[^\"]*api-flythings-oauth:[A-Za-z0-9._-]*" "${CORE_YML}" | head -1)"
  docker pull -q "${auth_img%:*}:${AUTH_TAG}"
  core pull -q connector
  for img in $(grep -o "${REGISTRY//./\\.}/[^}\"]*:latest" "${EDC_SRC}/setup.sh"); do
    docker pull -q "${img}"
  done
  echo "PULL OK"
}

oauth() {
  backup_dir > /dev/null
  step "OAuth -> ${AUTH_TAG}"
  case "$(pg_value "select confdeltype from pg_constraint where conname='fk390vwohuayoo1j69gfo5t62kj'")" in
    a) pg_file "${SQL_DIR}/oauth-1.2.0.sql" ;;
    c) echo "    1.2.0 already applied" ;;
    *) die "Unexpected oauth schema (constraint fk390vwohuayoo1j69gfo5t62kj not found)." ;;
  esac
  pg_file "${SQL_DIR}/oauth-2.0.0-pre.sql"
  [[ -n "$(pg_value "select 1 from pg_constraint where conname='flyapp_scope_scope_unique'")" ]] \
    || die "flyapp_scope_scope_unique missing after 2.0.0-pre."

  # The Indaga template left flythings.oidc.sig=${FLYTHINGS_JWT_SIGN_KEY} unresolved: 1.1.0 ignored it, 2.0 does not start.
  local sig_file="${AUTH_DIR}/application.properties" sig
  if [[ "$(prop "${sig_file}" flythings.oidc.sig)" == *'${'* ]]; then
    openssl rsa -in "${AUTH_DIR}/privateKey.pem" -check -noout > /dev/null 2>&1 && sig=RS256 || sig=ES256
    sed -i "s#^flythings.oidc.sig=.*#flythings.oidc.sig=${sig}#" "${sig_file}"
    echo "    flythings.oidc.sig=${sig} (from privateKey.pem)"
  fi

  s3_storage_keys "${AUTH_DIR}/application.properties"
  sed -i "s#\(api-flythings-oauth\):[A-Za-z0-9._-]*#\1:${AUTH_TAG}#" "${CORE_YML}"
  local since; since="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  core up -d --no-deps --force-recreate auth
  wait_started auth "${since}"

  # Section 5 needs the tables Hibernate has just created.
  table_exists oauth.user_role || die "oauth.user_role was not created by auth 2.0."
  pg_file "${SQL_DIR}/oauth-2.0.0-post.sql"
  echo "OAUTH OK"
}

# Connector 1.3.0 and OAuth alpha read s3.storage.*; 1.2.x and earlier read s3.minio.*.
s3_storage_keys() {
  local file="$1"
  grep -q '^s3\.minio\.' "${file}" || return 0
  sed -i -E -e 's/^s3\.minio\.signer-type=/s3.storage.signerType=/' \
    -e 's/^s3\.minio\.region=.*/s3.storage.region=us-east-1/' -e 's/^s3\.minio\./s3.storage./' "${file}"
  echo "    s3.minio.* -> s3.storage.* in $(basename "$(dirname "${file}")")"
}

add_property() {
  local file="$1" key="$2" value="$3"
  if grep -q "^${key}=" "${file}"; then
    echo "    ${key} already in $(basename "$(dirname "${file}")")"
  else
    printf '\n%s=%s\n' "${key}" "${value}" >> "${file}"
    echo "    + ${key} -> $(basename "$(dirname "${file}")")"
  fi
}

connector() {
  backup_dir > /dev/null
  step "Connector -> 1.3.0"
  # 1.3.0 reads the transfer metrics from Prometheus: the callback token of 1.1.x/1.2.x is gone.
  if grep -q '^transfer.metrics.callback-token=' "${CONN_DIR}/application.properties"; then
    sed -i '/^transfer.metrics.callback-token=/d' "${CONN_DIR}/application.properties"
    echo "    - transfer.metrics.callback-token (no longer used)"
  fi
  # Keep API keys and FlyApp tokens out of the logs.
  local logging='quarkus.log.category."es.itg.flythings.sdk.util.quarkus.client.LoggingFilter".level'
  add_property "${CONN_DIR}/application.properties" "${logging}" WARN
  add_property "${AUTH_DIR}/application.properties" "${logging}" WARN
  s3_storage_keys "${CONN_DIR}/application.properties"
  # The Indaga template set s3.minio.key=flythings; MinIO's user is the one auth uses. 1.0 never touched MinIO,
  # 1.1 creates its bucket at startup and does not start with the wrong user.
  local minio_user; minio_user="$(prop "${AUTH_DIR}/application.properties" s3.storage.key)"
  minio_user="${minio_user:-$(prop "${AUTH_DIR}/application.properties" s3.minio.key)}"
  if [[ -n "${minio_user}" && "$(prop "${CONN_DIR}/application.properties" s3.storage.key)" != "${minio_user}" ]]; then
    sed -i "s#^s3.storage.key=.*#s3.storage.key=${minio_user}#" "${CONN_DIR}/application.properties"
    echo "    s3.storage.key=${minio_user} (from the auth properties)"
  fi
  find "${CONN_DIR}" "${AUTH_DIR}" -maxdepth 1 \( -name '*.bak*' -o -name '*.old' -o -name '*.orig' \) | grep . \
    && echo "    WARNING: Quarkus reads /deployments/config; move the files above out of it" || true

  local since; since="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  core up -d --no-deps --force-recreate connector
  wait_started connector "${since}"
  liquibase_check "${since}"
  echo "CONNECTOR OK"
}

# Liquibase migrates the schema at startup; the connector does not start if it fails, so here it only reports.
liquibase_check() {
  local since="${1:-}"
  table_exists connector.databasechangelog || die "connector.databasechangelog missing: Liquibase did not run (is the connector 1.3.0?)."
  echo "    Liquibase: $(pg_value "select count(*) from connector.databasechangelog") changesets," \
       "tags: $(pg_value "select string_agg(tag, ',' order by orderexecuted) from connector.databasechangelog where tag is not null")"
  # Old rows that break a new constraint do not block the start: the FK stays NOT VALID or the old constraint is kept.
  local invalid
  invalid="$(pg -tA -c "select conrelid::regclass || '.' || conname from pg_constraint c join pg_namespace n on n.oid = c.connamespace where n.nspname = 'connector' and not convalidated")"
  [[ -z "${invalid}" ]] || echo "    WARNING: constraints left NOT VALID (old rows break them), fix the data and VALIDATE them: ${invalid//$'\n'/ }"
  # Unique and enum CHECK constraints that could not be applied only leave a RAISE WARNING in the PostgreSQL log.
  if [[ -n "${since}" ]]; then
    docker logs --since "${since}" "$(pg_container)" 2>&1 | grep -E 'WARNING: .*(NOT VALID|not created|not updated)' \
      | sed 's/^/    WARNING (postgres): /' || true
  fi
}

wait_edc_healthy() {
  local p waited=0 bad
  p="$(edc_project)"
  echo "    waiting for healthy containers..."
  while (( waited < STARTUP_TIMEOUT )); do
    bad="$(for s in ${edc_services} nginx prometheus; do
      [[ "$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "${p}_${s}" 2>/dev/null)" =~ ^(healthy|running)$ ]] || echo "${s}"
    done | tr '\n' ' ')"
    [[ -z "${bad// /}" ]] && return 0
    # A recreated control plane cannot take the data plane lease until the old one expires (~60s), and the
    # data plane gives up registering after a few seconds: one restart once the lease is gone.
    if (( waited == 90 )) && [[ " ${bad} " == *" dataplane "* ]]; then
      echo "    restarting dataplane (registration lease held by the previous control plane)"
      docker restart "${p}_dataplane" > /dev/null
    fi
    sleep 5; waited=$((waited + 5))
  done
  die "Not healthy: ${bad}. Logs: bash ${EDC_DIR}/setup.sh logs <service>"
}

edc() { for_each_edc edc_one; }

edc_one() {
  local dir; dir="$(backup_dir)"
  local p; p="$(edc_project)"
  [[ -d "${dir}/edc/${p}" ]] || die "The backup ${dir} has no copy of participant ${p}: run 'bash upgrade.sh backup' first."
  step "EDC ${p} -> latest"

  # participant.env ships INDAGA_POSTGRES_PASSWORD=indaga: the federated catalog needs the real one.
  local dbpass; dbpass="$(prop "${CONN_DIR}/application.properties" quarkus.datasource.password)"
  if [[ "$(edc_env INDAGA_POSTGRES_PASSWORD)" != "${dbpass}" ]]; then
    sed -i '/^INDAGA_POSTGRES_PASSWORD=/d' "${EDC_DIR}/participant.env"
    printf '\nINDAGA_POSTGRES_PASSWORD=%s\n' "${dbpass}" >> "${EDC_DIR}/participant.env"
    echo "    INDAGA_POSTGRES_PASSWORD -> participant.env (from the connector properties)"
  fi

  cp "${EDC_SRC}/setup.sh" "${EDC_SRC}/edc.yml" "${EDC_SRC}/vault-edc.yml" "${EDC_DIR}/"
  cp -r "${EDC_SRC}/env" "${EDC_SRC}/observability" "${EDC_DIR}/"
  cp "${EDC_SRC}"/nginx/*.template "${EDC_DIR}/nginx/"
  # vault-edc.yml now has restart: always; apply it without recreating (and resealing) the running vault.
  docker update --restart always "${p}_vault" > /dev/null 2>&1 || true
  # Distroless images run as uid 65532.
  chmod 755 "${EDC_DIR}/config"
  [[ -f "${EDC_DIR}/config/participants.json" ]] && chmod 644 "${EDC_DIR}/config/participants.json"

  (cd "${EDC_DIR}" && bash ./setup.sh render && bash ./setup.sh update-edc && bash ./setup.sh reload)
  docker exec "${p}_nginx" nginx -t
  docker restart "${p}_nginx" > /dev/null
  (cd "${EDC_DIR}" && bash ./setup.sh debug-close) || true

  wait_edc_healthy
  [[ "$(did_key)" == "$(grep -o '"[xyn]" *: *"[^"]*"' "${dir}/edc/${p}/did.json")" ]] \
    || die "The DID key changed ($(public_base)/did.json). Run 'bash upgrade.sh rollback' now."
  echo "    did.json: same key as before"
  prometheus_check
  tenant
  echo "EDC ${p} OK"
}

# Prometheus behind nginx with basic auth <participant>:<AUTH_KEY>, as the connector queries it.
prometheus_check() {
  local p key out waited=0
  p="$(edc_project)"
  key="$(edc_pass AUTH_KEY)"
  echo "    waiting for Prometheus targets..."
  while (( waited < 120 )); do
    out="$(printf 'user = "%s:%s"\n' "${p}" "${key}" | edc_curl "/prometheus/api/v1/query?query=up" -K -)" || true
    echo "${out}" | grep -q '"status":"success"' && ! echo "${out}" | grep -q '"0"\]' && \
      [[ "$(echo "${out}" | grep -o '"job"' | wc -l)" -ge 4 ]] && break
    sleep 10; waited=$((waited + 10))
  done
  echo "${out}" | grep -q '"status":"success"' || die "Prometheus query failed: ${out:0:200}"
  echo "${out}" | grep -o '"job":"[^"]*"[^]]*"[01]"' | sed -E 's/"job":"([^"]*)".*"([01])"$/    up{\1} = \2/'
  echo "${out}" | grep -q '"0"\]' && echo "    WARNING: some targets are down (up = 0)" || true
}

# Point the connector tenant to its FC and Prometheus. Only fills empty values; the token is the control plane key.
# The public base comes from the tenant's control plane URL (https://<BASE_URL>/<participant>/cp, via the host proxy).
tenant() {
  local base did rows
  base="https://$(edc_env BASE_URL)/$(edc_project)"
  did="$(edc_pass DID)"; did="${did:-did:web:$(edc_env BASE_URL):$(edc_project)}"
  table_exists connector.tenant_config || die "connector.tenant_config does not exist (is the connector 1.3.0 up?)."
  rows="$(pg -tA -c "update connector.tenant_config set
      prometheus_url = coalesce(nullif(prometheus_url, ''), regexp_replace(url, '/cp/?$', '') || '/prometheus'),
      federated_catalog_url = coalesce(nullif(federated_catalog_url, ''), regexp_replace(url, '/cp/?$', '') || '/fc'),
      federated_catalog_token = coalesce(nullif(federated_catalog_token, ''), token)
    where did = '${did}' and url ~ '/cp/?$' returning prometheus_url || ' ' || federated_catalog_url")"
  if [[ -z "${rows}" ]]; then
    echo "    WARNING: no tenant with DID ${did} and a .../cp URL: set Prometheus URL ${base}/prometheus and FC URL ${base}/fc in the connector UI"
  else
    echo "    tenant (Prometheus, FC): ${rows}"
  fi
}

verify() {
  step "Verify"
  echo "    auth:      $(docker inspect -f '{{.Config.Image}}' "$(svc_container auth)")"
  echo "    connector: $(docker inspect -f '{{.Config.Image}}' "$(svc_container connector)")"
  liquibase_check
  for_each_edc verify_edc
  echo "VERIFY OK"
}

verify_edc() {
  echo "    EDC $(edc_project):"
  wait_edc_healthy
  echo "    DID key:   $(edc_curl /did.json | grep -o '"kty" *: *"[A-Z]*"' | head -1)"
  echo "    FC liveness: $(edc_curl /fc/api/check/liveness -o /dev/null -w '%{http_code}')"
  prometheus_check
}

rollback() {
  local dir; dir="$(backup_dir "${1:-}")"
  [[ -f "${dir}/images.txt" ]] \
    || die "${dir} is an extra copy taken after the first run, not a rollback point. Use $(cat "${LAST_BACKUP_FILE}" 2>/dev/null)."
  for_each_edc rollback_edc_check "${dir}"
  step "Rollback from ${dir}"
  if [[ "${ASSUME_YES:-}" != 1 ]]; then
    read -r -p "This restores the DBs and config from ${dir}. Type 'yes' to continue: " answer
    [[ "${answer}" == "yes" ]] || die "Cancelled."
  fi

  core stop auth connector || true
  for_each_edc edc_stop

  # pg_restore --clean cannot drop tables the new versions reference, so restore into a fresh database and swap names.
  # The upgraded database is kept as ${PG_DB}_upgraded_<time> in case something has to be recovered from it.
  echo "    connector DB"
  local pgc stamp; pgc="$(pg_container)"; stamp="$(date +%Y%m%d%H%M%S)"
  docker exec "${pgc}" psql -U "${PG_USER}" -d postgres -q -c "drop database if exists ${PG_DB}_rollback" -c "create database ${PG_DB}_rollback"
  docker exec -i "${pgc}" pg_restore -U "${PG_USER}" -d "${PG_DB}_rollback" --exit-on-error < "${dir}/flythings.dump"
  docker exec "${pgc}" psql -U "${PG_USER}" -d postgres -q -v ON_ERROR_STOP=1 \
    -c "select pg_terminate_backend(pid) from pg_stat_activity where datname = '${PG_DB}'" \
    -c "alter database ${PG_DB} rename to ${PG_DB}_upgraded_${stamp}" \
    -c "alter database ${PG_DB}_rollback rename to ${PG_DB}" > /dev/null
  echo "    (upgraded DB kept as ${PG_DB}_upgraded_${stamp})"

  echo "    config"
  tar xzf "${dir}/opt.tgz" -P

  echo "    images"
  local img ref
  while read -r img; do
    docker tag "${img%:*}:pre-1.3.0" "${img}"
    # Also the tag the restored compose file asks for, in case the container ran with another one.
    for ref in $(grep -o "${img%:*}:[A-Za-z0-9._-]*" "${CORE_YML}" | sort -u); do
      docker tag "${img%:*}:pre-1.3.0" "${ref}"
    done
  done < <(sort -u "${dir}/images.txt")

  core up -d --pull never --force-recreate auth connector
  for_each_edc rollback_edc "${dir}"
  # Back on the old versions: the next upgrade takes a new rollback point.
  rm -f "${LAST_BACKUP_FILE}"
  echo "ROLLBACK DONE. Check the services and the did.json of each participant above"
}

# Before touching anything: every participant to restore must be in the backup.
rollback_edc_check() {
  [[ -d "$1/edc/$(edc_project)/dir" ]] || die "$1 has no copy of participant $(edc_project) (${EDC_DIR})." \
    "It has: $(ls "$1/edc" 2>/dev/null | tr '\n' ' '). Set EDC_DIR=/opt/indaga-edc/<participant> to restore only those."
}

edc_stop() {
  local p s; p="$(edc_project)"
  for s in ${edc_services} prometheus; do docker stop "${p}_${s}" > /dev/null 2>&1 || true; done
}

rollback_edc() {
  local p b; p="$(edc_project)"; b="$1/edc/${p}"
  echo "    EDC ${p}: DB and folder"
  docker exec -i "${p}_postgres" sh -c 'psql -q -U "$POSTGRES_USER" -d postgres' < "${b}/postgres.sql" > "${b}/restore.log" 2>&1 || true
  echo "    $(grep -c '^ERROR' "${b}/restore.log" || true) errors restoring the EDC DB (the role ones are expected), see ${b}/restore.log"
  rm -rf "${EDC_DIR}" && cp -a "${b}/dir" "${EDC_DIR}"
  # The restored (old) setup.sh reload does not pull, so it recreates with the retagged images.
  (cd "${EDC_DIR}" && bash ./setup.sh reload) || echo "    WARNING: recreate the EDC by hand from ${EDC_DIR}"
  docker restart "${p}_nginx" > /dev/null || true
  echo "    EDC ${p}: check $(public_base)/did.json"
}

case "${1:-help}" in
  check) check ;;
  backup) check; backup ;;
  pull) pull ;;
  oauth) oauth ;;
  connector) connector ;;
  edc) edc ;;
  verify) verify ;;
  all) check; backup; pull; oauth; connector; edc; verify ;;
  rollback) rollback "${2:-}" ;;
  *) sed -n '2,18p' "$0" ;;
esac
