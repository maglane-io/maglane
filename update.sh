#!/usr/bin/env bash
set -euo pipefail

# The Git updater already refreshed the configuration in its checkout.
local_config=false
legacy_defaults=false
case "${1:-}" in
  --local-config) local_config=true ;;
  "") ;;
  *) echo "Usage: update.sh [--local-config]" >&2; exit 1 ;;
esac
if [ "${2:-}" = "--legacy-defaults" ] && [ "${local_config}" = true ]; then
  legacy_defaults=true
fi

REPO_OWNER="${MAGLANE_REPO_OWNER:-${MAGPIE_REPO_OWNER:-maglane-io}}"
REPO_NAME="${MAGLANE_REPO_NAME:-${MAGPIE_REPO_NAME:-maglane}}"
REPO_REF="${MAGLANE_REPO_REF:-${MAGPIE_REPO_REF:-master}}"
if [[ "${REPO_REF}" == refs/* ]]; then
  REPO_REF_PATH="${REPO_REF}"
else
  REPO_REF_PATH="refs/heads/${REPO_REF}"
fi

INSTALL_DIR="${MAGLANE_INSTALL_DIR:-${MAGPIE_INSTALL_DIR:-}}"
if [ -z "${INSTALL_DIR}" ]; then
  INSTALL_DIR=maglane
  if [ ! -d maglane ] && [ -d magpie ]; then
    INSTALL_DIR=magpie
  fi
fi
COMPOSE_URL="${MAGLANE_COMPOSE_URL:-${MAGPIE_COMPOSE_URL:-https://raw.githubusercontent.com/${REPO_OWNER}/${REPO_NAME}/${REPO_REF_PATH}/docker-compose.yml}}"
ENV_EXAMPLE_URL="${MAGLANE_ENV_EXAMPLE_URL:-${MAGPIE_ENV_EXAMPLE_URL:-https://raw.githubusercontent.com/${REPO_OWNER}/${REPO_NAME}/${REPO_REF_PATH}/.env.example}}"
PRODUCTION_COMPOSE_URL="${MAGLANE_PRODUCTION_COMPOSE_URL:-${MAGPIE_PRODUCTION_COMPOSE_URL:-https://raw.githubusercontent.com/${REPO_OWNER}/${REPO_NAME}/${REPO_REF_PATH}/docker-compose.production.yml}}"

if [[ -z "${INSTALL_DIR}" || "${INSTALL_DIR}" == "/" ]]; then
  echo "MAGLANE_INSTALL_DIR must not be empty or '/'." >&2
  exit 1
fi

if [ ! -d "${INSTALL_DIR}" ]; then
  echo "Install directory not found: ${INSTALL_DIR}" >&2
  echo "Run the installer first or set MAGLANE_INSTALL_DIR." >&2
  exit 1
fi

if ! command -v docker >/dev/null 2>&1; then
  echo "Docker is required but was not found in PATH." >&2
  exit 1
fi

docker_cmd=(docker)
docker_needs_sudo=0

docker_err=""
if ! "${docker_cmd[@]}" info >/dev/null 2>&1; then
  docker_err="$("${docker_cmd[@]}" info 2>&1 || true)"
  if printf '%s' "${docker_err}" | grep -qi "permission denied" && [ "$(id -u)" -ne 0 ] && command -v sudo >/dev/null 2>&1; then
    echo "Docker socket requires elevated permissions; trying sudo..." >&2
    if sudo -n docker info >/dev/null 2>&1; then
      docker_cmd=(sudo docker)
      docker_needs_sudo=1
      docker_err=""
    else
      echo "Sudo is required for Docker; you may be prompted for your password." >&2
      if sudo docker info >/dev/null; then
        docker_cmd=(sudo docker)
        docker_needs_sudo=1
        docker_err=""
      else
        docker_err="$(sudo docker info 2>&1 || true)"
      fi
    fi
  fi
fi

if ! "${docker_cmd[@]}" info >/dev/null 2>&1; then
  err="${docker_err:-$("${docker_cmd[@]}" info 2>&1 || true)}"
  echo "Docker daemon not reachable from this shell." >&2
  if [ -n "${err}" ]; then
    echo >&2
    echo "Docker output:" >&2
    echo "${err}" >&2
  fi
  echo >&2
  if printf '%s' "${err}" | grep -qi "permission denied"; then
    echo "Tip (Linux): your user may not have access to the Docker socket." >&2
    echo "  - Try: sudo usermod -aG docker \"$USER\"  (then log out/in, or run: newgrp docker)" >&2
    echo "  - If you rerun with sudo, pipe bash through sudo (common gotcha):" >&2
    echo "      curl ... | sudo bash" >&2
    echo "    (NOT: sudo curl ... | bash, which still runs bash as your user)" >&2
  else
    echo "Tip:" >&2
    echo "  - Ensure Docker Desktop/Engine is running" >&2
    echo "  - Check: docker context show && docker context ls" >&2
  fi
  exit 1
fi

if "${docker_cmd[@]}" compose version >/dev/null 2>&1; then
  compose_cmd=("${docker_cmd[@]}" compose)
elif command -v docker-compose >/dev/null 2>&1; then
  if [ "${docker_needs_sudo}" = "1" ]; then
    compose_cmd=(sudo docker-compose)
  else
    compose_cmd=(docker-compose)
  fi
else
  echo "Docker Compose is required but was not found. Install Docker Desktop or docker-compose." >&2
  exit 1
fi

download() {
  local url="$1"
  local dest="$2"

  if command -v curl >/dev/null 2>&1; then
    if ! curl -fsSL "${url}" -o "${dest}"; then
      echo "Download failed: ${url}" >&2
      return 1
    fi
  elif command -v wget >/dev/null 2>&1; then
    if ! wget -qO "${dest}" "${url}"; then
      echo "Download failed: ${url}" >&2
      return 1
    fi
  else
    echo "Need curl or wget to download files." >&2
    exit 1
  fi
}

cd "${INSTALL_DIR}"

dotenv_has_key() {
  local bom=$'\xef\xbb\xbf'
  [ -f .env ] && grep -Eq "^(${bom})?[[:space:]]*(export[[:space:]]+)?$1[[:space:]]*([:=]|#|$)" .env
}

append_dotenv() {
  (
    umask 077
    {
      if [ -s .env ] && [ -n "$(tail -c 1 .env)" ]; then
        printf '\n'
      fi
      printf '%s\n' "$@"
    } >> .env
  )
}

# BEGIN shared with install.sh and update.sh. Keep both copies identical.
dotenv_value() {
  [ -f .env ] || return 0
  awk -v key="$1" '
    NR == 1 { sub(/^\357\273\277/, "") }
    $0 ~ "^[[:space:]]*(export[[:space:]]+)?" key "[[:space:]]*([:=]|#|$)" {
      value = $0
      sub("^[[:space:]]*(export[[:space:]]+)?" key "[[:space:]]*", "", value)
      if (value !~ /^[:=]/) { value = ""; next }
      sub(/^[:=][[:space:]]*/, "", value)
      quote = substr(value, 1, 1)
      if (quote == "\"" || quote == sprintf("%c", 39)) {
        value = substr(value, 2)
        sub(quote ".*$", "", value)
      } else {
        sub(/[[:space:]]+#.*$/, "", value)
        sub(/[[:space:]]+$/, "", value)
      }
    }
    END { print value }
  ' .env
}

