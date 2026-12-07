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
  # another installation. Paths are relative to the demo folder.
  while IFS= read -r variable; do
    case "${variable}" in
      COMPOSE_*) unset "${variable}" ;;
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
} > .env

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
