#!/usr/bin/env bash
set -euo pipefail

DEMO=0
for arg in "$@"; do
  case "${arg}" in
    --demo) DEMO=1 ;;
    -h|--help)
      cat <<'USAGE'
Usage: install.sh [--demo]

Without options, installs Maglane into ./maglane.
  --demo  Start a local demo in ./maglane-demo instead: two local upstream
          proxies, one rotating listener and a demo account, all on 127.0.0.1.
USAGE
      exit 0
      ;;
    *)
      echo "Unknown option: ${arg} (use --demo or --help)" >&2
      exit 1
      ;;
  esac
done

REPO_OWNER="${MAGLANE_REPO_OWNER:-${MAGPIE_REPO_OWNER:-maglane-io}}"
REPO_NAME="${MAGLANE_REPO_NAME:-${MAGPIE_REPO_NAME:-maglane}}"
REPO_REF="${MAGLANE_REPO_REF:-${MAGPIE_REPO_REF:-master}}"
if [[ "${REPO_REF}" == refs/* ]]; then
  REPO_REF_PATH="${REPO_REF}"
else
  REPO_REF_PATH="refs/heads/${REPO_REF}"
fi

INSTALL_DIR="${MAGLANE_INSTALL_DIR:-${MAGPIE_INSTALL_DIR:-maglane}}"
BASE_COMPOSE_URL="${MAGLANE_COMPOSE_URL:-${MAGPIE_COMPOSE_URL:-https://raw.githubusercontent.com/${REPO_OWNER}/${REPO_NAME}/${REPO_REF_PATH}/docker-compose.yml}}"
ENV_EXAMPLE_URL="${MAGLANE_ENV_EXAMPLE_URL:-${MAGPIE_ENV_EXAMPLE_URL:-https://raw.githubusercontent.com/${REPO_OWNER}/${REPO_NAME}/${REPO_REF_PATH}/.env.example}}"
PRODUCTION_COMPOSE_URL="${MAGLANE_PRODUCTION_COMPOSE_URL:-${MAGPIE_PRODUCTION_COMPOSE_URL:-https://raw.githubusercontent.com/${REPO_OWNER}/${REPO_NAME}/${REPO_REF_PATH}/docker-compose.production.yml}}"
DEMO_COMPOSE_URL="${MAGLANE_DEMO_COMPOSE_URL:-https://raw.githubusercontent.com/${REPO_OWNER}/${REPO_NAME}/${REPO_REF_PATH}/docker-compose.demo.yml}"
if [ "${DEMO}" = "1" ]; then
  INSTALL_DIR="${MAGLANE_DEMO_INSTALL_DIR:-maglane-demo}"
fi

if [[ -z "${INSTALL_DIR}" || "${INSTALL_DIR}" == "/" ]]; then
  echo "MAGLANE_INSTALL_DIR must not be empty or '/'." >&2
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

generate_random_hex() {
  local bytes="$1"

  if command -v openssl >/dev/null 2>&1; then
    openssl rand -hex "${bytes}"
    return
  fi

  od -An -N "${bytes}" -tx1 /dev/urandom | tr -d ' \n'
}

DEMO_PROJECT="maglane-demo"
DEMO_MARKER=".maglane-demo"
DEMO_MARKER_VERSION="1"
DEMO_MIN_COMPOSE="2.24.4"

# Succeeds when the Compose version is at least MAJOR.MINOR.PATCH.
# Accepts versions such as "2.24.4", "v2.29.1" and "2.24.6-desktop.1".
compose_version_at_least() {
  local version="$1" want_major="$2" want_minor="$3" want_patch="$4"
  local major minor patch
  if [[ ! "${version}" =~ ^v?([0-9]+)\.([0-9]+)(\.([0-9]+))? ]]; then
    return 1
  fi
  major=$((10#${BASH_REMATCH[1]}))
  minor=$((10#${BASH_REMATCH[2]}))
  patch=$((10#${BASH_REMATCH[4]:-0}))
  if [ "${major}" -ne "${want_major}" ]; then
    [ "${major}" -gt "${want_major}" ]
    return
  fi
  if [ "${minor}" -ne "${want_minor}" ]; then
    [ "${minor}" -gt "${want_minor}" ]
    return
  fi
  [ "${patch}" -ge "${want_patch}" ]
}

# Demo folders created before the demo-only names stored the settings under
# the names the base Compose file reads. Copy them to the MAGLANE_DEMO_* names
# the overlay reads, so the existing database still accepts its credentials
# and the stored proxies still decrypt with the same key. Like Compose, the
# last assignment of a name wins.
migrate_demo_env() {
  local env_file="$1" name line migrated=0
  for name in DB_USERNAME DB_PASSWORD DB_NAME PROXY_ENCRYPTION_KEY JWT_SECRET; do
    grep -q "^MAGLANE_DEMO_${name}=" "${env_file}" && continue
    line="$(grep "^${name}=" "${env_file}" | tail -n 1 || true)"
    [ -n "${line}" ] || continue
    if [ "${migrated}" = "0" ]; then
      # Ensure the appended lines start on a new line.
      if [ -s "${env_file}" ] && [ -n "$(tail -c1 "${env_file}")" ]; then
        echo >> "${env_file}"
      fi
      echo "# Demo-only names, copied from the lines above." >> "${env_file}"
      migrated=1
    fi
    printf 'MAGLANE_DEMO_%s=%s\n' "${name}" "${line#*=}" >> "${env_file}"
  done
}

# A folder is a demo folder only when this installer wrote it: it holds the
# marker file and a .env that names the maglane-demo Compose project.
is_installer_demo_folder() {
  local dir="$1"
  [ -d "${dir}" ] || return 1
  [ -f "${dir}/${DEMO_MARKER}" ] || return 1
  grep -qxE 'version=[0-9]+' "${dir}/${DEMO_MARKER}" || return 1
  [ -f "${dir}/.env" ] || return 1
  grep -qx "COMPOSE_PROJECT_NAME=${DEMO_PROJECT}" "${dir}/.env"
}

if [ "${DEMO}" = "1" ]; then
  compose_version="$("${compose_cmd[@]}" version --short 2>/dev/null || true)"
  if ! compose_version_at_least "${compose_version}" 2 24 4; then
    echo "The demo needs Docker Compose ${DEMO_MIN_COMPOSE} or newer; found: ${compose_version:-unknown}." >&2
    echo "It uses the Compose !override and !reset tags to publish only 127.0.0.1 ports." >&2
    echo "Update Docker Desktop or the Docker Compose plugin and try again." >&2
    exit 1
  fi

  # Every demo Compose command names the demo project, both Compose files and
  # the demo .env explicitly, and runs without inherited COMPOSE_* variables,
  # so an exported COMPOSE_PROJECT_NAME or COMPOSE_FILE can never point it at
  # another installation. An exported instance ID belongs to another backend,
  # too. Paths are relative to the demo folder.
  while IFS= read -r variable; do
    case "${variable}" in
      COMPOSE_*|MAGLANE_INSTANCE_ID*|MAGPIE_INSTANCE_ID*) unset "${variable}" ;;
    esac
  done < <(compgen -e)
  demo_compose=("${compose_cmd[@]}" --env-file .env -p "${DEMO_PROJECT}" -f docker-compose.yml -f docker-compose.demo.yml)

  force="${MAGLANE_FORCE:-${MAGPIE_FORCE:-0}}"
  demo_reused=0
  if [ -e "${INSTALL_DIR}" ] || [ -L "${INSTALL_DIR}" ]; then
    if ! is_installer_demo_folder "${INSTALL_DIR}"; then
      echo "Refusing to use ${INSTALL_DIR}: it exists but was not created by the Maglane demo installer." >&2
      echo "Nothing was changed. Delete it or set MAGLANE_DEMO_INSTALL_DIR to another folder." >&2
      exit 1
    fi
    if [ "${force}" = "1" ]; then
      echo "Removing the existing demo and its data..."
      (cd "${INSTALL_DIR}" && "${demo_compose[@]}" down -v --remove-orphans)
      rm -rf "${INSTALL_DIR}"
    else
      echo "Found an existing demo in ${INSTALL_DIR}; reusing its settings and data."
      demo_reused=1
      migrate_demo_env "${INSTALL_DIR}/.env"
    fi
  fi

  if [ "${demo_reused}" = "0" ]; then
    mkdir -p "${INSTALL_DIR}"
    # Throwaway secrets: the demo holds no real proxies or credentials.
    umask 077
    {
      echo "# Maglane demo settings, generated by install.sh --demo."
      echo "# Remove the demo from this folder with:"
      echo "#   docker compose --env-file .env -p ${DEMO_PROJECT} -f docker-compose.yml -f docker-compose.demo.yml down -v"
      echo "COMPOSE_PROJECT_NAME=${DEMO_PROJECT}"
      echo "COMPOSE_FILE=docker-compose.yml:docker-compose.demo.yml"
      # Demo-only names: values exported for another installation must never
      # become the demo's key, JWT secret or database credentials. The base
      # file still requires PROXY_ENCRYPTION_KEY; the overlay replaces it.
      demo_key="$(generate_random_hex 32)"
      echo "PROXY_ENCRYPTION_KEY=${demo_key}"
      echo "MAGLANE_DEMO_PROXY_ENCRYPTION_KEY=${demo_key}"
      echo "MAGLANE_DEMO_JWT_SECRET=$(generate_random_hex 32)"
      echo "MAGLANE_DEMO_DB_NAME=maglane"
      echo "MAGLANE_DEMO_DB_USERNAME=maglane_demo_$(generate_random_hex 4)"
      echo "MAGLANE_DEMO_DB_PASSWORD=$(generate_random_hex 20)"
    } > "${INSTALL_DIR}/.env"
    {
      echo "# Created by the Maglane demo installer (install.sh --demo)."
      echo "# The installer reuses or removes this folder only while this file exists."
      echo "version=${DEMO_MARKER_VERSION}"
    } > "${INSTALL_DIR}/${DEMO_MARKER}"
  fi

  echo "Downloading docker-compose.yml..."
  download "${BASE_COMPOSE_URL}" "${INSTALL_DIR}/docker-compose.yml"
  echo "Downloading docker-compose.demo.yml..."
  download "${DEMO_COMPOSE_URL}" "${INSTALL_DIR}/docker-compose.demo.yml"

  cd "${INSTALL_DIR}"
  echo "Pulling images..."
  "${demo_compose[@]}" pull
  echo "Starting the Maglane demo..."
  "${demo_compose[@]}" up -d
  if [ "${demo_reused}" = "1" ]; then
    # Compose does not notice changes to inline configs; restart the target.
    "${demo_compose[@]}" up -d --no-deps --force-recreate demo-target
  fi
  echo "Seeding the demo (the first start takes a minute or two)..."
  "${demo_compose[@]}" run --rm demo-seed

  demo_display="${compose_cmd[*]} --env-file .env -p ${DEMO_PROJECT} -f docker-compose.yml -f docker-compose.demo.yml"
  cat <<EOF
The demo runs in: ${INSTALL_DIR}
Run these from that folder (cd "${INSTALL_DIR}"):
  Stop it:   ${demo_display} stop
  Remove it: ${demo_display} down -v
             then delete the folder.
Nothing from the demo carries over to a normal install.
EOF
  exit 0
fi

if [ -e "${INSTALL_DIR}" ] && [ "${MAGLANE_FORCE:-${MAGPIE_FORCE:-0}}" != "1" ]; then
  echo "Refusing to install into existing path: ${INSTALL_DIR}" >&2
  echo "Delete it or re-run with MAGLANE_FORCE=1." >&2
  exit 1
fi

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

# Keep the ID that owns existing rotating proxies. A forced reinstall replaces
# .env and the backend, but the database volume stays.
instance_id="${MAGLANE_INSTANCE_ID:-${MAGPIE_INSTANCE_ID:-}}"
if [ -z "${instance_id}" ] && [ -d "${INSTALL_DIR}" ]; then
  start_directory="${PWD}"
  cd "${INSTALL_DIR}"
  existing_backend=""
  existing_project=""
  for backend_id in $("${docker_cmd[@]}" ps -a -q --filter label=com.docker.compose.service=backend --filter label=com.docker.compose.oneoff=False); do
    directory="$("${docker_cmd[@]}" inspect --format '{{index .Config.Labels "com.docker.compose.project.working_dir"}}' "${backend_id}" 2>/dev/null || true)"
    if [ -d "${directory}" ] && [ "$(cd "${directory}" && pwd -P)" = "$(pwd -P)" ]; then
      existing_backend="${backend_id}"
      existing_project="$("${docker_cmd[@]}" inspect --format '{{index .Config.Labels "com.docker.compose.project"}}' "${backend_id}" 2>/dev/null || true)"
    fi
  done
  find_instance_id "${existing_backend}" "${existing_project}" "" ""
  instance_id="${configured_instance_id:-${detected_instance_id}}"
  cd "${start_directory}"
fi
if [ -n "${instance_id}" ] && ! instance_id_is_safe "${instance_id}"; then
  echo "Warning: the configured instance ID has characters that are not safe to write to .env. Set MAGLANE_INSTANCE_ID there yourself." >&2
  instance_id=""
fi

rm -rf "${INSTALL_DIR}"
mkdir -p "${INSTALL_DIR}"

echo "Downloading docker-compose.yml..."
download "${BASE_COMPOSE_URL}" "${INSTALL_DIR}/docker-compose.yml"

echo "Downloading production Compose configuration..."
download "${PRODUCTION_COMPOSE_URL}" "${INSTALL_DIR}/docker-compose.production.yml"

echo "Downloading .env.example..."
if ! download "${ENV_EXAMPLE_URL}" "${INSTALL_DIR}/.env.example"; then
  : # best-effort; we'll still proceed
fi

cd "${INSTALL_DIR}"

if [ -n "${PROXY_ENCRYPTION_KEY:-}" ]; then
  key="${PROXY_ENCRYPTION_KEY}"
else
  key=""
  key2=""
  fd=0
  opened_fd=0
  if [ -t 0 ]; then
    fd=0
  elif exec 3</dev/tty; then
    fd=3
    opened_fd=3
  else
    echo "PROXY_ENCRYPTION_KEY must be set when running non-interactively." >&2
    exit 1
  fi

  printf "Enter PROXY_ENCRYPTION_KEY (will be saved to .env):" >&2
  if ! IFS= read -r -s -u "${fd}" key; then
    echo "Failed to read PROXY_ENCRYPTION_KEY from terminal." >&2
    exit 1
  fi
  printf "\n" >&2
  if [ -z "${key}" ]; then
    echo "PROXY_ENCRYPTION_KEY cannot be empty." >&2
    exit 1
  fi
  printf "Confirm PROXY_ENCRYPTION_KEY:" >&2
  if ! IFS= read -r -s -u "${fd}" key2; then
    echo "Failed to read PROXY_ENCRYPTION_KEY confirmation from terminal." >&2
    exit 1
  fi
  printf "\n" >&2
  if [ "${key}" != "${key2}" ]; then
    echo "Keys did not match." >&2
    exit 1
  fi
  if [ "${opened_fd}" -eq 3 ]; then
    exec 3<&-
  fi
fi

if [[ "${key}" == *$'\n'* || "${key}" == *$'\r'* ]]; then
  echo "PROXY_ENCRYPTION_KEY must be a single line." >&2
  exit 1
fi

if [ -n "${JWT_SECRET:-}" ]; then
  jwt_secret="${JWT_SECRET}"
else
  jwt_secret="$(generate_random_hex 32)"
fi

if [[ "${jwt_secret}" == *$'\n'* || "${jwt_secret}" == *$'\r'* ]]; then
  echo "JWT_SECRET must be a single line." >&2
  exit 1
fi

if [ -n "${DB_USERNAME:-}" ]; then
  db_username="${DB_USERNAME}"
else
  db_username="maglane_$(generate_random_hex 6)"
fi

if [ -n "${DB_PASSWORD:-}" ]; then
  db_password="${DB_PASSWORD}"
else
  db_password="$(generate_random_hex 20)"
fi

db_name="${DB_NAME:-maglane}"

if [[ -z "${db_username}" ]]; then
  echo "DB_USERNAME cannot be empty." >&2
  exit 1
fi
if [[ -z "${db_password}" ]]; then
  echo "DB_PASSWORD cannot be empty." >&2
  exit 1
fi
if [[ -z "${db_name}" ]]; then
  echo "DB_NAME cannot be empty." >&2
  exit 1
fi
if [[ "${db_username}" == *$'\n'* || "${db_username}" == *$'\r'* ]]; then
  echo "DB_USERNAME must be a single line." >&2
  exit 1
fi
if [[ "${db_password}" == *$'\n'* || "${db_password}" == *$'\r'* ]]; then
  echo "DB_PASSWORD must be a single line." >&2
  exit 1
fi
if [[ "${db_name}" == *$'\n'* || "${db_name}" == *$'\r'* ]]; then
  echo "DB_NAME must be a single line." >&2
  exit 1
fi

backend_image="${MAGLANE_BACKEND_IMAGE:-${MAGPIE_BACKEND_IMAGE:-}}"
frontend_image="${MAGLANE_FRONTEND_IMAGE:-${MAGPIE_FRONTEND_IMAGE:-}}"
backend_tag="${MAGLANE_BACKEND_TAG:-${MAGPIE_BACKEND_TAG:-${MAGLANE_IMAGE_TAG:-${MAGPIE_IMAGE_TAG:-}}}}"
frontend_tag="${MAGLANE_FRONTEND_TAG:-${MAGPIE_FRONTEND_TAG:-${MAGLANE_IMAGE_TAG:-${MAGPIE_IMAGE_TAG:-}}}}"

for image_setting in "${backend_image}" "${frontend_image}" "${backend_tag}" "${frontend_tag}"; do
  if [[ "${image_setting}" == *$'\n'* || "${image_setting}" == *$'\r'* ]]; then
    echo "Maglane image names and tags must be single-line values." >&2
    exit 1
  fi
done

escaped_key="${key//\\/\\\\}"
escaped_key="${escaped_key//\"/\\\"}"
escaped_jwt_secret="${jwt_secret//\\/\\\\}"
escaped_jwt_secret="${escaped_jwt_secret//\"/\\\"}"
escaped_db_name="${db_name//\\/\\\\}"
escaped_db_name="${escaped_db_name//\"/\\\"}"
escaped_db_username="${db_username//\\/\\\\}"
escaped_db_username="${escaped_db_username//\"/\\\"}"
escaped_db_password="${db_password//\\/\\\\}"
escaped_db_password="${escaped_db_password//\"/\\\"}"
escaped_backend_image="${backend_image//\\/\\\\}"
escaped_backend_image="${escaped_backend_image//\"/\\\"}"
escaped_frontend_image="${frontend_image//\\/\\\\}"
escaped_frontend_image="${escaped_frontend_image//\"/\\\"}"
escaped_backend_tag="${backend_tag//\\/\\\\}"
escaped_backend_tag="${escaped_backend_tag//\"/\\\"}"
escaped_frontend_tag="${frontend_tag//\\/\\\\}"
escaped_frontend_tag="${escaped_frontend_tag//\"/\\\"}"

umask 077
{
  printf "PROXY_ENCRYPTION_KEY=\"%s\"\n" "${escaped_key}"
  printf "JWT_SECRET=\"%s\"\n" "${escaped_jwt_secret}"
  printf "DB_NAME=\"%s\"\n" "${escaped_db_name}"
  printf "DB_USERNAME=\"%s\"\n" "${escaped_db_username}"
  printf "DB_PASSWORD=\"%s\"\n" "${escaped_db_password}"
  if [ -n "${backend_image}" ]; then
    printf "MAGLANE_BACKEND_IMAGE=\"%s\"\n" "${escaped_backend_image}"
  fi
  if [ -n "${backend_tag}" ]; then
    printf "MAGLANE_BACKEND_TAG=\"%s\"\n" "${escaped_backend_tag}"
  fi
  if [ -n "${frontend_image}" ]; then
    printf "MAGLANE_FRONTEND_IMAGE=\"%s\"\n" "${escaped_frontend_image}"
  fi
  if [ -n "${frontend_tag}" ]; then
    printf "MAGLANE_FRONTEND_TAG=\"%s\"\n" "${escaped_frontend_tag}"
  fi
  if [ -n "${instance_id}" ]; then
    printf "MAGLANE_INSTANCE_ID=\"%s\"\n" "${instance_id}"
  fi
} > .env
if [ -n "${instance_id}" ]; then
  echo "Saved MAGLANE_INSTANCE_ID=${instance_id} in .env. This backend opens the rotating proxies that ID owns."
fi

echo "Pulling images..."
"${compose_cmd[@]}" -f docker-compose.yml pull

echo "Preparing database..."
"${compose_cmd[@]}" -f docker-compose.yml run --rm backend --migrate-only

echo "Starting Maglane..."
"${compose_cmd[@]}" -f docker-compose.yml up -d

compose_display="${compose_cmd[*]}"
cat <<EOF

Maglane is up.
- UI:  http://localhost:5050
- API: http://localhost:5656/api

To stop:
  cd "${INSTALL_DIR}" && ${compose_display} down
EOF