container_env() {
  printf '%s\n' "${backend_environment}" | awk -v key="$1=" '
    index($0, key) == 1 { value = substr($0, length(key) + 1) }
    END { print value }
  '
}

compose_container() {
  "${docker_cmd[@]}" ps -q --filter "label=com.docker.compose.project=$1" \
    --filter "label=com.docker.compose.service=$2" --filter label=com.docker.compose.oneoff=False 2>/dev/null |
    awk 'NR == 1' || true
}

# IDs are free text. Only accept what a quoted .env value holds literally.
instance_id_is_safe() {
  local LC_ALL=C pattern='^[A-Za-z0-9._:/@+-]([A-Za-z0-9 ._:/@+-]*[A-Za-z0-9._:/@+-])?$'
  [ "${#1}" -le 191 ] && [[ "$1" =~ ${pattern} ]]
}

warn_instance_id() {
  # An ID file works without .env unless its ID is known to be the wrong one.
  [ -z "${configured_instance_id}" ] || return 0
  {
    echo "Warning: no instance ID was saved to .env: $1."
    if [ -n "${owner_ids}" ]; then
      echo "  IDs that own rotating proxies:"
      printf '%s\n' "${owner_ids}" | sed 's/^/    /'
    fi
    if [ -n "${live_ids}" ]; then
      echo "  IDs of running backends:"
      printf '%s\n' "${live_ids}" | sed 's/^/    /'
    fi
    echo "  A backend opens only the rotating proxies its own ID owns. If they stay closed, set"
    echo "  MAGLANE_INSTANCE_ID=<ID> in .env to the ID that owns them and run: docker compose up -d backend"
    if [ -z "${owner_ids}" ]; then
      echo "  To list those IDs, run:"
      echo "    docker compose exec postgres sh -c 'psql -U \"\$POSTGRES_USER\" -d \"\$POSTGRES_DB\" -c \"SELECT DISTINCT instance_id FROM rotating_proxies\"'"
    fi
  } >&2
}

