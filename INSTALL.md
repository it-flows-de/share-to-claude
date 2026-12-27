# Installation of share-to-claude

Everything runs on the **source system** (the machine that shares directories), except step 5, which is done on the client. Work as a normal user with `sudo`, in **one terminal session**: the variables from step 0 and step 3 are only valid there.

All addresses and names are examples, see `share-to-claude.config.example`.

## 0. Variables

```bash
SCRIPT_HOME=/usr/local/scripts
SCRIPT_NAME=share-to-claude
SCRIPT_DIR="${SCRIPT_HOME}/${SCRIPT_NAME}"
CONFIG_FILE="${SCRIPT_DIR}/${SCRIPT_NAME}.config"
```

## 1. Requirements

On the source system:

```bash
sudo apt install git nfs-kernel-server openssh-client
systemctl is-active nfs-server
```

Expected: `active`

- The file `/etc/get-scriptupdate/allowed_signers` is set up as described in your internal howtos (only needed for the release way in step 2).
- The NFS server starts at boot and listens on all interfaces. Without a share it does not hand out any data. It must never be reachable from the internet: on hosted servers, block TCP 2049 on the public interface. On laptops you may prefer to start it only when needed:

```bash
sudo systemctl disable nfs-server     # no start at boot
sudo systemctl start nfs-server       # before sharing
```

On the client, once:

- Package `nfs-common` is installed.
- The user from `CLIENT_USER` can log in with an SSH key and has `sudo` without password.

### Firewall between source and client (pfSense)

Needed once, if source and client are in different networks. The names are suggestions.

1. **Firewall > Aliases > IP**, two aliases of type *Host(s)*:

| Alias | Content |
|---|---|
| `HOST_Client` | address of the client, for example `192.0.2.10` |
| `NFS_Sources` | addresses of all source systems |

2. **Firewall > Rules**, one rule on the interface of the client network and one on the interface of every network that contains source systems (for VPN sources: the VPN interface):

| Interface | Action | Protocol | Source | Destination | Port | Description |
|---|---|---|---|---|---|---|
| Client network | Pass | IPv4 TCP | `HOST_Client` | `NFS_Sources` | 2049 | NFS from client to sources |
| Source network | Pass | IPv4 TCP | `NFS_Sources` | `HOST_Client` | 22 | SSH from sources to client |

- Rules are evaluated from top to bottom, the first match wins: put them above the block rules of the interface, then *Apply Changes*.
- Everything else from the client to other internal networks should stay blocked. This is the actual protection, because a firewall on the client itself can be changed by its root user.
- Never add backup or management systems to `NFS_Sources`.
- The client needs a fixed address (static or DHCP reservation), and so does every source.
- A new source system later only needs an entry in the alias `NFS_Sources`.
- VPN sources: the route to the client must lead through the tunnel, and its address must arrive unchanged (no NAT). With WireGuard, add the client address to `AllowedIPs` of the peer on the source system.

### Local firewalls

- **Client:** allow TCP 22 from the networks of the sources, for example with nftables in the `input` chain: `ip saddr { 192.0.2.0/24, 198.51.100.0/24 } tcp dport 22 accept`
- **Source:** if a local firewall is active, allow TCP 2049 only from the address of the client.

## 2. Script directory and files

```bash
sudo mkdir -p "${SCRIPT_HOME}"
sudo chown "$USER": "${SCRIPT_HOME}"
```

The script runs as root. Make sure that no other user can write to this directory.

### Release way (default)

```bash
git clone "https://github.com/it-flows-de/${SCRIPT_NAME}.git" "${SCRIPT_DIR}"
cd "${SCRIPT_DIR}"
TAG="$(git tag --list 'v*' --sort=-v:refname | head -n 1)"
echo "Installing ${TAG}"
git -c gpg.ssh.allowedSignersFile=/etc/get-scriptupdate/allowed_signers verify-tag "${TAG}" && git checkout "${TAG}"
```

The checkout only runs if the signature is valid.

### Development way (only before the first release)

