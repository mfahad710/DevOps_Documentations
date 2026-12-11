# Bastion & Operator Server User Management

## Purpose

Script that **creates or deletes a Linux user on two servers at once**: the **Bastion server** (the SSH jump host) and the **Operator server** (the internal server reached through the bastion).

Without it, an admin has to log in to each server, run `useradd`, set up `.ssh`, fix permissions, generate keys and copy them across by hand, then do the reverse when someone leaves. The script does all of that in one run, so both servers stay in step and every action is logged.

### Access model it sets up

```
 Engineer's laptop ──(own SSH key)──▶ Bastion ──(key generated on bastion)──▶ Operator
```

1. The engineer's **own public key** goes into their `authorized_keys` on the **bastion**, so they can log in to the bastion.
2. The script **generates a new RSA 4096 key pair** for the user on the bastion (`~/.ssh/id_rsa`, comment `username@bastion-hostname`).
3. The **public half of that bastion key** goes into the user's `authorized_keys` on the **operator server**, so the user can only reach the operator server **from the bastion**.
4. The same password is set on both servers (useful for `sudo` or console login, if granted later).


## Use Cases

| Scenario | Action | What happens |
|---|---|---|
| New engineer / contractor joins and needs access to the operator server | **Create** | Account, SSH access and bastion→operator key are set up on both servers in one step |
| Someone leaves the team, or a contract ends | **Delete** | Their processes are killed, crontab removed, account, home directory, group and sudoers file deleted on both servers |
| Access must be revoked urgently (compromised key, security incident) | **Delete** | Removes access from both servers in one run, so the operator server isn't missed |
| A user's key is lost or must be rotated | **Delete**, then **Create** | Recreates the account with a new public key and a new bastion key pair (note: the home directory is wiped) |
| A create failed halfway (user exists on bastion only) | **Delete** | Rolls back the partial account; the script tells you to do this |
| Audit / compliance | — | Every run writes a timestamped log file showing who was created/deleted, where and when |


## Prerequisites

### On the Bastion server (where the script runs)
- Run as **your own user with sudo rights** — **not** as root and **not** with `sudo ./...` (the script calls `sudo` itself and refuses to run as root).
- Tools: `ssh`, `ssh-keygen`, `useradd`, `chpasswd`, `userdel`, `groupdel`, `pkill`/`pgrep` (procps), `crontab`.
- A private key that can SSH into the operator server, readable by the user running the script.

### On the Operator server
- An admin account (`OPERATOR_SSH_USER`) that accepts the key above and has **passwordless sudo** (`sudo -n`).

### Configuration
Edit the **Config** section at the top of the script before first use:

| Variable | Meaning | Example |
|---|---|---|
| `OPERATOR_HOST` | IP or hostname of the operator server | `10.0.1.25` |
| `OPERATOR_SSH_USER` | Admin user to SSH into the operator server as | `ubuntu` |
| `OPERATOR_SSH_KEY` | Path to the private key for that SSH hop | `/home/ubuntu/.ssh/operator.pem` |
| `PROTECTED_USERS` | Accounts the script will never create or delete | `root ubuntu ec2-user admin operator nobody sshd` |
| `USER_KEY_NAME` | File name of the key pair generated for the user on the bastion | `id_rsa` |
| `LOG_DIR` (env var, optional) | Where log files are written. Default: script directory, falls back to `$HOME` if not writable | `LOG_DIR=/var/log/useradmin` |

The script stops with an error if any of the first three are still `CHANGE_ME`.