# Finds the instance ID an existing backend must keep once its container is
# replaced. $1 is the backend container and $2 its Compose project; $3 and $4
# are an exported ID and ID file. An ID that is already configured goes to
# configured_instance_id, a detected one to detected_instance_id. Problems only
# print a warning. An ID file does not count as configured when it left all
# rotating proxies without a running backend: a Compose file refreshed without
# this script makes the backend create a new ID.
find_instance_id() {
  local backend="$1" project="$2" value path pattern postgres redis probe lua status chosen others
  local backend_environment="" owner_ids="" live_ids=""
  configured_instance_id=""
  detected_instance_id=""
  detected_instance_reason=""

  if [ -n "${backend}" ]; then
    backend_environment="$("${docker_cmd[@]}" inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "${backend}" 2>/dev/null || true)"
  fi
  for value in "$3" "$(dotenv_value MAGLANE_INSTANCE_ID)" "$(dotenv_value MAGPIE_INSTANCE_ID)" \
               "$(container_env MAGLANE_INSTANCE_ID)" "$(container_env MAGPIE_INSTANCE_ID)"; do
    if [ -n "${value//[[:space:]]/}" ]; then
      configured_instance_id="${value}"
      return 0
    fi
  done
  if [ -z "${backend}" ]; then
    warn_instance_id "no backend container exists to check"
    return 0
  fi
  # The backend image has no shell; docker cp also reads stopped containers.
  for path in "$4" "$(dotenv_value MAGLANE_INSTANCE_ID_FILE)" "$(dotenv_value MAGPIE_INSTANCE_ID_FILE)" \
              "$(container_env MAGLANE_INSTANCE_ID_FILE)" "$(container_env MAGPIE_INSTANCE_ID_FILE)"; do
    [ -n "${path//[[:space:]]/}" ] || continue
    value="$("${docker_cmd[@]}" cp -L "${backend}:${path}" - 2>/dev/null | tar -xOf - 2>/dev/null | tr -d '\r\n' || true)"
    if [ -n "${value//[[:space:]]/}" ]; then
      configured_instance_id="${value}"
      break
    fi
  done

  if [ "$(container_env DB_HOST)" != postgres ]; then
    warn_instance_id "the backend does not use this project's PostgreSQL container"
    return 0
  fi
  postgres="$(compose_container "${project}" postgres)"
  if [ -z "${postgres}" ]; then
    warn_instance_id "the PostgreSQL container is not running"
    return 0
  fi
  if ! owner_ids="$("${docker_cmd[@]}" exec -e PGCONNECT_TIMEOUT=10 -e "PGOPTIONS=-c statement_timeout=15000" "${postgres}" \
      psql -X -q -A -t -v ON_ERROR_STOP=1 -U "$(container_env DB_USERNAME)" -d "$(container_env DB_NAME)" -c \
      "SELECT DISTINCT regexp_replace(instance_id, '[[:cntrl:]]', '?', 'g') FROM rotating_proxies WHERE btrim(COALESCE(instance_id, '')) <> ''" \
      2>/dev/null)"; then
    owner_ids=""
    warn_instance_id "the rotating proxies in PostgreSQL could not be read"
    return 0
  fi
  owner_ids="$(printf '%s' "${owner_ids}" | LC_ALL=C sort -u)"
  if [ -z "${owner_ids}" ] ||
     { [ -n "${configured_instance_id}" ] && printf '%s\n' "${owner_ids}" | grep -Fxq -e "${configured_instance_id}"; }; then
    return 0
  fi

  # Each running backend keeps a heartbeat in Redis. v2.1.0 and older use the
  # magpie: prefix.
  value="$(container_env REDIS_URL)"
  [ -n "${value}" ] || value="$(container_env redisUrl)"
  pattern='^redis://([^/]*@)?redis(:6379)?(/0?)?$'
  if [[ ! "${value}" =~ ${pattern} ]] ||
     ! printf '%s\n' "$(container_env REDIS_MODE)" | grep -Eiq '^[[:space:]]*(single)?[[:space:]]*$'; then
    warn_instance_id "the backend does not use this project's Redis container"
    return 0
  fi
  redis="$(compose_container "${project}" redis)"
  if [ -z "${redis}" ]; then
    warn_instance_id "the Redis container is not running"
    return 0
  fi
  # No double quotes in here: Windows PowerShell drops them, and install.ps1
  # and update.ps1 run the same commands.
  probe='case $REDIS_PASSWORD in ?*) REDISCLI_AUTH=$REDIS_PASSWORD; export REDISCLI_AUTH;; esac; set -f; IFS=; exec redis-cli -e --raw EVAL $1 0'
  lua='local now=redis.call([[TIME]])[1]*1000 local ids={[[ok]]} for _,prefix in ipairs({[[maglane]],[[magpie]]}) do for _,id in ipairs(redis.call([[ZRANGEBYSCORE]],prefix..[[:instances:active]],[[(]]..now,[[+inf]])) do ids[#ids+1]=string.gsub(id,[[%c]],[[?]]) end end return ids'
  live_ids="$("${docker_cmd[@]}" exec "${redis}" sh -c "${probe}" sh "${lua}" 2>/dev/null || true)"
  if [ "$(printf '%s\n' "${live_ids}" | awk 'NR == 1')" != ok ]; then
    live_ids=""
    warn_instance_id "the running backends in Redis could not be read"
    return 0
  fi
  live_ids="$(printf '%s\n' "${live_ids}" | awk 'NR > 1 && NF' | LC_ALL=C sort -u)"
  if [ -n "${configured_instance_id}" ]; then
    if printf '%s\n' "${live_ids}" | grep -Fxq -e "${owner_ids}"; then
      return 0
    fi
    configured_instance_id=""
  fi

  status="$("${docker_cmd[@]}" inspect --format '{{.State.Status}}' "${backend}" 2>/dev/null || true)"
  if [ -n "${live_ids}" ] && [ "${status}" != running ]; then
    warn_instance_id "this backend is not running, but another one is"
    return 0
  fi
  case "${live_ids}" in
    *$'\n'*)
      warn_instance_id "several backends are running"
      return 0
      ;;
  esac
  if [ -n "${live_ids}" ] && printf '%s\n' "${owner_ids}" | grep -Fxq -e "${live_ids}"; then
    chosen="${live_ids}"
    detected_instance_reason="the running backend uses it for its rotating proxies"
  else
    case "${owner_ids}" in
      *$'\n'*)
        warn_instance_id "several IDs own rotating proxies and none belongs to the running backend"
        return 0
        ;;
    esac
    chosen="${owner_ids}"
    detected_instance_reason="it is the only ID that owns rotating proxies"
  fi
  if ! instance_id_is_safe "${chosen}"; then
    warn_instance_id "the ID to keep has characters that are not safe to write to .env"
    return 0
  fi
  detected_instance_id="${chosen}"
  others="$(printf '%s\n' "${owner_ids}" | grep -Fxv -e "${chosen}" || true)"
  if [ -n "${others}" ]; then
    {
      echo "Warning: these other instance IDs also own rotating proxies. Those stay closed unless another backend uses the ID:"
      printf '%s\n' "${others}" | sed 's/^/    /'
    } >&2
  fi
}
# END shared with install.sh and update.sh.

