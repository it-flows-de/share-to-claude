# share-to-claude

Shares a local directory with one client machine via NFS and mounts it there in the same step.

The typical use case is a separate virtual machine for an AI assistant such as Claude Code, which has no access to other systems. With one command on the machine that holds the data, a single directory becomes available in the VM, read-only or writable, and disappears again with a second command.

## How it works

1. The directory is exported via NFSv4, only for the address of the client.
2. The script connects to the client via SSH and mounts the directory as `<MOUNT_BASE>/<source name>/<directory>`.
3. If mounting fails, the export is withdrawn.

The part that runs on the client is sent over SSH with every call, so the script is only installed on the source system. Data flows directly between source and client.

Shares are temporary: they are not written to `/etc/exports` and are gone after a reboot of the source.

## Requirements

- **Source:** Debian or a derivative, `bash`, `nfs-kernel-server`, `openssh-client`. Runs as root (`sudo`).
- **Client:** Linux with `bash`, `nfs-common`, a user with SSH key login and `sudo` without password.
- **Network:** TCP 22 from source to client, TCP 2049 from client to source. IPv4 only.

## Installation

See [INSTALL.md](INSTALL.md).

## Configuration

All settings are explained in `share-to-claude.config.example`. The most important ones:

| Parameter | Meaning | Default |
|---|---|---|
| `CLIENT_IP` | Only address that may access the shares | required |
| `CLIENT_USER` | SSH user on the client | required |
| `SOURCE_NAME` | Name of this system on the client | short host name |
| `MOUNT_BASE` | Base directory on the client | `/mnt` |
| `MOUNT_OPTIONS` | NFS mount options | `hard,nosuid,nodev,retry=0` |
| `SSH_KEY` | Private key for the client | `/root/.secrets/share-to-claude.key` |

## Usage

```bash
sudo share-to-claude /srv/data                       # share read-only
sudo share-to-claude --rw /srv/data                  # share writable
sudo share-to-claude --rw --as www-data /srv/data    # access as a certain user
sudo share-to-claude --list                          # show active shares
sudo share-to-claude --stop /srv/data                # unmount and stop sharing
```

| Option | Meaning |
|---|---|
| `--rw` | The client may write and delete. Default is read-only |
| `--as <user>` | Local user for all access. Default is the owner of the directory |
| `--stop` | Unmount on the client, then stop sharing |
| `--force` | With `--stop`: also if the client is busy or unreachable |
| `--list` | Show active shares |
| `--help` | Show help |

## Security

- **Read-only is enforced by the source**, the client cannot bypass it.
- **No access as root:** all access from the client is mapped to one local user. A directory owned by root can only be shared writable together with `--as`.
- **With `--rw`, deleting affects the original data.** Have a backup.
- **The SSH key gives full access to the client**, including root. Use one key per source and limit it to the address of the source (see `INSTALL.md`). Do not keep valuable data on the client.
- NFS trusts the address of the client and the traffic is not encrypted. Use it only in trusted networks or through a VPN.

## Limitations

- File systems mounted below the shared directory appear as empty directories.
- Two directories with the same name cannot be shared from one source at the same time.
- With the default option `hard`, programs on the client wait while the source is unreachable. Stop the share before you shut down a laptop.

## Exit codes

| Code | Meaning |
|---|---|
| 0 | Success |
| 1 | General error |
| 2 | Wrong call |
| 3 | Error in config or SSH key |
| 5 | Client could not mount |
| 6 | Client could not unmount |