## Script
```bash
#!/bin/bash
#
# =============================================================================
# Create and Delete User From Bastion and Operator Server Script
# =============================================================================
#
# This script will be placed on the Bastion Server and will be used to create and delete users on the Bastion Server and the Operator Server.
#
#
# First script ask what to do create or delete user:
#    then it will ask for the username and password and public key that will be used in bastion server if creating a new user
#    in case of deleting a user it just ask username.
#
#
# This script will be run on the bastion server and it will run by already created user on the bastion server with sudo privileges.
#
#
# Create user Steps:
#    In bastion server:
#    1. Create user with username and password.
#    2. Add the public key of the user that was collected when asking username password and public key to the authorized_keys file of the user on the bastion server.
#    3. Change the permissions of the authorized_keys file to 600.
#    4. Change the ownership of the authorized_keys file to the user.
#    5. Change the permissions of the .ssh directory to 700.
#    6. Change the ownership of the .ssh directory to the user.
#    7. Generate the ssh key pair for the user on the bastion server. with -c option to add comment to the key pair. (username@hostname)
#
#   After the user is created on the bastion server, ssh into the operator server and perform the following steps to create the user on the operator server:
#    In operator server:
#    1. Create user with username and password.
#    2. copy the public key of the user to the authorized_keys file of the user on the operator server. that was copied from the bastion server.
#    3. Change the permissions of the authorized_keys file to 600.
#    4. Change the ownership of the authorized_keys file to the user.
#    5. Change the permissions of the .ssh directory to 700.
#    6. Change the ownership of the .ssh directory to the user.
#
#
#
# Delete user Steps:
#    In bastion server:
#    1. Check processes running by the user and kill them if any.
#    2. Check the crontab of the user and remove it if any.
#    3. Delete the user from the bastion server. with home directory by (userdel --remove username)
#    4. Delete the group of the user from the bastion server. with (groupdel username)
#    5. Cleanup leftover files (rm -f /etc/sudoers.d/username)
#
#   After the user is deleted from the bastion server, ssh into the operator server and perform the following steps to delete the user on the operator server:
#    In operator server:
#    1. Check processes running by the user and kill them if any.
#    2. Check the crontab of the user and remove it if any.
#    3. Delete the user from the operator server. with home directory by (userdel --remove username)
#    4. Delete the group of the user from the operator server. with (groupdel username)
#    5. Cleanup leftover files (rm -f /etc/sudoers.d/username)
#
# Usage:
#   ./user-create-delete.sh
#
#   Run as your own sudo user, NOT with sudo: the script calls sudo itself and
#   SSHes to the operator server with OPERATOR_SSH_KEY.
#
# Config (hard-coded in the Config section below):
#   OPERATOR_HOST      operator server IP / hostname
#   OPERATOR_SSH_USER  user to SSH in as; needs passwordless sudo (sudo -n)
#                      on the operator server
#   OPERATOR_SSH_KEY   private key for that SSH hop; must be readable by the
#                      user running the script
#   LOG_DIR            env var: where the log file is written
#                      (default: script directory)
#
# Requires: ssh, ssh-keygen, useradd, chpasswd, userdel, groupdel, pkill (procps)
# =============================================================================

set -euo pipefail

# ─── Colors (disabled when not writing to a terminal) ────────────────────────
if [[ -t 1 ]]; then
    RED='\033[0;31m'
    GREEN='\033[0;32m'
    YELLOW='\033[1;33m'
    CYAN='\033[0;36m'
    NC='\033[0m'
else
    RED='' GREEN='' YELLOW='' CYAN='' NC=''
fi

# ─── Logging ──────────────────────────────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOG_DIR="${LOG_DIR:-$SCRIPT_DIR}"
[[ -w "$LOG_DIR" ]] || LOG_DIR="$HOME"
LOG_FILE="${LOG_DIR}/user_create_delete_$(date +%Y%m%d_%H%M%S).log"

log()    { echo -e "${GREEN}[INFO]${NC}  $(date '+%Y-%m-%d %H:%M:%S') $*" | tee -a "$LOG_FILE"; }
warn()   { echo -e "${YELLOW}[WARN]${NC}  $(date '+%Y-%m-%d %H:%M:%S') $*" | tee -a "$LOG_FILE"; }
error()  { echo -e "${RED}[ERROR]${NC} $(date '+%Y-%m-%d %H:%M:%S') $*" | tee -a "$LOG_FILE" >&2; }
section(){ echo -e "\n${CYAN}════════════════════════════════════════${NC}" | tee -a "$LOG_FILE"
           echo -e "${CYAN}  $*${NC}" | tee -a "$LOG_FILE"
           echo -e "${CYAN}════════════════════════════════════════${NC}\n" | tee -a "$LOG_FILE"; }

# ─── Config ──────────────────────────────────────────────────────────────────
OPERATOR_HOST="CHANGE_ME"                          # e.g. 10.0.1.25
OPERATOR_SSH_USER="CHANGE_ME"                      # e.g. ubuntu
OPERATOR_SSH_KEY="CHANGE_ME"                       # e.g. /home/ubuntu/.ssh/operator.pem

# Accounts this script must never create over or delete
PROTECTED_USERS=(root ubuntu ec2-user admin operator nobody sshd)

# Key pair generated for the user on the bastion; its public half is what
# lets the user hop from the bastion to the operator server
USER_KEY_NAME="id_rsa"

SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=15 -o StrictHostKeyChecking=accept-new)

# ─── Runtime State ───────────────────────────────────────────────────────────
ACTION=""
USERNAME=""
PASSWORD=""
PUBKEY=""
BASTION_HOST="$(hostname)"

trap 'PASSWORD=""' EXIT

# ─── Account Functions ───────────────────────────────────────────────────────
# These run as root on either server: they are shipped as script text over
# stdin to "sudo bash -s" (locally or via SSH), so the password never appears
# in a process's command line.

create_account() {
    local user="$1" pass="$2" pubkey="$3"

    if id "$user" &>/dev/null; then
        echo "ERROR: user '$user' already exists"
        return 1
    fi

    useradd --create-home --user-group --shell /bin/bash "$user"
    printf '%s:%s\n' "$user" "$pass" | chpasswd
    echo "✔ Created user '$user' and set its password"

    local home
    home=$(getent passwd "$user" | cut -d: -f6)

    mkdir -p "$home/.ssh"
    printf '%s\n' "$pubkey" > "$home/.ssh/authorized_keys"
    chmod 600 "$home/.ssh/authorized_keys"
    chown "$user:$user" "$home/.ssh/authorized_keys"
    chmod 700 "$home/.ssh"
    chown "$user:$user" "$home/.ssh"
    echo "✔ Installed authorized_keys (600) and .ssh (700), owned by '$user'"
}

generate_keypair() {
    local user="$1" key_name="$2" comment="$3"
    local home
    home=$(getent passwd "$user" | cut -d: -f6)

    sudo -u "$user" ssh-keygen -q -t rsa -b 4096 -N "" -C "$comment" -f "$home/.ssh/$key_name"
    echo "✔ Generated SSH key pair $home/.ssh/$key_name ($comment)"
}

delete_account() {
    local user="$1"

    if id "$user" &>/dev/null; then
        if pgrep -u "$user" &>/dev/null; then
            echo "Killing processes owned by '$user': $(pgrep -u "$user" | paste -sd' ' -)"
            pkill -TERM -u "$user" || true
            local i
            for i in 1 2 3 4 5; do
                pgrep -u "$user" &>/dev/null || break
                sleep 1
            done
            pkill -KILL -u "$user" || true
            sleep 1
            echo "✔ Processes of '$user' terminated"
        else
            echo "No running processes for '$user'"
        fi

        if crontab -l -u "$user" &>/dev/null; then
            crontab -r -u "$user"
            echo "✔ Removed crontab of '$user'"
        else
            echo "No crontab for '$user'"
        fi

        userdel --remove "$user"
        echo "✔ Deleted user '$user' and its home directory"
    else
        echo "WARN: user '$user' does not exist, skipping process/crontab/user removal"
    fi

    # userdel normally removes the user's private group already
    if getent group "$user" &>/dev/null; then
        groupdel "$user"
        echo "✔ Deleted group '$user'"
    else
        echo "No group '$user' left to delete"
    fi

    rm -f "/etc/sudoers.d/$user"
    echo "✔ Cleaned up /etc/sudoers.d/$user"
}

# Builds a root script that defines the given function and calls it with args
build_script() {
    local func="$1"; shift
    printf 'set -euo pipefail\nexport PATH="$PATH:/usr/sbin:/sbin"\n'
    declare -f "$func"
    printf '%s' "$func"
    printf ' %q' "$@"
    printf '\n'
}

# Prefixes each output line with the server it came from and logs it
log_output() {
    local server="$1" line
    while IFS= read -r line; do
        log "[$server] $line"
    done
}

run_on_bastion() {
    build_script "$@" | sudo bash -s 2>&1 | log_output "bastion"
}

operator_ssh() {
    ssh "${SSH_OPTS[@]}" -i "$OPERATOR_SSH_KEY" -o IdentitiesOnly=yes \
        "${OPERATOR_SSH_USER}@${OPERATOR_HOST}" "$@"
}

run_on_operator() {
    build_script "$@" | operator_ssh 'sudo -n bash -s' 2>&1 | log_output "operator"
}

# ─── Input Handling ──────────────────────────────────────────────────────────
prompt_action() {
    section "Bastion / Operator User Management"
    echo "  1) Create user"
    echo "  2) Delete user"
    local choice
    read -rp "Choose an action [1-2]: " choice
    case "$choice" in
        1|create) ACTION="create" ;;
        2|delete) ACTION="delete" ;;
        *) error "Invalid choice: '$choice'"; exit 1 ;;
    esac
}

prompt_username() {
    read -rp "Username: " USERNAME

    if [[ ! "$USERNAME" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]; then
        error "Invalid username: '$USERNAME' (lowercase letters, digits, '_' and '-', max 32 chars)"
        exit 1
    fi

    local protected
    for protected in "${PROTECTED_USERS[@]}" "$USER" "$OPERATOR_SSH_USER"; do
        if [[ "$USERNAME" == "$protected" ]]; then
            error "Refusing to $ACTION protected account: $USERNAME"
            exit 1
        fi
    done
}

prompt_password() {
    local confirm_pass
    read -rsp "Password: " PASSWORD; echo
    read -rsp "Confirm password: " confirm_pass; echo

    if [[ -z "$PASSWORD" ]]; then
        error "Password cannot be empty"
        exit 1
    fi
    if [[ "$PASSWORD" != "$confirm_pass" ]]; then
        error "Passwords do not match"
        exit 1
    fi
}

prompt_pubkey() {
    local input
    read -rp "User's SSH public key (paste the key, or a path to the .pub file): " input

    if [[ -f "$input" ]]; then
        PUBKEY=$(head -n1 "$input")
    else
        PUBKEY="$input"
    fi

    local tmp
    tmp=$(mktemp)
    printf '%s\n' "$PUBKEY" > "$tmp"
    if ! ssh-keygen -l -f "$tmp" &>/dev/null; then
        rm -f "$tmp"
        error "Not a valid SSH public key"
        exit 1
    fi
    log "Public key fingerprint: $(ssh-keygen -l -f "$tmp")"
    rm -f "$tmp"
}

confirm() {
    section "Summary"
    log "Action          : $ACTION"
    log "Username        : $USERNAME"
    log "Bastion server  : $BASTION_HOST"
    log "Operator server : ${OPERATOR_SSH_USER}@${OPERATOR_HOST}"

    local answer
    if [[ "$ACTION" == "delete" ]]; then
        warn "This permanently deletes '$USERNAME' and its home directory on BOTH servers"
        read -rp "Type the username again to confirm: " answer
        [[ "$answer" == "$USERNAME" ]] || { error "Confirmation did not match. Aborting."; exit 1; }
    else
        read -rp "Proceed? (y/N): " answer
        [[ "$answer" =~ ^[Yy]$ ]] || { log "Aborted by user."; exit 0; }
    fi
}

# ─── Pre-flight Checks ────────────────────────────────────────────────────────
preflight_checks() {
    section "Pre-flight Checks"

    if [[ $EUID -eq 0 ]]; then
        error "Run this script as your own sudo user, not as root / with sudo"
        exit 1
    fi

    local var
    for var in OPERATOR_HOST OPERATOR_SSH_USER OPERATOR_SSH_KEY; do
        if [[ -z "${!var}" || "${!var}" == "CHANGE_ME" ]]; then
            error "$var is not set; edit the Config section of this script"
            exit 1
        fi
    done

    if [[ ! -r "$OPERATOR_SSH_KEY" ]]; then
        error "Operator SSH key not found or not readable: $OPERATOR_SSH_KEY"
        exit 1
    fi

    local tool
    for tool in ssh ssh-keygen; do
        command -v "$tool" &>/dev/null || { error "Required tool not found: $tool"; exit 1; }
    done

    sudo -v || { error "sudo privileges are required on the bastion server"; exit 1; }
    log "✔ sudo available on bastion"

    if ! operator_ssh 'sudo -n true' &>>"$LOG_FILE"; then
        error "Cannot SSH to ${OPERATOR_SSH_USER}@${OPERATOR_HOST} with passwordless sudo"
        exit 1
    fi
    log "✔ SSH + sudo available on operator server ($OPERATOR_HOST)"
}

# Create must not half-succeed because the user already exists on one side
check_user_absent() {
    if id "$USERNAME" &>/dev/null; then
        error "User '$USERNAME' already exists on the bastion server"
        exit 1
    fi
    if operator_ssh "id $(printf '%q' "$USERNAME")" &>/dev/null; then
        error "User '$USERNAME' already exists on the operator server"
        exit 1
    fi
    log "✔ '$USERNAME' does not exist on either server"
}

# ─── Actions ─────────────────────────────────────────────────────────────────
create_user() {
    section "Bastion: Create '$USERNAME'"
    run_on_bastion create_account "$USERNAME" "$PASSWORD" "$PUBKEY" \
        || { error "✘ Failed to create '$USERNAME' on the bastion server"; exit 1; }
    run_on_bastion generate_keypair "$USERNAME" "$USER_KEY_NAME" "${USERNAME}@${BASTION_HOST}" \
        || { error "✘ Failed to generate the key pair for '$USERNAME' on the bastion server"; exit 1; }

    local home bastion_pubkey
    home=$(getent passwd "$USERNAME" | cut -d: -f6)
    bastion_pubkey=$(sudo cat "$home/.ssh/${USER_KEY_NAME}.pub")

    section "Operator: Create '$USERNAME'"
    if ! run_on_operator create_account "$USERNAME" "$PASSWORD" "$bastion_pubkey"; then
        error "✘ Failed to create '$USERNAME' on the operator server"
        error "  '$USERNAME' exists on the bastion only; rerun with 'delete' to roll back"
        exit 1
    fi

    section "Done"
    log "✔ '$USERNAME' created on bastion and operator server"
    log "  ${USERNAME} can now: ssh ${USERNAME}@${BASTION_HOST}, then ssh ${USERNAME}@${OPERATOR_HOST}"
}

delete_user() {
    local failed=false

    section "Bastion: Delete '$USERNAME'"
    run_on_bastion delete_account "$USERNAME" \
        || { error "✘ Failed to delete '$USERNAME' on the bastion server"; failed=true; }

    section "Operator: Delete '$USERNAME'"
    run_on_operator delete_account "$USERNAME" \
        || { error "✘ Failed to delete '$USERNAME' on the operator server"; failed=true; }

    section "Done"
    if [[ "$failed" == true ]]; then
        error "Deletion finished with errors, see $LOG_FILE"
        exit 1
    fi
    log "✔ '$USERNAME' deleted from bastion and operator server"
}

# ─── Main ────────────────────────────────────────────────────────────────────
main() {
    prompt_action
    prompt_username
    if [[ "$ACTION" == "create" ]]; then
        prompt_password
        prompt_pubkey
    fi

    preflight_checks
    [[ "$ACTION" == "create" ]] && check_user_absent
    confirm

    case "$ACTION" in
        create) create_user ;;
        delete) delete_user ;;
    esac

    log "Log file: $LOG_FILE"
}

main "$@"
```
### Usage

