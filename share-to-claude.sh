#!/usr/bin/env bash
#===============================================================================
# Name:         share-to-claude.sh
# Author:       flo.alt@it-flows.de
# Date:         2026-12-27
# Purpose:      Share a local directory with one client via NFS and mount it
#               there in the same step. The client part is sent over SSH, nothing
#               has to be installed there except nfs-common.
# Usage:        share-to-claude.sh [--rw] [--as <user>] <directory>
#               share-to-claude.sh --stop [--force] <directory>
#               share-to-claude.sh --list | --help
# Requires:     bash, nfs-kernel-server, openssh-client; runs as root
#               Client: bash, nfs-common, SSH key login, sudo without password
# Exit codes:   0 ok | 1 error | 2 usage | 3 config/key
#               5 client could not mount | 6 client could not unmount
#===============================================================================

set -euo pipefail

VERSION="1.0.0"
REQUIRED_CONFIG_VERSION="1"

# The only paths derived in the script: its own directory and, by convention,
# the config next to it. Every other path comes from the config.
SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
SCRIPT_NAME="$(basename "$(readlink -f "${BASH_SOURCE[0]}")" .sh)"
CONFIG_FILE="${SCRIPT_DIR}/${SCRIPT_NAME}.config"

# --- Exit codes ---
EXIT_ERROR=1
EXIT_USAGE=2
EXIT_CONFIG=3
EXIT_MOUNT=5
EXIT_UMOUNT=6

# Print an error and terminate with the given exit code
die() {
    printf 'ERROR: %s\n' "$2" >&2
    exit "$1"
}

usage() {
    cat <<USAGE
${SCRIPT_NAME} ${VERSION} - share a directory with the client and mount it there

  ${SCRIPT_NAME}.sh [--rw] [--as <user>] <directory>   share (default: read-only)
  ${SCRIPT_NAME}.sh --stop [--force] <directory>       unmount and stop sharing
  ${SCRIPT_NAME}.sh --list                             show active shares

  --rw           allow the client to write and delete
  --as <user>    local user for all access (default: owner of the directory)
  --force        stop sharing even if the client is busy or unreachable
USAGE
}

# Abort unless file exists and has the expected octal permissions.
# With a third argument "root" the file must also be owned by root:root.
check_file() {
    local file="$1" expected="$2" need_owner="${3:-}" actual owner
    [[ -f "${file}" ]] || die "${EXIT_CONFIG}" "Missing file: ${file}"
    if [[ "${need_owner}" == "root" ]]; then
        owner="$(stat -c '%U:%G' "${file}")"
        [[ "${owner}" == "root:root" ]] \
            || die "${EXIT_CONFIG}" "Wrong owner on ${file}: ${owner} (expected root:root)"
    fi
    actual="$(stat -c '%a' "${file}")"
    [[ "${actual}" == "${expected}" ]] \
        || die "${EXIT_CONFIG}" "Wrong permissions on ${file}: ${actual} (expected ${expected})"
}

# Print "<directory><TAB><options>" for every share of this client.
# exportfs escapes special characters as octal (\040 = space).
list_shares() {
    local path rest
    exportfs -s | while read -r path rest; do
        [[ "${rest}" == "${CLIENT_IP}("* ]] || continue
        printf '%b\t%s\n' "${path}" "${rest#"${CLIENT_IP}"}"
    done
}

is_shared() {
    list_shares | cut -f1 | grep -Fxq -- "$1"
}

# --- Client part: these functions are sent to the client and run there --------

# Print the source (server:/path) mounted at a target, empty if not mounted.
# Reads the mount table only, so a dead server cannot block it.
# findmnt escapes special characters as \xNN.
remote_source() {
    local target source
    { findmnt -rn -t nfs4 -o TARGET,SOURCE || true; } \
        | while read -r target source; do
            [[ "$(printf '%b' "${target}")" != "$1" ]] || printf '%b\n' "${source}"
        done
}

# Remove the empty mount point and the empty source directory above it
remote_cleanup() {
    sudo -n rmdir -- "$1" 2>/dev/null || true
    sudo -n rmdir -- "$(dirname "$1")" 2>/dev/null || true
}