required_secrets=("PROXY_ENCRYPTION_KEY")

if [ -f .env ]; then
  for secret_name in "${required_secrets[@]}"; do
    env_fallback="${!secret_name-}"
    if ! dotenv_has_key "${secret_name}" && [ -z "${env_fallback}" ]; then
      echo "Missing ${secret_name} in ${INSTALL_DIR}/.env" >&2
      echo "Add ${secret_name} to .env or export ${secret_name} and rerun." >&2
      exit 1
    fi
  done
else
  missing=()
  for secret_name in "${required_secrets[@]}"; do
    if [ -z "${!secret_name-}" ]; then
      missing+=("${secret_name}")
    fi
  done

  if [ "${#missing[@]}" -gt 0 ]; then
    echo "Missing ${INSTALL_DIR}/.env (required secrets: ${missing[*]})." >&2
    echo "Restore it or export ${missing[*]} and rerun." >&2
    exit 1
  fi
fi

# Discover independently of Compose's inferred project name: an overlay may
# supply name:, or the original deployment may have used -p. Match containers
# by their recorded working directory or this installation's base file.
install_path="$(pwd -P)"
# Check the old base file before refreshing it, including stacks whose
# containers have been removed.
if [ "${install_path##*/}" = magpie ] ||
   { [ -f docker-compose.yml ] && grep -Eq '^[[:space:]]*container_name:[[:space:]]*magpie_backend([[:space:]]|$)' docker-compose.yml; }; then
  legacy_defaults=true
