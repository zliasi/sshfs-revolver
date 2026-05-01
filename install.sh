#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR
readonly USER_UNIT_DIR="${HOME}/.config/systemd/user"
readonly USER_BIN_DIR="${HOME}/.local/bin"
readonly TEMPLATE_DIR="${SCRIPT_DIR}/user"
readonly BIN_TEMPLATE_DIR="${SCRIPT_DIR}/bin"

readonly UNIT_FILES=(
  "sshfs-revolver.service"
  "sshfs-revolver-reconnect.service"
  "sshfs-revolver-reconnect.timer"
)

readonly BIN_FILES=(
  "sshfs-revolver-mount"
  "sshfs-revolver-check"
)

readonly DEFAULT_SSH_PORT="22"
readonly DEFAULT_PROBE_TIMEOUT="3"
readonly DEFAULT_SSHFS_OPTIONS="reconnect,ServerAliveInterval=15,ServerAliveCountMax=3"

print_usage() {
  cat <<'EOF'
Usage: ./install.sh [OPTIONS]

Install or uninstall sshfs-revolver as a user-level systemd service.

Options:
  --remote-user USER      SSH username on the remote host
  --remote-hosts HOSTS    Space-separated list of candidate hosts (failover order)
  --remote-path PATH      Absolute remote path to mount
  --mountpoint PATH       Absolute local mount directory
  --identity-file PATH    Absolute path to the SSH private key
  --ssh-port PORT         SSH port (default: 22)
  --sshfs-options OPTS    Comma-separated sshfs -o options
                          (default: reconnect,ServerAliveInterval=15,ServerAliveCountMax=3)
  --probe-timeout SECS    TCP probe timeout in seconds (default: 3)
  --no-linger             Do not enable systemd lingering (boot persistence skipped)
  --uninstall             Stop, disable, and remove the installed services
  --dry-run               Print rendered unit files instead of installing
  --help                  Show this help message

Interactive mode (no flags):
  ./install.sh

Non-interactive example:
  ./install.sh \
    --remote-user alice \
    --remote-hosts "front01.example.org front02.example.org" \
    --remote-path /home/alice \
    --mountpoint /home/alice/remote \
    --identity-file /home/alice/.ssh/id_ed25519
EOF
}

log() {
  local level="$1"
  shift
  echo "install [${level}] $*" >&2
}

# expand leading ~
expand_path() {
  local path="$1"

  if [[ "${path}" == "~" ]]; then
    echo "${HOME}"
  elif [[ "${path}" == "~/"* ]]; then
    echo "${HOME}/${path#~/}"
  else
    echo "${path}"
  fi
}

validate_non_empty() {
  local field_name="$1"
  local value="$2"

  [[ -n "${value}" ]] || {
    log error "${field_name} cannot be empty"
    return 1
  }
}

