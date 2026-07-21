#!/usr/bin/env bash
# Install/uninstall sshfs-revolver as a user-level systemd service.
#
# Renders the unit templates with the provided configuration, copies
# scripts into the user's local bin, enables the unit and the health
# check timer, and (optionally) enables systemd lingering so the mount
# is brought up at boot without requiring an interactive login.
#
# Usage: ./install.sh [OPTIONS]
# Run with --help for full usage information.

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
readonly DEFAULT_SSHFS_OPTIONS="reconnect,ServerAliveInterval=15,ServerAliveCountMax=3,ConnectTimeout=10,StrictHostKeyChecking=accept-new"

# Prints usage information.
#
# Arguments:
#   None
#
# Returns:
#   Usage text to stdout
#
# Exit codes:
#   0 - Always succeeds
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
                          (default: reconnect,ServerAliveInterval=15,
                          ServerAliveCountMax=3,ConnectTimeout=10,
                          StrictHostKeyChecking=accept-new)
  --probe-timeout SECS    ssh probe ConnectTimeout in seconds (default: 3)
  --no-linger             Do not enable systemd lingering (boot persistence skipped)
  --uninstall             Stop, disable, and remove the installed services
  --dry-run               Print rendered unit files instead of installing
  --help                  Show this help message

Interactive mode (no configuration flags):
  ./install.sh

--no-linger and --dry-run modify the flow without supplying configuration,
so either may be combined with interactive prompting.

Non-interactive example:
  ./install.sh \
    --remote-user dennis \
    --remote-hosts "front01.example.org front02.example.org" \
    --remote-path /home/dennis \
    --mountpoint /home/dennis/remote \
    --identity-file /home/dennis/.ssh/id_ed25519
EOF
}

# Writes a tagged log line to stderr.
#
# Arguments:
#   $1 - level: Severity tag (info, warn, error)
#   $@ - message: Remaining args concatenated as the log message
#
# Returns:
#   Nothing
#
# Exit codes:
#   0 - Always succeeds
log() {
  local level="$1"
  shift
  echo "install [${level}] $*" >&2
}

# Expands a leading ~ to $HOME in a path argument.
#
# Arguments:
#   $1 - path: Path that may begin with ~
#
# Returns:
#   Expanded path on stdout
#
# Exit codes:
#   0 - Always succeeds
expand_path() {
  local path="$1"

  # shellcheck disable=SC2088  # literal ~ prefix match is intended; the
  # expansion is performed explicitly with ${HOME} below
  if [[ "${path}" == "~" ]]; then
    echo "${HOME}"
  elif [[ "${path}" == "~/"* ]]; then
    echo "${HOME}/${path#~/}"
  else
    echo "${path}"
  fi
}

# Validates that a string is non-empty.
#
# Arguments:
#   $1 - field_name: Human-readable field label for error messages
#   $2 - value: String to check
#
# Returns:
#   Nothing
#
# Exit codes:
#   0 - Value is non-empty
#   1 - Value is empty
validate_non_empty() {
  local field_name="$1"
  local value="$2"

  [[ -n "${value}" ]] || {
    log error "${field_name} cannot be empty"
    return 1
  }
}