fi
compose_update_cmd=("${compose_cmd[@]}")
backend_ids="$("${docker_cmd[@]}" ps -a -q --filter label=com.docker.compose.service=backend)"
selected_files=""
selected_project=""
selected_directory=""
selected_backend=""
for backend_id in ${backend_ids}; do
  metadata="$("${docker_cmd[@]}" inspect --format '{{index .Config.Labels "com.docker.compose.project.config_files"}}{{println}}{{index .Config.Labels "com.docker.compose.project"}}{{println}}{{index .Config.Labels "com.docker.compose.project.working_dir"}}{{println}}{{index .Config.Labels "com.docker.compose.oneoff"}}{{println}}{{.Name}}' "${backend_id}")"
  {
    IFS= read -r files
    IFS= read -r project
    IFS= read -r directory
    IFS= read -r oneoff
    IFS= read -r container_name
  } <<<"${metadata}"
  case "${oneoff}" in True|true) continue ;; esac

  belongs_to_install=false
  if [ -d "${directory}" ] && [ "$(cd "${directory}" && pwd -P)" = "${install_path}" ]; then
    belongs_to_install=true
  fi
  if [ -n "${files}" ]; then
    IFS=',' read -r -a candidate_files <<<"${files}"
    for file in "${candidate_files[@]}"; do
      if [ "${file}" = "${install_path}/docker-compose.yml" ] || [ "${file}" -ef "${install_path}/docker-compose.yml" ]; then
        belongs_to_install=true
      fi
    done
  fi
  if [ "${belongs_to_install}" = false ]; then
    continue
  fi

  if [ -z "${files}" ] || [ "${files}" = "<no value>" ] || [ -z "${project}" ] || [ "${project}" = "<no value>" ] || [ ! -d "${directory}" ]; then
    echo "Cannot determine the existing backend's Compose project and files. Update aborted." >&2
    exit 1
  fi
  if [ -n "${selected_files}" ] && { [ "${selected_files}" != "${files}" ] || [ "${selected_project}" != "${project}" ] || [ "${selected_directory}" != "${directory}" ]; }; then
    echo "Multiple Compose configurations match this installation. Update aborted." >&2
    exit 1
  fi
  selected_files="${files}"
  selected_project="${project}"
  selected_directory="${directory}"
  selected_backend="${backend_id}"
  if [ "${container_name}" = "/magpie_backend" ]; then
    legacy_defaults=true
  fi
done

if [ -n "${selected_files}" ]; then
  compose_update_cmd+=(-p "${selected_project}" --project-directory "${selected_directory}")
  IFS=',' read -r -a files <<<"${selected_files}"
  for file in "${files[@]}"; do
    file="${file%$'\r'}"
    if [ ! -f "${file}" ]; then
      echo "Existing Compose file is missing: ${file}. Update aborted." >&2
      exit 1
    fi
    compose_update_cmd+=(-f "${file}")
  done
  echo "Preserving Compose project ${selected_project} and files: ${selected_files}"