```bash
chmod +x user_create_delete.sh
./user_create_delete.sh

# or, with a custom log location:
LOG_DIR=/var/log/useradmin ./user_create_delete.sh
```

The script is fully interactive.

#### Creating a user

```
  1) Create user
  2) Delete user
Choose an action [1-2]: 1
Username: jdoe
Password:                      (hidden)
Confirm password:              (hidden)
User's SSH public key (paste the key, or a path to the .pub file): /tmp/jdoe.pub
...pre-flight checks...
Proceed? (y/N): y
```

At the end it prints how the user connects:

```
jdoe can now: ssh jdoe@<bastion>, then ssh jdoe@<operator-host>
```

#### Deleting a user

```
Choose an action [1-2]: 2
Username: jdoe
...pre-flight checks...
[WARN] This permanently deletes 'jdoe' and its home directory on BOTH servers
Type the username again to confirm: jdoe
```

Deletion asks you to **type the username again**, as a guard against accidental deletes.


## What the Script Does, Step by Step

### 1. Input & validation
- **Username** must match `^[a-z_][a-z0-9_-]{0,31}$` (standard Linux username rules).
- Refuses any name in `PROTECTED_USERS`, the user running the script (`$USER`), or `OPERATOR_SSH_USER` — you cannot lock yourself out.
- **Password** (create only): entered twice, hidden, must not be empty, must match.
- **Public key** (create only): pasted directly or given as a path to a `.pub` file; validated with `ssh-keygen -l` and its fingerprint is logged.

