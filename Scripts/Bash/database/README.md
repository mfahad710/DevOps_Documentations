# Database Access Management

`db_access.sh` gives engineers time-bound access to the PostgreSQL databases and takes it away again: onboarding, extending, re-enabling, revoking and offboarding, all from one script.

It manages access on two layers in a single run:

| Layer | What it manages |
|---|---|
| **Server** | The user's Linux account on the **bastion** and on the **operator** server |
| **Database** | The user's PostgreSQL **login role**, plus membership in NOLOGIN **group roles** (e.g. `stg-readwrite`) or privileges on **specific tables** |

Access path for a user:

```
engineer ──ssh──▶ bastion (public subnet) ──ssh──▶ operator (private subnet) ──psql──▶ database
```

Only the operator can reach the databases.


## Contents

- [Features](#features)
- [Environments](#environments)
- [Prerequisites](#prerequisites)
- [First-time setup on a bastion](#first-time-setup-on-a-bastion)
- [Usage](#usage)
  - [Interactive menu](#interactive-menu)
  - [Commands](#commands)
  - [Options](#options)
  - [Examples](#examples)
- [How it works](#how-it-works)
  - [Grant](#grant)
  - [Per-table grants](#per-table-grants)
  - [Revoke](#revoke)
  - [Offboard](#offboard)
  - [Expiry and the sweep job](#expiry-and-the-sweep-job)
  - [Passwords](#passwords)
  - [Shared dev / stg / uat resources](#shared-dev--stg--uat-resources)
- [Files on the bastion](#files-on-the-bastion)
- [Configuration](#configuration)
- [Security design](#security-design)
- [Troubleshooting](#troubleshooting)
- [Things to know](#things-to-know)


## Features

- **One command per lifecycle step**: `grant`, `revoke`, `offboard`, `status`, `list`, `sweep`, `install-cron`.
- **Interactive menu**: run the script with no arguments; it lists the database's group roles (or the user's current access when revoking) and lets you pick by number.
- **Time-bound access**: `--for 30m|12h|7d|2w`, `--until "YYYY-MM-DD HH:MM"`, or `--no-expiry`. Maximum 90 days per grant.
- **Automatic expiry on three independent layers**: ledger + cron sweep, PostgreSQL `VALID UNTIL`, and Linux account expiry. Access ends on time even if one layer fails.
- **Two kinds of database access**: group roles (`-r`), or privileges on specific tables (`-t`, prod only).
- **Idempotent grant**: rerunning is safe. It creates what is missing, re-enables what is locked and extends what exists.
- **One generated password** shared by the bastion account, the operator account and the DB login; `--reset-password` sets a new one everywhere.
- **Clean offboarding**: revokes everything, drops the DB logins (owned objects are kept and reassigned to the master user), deletes the Linux accounts and home directories.
- **Kills open sessions** when access is removed (Linux processes and PostgreSQL backends).
- **Audit trail**: every grant, revoke and offboard is written to a history file and a log, under the name of the engineer who ran it.
- **Safety checks**: protected system accounts are never touched, you cannot modify yourself or the DB master user, and preprod/prod require typing the environment name to confirm.
- **Works on Amazon Linux and Ubuntu** bastions and operators.


## Prerequisites

### Every DevOps engineer who runs the script

On the **bastion**:
- your own account with `sudo` rights
- an SSH key in `~/.ssh` that can log in to the operator

On **every operator** you work with:
- an account with the **same username** as on the bastion
- your bastion key in that account's `~/.ssh/authorized_keys`
- **passwordless sudo** (`sudo -n`): the script sends commands over SSH and cannot answer a sudo prompt
- AWS credentials (instance role or profile) that can read the DB master secret

Check it from the bastion:

```bash
ssh <operator-ip> 'sudo -n true' && echo OK
```

### Tools

| Server | Required |
|---|---|
| Bastion | `ssh`, `ssh-keygen`, `python3`, `flock`, `useradd`/`usermod`/`userdel`, `cron` (`cronie` on Amazon Linux), `curl` (optional, to detect the bastion's public IP) |
| Operator | `aws` CLI, `jq`, `psql` (`postgresql-client` on Ubuntu) |

---

## First-time setup on a bastion

```bash
git clone <devops-repo> ~/devops
cd ~/devops/scripts/database/user-management
./db_access.sh install-cron
```

`install-cron` copies the script to `/usr/local/sbin/db-access` (root-owned) and creates `/etc/cron.d/db-access`, which runs the sweep every 15 minutes.

> **Rerun `install-cron` after every `git pull`.** The cron job runs the installed copy, not your clone. The script warns on every run when the two differ:
> `[WARN] The sweep cron job runs a different version (/usr/local/sbin/db-access). Refresh it: ... install-cron`

---

## Usage

Run the script **as your own user**, not as root and not after `sudo su`. It re-runs itself with `sudo` and uses `$SUDO_USER` to know who you are.

### Interactive menu

```bash
./db_access.sh
```

```
══ Database Access Management (non-prod-bastion) ══
  1) Grant access     (onboard, extend or re-enable)
  2) Revoke access
  3) Offboard user    (leaving the company)
  4) User status
  5) List active grants
Choose [1-5]:
```

- **Grant** lists the group roles that exist in the chosen database; pick by number or name (`1,3`). In prod you can choose specific tables instead. Duration accepts `12h`, `7d`, `2w`, an end time `YYYY-MM-DD HH:MM`, or `never`. For a new user it asks for their SSH public key. If the user already has an account, it asks whether to reset the password.
- **Revoke** lists what the user currently holds in that database, with the expiry of each item. Pick items by number, or `0` / Enter for ALL.

### Commands

| Command | What it does |
|---|---|
| `grant` | Gives a user time-bound access. Creates, re-enables or extends whatever is needed. |
| `revoke` | Removes roles or table privileges now. When nothing is left, the DB login is disabled and the Linux accounts are locked. |
| `offboard` | For someone leaving the company: removes all access in every env behind the operator, drops the DB logins and deletes the Linux accounts. |
| `status` | Shows the user's Linux state on bastion and operator, their DB login in each env, and their ledger entries. |
| `list` | Lists all active grants on this bastion, soonest expiry first. |
| `sweep` | Revokes expired grants. Run by cron; you normally don't run it by hand. |
| `install-cron` | Installs the root-owned copy and the cron job. Once per bastion, and after each `git pull`. |

### Options

| Option | Meaning |
|---|---|
| `-u, --user <name>` | Linux username, e.g. `fahad` (lowercase letters, digits, `_`, `-`; max 32 chars) |
| `-e, --env <env>` | `dev`, `stg`, `uat`, `preprod` or `prod` |
| `-r, --roles <list>` | Comma-separated NOLOGIN group roles. For `revoke`, `ALL` means every role and table privilege (the default when neither `-r` nor `-t` is given) |
| `-t, --tables <list>` | Comma-separated tables (`schema.table`; no schema means `public`). Per-table grants are allowed only in prod |
| `-p, --privileges <list>` | With `-t`: `readonly` (SELECT, default), `readwrite` (SELECT, INSERT, UPDATE, DELETE), or a list such as `SELECT,UPDATE` |
| `--for <duration>` | Access length: `30m`, `12h`, `7d`, `2w` |
| `--until "<date time>"` | Access end in server time: `"2026-12-05 18:00"` |
| `--no-expiry` | Never expires; lasts until `revoke` or `offboard` |
| `-k, --key <key or file>` | User's SSH public key, or a path to a `.pub` file. Required for a new user; for an existing user it is added as an extra key |
| `--reset-password` | Existing user: one new password on bastion, operator and all their DB logins behind the operator |
| `-y, --yes` | Skip confirmation (required when there is no terminal) |
| `-h, --help` | Show help |

The command must come first: `./db_access.sh grant -u fahad ...`.

### Examples

```bash
# New user, read-only on stg for 7 days
./db_access.sh grant -u fahad -e stg -r stg-readonly --for 7d -k fahad.pub

# Read-write until a fixed time
./db_access.sh grant -u fahad -e stg -r stg-readwrite --until "2026-12-05 18:00"

# Access with no expiry (until revoked)
./db_access.sh grant -u fahad -e dev -r dev-readonly --no-expiry

# Extend an existing grant and give the user a fresh password everywhere
./db_access.sh grant -u fahad -e stg -r stg-readonly --for 14d --reset-password

# Prod: read-only on two tables for 7 days
./db_access.sh grant -u fahad -e prod -t public.orders,public.customers -p readonly --for 7d

# Revoke everything in stg (ALL is the default)
./db_access.sh revoke -u fahad -e stg

# Revoke one role / one table
./db_access.sh revoke -u fahad -e stg -r stg-readwrite
./db_access.sh revoke -u fahad -e prod -t public.orders

# Check a user, list all grants
./db_access.sh status -u fahad -e stg
./db_access.sh list

# User leaves the company (dev, stg and uat in one go)
./db_access.sh offboard -u fahad -e stg
```

When credentials are created or reset, they are printed **once** at the end and are never written to a log:

```
Send to fahad over a secure channel (shown once, not logged):
  Server username : fahad  (bastion and operator)
  DB username     : stg-fahad  (stg_db)
  Password        : ••••••••••••••••••••
  Password set on : bastion, operator, stg-fahad
  Connect:
    ssh fahad@<bastion-public-ip>
    ssh fahad@10.20.175.93
    psql -h 10.20.170.205 -p 5432 -U stg-fahad -d stg_db
```


## How it works

### Grant

1. **Validates** the input: username, environment, roles or tables, duration (max 90 days), SSH key.
2. **Preflight**: checks you can SSH to the operator and run `sudo -n`.
3. **Database checks**: each role exists and is a grantable NOLOGIN group role. If not, it prints the valid roles. A user gets either group roles or table privileges in one database, never both.
4. **Linux checks**: the user's state on bastion and operator: `missing`, `disabled` (locked or expired) or `active`.
5. **Summary and confirmation**: shows what will be created, re-enabled or extended. Preprod and prod require typing the env name.
6. **Bastion**: creates the account (with the generated password and the user's SSH key) or unlocks it and sets its expiry. Makes sure the user has a hop key pair `~/.ssh/id_rsa` for reaching the operator.
7. **Operator**: creates the account with the bastion hop key authorized, or unlocks it, sets its expiry and adds the hop key.
8. **Database**: creates the login (`CREATE ROLE ... LOGIN PASSWORD ... VALID UNTIL ...`) or re-enables it and moves `VALID UNTIL`, then grants the roles.
9. **Records** the grant in the ledger and history, then prints the credentials once.

Running the same grant again is safe; it just extends the expiry.

### Per-table grants

Instead of a group role, a user can get privileges on specific tables (prod only, `TABLE_GRANT_ENVS`).

- The table must exist (table, view, materialized view, partitioned or foreign table), and the master user must be able to grant on it.
- Each table is set to **exactly** the requested privileges in one transaction: `REVOKE ALL`, `GRANT USAGE ON SCHEMA`, `GRANT <privs>`. When INSERT is granted, `USAGE, SELECT` on the table's own sequences (serial/identity columns) is added.
- Granting a table again replaces its privileges.
- Expiry, sweep, `list` and `status` work as for roles (ledger key `table:<schema>.<table>`).
- Revoking drops schema `USAGE` where the user has no table privileges left.

### Revoke

- Revokes the chosen roles / tables from the env's DB login.
- When the user has **no access left on that login**: `ALTER ROLE ... NOLOGIN` and open DB sessions are terminated.
- When the user has **no grants left on any env behind the operator**: both Linux accounts are locked and expired (`usermod -L -e 1`) and the user's processes are killed.
- Revoke only touches the env you name. With `-e stg`, `dev-fahad` and `uat-fahad` are not changed, and the Linux accounts stay active while dev/uat grants remain.
- The DB login is disabled, not dropped. A later grant re-enables it.

### Offboard

For every env behind the operator (e.g. `-e stg` covers dev, stg and uat):

1. Revokes ALL roles and table privileges, sets NOLOGIN and kills sessions on each login.
2. In every env's database, reassigns objects the logins own to the master user (data is kept) and drops their remaining privileges.
3. Drops the DB logins. If a drop fails, the login stays disabled, PostgreSQL's reason is shown and the command exits with an error.
4. Deletes the Linux user, home directory, crontab and group on the bastion and operator.
5. Clears the user's ledger rows.

You must type the username to confirm. Offboard cannot be undone.

> Repeat offboarding on the **other bastions** (non-prod, preprod, prod) where the person had access.
> If the person being offboarded is the one the sweep cron job runs as, another engineer must run `install-cron` afterwards.

### Expiry and the sweep job

Access ends through three independent layers:

| Layer | Mechanism | Effect |
|---|---|---|
| 1. Ledger + sweep | `/var/lib/db-access/grants.tsv`; cron runs `sweep` every 15 min | Revokes expired roles/tables, disables the login, locks Linux |
| 2. PostgreSQL | `VALID UNTIL` on the login = latest grant on that login | The password stops working on its own |
| 3. Linux | Account expiry = the day after the user's last grant behind that operator | SSH stops working on its own |

- A row whose revoke fails stays in the ledger, so the next sweep retries it.
- `--no-expiry` grants are stored with expiry `0`: the sweep skips them, PostgreSQL gets `VALID UNTIL 'infinity'` and Linux gets no expiry date. They end only through `revoke` or `offboard`.
- The sweep runs as the engineer who ran `install-cron`, because it needs their SSH key to reach the operator. History records it as `sweep:<engineer>`.
- If another run holds the lock, the sweep exits quietly and the next one retries.

### Passwords

- Generated with Python `secrets`: 20 letters and digits, at least one uppercase, one lowercase and one digit.
- A grant generates **one** password and sets it on every account it **creates**, so bastion, operator and DB login match.
- Existing accounts keep their password unless you pass `--reset-password` (or answer `y` in the menu). A reset sets the new password on the bastion, the operator and **all** the user's existing DB logins behind the operator.
- If a grant creates a new account for a user who already has others, the script warns that their passwords now differ and suggests `--reset-password`.
- The output always says where the password was set and where it was left unchanged.


## Files on the bastion

| Path | Contents |
|---|---|
| `/var/lib/db-access/grants.tsv` | Ledger of active grants: `user, env, role, expires_epoch, granted_at, granted_by` |
| `/var/lib/db-access/history.tsv` | Audit trail: `time, actor, action, user, env, roles, detail` |
| `/var/lib/db-access/lock` | Lock file so two runs don't change things at the same time |
| `/var/log/db-access/db-access.log` | Log of every run by every engineer (passwords are never logged) |
| `/usr/local/sbin/db-access` | Root-owned copy of the script that cron runs |
| `/etc/cron.d/db-access` | Cron job for the sweep |

These are root-only (`700` / `600`). Read them with `sudo`:

```bash
sudo cat /var/lib/db-access/grants.tsv
sudo grep fahad /var/lib/db-access/history.tsv
sudo tail -50 /var/log/db-access/db-access.log
```


## Configuration

All settings are at the top of the script. Nothing needs editing per server.

| Setting | Default | Meaning |
|---|---|---|
| `OPERATOR_HOST`, `DB_HOST`, `DB_PORT`, `DB_NAME`, `DB_SECRET_ID` | see [Environments](#environments) | Where each env lives |
| `DB_USER_FORMAT` | `'{env}-{user}'` | DB login name. `'{user}'` would give one login shared by all envs on a DB server |
| `PROTECTED_ENVS` | `preprod prod` | Confirmation requires typing the env name |
| `TABLE_GRANT_ENVS` | `prod` | Where `-t` per-table grants are allowed |
| `TABLE_PRIVS` | `SELECT INSERT UPDATE DELETE` | Privileges a per-table grant may give |
| `MAX_DURATION_DAYS` | `90` | Longest single grant |
| `PASSWORD_LENGTH` | `20` | Generated password length |
| `SWEEP_INTERVAL_MIN` | `15` | Sweep frequency (minutes) |
| `BASTION_HOST` | empty | Address shown in the "Connect" line. Empty = the bastion's public IP from EC2 instance metadata |
| `PROTECTED_USERS` | `root ubuntu ec2-user admin operator nobody sshd postgres rdsadmin` | Accounts the script never touches (the engineer running it is protected too) |

After changing a setting: commit, `git pull` on each bastion and rerun `install-cron`.


## Troubleshooting

| Message | Cause / fix |
|---|---|
| `Run this script as your own user ... not as root or 'sudo su'` | Exit the root shell and run `./db_access.sh` as yourself. |
| `Cannot SSH to <you>@<operator> with your ~/.ssh keys and passwordless sudo` | Check `ssh <operator-ip> 'sudo -n true'` as yourself on the bastion: account, key in `authorized_keys`, and NOPASSWD sudo on the operator. |
| `The sweep cron job is not installed on this bastion` | Run `./db_access.sh install-cron`. |
| `The sweep cron job runs a different version` | Run `./db_access.sh install-cron` (needed after each `git pull`). |
| `role '<x>' does not exist` / `is a LOGIN role` | Use one of the group roles listed in the error, or pick from the menu. |
| `'<user>' is a new user: pass their SSH public key with -k` | Add `-k <key or file.pub>`. |
| `'<user>' has per-table privileges` / `is a member of group role(s)` | One kind of access per database. Revoke the other kind first. |
| `ERROR: cannot read secret ...` | Your AWS credentials on the operator cannot read the master secret. |
| `Another db_access.sh run is in progress` | Wait and retry; another engineer (or the sweep) is running. |
| `could not drop DB login ...; it stays disabled (NOLOGIN)` | The login still owns objects or has privileges somewhere the script does not manage. Read PostgreSQL's reason in the output, clean up manually, then drop the role. |
| Sweep log shows `DB login '<x>' does not exist ..., nothing to revoke` | The login name it looked for is wrong (e.g. an outdated installed copy). Run `install-cron`, then `revoke -u <user> -e <env>` for affected users. |

To see exactly what happened for a user:

```bash
sudo grep '<user>' /var/log/db-access/db-access.log | tail -30
sudo grep '<user>' /var/lib/db-access/history.tsv
./db_access.sh status -u <user> -e <env>
```


## Things to know

- **Use the right bastion.** Run dev/stg/uat commands on the non-prod bastion, preprod on the preprod bastion and prod on the prod bastion. The script lists every env on every bastion, but each bastion's ledger and Linux accounts are separate.
- **Revoke is per env; offboard is per operator.** To remove all non-prod access without deleting the user, revoke dev, stg and uat one by one.
- **Disabled logins stay in the database** after `revoke` and the sweep (NOLOGIN, no roles). Only `offboard` drops them.
- **Every grant needs an expiry** (`--for`, `--until` or an explicit `--no-expiry`).
- **Times** for `--until` are in the bastion's local time (UTC on the EC2 servers).