# Validates that a path is absolute.
#
# Arguments:
#   $1 - field_name: Human-readable field label for error messages
#   $2 - path: Path to check
#
# Returns:
#   Nothing
#
# Exit codes:
#   0 - Path is absolute
#   1 - Path is not absolute
validate_absolute_path() {
  local field_name="$1"
  local path="$2"

  [[ "${path}" == /* ]] || {
    log error "${field_name} must be absolute: ${path}"
    return 1
  }
}

# Validates a TCP port number.
#
# Arguments:
#   $1 - port: Port string to check
#
# Returns:
#   Nothing
#
# Exit codes:
#   0 - Port is in range 1-65535
#   1 - Port is invalid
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

# Validates a positive integer (used for timeouts).
#
# Arguments:
#   $1 - field_name: Human-readable field label for error messages
#   $2 - value: Value to check
#
# Returns:
#   Nothing
#
# Exit codes:
#   0 - Value is a positive integer
#   1 - Value is invalid
validate_positive_integer() {
  local field_name="$1"
  local value="$2"

  [[ "${value}" =~ ^[1-9][0-9]*$ ]] || {
    log error "${field_name} must be a positive integer: ${value}"
    return 1
  }
}

# Validates the host list: non-empty and restricted to hostname
# characters (letters, digits, dot, hyphen) separated by spaces. A
# whitelist, rather than blocking known-bad metacharacters, keeps the
# values safe in Environment= lines, unit descriptions, and the
# wrapper's read -ra split.
#
# Arguments:
#   $1 - hosts: Space-separated hostname list
#
# Returns:
#   Nothing
#
# Exit codes:
#   0 - Host list is acceptable
#   1 - Host list is empty or contains forbidden characters
validate_hosts() {
  local hosts="$1"

  validate_non_empty "remote hosts" "${hosts}"

  [[ "${hosts}" =~ ^[A-Za-z0-9.\ -]+$ ]] || {
    log error "Remote hosts may only contain letters, digits, dots, hyphens, and spaces"
    return 1
  }

  local -a host_array
  read -ra host_array <<<"${hosts}"
  [[ "${#host_array[@]}" -ge 1 ]] || {
    log error "Remote hosts list is empty after parsing"
    return 1
  }
}

# Validates that the identity file exists and is a regular file.
#
# Arguments:
#   $1 - path: Identity file path
#
# Returns:
#   Nothing
#
# Exit codes:
#   0 - File exists and is readable
#   1 - File missing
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

# Resolves the absolute path to the sshfs binary.
#
# Arguments:
#   None
#
# Returns:
#   Absolute path to sshfs on stdout
#
# Exit codes:
#   0 - sshfs found
#   1 - sshfs not found in PATH
resolve_sshfs_binary() {
  command -v sshfs >/dev/null 2>&1 || {
    log error "sshfs not found in PATH; install the sshfs package"
    return 1
  }

  command -v sshfs
}

# Resolves the absolute path to the systemctl binary (its location
# varies across distributions, e.g. /usr/bin vs /bin).
#
# Arguments:
#   None
#
# Returns:
#   Absolute path to systemctl on stdout
#
# Exit codes:
#   0 - systemctl found
#   1 - systemctl not found in PATH
resolve_systemctl_binary() {
  command -v systemctl >/dev/null 2>&1 || {
    log error "systemctl not found in PATH; systemd is required"
    return 1
  }

  command -v systemctl
}

# Prompts for a single string field, with optional default.
#
# Arguments:
#   $1 - prompt: Prompt label shown to the user
#   $2 - default_value: Default returned if the user enters nothing
#
# Returns:
#   User input or default on stdout
#
# Exit codes:
#   0 - Always succeeds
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

# Walks the user through every required field interactively.
#
# Arguments:
#   None
#
# Returns:
#   Sets globals: CFG_REMOTE_USER, CFG_REMOTE_HOSTS, CFG_REMOTE_PATH,
#   CFG_MOUNTPOINT, CFG_IDENTITY_FILE, CFG_SSH_PORT, CFG_SSHFS_OPTIONS,
#   CFG_PROBE_TIMEOUT
#
# Exit codes:
#   0 - Always succeeds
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

# Normalises tilde-prefixed paths in the resolved configuration.
#
# Arguments:
#   None (operates on globals)
#
# Returns:
#   Updates CFG_MOUNTPOINT and CFG_IDENTITY_FILE in place
#
# Exit codes:
#   0 - Always succeeds
expand_config_paths() {
  CFG_MOUNTPOINT="$(expand_path "${CFG_MOUNTPOINT}")"
  CFG_IDENTITY_FILE="$(expand_path "${CFG_IDENTITY_FILE}")"
}

# Runs all validators against the resolved configuration globals.
#
# Arguments:
#   None (reads CFG_* globals)
#
# Returns:
#   Nothing
#
# Exit codes:
#   0 - All values valid
#   1 - At least one value invalid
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

# Renders a template file with all placeholder substitutions. Literal %
# in substituted values is escaped as %% so systemd does not interpret
# it as a unit specifier.
#
# Arguments:
#   $1 - template_path: Path to the template
#   $2 - mount_bin: Absolute path to installed sshfs-revolver-mount
#   $3 - check_bin: Absolute path to installed sshfs-revolver-check
#   $4 - systemctl_bin: Absolute path to systemctl
#
# Returns:
#   Rendered content on stdout
#
# Exit codes:
#   0 - Success
#   1 - Template missing
render_template() {
  local template_path="$1"
  local mount_bin="$2"
  local check_bin="$3"
  local systemctl_bin="$4"

  [[ -f "${template_path}" ]] || {
    log error "Template not found: ${template_path}"
    return 1
  }

  local -A substitutions=(
    [__MOUNT_BIN__]="${mount_bin}"
    [__CHECK_BIN__]="${check_bin}"
    [__SYSTEMCTL_BIN__]="${systemctl_bin}"
    [__REMOTE_USER__]="${CFG_REMOTE_USER}"
    [__REMOTE_HOSTS__]="${CFG_REMOTE_HOSTS}"
    [__REMOTE_PATH__]="${CFG_REMOTE_PATH}"
    [__MOUNTPOINT__]="${CFG_MOUNTPOINT}"
    [__IDENTITY_FILE__]="${CFG_IDENTITY_FILE}"
    [__SSH_PORT__]="${CFG_SSH_PORT}"
    [__SSHFS_OPTIONS__]="${CFG_SSHFS_OPTIONS}"
    [__PROBE_TIMEOUT__]="${CFG_PROBE_TIMEOUT}"
  )

  local content value
  content="$(<"${template_path}")"
  for placeholder in "${!substitutions[@]}"; do
    value="${substitutions[${placeholder}]//%/%%}"
    content="${content//${placeholder}/${value}}"
  done

  echo "${content}"
}

# Warns the user if any unit or script files already exist at the install
# destinations (they will be overwritten).
#
# Arguments:
#   None
#
# Returns:
#   Nothing
#
# Exit codes:
#   0 - Always succeeds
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

# Copies wrapper scripts to the user bin directory and marks executable.
#
# Arguments:
#   None
#
# Returns:
#   Nothing
#
# Exit codes:
#   0 - Success
install_scripts() {
  mkdir -p "${USER_BIN_DIR}"
  log info "Installing scripts to ${USER_BIN_DIR}"

  for bin_file in "${BIN_FILES[@]}"; do
    install -m 755 "${BIN_TEMPLATE_DIR}/${bin_file}" \
      "${USER_BIN_DIR}/${bin_file}"
  done
}

# Renders and installs all unit files into the user systemd directory.
#
# Arguments:
#   $1 - mount_bin: Absolute path to installed sshfs-revolver-mount
#   $2 - check_bin: Absolute path to installed sshfs-revolver-check
#   $3 - systemctl_bin: Absolute path to systemctl
#
# Returns:
#   Nothing
#
# Exit codes:
#   0 - Success
install_units() {
  local mount_bin="$1"
  local check_bin="$2"
  local systemctl_bin="$3"

  mkdir -p "${USER_UNIT_DIR}"
  log info "Installing units to ${USER_UNIT_DIR}"

  for unit_file in "${UNIT_FILES[@]}"; do
    render_template \
      "${TEMPLATE_DIR}/${unit_file}" \
      "${mount_bin}" "${check_bin}" "${systemctl_bin}" |
      install -m 644 /dev/stdin "${USER_UNIT_DIR}/${unit_file}"
  done
}

# Enables systemd lingering for the current user via sudo.
#
# Arguments:
#   None
#
# Returns:
#   Nothing
#
# Exit codes:
#   0 - Lingering enabled
#   1 - sudo or loginctl failed
enable_lingering() {
  log info "Enabling systemd lingering for ${USER} (sudo required)"
  sudo loginctl enable-linger "${USER}" || {
    log error "Failed to enable lingering"
    return 1
  }
}

# Reloads the user systemd daemon and enables/starts the units.
#
# Arguments:
#   None
#
# Returns:
#   Nothing
#
# Exit codes:
#   0 - Services started
start_services() {
  systemctl --user daemon-reload
  systemctl --user enable --now \
    sshfs-revolver.service \
    sshfs-revolver-reconnect.timer
  log info "View logs with: journalctl --user-unit sshfs-revolver -f"
}

# Stops, disables, and removes installed unit files and bin scripts.
# Lingering is left enabled (other services may rely on it).
#
# Arguments:
#   None
#
# Returns:
#   Nothing
#
# Exit codes:
#   0 - Success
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

# Prints rendered unit files to stdout for review without installing.
#
# Arguments:
#   $1 - mount_bin: Absolute path placeholder for sshfs-revolver-mount
#   $2 - check_bin: Absolute path placeholder for sshfs-revolver-check
#   $3 - systemctl_bin: Absolute path to systemctl
#
# Returns:
#   Nothing
#
# Exit codes:
#   0 - Success
run_dry_run() {
  local mount_bin="$1"
  local check_bin="$2"
  local systemctl_bin="$3"

  for unit_file in "${UNIT_FILES[@]}"; do
    echo "--- ${unit_file} ---"
    render_template \
      "${TEMPLATE_DIR}/${unit_file}" \
      "${mount_bin}" "${check_bin}" "${systemctl_bin}"
    echo ""
  done
}

# Validates that a value-taking option received a non-empty value.
#
# Arguments:
#   $1 - option: Option name (for the error message)
#   $2 - value: Value that followed the option, possibly empty
#
# Returns:
#   Nothing
#
# Exit codes:
#   0 - Value present
#   1 - Value missing
require_option_value() {
  local option="$1"
  local value="$2"

  [[ -n "${value}" ]] || {
    log error "Missing value for ${option}"
    return 1
  }
}

# Parses command-line arguments into the ARG_* globals.
#
# Arguments:
#   $@ - Command-line arguments
#
# Returns:
#   Sets globals: ARG_REMOTE_USER, ARG_REMOTE_HOSTS, ARG_REMOTE_PATH,
#   ARG_MOUNTPOINT, ARG_IDENTITY_FILE, ARG_SSH_PORT, ARG_SSHFS_OPTIONS,
#   ARG_PROBE_TIMEOUT, ARG_NO_LINGER, ARG_UNINSTALL, ARG_DRY_RUN, ARG_HELP
#
# Exit codes:
#   0 - Success
#   1 - Invalid argument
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
      # First pass (;;& falls through): every value-taking option must
      # have a non-empty value before the per-option assignment below.
      --remote-user | --remote-hosts | --remote-path | --mountpoint | \
        --identity-file | --ssh-port | --sshfs-options | --probe-timeout)
        require_option_value "$1" "${2:-}" || return 1
        ;;&
      --remote-user)
        ARG_REMOTE_USER="$2"
        shift 2
        ;;
      --remote-hosts)
        ARG_REMOTE_HOSTS="$2"
        shift 2
        ;;
      --remote-path)
        ARG_REMOTE_PATH="$2"
        shift 2
        ;;
      --mountpoint)
        ARG_MOUNTPOINT="$2"
        shift 2
        ;;
      --identity-file)
        ARG_IDENTITY_FILE="$2"
        shift 2
        ;;
      --ssh-port)
        ARG_SSH_PORT="$2"
        shift 2
        ;;
      --sshfs-options)
        ARG_SSHFS_OPTIONS="$2"
        shift 2
        ;;
      --probe-timeout)
        ARG_PROBE_TIMEOUT="$2"
        shift 2
        ;;
      --no-linger)
        ARG_NO_LINGER=true
        shift
        ;;
      --uninstall)
        ARG_UNINSTALL=true
        shift
        ;;
      --dry-run)
        ARG_DRY_RUN=true
        shift
        ;;
      --help)
        ARG_HELP=true
        shift
        ;;
      *)
        log error "Unknown option: $1"
        print_usage >&2
        return 1
        ;;
    esac
  done
}

# Reports whether any configuration flag was supplied (used to decide
# between interactive and non-interactive flow). Mode flags such as
# --no-linger and --dry-run do not count: they carry no configuration,
# so on their own the installer still prompts for the required fields.
#
# Arguments:
#   None (reads ARG_* globals)
#
# Returns:
#   Nothing
#
# Exit codes:
#   0 - At least one configuration flag was supplied
#   1 - No configuration flags supplied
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
  return 1
}

# Copies parsed flags into the CFG_* globals, applying defaults where
# the flag was not supplied.
#
# Arguments:
#   None (reads ARG_*, writes CFG_*)
#
# Returns:
#   Nothing
#
# Exit codes:
#   0 - Always succeeds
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

# Performs the install (interactive or non-interactive shared path).
#
# Arguments:
#   None (reads CFG_* and ARG_NO_LINGER)
#
# Returns:
#   Nothing
#
# Exit codes:
#   0 - Success
run_install() {
  expand_config_paths
  validate_configuration

  local sshfs_binary systemctl_binary
  sshfs_binary="$(resolve_sshfs_binary)"
  systemctl_binary="$(resolve_systemctl_binary)"
  log info "Found sshfs at ${sshfs_binary}"

  local mount_bin="${USER_BIN_DIR}/sshfs-revolver-mount"
  local check_bin="${USER_BIN_DIR}/sshfs-revolver-check"

  if [[ "${ARG_DRY_RUN}" == "true" ]]; then
    run_dry_run "${mount_bin}" "${check_bin}" "${systemctl_binary}"
    return 0
  fi

  detect_existing_install
  install_scripts
  install_units "${mount_bin}" "${check_bin}" "${systemctl_binary}"

  if [[ "${ARG_NO_LINGER}" == "false" ]]; then
    enable_lingering
  else
    log warn "Skipping lingering; mount will not auto-start before login"
  fi

  start_services
  log info "sshfs-revolver installed"
}

# Main entry point.
#
# Arguments:
#   $@ - Command-line arguments
#
# Returns:
#   Nothing
#
# Exit codes:
#   0 - Success
#   1 - Failure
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