```bash
mkdir -p "${SCRIPT_DIR}"
cd "${SCRIPT_DIR}"
touch share-to-claude.sh share-to-claude.config.example .gitignore README.md INSTALL.md
chmod 755 share-to-claude.sh
```

Fill the files with their content, for example with `vi`. After the first release the directory is converted to a git clone once, see your internal howtos.

### Short command

The link must be in `/usr/local/bin`, because `sudo` does not search `~/.local/bin`:

```bash
sudo ln -s "${SCRIPT_DIR}/${SCRIPT_NAME}.sh" "/usr/local/bin/${SCRIPT_NAME}"
```

## 3. Config

```bash
cp "${SCRIPT_NAME}.config.example" "${CONFIG_FILE}"
vi "${CONFIG_FILE}"
chmod 660 "${CONFIG_FILE}"
```

Set at least `CLIENT_IP` and `CLIENT_USER`. Then load the config into the shell and check the values:

```bash
source "${CONFIG_FILE}"
echo "client: ${CLIENT_USER}@${CLIENT_IP}, key: ${SSH_KEY}"
```

## 4. SSH key

Every source system gets its own key:

```bash
sudo install -d -m 700 "$(dirname "${SSH_KEY}")"
sudo ssh-keygen -t ed25519 -N '' -C "${SCRIPT_NAME}@$(hostname -s)" -f "${SSH_KEY}"
```

The key gives access to the client as `CLIENT_USER`, and therefore root access there. If you want to be asked for a passphrase on every call, leave out `-N ''`.

Print the line for the client. It limits the key to the address of this system:

```bash
SOURCE_IP="$(ip -4 route get "${CLIENT_IP}" | grep -oP 'src \K\S+')"
echo "restrict,from=\"${SOURCE_IP}\" $(sudo cat "${SSH_KEY}.pub")"
```

If the address of this system changes (for example a laptop in LAN and VPN), list all addresses, separated by commas: `from="192.0.2.20,198.51.100.20"`.

## 5. Allow the key on the client

Run this **on the client** as `CLIENT_USER`. Add the line from step 4 at the end of the file:

```bash
vi ~/.ssh/authorized_keys
chmod 600 ~/.ssh/authorized_keys
```

Show the fingerprint of the client, it is needed in step 6:

```bash
ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub
```

## 6. Test

Back on the source system:

```bash
share-to-claude --help
mkdir -p ~/share-test
echo "hello" > ~/share-test/hello.txt
```

Share the directory. The first connection asks for the fingerprint, compare it with step 5 before you answer `yes`:

```bash
sudo share-to-claude ~/share-test
```

Expected:

```
Mounted on client (ro): /mnt/<source>/share-test
Shared (ro): /home/user/share-test
```

On the client, reading works and writing is refused:

```bash
cat /mnt/*/share-test/hello.txt
touch /mnt/*/share-test/new.txt
```

Stop the share. The list must be empty afterwards:

```bash
sudo share-to-claude --stop ~/share-test
sudo share-to-claude --list
rm -r ~/share-test
```

## Troubleshooting

| Exit code | Meaning | What to check |
|---|---|---|
| 1 | General error | Run with `sudo`? NFS server running? Does the directory exist? Already shared? |
| 2 | Wrong call | `share-to-claude --help`. Write access to a directory owned by root needs `--as <user>` |
| 3 | Config or key | File missing, permissions (config 660, key 600 and `root:root`), `CONFIG_VERSION` |
| 5 | Client could not mount | See below |
| 6 | Client could not unmount | A program on the client still uses the directory. Close it or use `--stop --force` |

- **`Permission denied (publickey)`:** the line in `authorized_keys` is missing or the address in `from=` is wrong.
- **SSH connection times out:** TCP 22 from the source to the client is blocked.
- **Mount fails after about 30 seconds:** TCP 2049 from the client to the source is blocked, by a firewall in between or on the source itself.
- **The source was rebooted while a directory was shared:** the share is gone, but the client may still have it mounted. Run `--stop` for this directory, then share it again.