### 2. Pre-flight checks
- Not running as root.
- Config values are set and the operator SSH key is readable.
- `ssh` and `ssh-keygen` are installed.
- `sudo` works on the bastion.
- SSH to the operator server works **and** passwordless sudo works there.
- **Create only:** the user must not already exist on **either** server, so a create never half-succeeds because of an existing account.

### 3a. Create flow

**On the Bastion:**
1. `useradd --create-home --user-group --shell /bin/bash <user>`
2. Set password via `chpasswd`
3. Write the user's public key to `~/.ssh/authorized_keys`
4. `authorized_keys` → mode `600`, owned by the user
5. `~/.ssh` → mode `700`, owned by the user
6. Generate RSA 4096 key pair as the user (`ssh-keygen -C "<user>@<bastion-hostname>"`, no passphrase)

**On the Operator server (via SSH):**
1. Create user with the same password
2. Put the **bastion-generated public key** in `~/.ssh/authorized_keys`
3. Same permissions/ownership as above (`600` / `700`)

### 3b. Delete flow (same steps on both servers)
1. Kill the user's processes — `SIGTERM`, wait up to 5 seconds, then `SIGKILL`
2. Remove the user's crontab, if any
3. `userdel --remove <user>` (deletes home directory and mail spool)
4. `groupdel <user>` if the group still exists
5. `rm -f /etc/sudoers.d/<user>`

If the user doesn't exist on a server, that server's steps are skipped with a warning; the group and sudoers cleanup still runs. The script **continues to the operator server even if the bastion delete fails**, and exits with an error at the end if either side failed.


## Logging

Every run creates a log file:
```
<LOG_DIR>/user_create_delete_YYYYMMDD_HHMMSS.log
```

Each line is timestamped and tagged with the server it came from (`[bastion]` / `[operator]`). Colours are used in a terminal and switched off when output is redirected. The password is never logged.


## Limitations & Notes

- Supports exactly **one bastion and one operator server** (`OPERATOR_HOST` is a single value).
- Does **not** grant sudo to new users; it only *removes* `/etc/sudoers.d/<user>` on delete.
- The bastion-generated private key has **no passphrase** — protect the bastion accordingly.
- Deletion is permanent: home directories are removed on both servers. Back up anything needed first.
- The header's usage line says `./user-create-delete.sh`; the actual file name is `user_create_delete.sh`.