# Arguments (base64): action, mode, directory, target, mount options, timeout.
# The server address is taken from the SSH connection, so it is always the
# address under which the client sees this system.
remote_main() {
    local args=() arg action mode target source options timeout current
    for arg in "$@"; do args+=("$(base64 -d <<< "${arg}")"); done
    action="${args[0]}" mode="${args[1]}" target="${args[3]}"
    options="${args[4]}" timeout="${args[5]}"
    source="${SSH_CONNECTION%% *}:${args[2]}"
    current="$(remote_source "${target}")"

    if [[ "${action}" == "mount" ]]; then
        if [[ -n "${current}" ]]; then
            printf 'Client: already in use: %s (%s)\n' "${target}" "${current}" >&2
            return 1
        fi
        sudo -n mkdir -p -- "${target}" || return 1
        if ! sudo -n timeout -k 5 "${timeout}" \
            mount -t nfs4 -o "${mode},${options}" -- "${source}" "${target}" < /dev/null; then
            remote_cleanup "${target}"
            return 1
        fi
        printf 'Mounted on client (%s): %s\n' "${mode}" "${target}"
        return 0
    fi

    # Nothing mounted (e.g. after a reboot of the client) counts as success,
    # a mount that belongs to another source is never touched.
    if [[ -z "${current}" ]]; then
        printf 'Was not mounted on client: %s\n' "${target}"
        return 0
    elif [[ "${current}" != "${source}" ]]; then
        printf 'Client: belongs to another source: %s (%s)\n' "${target}" "${current}" >&2
        return 1
    fi
    # Force also detaches a mount that is still in use
    local flags=()
    [[ "${mode}" != "force" ]] || flags=(-f -l)
    sudo -n timeout -k 5 "${timeout}" umount "${flags[@]}" -- "${target}" < /dev/null || return 1
    remote_cleanup "${target}"
    printf 'Unmounted on client: %s\n' "${target}"
}

# --- End of client part -------------------------------------------------------

# Run remote_main on the client. All values are base64-encoded, so spaces and
# special characters survive the transport and are never evaluated by a shell.
# Only the dedicated key is offered; a key passphrase would be asked here.
client() {
    local arg encoded=""
    for arg in "$1" "$2" "${DIRECTORY}" "${MOUNT_BASE}/${SOURCE_NAME}/${DIRECTORY##*/}" \
        "${MOUNT_OPTIONS}" "${MOUNT_TIMEOUT}"; do
        encoded+=" $(printf '%s' "${arg}" | base64 -w0)"
    done
    { declare -f remote_source remote_cleanup remote_main; printf 'remote_main "$@"; exit\n'; } \
        | ssh -T -F /dev/null -i "${SSH_KEY}" -p "${SSH_PORT}" \
            -o IdentitiesOnly=yes -o PreferredAuthentications=publickey \
            -o ConnectTimeout="${SSH_TIMEOUT}" -o ServerAliveInterval=15 \
            "${CLIENT_USER}@${CLIENT_IP}" "bash -s --${encoded}"
}

# Undo the export if sharing does not complete (error or Ctrl+C)
rollback() {
    local rc=$?
    trap - EXIT
    exportfs -u "${CLIENT_IP}:${DIRECTORY}" || true
    printf 'Share was withdrawn again.\n' >&2
    exit "${rc}"
}

# Export the directory for the client only, then let the client mount it
start_share() {
    local uid gid options
    [[ -d "${DIRECTORY}" ]] || die "${EXIT_ERROR}" "Not a directory: ${DIRECTORY}"
    systemctl is-active --quiet nfs-server \
        || die "${EXIT_ERROR}" "NFS server is not running (systemctl start nfs-server)"
    ! is_shared "${DIRECTORY}" \
        || die "${EXIT_ERROR}" "Already shared, stop it first: ${DIRECTORY}"

    # All access is mapped to one local user, never to root
    if [[ -n "${AS_USER}" ]]; then
        uid="$(id -u -- "${AS_USER}")" || die "${EXIT_USAGE}" "Unknown user: ${AS_USER}"
        gid="$(id -g -- "${AS_USER}")"
    else
        uid="$(stat -c '%u' -- "${DIRECTORY}")"
        gid="$(stat -c '%g' -- "${DIRECTORY}")"
    fi
    if [[ "${uid}" == "0" || "${gid}" == "0" ]]; then
        [[ "${MODE}" == "ro" && -z "${AS_USER}" ]] \
            || die "${EXIT_USAGE}" "Access as root is not allowed, use --as <user>"
        printf 'Directory belongs to root: only world-readable files will be accessible (or use --as <user>).\n'
        uid=65534
        gid=65534
    fi

    options="${MODE},${EXPORT_OPTIONS},all_squash,anonuid=${uid},anongid=${gid}"
    trap rollback EXIT
    trap 'exit 130' INT TERM
    exportfs -o "${options}" "${CLIENT_IP}:${DIRECTORY}"
    client mount "${MODE}" || die "${EXIT_MOUNT}" "The client could not mount the share"
    trap - EXIT INT TERM
    printf 'Shared (%s): %s\n' "${MODE}" "${DIRECTORY}"
}