fi

if [ "${legacy_defaults}" = true ]; then
  pins=()
  if ! dotenv_has_key DB_NAME; then
    pins+=(DB_NAME=magpie)
  fi
  if ! dotenv_has_key DB_USERNAME; then
    pins+=(DB_USERNAME=magpie_user)
  fi
  if [ "$(dotenv_value REDIS_MODE | tr '[:upper:]' '[:lower:]')" = sentinel ] && ! dotenv_has_key REDIS_MASTER_NAME; then
    pins+=(REDIS_MASTER_NAME=magpie-master)
  fi
  if [ -n "${pins[*]:-}" ]; then
    append_dotenv "${pins[@]}"
    printf 'Added %s to .env to preserve the existing deployment.\n' "${pins[@]}"
  fi
fi

# Do this before refreshing the Compose file and replacing the backend: the new
# file gives a backend without a configured ID a new one from its data volume.
find_instance_id "${selected_backend}" "${selected_project}" \
  "${MAGLANE_INSTANCE_ID:-${MAGPIE_INSTANCE_ID:-}}" "${MAGLANE_INSTANCE_ID_FILE:-${MAGPIE_INSTANCE_ID_FILE:-}}"
if [ -n "${detected_instance_id}" ]; then
  if append_dotenv "MAGLANE_INSTANCE_ID=\"${detected_instance_id}\""; then
    # An exported empty value would hide the one in .env.
    unset MAGLANE_INSTANCE_ID
    echo "Added MAGLANE_INSTANCE_ID=${detected_instance_id} to .env: ${detected_instance_reason}."
  else
    echo "Warning: could not write to .env. Add MAGLANE_INSTANCE_ID=${detected_instance_id} there to keep rotating proxies working." >&2
  fi
fi

warn_legacy_image() {
  local old_key="$1" old_image="$2" new_key="$3" new_image="$4"
  if [ "$(dotenv_value "${old_key}")" = "${old_image}" ] &&
     [ -z "${!new_key-}" ] && [ -z "$(dotenv_value "${new_key}")" ]; then
    echo "Warning: .env sets ${old_key}=${old_image}. To switch images, set ${new_key}=${new_image} in .env and rerun the update." >&2
  fi
}

warn_legacy_image MAGPIE_BACKEND_IMAGE kuuchen/magpie-backend MAGLANE_BACKEND_IMAGE maglane/backend
warn_legacy_image MAGPIE_FRONTEND_IMAGE kuuchen/magpie-frontend MAGLANE_FRONTEND_IMAGE maglane/frontend

if [ "${local_config}" = false ]; then
  tmp_compose="docker-compose.yml.new.$$"
  echo "Downloading latest docker-compose.yml..."
  download "${COMPOSE_URL}" "${tmp_compose}"

  if [ -f docker-compose.yml ]; then
    cp -f docker-compose.yml "docker-compose.yml.bak"
  fi
  mv -f "${tmp_compose}" docker-compose.yml

  echo "Downloading production Compose configuration..."
  download "${PRODUCTION_COMPOSE_URL}" "docker-compose.production.yml.new.$$"
  mv -f "docker-compose.production.yml.new.$$" docker-compose.production.yml

  echo "Refreshing .env.example (optional)..."
  download "${ENV_EXAMPLE_URL}" ".env.example" || true
fi

"${compose_update_cmd[@]}" config --quiet

echo "Pulling images..."
"${compose_update_cmd[@]}" pull

echo "Migration safety: confirm you have coordinated PostgreSQL and Redis backups."
echo "Workspace migrations change resource ownership columns; rollback requires those backups."
echo "Stopping backend for database migration..."
"${compose_update_cmd[@]}" stop backend

echo "Running database migration..."
"${compose_update_cmd[@]}" run --rm backend --migrate-only

echo "Applying update..."
up_args=(up -d)
if [ "${local_config}" = true ]; then
  up_args+=(--remove-orphans)
fi
"${compose_update_cmd[@]}" "${up_args[@]}"

echo "Done."