validate_absolute_path() {
  local field_name="$1"
  local path="$2"

  [[ "${path}" == /* ]] || {
    log error "${field_name} must be absolute: ${path}"
    return 1
  }
}

validate_port() {
  local port="$1"

  [[ "${port}" =~ ^[0-9]+$ ]] || {
    log error "Port must be numeric: ${port}"
    return 1
  }

  [[ "${port}" -ge 1 && "${port}" -le 65535 ]] || {
    log error "Port out of range: ${port}"
    return 1
  }
}

validate_positive_integer() {
  local field_name="$1"
  local value="$2"

  [[ "${value}" =~ ^[1-9][0-9]*$ ]] || {
    log error "${field_name} must be a positive integer: ${value}"
    return 1
  }
}

# reject quotes/dollar/backtick in host list
validate_hosts() {
  local hosts="$1"

  validate_non_empty "remote hosts" "${hosts}"

  if [[ "${hosts}" == *[\"\'\$\`\\]* ]]; then
    log error "Remote hosts must not contain quotes, dollar, backtick, or backslash"
    return 1
  fi

  local -a host_array
  read -ra host_array <<<"${hosts}"
  [[ "${#host_array[@]}" -ge 1 ]] || {
    log error "Remote hosts list is empty after parsing"
    return 1
  }
}

validate_identity_file() {
  local path="$1"

  [[ -f "${path}" ]] || {
    log error "Identity file not found: ${path}"
    return 1
  }

  [[ -r "${path}" ]] || {
    log error "Identity file not readable: ${path}"
    return 1
  }
}

resolve_sshfs_binary() {
  command -v sshfs >/dev/null 2>&1 || {
    log error "sshfs not found in PATH; install the sshfs package"
    return 1
  }

  command -v sshfs
}

prompt_with_default() {
  local prompt="$1"
  local default_value="$2"
  local input

  if [[ -n "${default_value}" ]]; then
    read -rp "${prompt} [${default_value}]: " input
    echo "${input:-${default_value}}"
  else
    read -rp "${prompt}: " input
    echo "${input}"
  fi
}

# interactive prompts for all fields
prompt_all_fields() {
  CFG_REMOTE_USER="$(prompt_with_default "SSH username on remote host" "")"
  CFG_REMOTE_HOSTS="$(prompt_with_default "Remote hosts (space-separated, failover order)" "")"
  CFG_REMOTE_PATH="$(prompt_with_default "Remote path to mount" "")"
  CFG_MOUNTPOINT="$(prompt_with_default "Local mountpoint directory" "")"
  CFG_IDENTITY_FILE="$(prompt_with_default "SSH identity file" "${HOME}/.ssh/id_ed25519")"
  CFG_SSH_PORT="$(prompt_with_default "SSH port" "${DEFAULT_SSH_PORT}")"
  CFG_SSHFS_OPTIONS="$(prompt_with_default "sshfs options" "${DEFAULT_SSHFS_OPTIONS}")"
  CFG_PROBE_TIMEOUT="$(prompt_with_default "Probe timeout (seconds)" "${DEFAULT_PROBE_TIMEOUT}")"
}

expand_config_paths() {
  CFG_MOUNTPOINT="$(expand_path "${CFG_MOUNTPOINT}")"
  CFG_IDENTITY_FILE="$(expand_path "${CFG_IDENTITY_FILE}")"
}

validate_configuration() {
  validate_non_empty "remote user" "${CFG_REMOTE_USER}"
  validate_hosts "${CFG_REMOTE_HOSTS}"
  validate_non_empty "remote path" "${CFG_REMOTE_PATH}"
  validate_absolute_path "remote path" "${CFG_REMOTE_PATH}"
  validate_non_empty "mountpoint" "${CFG_MOUNTPOINT}"
  validate_absolute_path "mountpoint" "${CFG_MOUNTPOINT}"
  validate_non_empty "identity file" "${CFG_IDENTITY_FILE}"
  validate_absolute_path "identity file" "${CFG_IDENTITY_FILE}"
  validate_identity_file "${CFG_IDENTITY_FILE}"
  validate_port "${CFG_SSH_PORT}"
  validate_non_empty "sshfs options" "${CFG_SSHFS_OPTIONS}"
  validate_positive_integer "probe timeout" "${CFG_PROBE_TIMEOUT}"
}

# substitute placeholders in unit template
render_template() {
  local template_path="$1"
  local mount_bin="$2"
  local check_bin="$3"

  [[ -f "${template_path}" ]] || {
    log error "Template not found: ${template_path}"
    return 1
  }

  local content
  content="$(<"${template_path}")"
  content="${content//__MOUNT_BIN__/${mount_bin}}"
  content="${content//__CHECK_BIN__/${check_bin}}"
  content="${content//__REMOTE_USER__/${CFG_REMOTE_USER}}"
  content="${content//__REMOTE_HOSTS__/${CFG_REMOTE_HOSTS}}"
  content="${content//__REMOTE_PATH__/${CFG_REMOTE_PATH}}"
  content="${content//__MOUNTPOINT__/${CFG_MOUNTPOINT}}"
  content="${content//__IDENTITY_FILE__/${CFG_IDENTITY_FILE}}"
  content="${content//__SSH_PORT__/${CFG_SSH_PORT}}"
  content="${content//__SSHFS_OPTIONS__/${CFG_SSHFS_OPTIONS}}"
  content="${content//__PROBE_TIMEOUT__/${CFG_PROBE_TIMEOUT}}"

  echo "${content}"
}

detect_existing_install() {
  local found=false

  for unit_file in "${UNIT_FILES[@]}"; do
    [[ -f "${USER_UNIT_DIR}/${unit_file}" ]] && found=true
  done

  for bin_file in "${BIN_FILES[@]}"; do
    [[ -f "${USER_BIN_DIR}/${bin_file}" ]] && found=true
  done

  if [[ "${found}" == "true" ]]; then
    log warn "Existing install detected; files will be overwritten"
  fi
}

install_scripts() {
  mkdir -p "${USER_BIN_DIR}"
  log info "Installing scripts to ${USER_BIN_DIR}"

  for bin_file in "${BIN_FILES[@]}"; do
    install -m 755 "${BIN_TEMPLATE_DIR}/${bin_file}" \
      "${USER_BIN_DIR}/${bin_file}"
  done
}

install_units() {
  local mount_bin="$1"
  local check_bin="$2"

  mkdir -p "${USER_UNIT_DIR}"
  log info "Installing units to ${USER_UNIT_DIR}"

  for unit_file in "${UNIT_FILES[@]}"; do
    render_template \
      "${TEMPLATE_DIR}/${unit_file}" \
      "${mount_bin}" "${check_bin}" |
      install -m 644 /dev/stdin "${USER_UNIT_DIR}/${unit_file}"
  done
}

# requires sudo
enable_lingering() {
  log info "Enabling systemd lingering for ${USER} (sudo required)"
  sudo loginctl enable-linger "${USER}" || {
    log error "Failed to enable lingering"
    return 1
  }
}

start_services() {
  systemctl --user daemon-reload
  systemctl --user enable --now \
    sshfs-revolver.service \
    sshfs-revolver-reconnect.timer
  log info "View logs with: journalctl --user-unit sshfs-revolver -f"
}

uninstall() {
  log info "Uninstalling sshfs-revolver"

  systemctl --user stop \
    sshfs-revolver.service \
    sshfs-revolver-reconnect.timer 2>/dev/null || true
  systemctl --user disable \
    sshfs-revolver.service \
    sshfs-revolver-reconnect.timer 2>/dev/null || true

  for unit_file in "${UNIT_FILES[@]}"; do
    rm -f "${USER_UNIT_DIR}/${unit_file}"
  done

  for bin_file in "${BIN_FILES[@]}"; do
    rm -f "${USER_BIN_DIR}/${bin_file}"
  done

  systemctl --user daemon-reload
  log info "Uninstall complete; lingering left as-is"
}

run_dry_run() {
  local mount_bin="$1"
  local check_bin="$2"

  for unit_file in "${UNIT_FILES[@]}"; do
    echo "--- ${unit_file} ---"
    render_template \
      "${TEMPLATE_DIR}/${unit_file}" \
      "${mount_bin}" "${check_bin}"
    echo ""
  done
}

parse_args() {
  ARG_REMOTE_USER=""
  ARG_REMOTE_HOSTS=""
  ARG_REMOTE_PATH=""
  ARG_MOUNTPOINT=""
  ARG_IDENTITY_FILE=""
  ARG_SSH_PORT=""
  ARG_SSHFS_OPTIONS=""
  ARG_PROBE_TIMEOUT=""
  ARG_NO_LINGER=false
  ARG_UNINSTALL=false
  ARG_DRY_RUN=false
  ARG_HELP=false

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --remote-user)    ARG_REMOTE_USER="$2";    shift 2 ;;
      --remote-hosts)   ARG_REMOTE_HOSTS="$2";   shift 2 ;;
      --remote-path)    ARG_REMOTE_PATH="$2";    shift 2 ;;
      --mountpoint)     ARG_MOUNTPOINT="$2";     shift 2 ;;
      --identity-file)  ARG_IDENTITY_FILE="$2";  shift 2 ;;
      --ssh-port)       ARG_SSH_PORT="$2";       shift 2 ;;
      --sshfs-options)  ARG_SSHFS_OPTIONS="$2";  shift 2 ;;
      --probe-timeout)  ARG_PROBE_TIMEOUT="$2";  shift 2 ;;
      --no-linger)      ARG_NO_LINGER=true;      shift   ;;
      --uninstall)      ARG_UNINSTALL=true;      shift   ;;
      --dry-run)        ARG_DRY_RUN=true;        shift   ;;
      --help)           ARG_HELP=true;           shift   ;;
      *)
        log error "Unknown option: $1"
        print_usage >&2
        return 1
        ;;
    esac
  done
}

has_any_flag() {
  [[ -n "${ARG_REMOTE_USER}" ]] && return 0
  [[ -n "${ARG_REMOTE_HOSTS}" ]] && return 0
  [[ -n "${ARG_REMOTE_PATH}" ]] && return 0
  [[ -n "${ARG_MOUNTPOINT}" ]] && return 0
  [[ -n "${ARG_IDENTITY_FILE}" ]] && return 0
  [[ -n "${ARG_SSH_PORT}" ]] && return 0
  [[ -n "${ARG_SSHFS_OPTIONS}" ]] && return 0
  [[ -n "${ARG_PROBE_TIMEOUT}" ]] && return 0
  [[ "${ARG_UNINSTALL}" == "true" ]] && return 0
  [[ "${ARG_DRY_RUN}" == "true" ]] && return 0
  return 1
}

configure_from_flags() {
  CFG_REMOTE_USER="${ARG_REMOTE_USER}"
  CFG_REMOTE_HOSTS="${ARG_REMOTE_HOSTS}"
  CFG_REMOTE_PATH="${ARG_REMOTE_PATH}"
  CFG_MOUNTPOINT="${ARG_MOUNTPOINT}"
  CFG_IDENTITY_FILE="${ARG_IDENTITY_FILE}"
  CFG_SSH_PORT="${ARG_SSH_PORT:-${DEFAULT_SSH_PORT}}"
  CFG_SSHFS_OPTIONS="${ARG_SSHFS_OPTIONS:-${DEFAULT_SSHFS_OPTIONS}}"
  CFG_PROBE_TIMEOUT="${ARG_PROBE_TIMEOUT:-${DEFAULT_PROBE_TIMEOUT}}"
}

run_install() {
  expand_config_paths
  validate_configuration

  local sshfs_binary
  sshfs_binary="$(resolve_sshfs_binary)"
  log info "Found sshfs at ${sshfs_binary}"

  local mount_bin="${USER_BIN_DIR}/sshfs-revolver-mount"
  local check_bin="${USER_BIN_DIR}/sshfs-revolver-check"

  if [[ "${ARG_DRY_RUN}" == "true" ]]; then
    run_dry_run "${mount_bin}" "${check_bin}"
    return 0
  fi

  detect_existing_install
  install_scripts
  install_units "${mount_bin}" "${check_bin}"

  if [[ "${ARG_NO_LINGER}" == "false" ]]; then
    enable_lingering
  else
    log warn "Skipping lingering; mount will not auto-start before login"
  fi

  start_services
  log info "sshfs-revolver installed"
}

main() {
  parse_args "$@"

  if [[ "${ARG_HELP}" == "true" ]]; then
    print_usage
    return 0
  fi

  if [[ "${ARG_UNINSTALL}" == "true" ]]; then
    uninstall
    return 0
  fi

  if has_any_flag; then
    configure_from_flags
  else
    prompt_all_fields
  fi

  run_install
}

main "$@"