# Unmount on the client first, then withdraw the export. The client is also
# asked if there is no export: after a reboot of this system the export is gone,
# but the client may still have the directory mounted.
stop_share() {
    local shared="yes"
    is_shared "${DIRECTORY}" || shared="no"
    if [[ "${FORCE}" == "yes" ]]; then
        client umount force \
            || printf 'WARNING: client did not unmount, stopping the share anyway.\n' >&2
    else
        client umount normal \
            || die "${EXIT_UMOUNT}" "Client did not unmount, nothing was changed (see --force)"
    fi
    if [[ "${shared}" == "no" ]]; then
        printf 'Was not shared: %s\n' "${DIRECTORY}"
        return
    fi
    exportfs -u "${CLIENT_IP}:${DIRECTORY}"
    printf 'Stopped: %s\n' "${DIRECTORY}"
}

# --- Arguments ---
ACTION="start"
MODE="ro"
FORCE="no"
AS_USER=""
DIRECTORY=""
while (( $# > 0 )); do
    case "$1" in
        --help|-h) usage; exit 0 ;;
        --list)    ACTION="list" ;;
        --stop)    ACTION="stop" ;;
        --rw)      MODE="rw" ;;
        --force)   FORCE="yes" ;;
        --as)      AS_USER="${2:-}"
                   [[ -n "${AS_USER}" ]] || die "${EXIT_USAGE}" "--as needs a user name"
                   shift ;;
        -*)        die "${EXIT_USAGE}" "Unknown option: $1 (see --help)" ;;
        *)         [[ -z "${DIRECTORY}" ]] || die "${EXIT_USAGE}" "Only one directory per call"
                   DIRECTORY="$1" ;;
    esac
    shift
done

# --- Startup ---
[[ "${EUID}" -eq 0 ]] || die "${EXIT_ERROR}" "Must run as root (sudo)"
check_file "${CONFIG_FILE}" 660
# shellcheck source=/dev/null
source "${CONFIG_FILE}"
[[ "${CONFIG_VERSION:-}" == "${REQUIRED_CONFIG_VERSION}" ]] \
    || die "${EXIT_CONFIG}" "CONFIG_VERSION '${CONFIG_VERSION:-unset}' does not match required '${REQUIRED_CONFIG_VERSION}'"
[[ "${CLIENT_IP}" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] \
    || die "${EXIT_CONFIG}" "CLIENT_IP must be one IPv4 address"
command -v exportfs >/dev/null || die "${EXIT_ERROR}" "exportfs not found (apt install nfs-kernel-server)"

if [[ "${ACTION}" == "list" ]]; then
    list_shares
    exit 0
fi

check_file "${SSH_KEY}" 600 root
SOURCE_NAME="${SOURCE_NAME:-$(hostname -s)}"
[[ "${SOURCE_NAME}" =~ ^[A-Za-z0-9][A-Za-z0-9_-]*$ ]] || die "${EXIT_CONFIG}" "Invalid SOURCE_NAME"
[[ -n "${DIRECTORY}" ]] || { usage >&2; exit "${EXIT_USAGE}"; }
DIRECTORY="$(realpath -m -- "${DIRECTORY}")"
[[ "${DIRECTORY}" != "/" ]] || die "${EXIT_USAGE}" "Sharing / is not allowed"
[[ ! "${DIRECTORY}" =~ [[:cntrl:]] ]] || die "${EXIT_USAGE}" "Control characters in the path are not supported"

case "${ACTION}" in
    start) start_share ;;
    stop)  stop_share ;;
esac
