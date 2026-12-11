#!/bin/bash
#
# =============================================================================
# Database Access Management - onboarding / offboarding in one script
# =============================================================================
#
# One script for the whole access lifecycle, on both layers:
#   Server layer   - Linux accounts on the bastion and operator servers
#   Database layer - PostgreSQL login role + membership in NOLOGIN group roles
#
# It replaces the manual steps of the "Database User Access Management" SOP
# and combines user_create_delete.sh, db_user_access_revoke.sh and
# pg_user_enable_disable.sh.
#
# Commands:
#   grant         Give a user time-bound access to a database. Safe to rerun:
#                 creates whatever is missing, re-enables whatever is locked,
#                 extends whatever already exists.
#   revoke        Take roles away now. When the user has no access left, the
#                 DB login is disabled, open sessions are killed and both
#                 Linux accounts are locked.
#   offboard      User leaves the company: revoke every role in every
#                 environment behind the env's operator, DROP the DB logins
#                 (objects they own go to the master user), delete the
#                 Linux account on bastion and operator.
#   status        Show a user's state on bastion, operator and each database.
#   list          Show all active grants and when they expire.
#   sweep         Revoke grants whose time is up (run by cron).
#   install-cron  Install the sweep cron job (see "Sweep job" below).
#
# Who connects to the operator:
#   The operator for each environment is hard-coded in OPERATOR_HOST below,
#   so nothing needs editing. The script SSHes to it as YOU (the user who
#   ran it, via $SUDO_USER) with the keys in YOUR ~/.ssh folder (and your
#   ~/.ssh/config, if you need a specific key). So every DevOps engineer
#   needs, on each operator they work on:
#     - an account with the same username as on the bastion
#     - their bastion ~/.ssh key in its authorized_keys
#     - passwordless sudo (sudo -n)
#   dev, stg and uat share one operator, so they also share Linux accounts.
#
# Sweep job:
#   'install-cron' copies this script to /usr/local/sbin/db-access (root
#   owned) and adds /etc/cron.d/db-access, which runs the sweep as the
#   engineer who installed it (it needs their SSH key to reach the
#   operator). Rerun install-cron after a 'git pull', or when that engineer
#   leaves the company, so the job runs as someone else.
#   Ledger, history and logs are shared by every engineer on the bastion
#   (/var/lib/db-access, /var/log/db-access); each action is recorded under
#   the username of the engineer who ran it.
#
# How expiry works - three independent layers, so access ends on time even
# if one of them fails:
#   1. Every grant is recorded in a ledger ($STATE_DIR/grants.tsv). The sweep
#      cron job revokes expired grants and locks the accounts.
#   2. PostgreSQL: the login role gets VALID UNTIL <expiry>, so the password
#      stops working on its own.
#   3. Linux: both accounts get an expiry date (the day after the user's last
#      grant ends), so SSH stops working on its own.
#
# Usage:
#   ./db_access.sh                                  interactive menu
#   ./db_access.sh grant    -u <user> -e <env> -r <role[,role]> --for <30m|12h|7d|2w>
#   ./db_access.sh grant    -u <user> -e <env> -r <role[,role]> --until "YYYY-MM-DD HH:MM"
#   ./db_access.sh grant    -u <user> -e <env> -r <role[,role]> --no-expiry
#   ./db_access.sh grant    -u <user> -e prod  -t <schema.table[,...]> [-p readonly|readwrite|SELECT,UPDATE] --for 7d
#   ./db_access.sh revoke   -u <user> -e <env> [-r <role[,role]|ALL>] [-t <schema.table[,...]>]
#   ./db_access.sh offboard -u <user> -e <env>
#   ./db_access.sh status   -u <user> -e <env>
#   ./db_access.sh list
#   ./db_access.sh sweep
#   ./db_access.sh install-cron
#
# Options:
#   -u, --user <name>       Linux username, e.g. ali. The DB login is built
#                           from it per env (DB_USER_FORMAT): dev-ali, stg-ali
#   -e, --env <env>         dev | stg | uat | preprod | prod
#   -r, --roles <list>      comma-separated NOLOGIN group roles
#                           (revoke: ALL = every role and table privilege,
#                           the default when neither -r nor -t is given)
#   -t, --tables <list>     comma-separated tables (schema.table; no schema =
#                           public) for a per-table grant instead of roles.
#                           Only in TABLE_GRANT_ENVS. A user gets either group
#                           roles or table privileges on a database, not both.
#   -p, --privileges <list> with -t: readonly (SELECT, the default), readwrite
#                           (SELECT,INSERT,UPDATE,DELETE) or a list such as
#                           SELECT,UPDATE. Re-granting a table replaces them.
#   --for <duration>        access length: 30m, 12h, 7d, 2w
#   --until <date time>     access end, server time: "2026-12-05 18:00"
#   --no-expiry             access never expires (no sweep, no DB VALID UNTIL,
#                           no Linux expiry date); it lasts until revoked
#   -k, --key <key|file>    user's SSH public key (needed only for a new user;
#                           for an existing user it is added as an extra key)
#   --reset-password        existing user: set one new password on the DB login
#                           and both Linux accounts (bastion + operator)
#   -y, --yes               skip the confirmation prompt
#   -h, --help              show this help
#
# Run it as your own user (with sudo rights), not as root: it re-runs itself
# with sudo and remembers who you are.
#
# Requires:
#   bastion  : ssh, ssh-keygen, python3, flock, useradd/usermod/userdel
#   operator : aws cli (with access to the DB master secrets), jq, psql;
#              your account there needs passwordless sudo (sudo -n)
# =============================================================================

set -euo pipefail

# ─── Config ──────────────────────────────────────────────────────────────────
# Operator server per environment (the only host that can reach the DB)
declare -A OPERATOR_HOST=(
    [dev]="<dev-operator-host-ip>"
    [stg]="<stg-operator-host-ip>"
    [uat]="<uat-operator-host-ip>"
    [preprod]="<preprod-operator-host-ip>"
    [prod]="<prod-operator-host-ip>"
)

declare -A DB_HOST=(
    [dev]="<dev-db-host>"
    [stg]="<stg-db-host>"
    [uat]="<uat-db-host>"
    [preprod]="<preprod-db-host>"
    [prod]="<prod-db-host>"
)
declare -A DB_PORT=(
    [dev]="5432"
    [stg]="5432"
    [uat]="5432"
    [preprod]="5432"
    [prod]="5432"
)
declare -A DB_NAME=(
    [dev]="dev_db"
    [stg]="stg_db"
    [uat]="uat_db"
    [preprod]="preprod_db"
    [prod]="prod_db"
)
# Secrets hold the master credentials under the keys "username" and "password"
declare -A DB_SECRET_ID=(
    [dev]="postgres/dev/master"
    [stg]="postgres/stg/master"
    [uat]="postgres/uat/master"
    [preprod]="postgres/preprod/master"
    [prod]="postgres/prod/master"
)

# DB login name built from the Linux username and the environment:
#   '{env}-{user}' = dev-ali, stg-ali (one login per environment)
#   '{user}'       = ali (one login shared by all envs on the same DB server)
# The Linux accounts on bastion and operator are always just the username.
DB_USER_FORMAT='{env}-{user}'

# Environments that need the env name typed to confirm
PROTECTED_ENVS=(preprod prod)

# Environments where per-table grants (-t) are allowed, and the privileges
# such a grant may give
TABLE_GRANT_ENVS=(prod)
TABLE_PRIVS=(SELECT INSERT UPDATE DELETE)

# Longest access a single grant may give
MAX_DURATION_DAYS=90

# Address users SSH to, shown in the "Connect" instructions. Empty = this
# bastion's public IP from the EC2 instance metadata service.
BASTION_HOST=""
IMDS_URL="http://169.254.169.254"

# Generated passwords: this many letters and digits, no special characters.
# One password per run, shared by the Linux accounts and the DB login.
PASSWORD_LENGTH=20

# How often cron runs the sweep (minutes)
SWEEP_INTERVAL_MIN=15

STATE_DIR="/var/lib/db-access"
LOG_DIR="/var/log/db-access"

# Root-owned copy of this script and the cron job that runs the sweep
INSTALL_PATH="/usr/local/sbin/db-access"
CRON_FILE="/etc/cron.d/db-access"

# Accounts this script never touches
PROTECTED_USERS=(root ubuntu ec2-user admin operator nobody sshd postgres rdsadmin)

SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=15 -o StrictHostKeyChecking=accept-new)

# ─── Runtime State ───────────────────────────────────────────────────────────
SCRIPT_PATH="$(readlink -f "${BASH_SOURCE[0]}")"
LEDGER=""
HISTORY=""
LOG_FILE="/dev/null"
ACTOR="${SUDO_USER:-root}"
OPERATOR_SSH_USER="${SUDO_USER:-}"   # you: SSH to the operator as yourself
OP_HOST=""                           # operator of the env being worked on

CMD=""
USERNAME=""
ENV=""
ROLES=""
TABLES=""                            # schema.table list; ledger key is table:schema.table
PRIVS=""
DURATION=""
UNTIL=""
UNTIL_EPOCH=0                        # 0 = never expires (also in the ledger)
NO_EXPIRY=false
PUBKEY_IN=""
PUBKEY=""
RESET_PW=false
ASSUME_YES=false
INTERACTIVE=false
REMOTE_OUT=""

# ─── Colors / Logging ────────────────────────────────────────────────────────
if [[ -t 1 ]]; then
    RED='\033[0;31m' GREEN='\033[0;32m' YELLOW='\033[1;33m' CYAN='\033[0;36m' BOLD='\033[1m' NC='\033[0m'
else
    RED='' GREEN='' YELLOW='' CYAN='' BOLD='' NC=''
fi

_log()   { printf '%s %-5s [%s] %s\n' "$(date '+%F %T')" "$1" "$ACTOR" "$2" >>"$LOG_FILE"; }
log()    { echo -e "${GREEN}[INFO]${NC}  $*";  _log INFO "$*"; }
warn()   { echo -e "${YELLOW}[WARN]${NC}  $*"; _log WARN "$*"; }
error()  { echo -e "${RED}[ERROR]${NC} $*" >&2; _log ERROR "$*"; }
die()    { error "$*"; exit 1; }
section(){ echo -e "\n${CYAN}══ $* ══${NC}"; _log INFO "== $* =="; }

# =============================================================================
# Functions shipped to a server and run there as root (bastion locally,
# operator over SSH). They are sent as script text on stdin to "bash -s", so
# passwords never show up in a process's command line. Lines of the form
# @@KEY=value@@ are machine-readable results for the caller.
# =============================================================================

lx_state() {
    local user="$1" pw exp exp_txt="never" today
    if ! id "$user" &>/dev/null; then
        echo "Linux user '$user' does not exist"
        echo "@@STATE=missing@@"
        return 0
    fi
    pw=$(getent shadow "$user" | cut -d: -f2)
    exp=$(getent shadow "$user" | cut -d: -f8)
    today=$(( $(date +%s) / 86400 ))
    [[ -n "$exp" ]] && exp_txt=$(date -u -d "@$(( exp * 86400 ))" +%F)

    if [[ -n "$exp" && "$today" -ge "$exp" ]]; then
        echo "Linux user '$user' exists but is EXPIRED (expiry $exp_txt)"
        echo "@@STATE=disabled@@"
    elif [[ "$pw" == '!'* ]]; then   # locked (usermod -L prefixes the hash with '!')
        echo "Linux user '$user' exists but is LOCKED (expiry $exp_txt)"
        echo "@@STATE=disabled@@"
    else
        echo "Linux user '$user' exists and is active (expiry $exp_txt)"
        echo "@@STATE=active@@"
    fi
}

# Sets the account expiry (YYYY-MM-DD, or empty = none) unless it already is
lx_set_expiry() {
    local user="$1" expire="$2" cur want=""
    cur=$(getent shadow "$user" | cut -d: -f8)
    [[ -z "$expire" ]] || want=$(( $(date -u -d "$expire" +%s) / 86400 ))
    [[ "$cur" == "$want" ]] || usermod -e "$expire" "$user"
}

lx_set_password() {
    local user="$1" pass="$2"
    printf '%s:%s\n' "$user" "$pass" | chpasswd
    echo "✔ Password set for '$user'"
}

# expire: YYYY-MM-DD, or empty for no expiry date
lx_create() {
    local user="$1" pass="$2" pubkey="$3" expire="$4" home
    if id "$user" &>/dev/null; then
        echo "ERROR: Linux user '$user' already exists"
        return 1
    fi
    useradd --create-home --user-group --shell /bin/bash "$user"
    lx_set_expiry "$user" "$expire"   # empty = no expiry (overrides any EXPIRE default)
    printf '%s:%s\n' "$user" "$pass" | chpasswd
    home=$(getent passwd "$user" | cut -d: -f6)
    install -d -m 700 -o "$user" -g "$(id -gn "$user")" "$home/.ssh"
    printf '%s\n' "$pubkey" > "$home/.ssh/authorized_keys"
    chmod 600 "$home/.ssh/authorized_keys"
    chown "$user:$(id -gn "$user")" "$home/.ssh/authorized_keys"
    echo "✔ Created Linux user '$user' (account expires ${expire:-never}), authorized_keys installed"
}

# expire: YYYY-MM-DD, or empty to remove the expiry date
lx_enable() {
    local user="$1" expire="$2"
    # Locked = password hash starts with '!'. Read from /etc/shadow, not
    # 'passwd -S', which prints L on Ubuntu but LK on Amazon Linux / RHEL
    if [[ "$(getent shadow "$user" | cut -d: -f2)" == '!'* ]]; then
        usermod -U "$user"
        echo "✔ Unlocked '$user'"
    fi
    lx_set_expiry "$user" "$expire"
    echo "✔ '$user' is active, account expiry set to ${expire:-never}"
}

lx_add_key() {
    local user="$1" pubkey="$2" home ak grp
    home=$(getent passwd "$user" | cut -d: -f6)
    grp=$(id -gn "$user")
    ak="$home/.ssh/authorized_keys"
    install -d -m 700 -o "$user" -g "$grp" "$home/.ssh"
    touch "$ak"
    if grep -qxF -- "$pubkey" "$ak"; then
        echo "SSH key already authorized for '$user'"
    else
        printf '%s\n' "$pubkey" >> "$ak"
        echo "✔ SSH key added to authorized_keys of '$user'"
    fi
    chmod 600 "$ak"
    chown "$user:$grp" "$ak"
}

# Key pair the user hops from the bastion to the operator with
lx_keypair() {
    local user="$1" comment="$2" home key
    home=$(getent passwd "$user" | cut -d: -f6)
    key="$home/.ssh/id_rsa"
    if [[ ! -f "$key" ]]; then
        install -d -m 700 -o "$user" -g "$(id -gn "$user")" "$home/.ssh"
        sudo -u "$user" ssh-keygen -q -t rsa -b 4096 -N "" -C "$comment" -f "$key"
        echo "✔ Generated hop key pair $key ($comment)"
    fi
    echo "@@PUBKEY=$(cat "$key.pub")@@"
}

lx_lock() {
    local user="$1"
    if ! id "$user" &>/dev/null; then
        echo "WARN: Linux user '$user' does not exist, nothing to lock"
        return 0
    fi
    usermod -L -e 1 "$user"
    echo "✔ Locked and expired Linux user '$user'"
    if pgrep -u "$user" &>/dev/null; then
        pkill -KILL -u "$user" || true
        echo "✔ Terminated running sessions of '$user'"
    fi
}

lx_delete() {
    local user="$1" i
    if id "$user" &>/dev/null; then
        if pgrep -u "$user" &>/dev/null; then
            pkill -TERM -u "$user" || true
            for i in 1 2 3 4 5; do
                pgrep -u "$user" &>/dev/null || break
                sleep 1
            done
            pkill -KILL -u "$user" || true
            sleep 1
            echo "✔ Terminated processes of '$user'"
        fi
        if crontab -l -u "$user" &>/dev/null; then
            crontab -r -u "$user"
            echo "✔ Removed crontab of '$user'"
        fi
        userdel --remove "$user" 2>&1 | grep -v 'mail spool' || true
        id "$user" &>/dev/null && { echo "ERROR: userdel failed for '$user'"; return 1; }
        echo "✔ Deleted Linux user '$user' and its home directory"
    else
        echo "Linux user '$user' does not exist, skipping"
    fi
    if getent group "$user" &>/dev/null; then
        groupdel "$user"
        echo "✔ Deleted group '$user'"
    fi
    rm -f "/etc/sudoers.d/$user"
}

# ─── Database functions (run on the operator as OPERATOR_SSH_USER) ───────────
# DBH / DBP / DBN / DBS (host, port, db name, secret id) are set by the
# script header. Values go to psql through \set on stdin, never argv.

db_init() {
    local t js
    for t in aws jq psql; do
        command -v "$t" &>/dev/null || { echo "ERROR: '$t' is not installed on the operator server"; return 1; }
    done
    js=$(aws secretsmanager get-secret-value --secret-id "$DBS" --query SecretString --output text) \
        || { echo "ERROR: cannot read secret $DBS"; return 1; }
    DBU=$(jq -r '.username // empty' <<<"$js")
    DBPW=$(jq -r '.password // empty' <<<"$js")
    [[ -n "$DBU" && -n "$DBPW" ]] || { echo "ERROR: secret $DBS has no username/password keys"; return 1; }
    psql_q -c 'SELECT 1' >/dev/null || { echo "ERROR: cannot connect to $DBH:$DBP/$DBN"; return 1; }
}

psql_q() {
    PGPASSWORD="$DBPW" PGCONNECT_TIMEOUT=30 psql -h "$DBH" -p "$DBP" -U "$DBU" -d "$DBN" \
        -X -q -t -A -v ON_ERROR_STOP=1 "$@"
}

# name value [name value ...] -> psql \set lines (values are pre-validated)
sql_vars() {
    while (( $# >= 2 )); do
        printf '\\set %s '\''%s'\''\n' "$1" "$2"
        shift 2
    done
}

db_roles_of() {
    { sql_vars u "$1"
      echo "SELECT r.rolname FROM pg_auth_members am JOIN pg_roles r ON r.oid = am.roleid JOIN pg_roles mem ON mem.oid = am.member WHERE mem.rolname = :'u' ORDER BY 1;"
    } | psql_q
}

db_role_login() {
    { sql_vars u "$1"; echo "SELECT rolcanlogin FROM pg_roles WHERE rolname = :'u';"; } | psql_q
}

# Tables (relkind r/v/m/p/f) the user holds privileges on in this database,
# one "schema.table|PRIV,PRIV" line each. Names are quoted where needed;
# with "raw" they are plain schema.table, as -t takes them.
db_tables_of() {
    local col="format('%I.%I', n.nspname, c.relname)"
    [[ "${2:-}" != raw ]] || col="n.nspname || '.' || c.relname"
    { sql_vars u "$1"; cat <<SQL
SELECT $col, string_agg(DISTINCT a.privilege_type, ',')
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
CROSS JOIN LATERAL aclexplode(c.relacl) a
WHERE a.grantee = (SELECT oid FROM pg_roles WHERE rolname = :'u')
  AND c.relkind IN ('r', 'v', 'm', 'p', 'f')
GROUP BY n.nspname, c.relname
ORDER BY 1;
SQL
    } | psql_q
}

# "schema.table|SELECT,UPDATE" lines -> "schema.table(SELECT,UPDATE) ..."
db_tables_text() { db_tables_of "$1" | sed 's/|\(.*\)/(\1)/' | paste -sd' ' -; }

# grant|revoke -> SQL (run with \gexec) for the sequences owned by table :s.:n
# (serial / identity columns), which INSERT needs
db_seq_sql() {
    local stmt='REVOKE ALL ON SEQUENCE %s FROM %I'
    [[ "$1" == grant ]] && stmt='GRANT USAGE, SELECT ON SEQUENCE %s TO %I'
    cat <<SQL
SELECT format('$stmt', d.objid::regclass, :'u')
FROM pg_depend d
JOIN pg_class s ON s.oid = d.objid AND s.relkind = 'S'
WHERE d.classid = 'pg_class'::regclass AND d.refclassid = 'pg_class'::regclass
  AND d.refobjid = format('%I.%I', :'s', :'n')::regclass
  AND d.deptype IN ('a', 'i') \gexec
SQL
}

# Creates the login, or re-enables it and moves VALID UNTIL
# (until: timestamp or 'infinity'; reset 1 = set the new password verifier)
db_ensure_login() {
    local user="$1" until="$2" verifier="$3" reset="$4"
    if [[ -z "$(db_role_login "$user")" ]]; then
        { sql_vars u "$user" pw "$verifier" t "$until"
          echo "CREATE ROLE :\"u\" LOGIN PASSWORD :'pw' VALID UNTIL :'t';"
          echo "COMMENT ON ROLE :\"u\" IS 'db-access login';"; } | psql_q
        echo "✔ Created DB login '$user' (valid until $until)"
        echo "@@PASSWORD_SET@@"
    else
        { sql_vars u "$user" t "$until"
          echo "ALTER ROLE :\"u\" LOGIN VALID UNTIL :'t';"; } | psql_q
        echo "✔ DB login '$user' exists: LOGIN enabled, valid until $until"
        if [[ "$reset" == 1 ]]; then
            { sql_vars u "$user" pw "$verifier"
              echo "ALTER ROLE :\"u\" PASSWORD :'pw';"; } | psql_q
            echo "✔ Password reset for '$user'"
            echo "@@PASSWORD_SET@@"
        fi
    fi
}

# @@LOGIN=exists@@ or @@LOGIN=missing@@: whether the DB login role exists
db_login_marker() {
    if [[ -n "$(db_role_login "$1")" ]]; then echo "@@LOGIN=exists@@"; else echo "@@LOGIN=missing@@"; fi
}

# user privs tables... : tables exist, the master user can grant on them,
# and the user is not a member of any group role
db_check_tables() {
    local user="$1" privs="$2" t info bad=0 roles
    shift 2
    db_init
    db_login_marker "$user"
    for t in "$@"; do
        info=$({ sql_vars s "${t%%.*}" n "${t#*.}" p "$privs"; cat <<'SQL'
SELECT c.relkind,
       (SELECT rolsuper FROM pg_roles WHERE rolname = current_user)
       OR pg_has_role(current_user, c.relowner, 'USAGE')
       OR (SELECT bool_and(has_table_privilege(c.oid, p || ' WITH GRANT OPTION'))
           FROM unnest(string_to_array(:'p', ',')) p)
FROM pg_class c JOIN pg_namespace ns ON ns.oid = c.relnamespace
WHERE ns.nspname = :'s' AND c.relname = :'n';
SQL
        } | psql_q)
        if [[ -z "$info" ]]; then
            echo "ERROR: table '$t' does not exist in $DBN"; bad=1
        elif [[ "${info%%|*}" != [rvmpf] ]]; then
            echo "ERROR: '$t' is not a table or view"; bad=1
        elif [[ "${info#*|}" != t ]]; then
            echo "ERROR: master user '$DBU' cannot grant on '$t' (not its owner or a member of the owner role)"; bad=1
        else
            echo "✔ Table '$t' exists in $DBN"
        fi
    done
    roles=$(db_roles_of "$user" | paste -sd, -)
    if [[ -n "$roles" ]]; then
        echo "ERROR: '$user' is a member of group role(s) $roles. A user gets either group roles or table privileges; revoke the roles first (revoke -r ALL)"
        bad=1
    fi
    return "$bad"
}

# What the user holds in this database, for the revoke menu:
# @@ROLE=<role>@@ and @@TABLE=<schema>.<table>|PRIV,PRIV@@ lines
db_user_access() {
    db_init
    db_roles_of "$1" | sed 's/^/@@ROLE=/; s/$/@@/'
    db_tables_of "$1" raw | sed 's/^/@@TABLE=/; s/$/@@/'
}

# Grantable NOLOGIN group roles, one @@ROLE=<name>@@ line each
db_list_groups() {
    db_init
    psql_q -c "SELECT r.rolname FROM pg_roles r WHERE $(db_group_sql) ORDER BY 1" \
        | sed 's/^/@@ROLE=/; s/$/@@/'
}

# SQL condition (on pg_roles r) for a grantable group role: NOLOGIN, not
# built in, and not a user login that is only disabled (offboarded or
# revoked logins stay as NOLOGIN roles). Logins made by this script always
# have VALID UNTIL (a date or infinity) and, since this check was added, the
# comment 'db-access login'; group roles have neither.
db_group_sql() {
    echo "NOT r.rolcanlogin AND r.rolname !~ '^(pg_|rds)' AND r.rolvaliduntil IS NULL" \
         "AND COALESCE(shobj_description(r.oid, 'pg_authid'), '') <> 'db-access login'"
}

# user roles... : roles exist and are NOLOGIN groups, and the user holds no
# per-table privileges in this database
db_check_groups() {
    local user="$1" r info bad=0 tables
    shift
    db_init
    db_login_marker "$user"
    tables=$(db_tables_text "$user")
    if [[ -n "$tables" ]]; then
        echo "ERROR: '$user' has per-table privileges in $DBN: $tables"
        echo "ERROR: A user gets either group roles or table privileges; revoke the tables first (revoke -t ...)"
        return 1
    fi
    for r in "$@"; do
        # login | grantable group?
        info=$({ sql_vars r "$r"
                 echo "SELECT r.rolcanlogin, ($(db_group_sql)) FROM pg_roles r WHERE r.rolname = :'r';"; } | psql_q)
        if [[ -z "$info" ]]; then
            echo "ERROR: role '$r' does not exist in $DBN"; bad=1
        elif [[ "${info%%|*}" == "t" ]]; then
            echo "ERROR: '$r' is a LOGIN role; only NOLOGIN group roles may be granted"; bad=1
        elif [[ "${info#*|}" != "t" ]]; then
            echo "ERROR: '$r' is a disabled user login (e.g. an offboarded user), not a group role"; bad=1
        else
            echo "✔ Group role '$r' exists in $DBN"
        fi
    done
    if [[ "$bad" == 1 ]]; then
        echo "Available group roles: $(psql_q -c "SELECT string_agg(r.rolname, ', ' ORDER BY r.rolname) FROM pg_roles r WHERE $(db_group_sql)")"
        return 1
    fi
}

db_grant() {
    local user="$1" until="$2" verifier="$3" reset="$4" r
    shift 4
    db_init
    [[ "$user" != "$DBU" ]] || { echo "ERROR: refusing to modify the master DB user '$DBU'"; return 1; }
    db_ensure_login "$user" "$until" "$verifier" "$reset"

    for r in "$@"; do
        { sql_vars u "$user" r "$r"; echo "GRANT :\"r\" TO :\"u\";"; } | psql_q 2>&1 | grep -v 'already a member' || true
        echo "✔ Granted '$r' to '$user'"
    done
    local now_roles
    now_roles=$(db_roles_of "$user" | paste -sd, -)
    echo "Roles of '$user' now: ${now_roles:-<none>}"
}

# Offboard, step 1 (run in every env's database): for each given login that
# exists, hand the objects it owns to the master user (kept, not deleted)
# and remove its privileges in this database, so DROP ROLE can succeed
db_cleanup_owned() {
    local l out
    db_init
    for l in "$@"; do
        [[ "$l" != "$DBU" ]] || continue
        [[ -n "$(db_role_login "$l")" ]] || continue
        if out=$({ sql_vars u "$l" m "$DBU"
                   echo 'REASSIGN OWNED BY :"u" TO :"m";'
                   echo 'DROP OWNED BY :"u";'; } | psql_q 2>&1); then
            echo "✔ Cleared objects and privileges of '$l' in $DBN (owned objects now belong to '$DBU')"
        else
            echo "WARN: could not clear objects/privileges of '$l' in $DBN: $(tr '\n' ' ' <<<"$out")"
        fi
    done
}

# Offboard, step 2: DROP ROLE. On failure the login stays (it is NOLOGIN)
db_drop_login() {
    local user="$1" out
    db_init
    [[ "$user" != "$DBU" ]] || { echo "ERROR: refusing to drop the master DB user '$DBU'"; return 1; }
    if [[ -z "$(db_role_login "$user")" ]]; then
        echo "DB login '$user' does not exist, nothing to drop"
        return 0
    fi
    { sql_vars u "$user"
      echo "SELECT count(pg_terminate_backend(pid)) FROM pg_stat_activity WHERE usename = :'u';"; } | psql_q >/dev/null
    if out=$({ sql_vars u "$user"; echo 'DROP ROLE :"u";'; } | psql_q 2>&1); then
        echo "✔ Dropped DB login '$user'"
    else
        echo "ERROR: could not drop DB login '$user'; it stays disabled (NOLOGIN)"
        echo "ERROR:   $(tr '\n' ' ' <<<"$out")"
        return 1
    fi
}

# Sets the password of an existing login (skips a login that does not exist)
db_set_password() {
    local user="$1" verifier="$2"
    db_init
    [[ "$user" != "$DBU" ]] || { echo "ERROR: refusing to modify the master DB user '$DBU'"; return 1; }
    if [[ -z "$(db_role_login "$user")" ]]; then
        echo "DB login '$user' does not exist, skipping"
        return 0
    fi
    { sql_vars u "$user" pw "$verifier"; echo "ALTER ROLE :\"u\" PASSWORD :'pw';"; } | psql_q
    echo "✔ Password set for DB login '$user'"
    echo "@@PASSWORD_SET@@"
}

# user until verifier reset privs tables...
# Sets each table's privileges to exactly <privs> (old ones are replaced),
# plus USAGE on its schema and, for INSERT, on the sequences it owns.
db_grant_tables() {
    local user="$1" until="$2" verifier="$3" reset="$4" privs="$5" t
    shift 5
    [[ "$privs" =~ ^(SELECT|INSERT|UPDATE|DELETE)(,(SELECT|INSERT|UPDATE|DELETE))*$ ]] \
        || { echo "ERROR: invalid privileges '$privs'"; return 1; }
    db_init
    [[ "$user" != "$DBU" ]] || { echo "ERROR: refusing to modify the master DB user '$DBU'"; return 1; }
    db_ensure_login "$user" "$until" "$verifier" "$reset"

    for t in "$@"; do
        { sql_vars u "$user" s "${t%%.*}" n "${t#*.}"
          echo 'BEGIN;'
          db_seq_sql revoke
          echo 'REVOKE ALL ON TABLE :"s".:"n" FROM :"u";'
          echo 'GRANT USAGE ON SCHEMA :"s" TO :"u";'
          echo "GRANT $privs ON TABLE :\"s\".:\"n\" TO :\"u\";"
          [[ ",$privs," != *,INSERT,* ]] || db_seq_sql grant
          echo 'COMMIT;'
        } | psql_q
        echo "✔ Granted $privs on '$t' to '$user'"
    done
    local now_tables
    now_tables=$(db_tables_text "$user")
    echo "Tables of '$user' now: ${now_tables:-<none>}"
}

# Revokes everything on one table (and the sequences it owns)
db_revoke_table() {
    local user="$1" t="$2" exists
    exists=$({ sql_vars s "${t%%.*}" n "${t#*.}"
               echo "SELECT to_regclass(format('%I.%I', :'s', :'n')) IS NOT NULL;"; } | psql_q)
    if [[ "$exists" != t ]]; then
        echo "WARN: table '$t' no longer exists in $DBN, skipping"
        return 0
    fi
    { sql_vars u "$user" s "${t%%.*}" n "${t#*.}"
      echo 'BEGIN;'
      db_seq_sql revoke
      echo 'REVOKE ALL ON TABLE :"s".:"n" FROM :"u";'
      echo 'COMMIT;'
    } | psql_q
    echo "✔ Revoked all privileges on '$t' from '$user'"
}

# Revokes the user's privileges on every table and sequence in this database
db_revoke_all_tables() {
    { sql_vars u "$1"; cat <<'SQL'
SELECT format('REVOKE ALL ON %s %s FROM %I',
              CASE WHEN c.relkind = 'S' THEN 'SEQUENCE' ELSE 'TABLE' END, c.oid::regclass, :'u')
FROM pg_class c
WHERE EXISTS (SELECT 1 FROM aclexplode(c.relacl) a
              WHERE a.grantee = (SELECT oid FROM pg_roles WHERE rolname = :'u')) \gexec
SQL
    } | psql_q
    echo "✔ Revoked all table privileges of '$1' in $DBN"
}

# Revokes schema USAGE where the user no longer holds any table privilege
db_drop_schema_usage() {
    { sql_vars u "$1"; cat <<'SQL'
SELECT format('REVOKE USAGE ON SCHEMA %I FROM %I', n.nspname, :'u')
FROM pg_namespace n
WHERE EXISTS (SELECT 1 FROM aclexplode(n.nspacl) a
              WHERE a.grantee = (SELECT oid FROM pg_roles WHERE rolname = :'u'))
  AND NOT EXISTS (SELECT 1 FROM pg_class c CROSS JOIN LATERAL aclexplode(c.relacl) a
                  WHERE c.relnamespace = n.oid
                    AND a.grantee = (SELECT oid FROM pg_roles WHERE rolname = :'u')) \gexec
SQL
    } | psql_q
}

# user disable(0|1) items...|ALL
# An item is a group role or table:<schema>.<table>; ALL = every role and
# every table privilege in this database.
db_revoke() {
    local user="$1" disable="$2" r t current killed tables_done=0
    shift 2
    db_init
    [[ "$user" != "$DBU" ]] || { echo "ERROR: refusing to modify the master DB user '$DBU'"; return 1; }

    if [[ -z "$(db_role_login "$user")" ]]; then
        echo "WARN: DB login '$user' does not exist in $DBN, nothing to revoke"
        return 0
    fi

    current=$(db_roles_of "$user")
    local roles=() tables=() first="${1:-}"
    if [[ "${first^^}" == "ALL" ]]; then
        [[ -n "$current" ]] && mapfile -t roles <<<"$current"
        db_revoke_all_tables "$user"
        tables_done=1
    else
        for r in "$@"; do
            if [[ "$r" == table:* ]]; then tables+=("${r#table:}"); else roles+=("$r"); fi
        done
    fi

    for r in "${roles[@]}"; do
        if ! grep -qxF -- "$r" <<<"$current"; then
            echo "Role '$r' is not granted to '$user', skipping"
            continue
        fi
        { sql_vars u "$user" r "$r"; echo "REVOKE :\"r\" FROM :\"u\";"; } | psql_q
        echo "✔ Revoked '$r' from '$user'"
    done
    for t in "${tables[@]}"; do
        db_revoke_table "$user" "$t"
        tables_done=1
    done
    if [[ "$tables_done" == 1 ]]; then
        db_drop_schema_usage "$user"
    fi

    if [[ "$disable" == 1 ]]; then
        { sql_vars u "$user"; echo "ALTER ROLE :\"u\" NOLOGIN;"; } | psql_q
        killed=$({ sql_vars u "$user"
                   echo "SELECT count(pg_terminate_backend(pid)) FROM pg_stat_activity WHERE usename = :'u';"; } | psql_q)
        echo "✔ DB login disabled for '$user' (NOLOGIN), $killed open session(s) terminated"
    fi
    local now_roles now_tables
    now_roles=$(db_roles_of "$user" | paste -sd, -)
    now_tables=$(db_tables_text "$user")
    echo "Roles of '$user' now: ${now_roles:-<none>}"
    [[ -z "$now_tables" ]] || echo "Tables of '$user' now: $now_tables"
}

db_status() {
    local user="$1" info
    db_init
    info=$({ sql_vars u "$user"
             echo "SELECT rolcanlogin, COALESCE(rolvaliduntil::text, 'never') FROM pg_roles WHERE rolname = :'u';"; } | psql_q)
    if [[ -z "$info" ]]; then
        echo "DB login '$user' does not exist in $DBN"
        return 0
    fi
    local roles tables
    roles=$(db_roles_of "$user" | paste -sd, -)
    tables=$(db_tables_text "$user")
    echo "DB login '$user' in $DBN: can_login=${info%%|*}, valid_until=${info#*|}, roles=${roles:-<none>}, tables=${tables:-<none>}"
}

# =============================================================================
# Local helpers (bastion)
# =============================================================================

# Builds a root script that defines the given function and calls it with args
build_script() {
    local func="$1" a
    shift
    printf 'set -euo pipefail\nexport PATH="$PATH:/usr/sbin:/sbin"\n'
    declare -f lx_set_expiry "$func"
    printf '%s' "$func"
    for a in "$@"; do printf ' %q' "$a"; done
    printf '\n'
}

build_db_script() {
    local env="$1" func="$2" a
    shift 2
    printf 'set -euo pipefail\n'
    printf 'DBH=%q DBP=%q DBN=%q DBS=%q\n' \
        "${DB_HOST[$env]}" "${DB_PORT[$env]}" "${DB_NAME[$env]}" "${DB_SECRET_ID[$env]}"
    declare -f db_init psql_q sql_vars db_roles_of db_role_login db_login_marker db_ensure_login db_list_groups db_group_sql db_user_access \
        db_tables_of db_tables_text db_seq_sql db_revoke_table db_revoke_all_tables \
        db_drop_schema_usage "$func"
    printf '%s' "$func"
    for a in "$@"; do printf ' %q' "$a"; done
    printf '\n'
}

# SSH runs as you, so it uses your ~/.ssh keys, config and known_hosts
operator_ssh() {
    sudo -u "$OPERATOR_SSH_USER" -H ssh "${SSH_OPTS[@]}" "${OPERATOR_SSH_USER}@${OP_HOST}" "$@"
}

use_env_operator() { OP_HOST="${OPERATOR_HOST[$1]}"; }

# Environments that share the operator of <env> (dev, stg, uat share one)
envs_on_operator() {
    local env="$1" e
    for e in "${!OPERATOR_HOST[@]}"; do
        [[ "${OPERATOR_HOST[$e]}" == "${OPERATOR_HOST[$env]}" ]] && echo "$e"
    done | sort
}

# Logs REMOTE_OUT line by line, hiding @@markers@@
show_output() {
    local target="$1" line
    while IFS= read -r line; do
        [[ -z "$line" || "$line" == @@* ]] && continue
        if [[ "$line" == ERROR:* ]]; then
            error "[$target] ${line#ERROR: }"
        elif [[ "$line" == WARN:* ]]; then
            warn "[$target] ${line#WARN: }"
        else
            log "[$target] $line"
        fi
    done <<<"$REMOTE_OUT"
}

# run_on bastion|operator <function> [args...]
run_on() {
    local target="$1" rc=0
    shift
    case "$target" in
        bastion)  REMOTE_OUT=$(build_script "$@" | bash -s 2>&1) || rc=$? ;;
        operator) REMOTE_OUT=$(build_script "$@" | operator_ssh 'sudo -n bash -s' 2>&1) || rc=$? ;;
    esac
    show_output "$target"
    return "$rc"
}

# run_db <env> <function> [args...]
run_db() {
    local env="$1" rc=0
    shift
    REMOTE_OUT=$(build_db_script "$env" "$@" | operator_ssh 'bash -s' 2>&1) || rc=$?
    show_output "db:$env"
    return "$rc"
}

marker() { sed -n "s/^@@$1=\(.*\)@@\$/\1/p" <<<"$REMOTE_OUT" | tail -n1; }
has_marker() { grep -qx "@@$1@@" <<<"$REMOTE_OUT"; }

# db_user_for <linux user> <env> -> DB login name (see DB_USER_FORMAT)
db_user_for() {
    local f="$DB_USER_FORMAT"
    f="${f//'{env}'/$2}"
    printf '%s' "${f//'{user}'/$1}"
}

# PASSWORD_LENGTH letters and digits (no special characters), with at least
# one upper-case letter, one lower-case letter and one digit
gen_password() {
    python3 -I -c 'import secrets, string, sys
n = int(sys.argv[1])
a = string.ascii_letters + string.digits
while True:
    p = "".join(secrets.choice(a) for _ in range(n))
    if any(c.isupper() for c in p) and any(c.islower() for c in p) and any(c.isdigit() for c in p):
        print(p)
        break' "$PASSWORD_LENGTH"
}

# Password on stdin -> SCRAM-SHA-256 verifier, so the plaintext password never
# reaches the database server or its (audit) logs
scram_verifier() {
    python3 -I -c 'import sys, os, hashlib, hmac, base64
p = sys.stdin.read().encode()
salt, it = os.urandom(16), 4096
sp = hashlib.pbkdf2_hmac("sha256", p, salt, it)
ck = hmac.new(sp, b"Client Key", "sha256").digest()
sk = hmac.new(sp, b"Server Key", "sha256").digest()
b = lambda x: base64.b64encode(x).decode()
print("SCRAM-SHA-256$%d:%s$%s:%s" % (it, b(salt), b(hashlib.sha256(ck).digest()), b(sk)))'
}

# Public address of this bastion: BASTION_HOST if set, else the public IPv4
# from the EC2 instance metadata (IMDSv2, falling back to v1), else a
# placeholder. Only the local metadata endpoint is queried.
bastion_address() {
    if [[ -n "$BASTION_HOST" ]]; then echo "$BASTION_HOST"; return 0; fi
    local token="" ip="" hdr=()
    if command -v curl &>/dev/null; then
        token=$(curl -sf --max-time 2 -X PUT "$IMDS_URL/latest/api/token" \
                    -H 'X-aws-ec2-metadata-token-ttl-seconds: 60' 2>/dev/null) || token=""
        [[ -z "$token" ]] || hdr=(-H "X-aws-ec2-metadata-token: $token")
        ip=$(curl -sf --max-time 2 "${hdr[@]}" "$IMDS_URL/latest/meta-data/public-ipv4" 2>/dev/null) || ip=""
    fi
    if [[ "$ip" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then echo "$ip"; else echo "<bastion-public-ip>"; fi
}

fmt_time() {   # epoch -> text; 0 = no expiry
    if [[ "$1" == 0 ]]; then echo "never (no expiry)"; else date -d "@$1" '+%F %H:%M %Z'; fi
}

plan_for() {   # Linux state -> what grant will do
    case "$1" in
        missing)  echo "create" ;;
        disabled) echo "re-enable" ;;
        *)        echo "extend" ;;
    esac
}

acquire_lock() {
    exec 9>"$STATE_DIR/lock"
    if [[ "$CMD" == "sweep" ]]; then
        flock -n 9 || exit 0      # another run is busy; the next sweep retries
    else
        flock -w 120 9 || die "Another db_access.sh run is in progress, try again shortly"
    fi
}

history_add() {   # action user env roles detail
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$(date -Iseconds)" "$ACTOR" "$@" >>"$HISTORY"
}

# ─── Ledger: user <TAB> env <TAB> role <TAB> expires_epoch <TAB> granted_at <TAB> granted_by
ledger_rows() { [[ -s "$LEDGER" ]] && cat "$LEDGER" || true; }

ledger_write() {   # replaces the ledger with stdin
    local tmp
    tmp=$(mktemp "$STATE_DIR/.grants.XXXXXX")
    cat >"$tmp"
    chmod 600 "$tmp"
    mv -f "$tmp" "$LEDGER"
}

ledger_put() {     # user env role expires
    { ledger_rows | awk -F'\t' -v u="$1" -v e="$2" -v r="$3" '!($1==u && $2==e && $3==r)'
      printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" "$(date -Iseconds)" "$ACTOR"
    } | ledger_write
}

ledger_del() {     # user env|'*' roles...|ALL
    local u="$1" e="$2"
    shift 2
    ledger_rows | awk -F'\t' -v u="$u" -v e="$e" -v rl=" $* " \
        '!($1==u && (e=="*" || $2==e) && (rl==" ALL " || index(rl, " " $3 " ")))' | ledger_write
}

# Rows of a user, optionally excluding some roles in one env:
#   ledger_rows_of <user> [<env> <role>...]
ledger_rows_of() {
    local u="$1" e="${2:-}"
    shift; (( $# )) && shift
    ledger_rows | awk -F'\t' -v u="$u" -v e="$e" -v rl=" $* " \
        '$1==u && !(e != "" && $2==e && index(rl, " " $3 " "))'
}

# Latest expiry of the rows on stdin and <start>; 0 (never) beats any date
max_expiry() { awk -F'\t' -v m="$1" 'm == 0 {next} $4 == 0 {m = 0; next} $4 > m {m = $4} END {print m}'; }

# Filters ledger rows (stdin) to the envs behind the operator of <env>;
# those envs share the user's Linux accounts
on_operator_of() {
    awk -F'\t' -v g=" $(envs_on_operator "$1" | paste -sd' ' -) " 'index(g, " " $2 " ")'
}

# Environments on the same PostgreSQL server as <env> (dev, stg and uat are
# three databases on one server; logins and roles are server-wide)
envs_on_db() {
    local env="$1" e
    for e in "${!DB_HOST[@]}"; do
        [[ "${DB_HOST[$e]}:${DB_PORT[$e]}" == "${DB_HOST[$env]}:${DB_PORT[$env]}" ]] && echo "$e"
    done | sort
}

# Environments that share <user>'s DB login with <env>: same DB server and
# same login name. With DB_USER_FORMAT '{env}-{user}' that is only <env>
# itself (dev-ali, stg-ali are separate logins); with '{user}' it is every
# env on the server. These envs share the login's VALID UNTIL, its role
# memberships and when it is disabled.
login_envs() {
    local user="$1" env="$2" e login
    login=$(db_user_for "$user" "$env")
    while IFS= read -r e; do
        if [[ "$(db_user_for "$user" "$e")" == "$login" ]]; then echo "$e"; fi
    done < <(envs_on_db "$env")
}

# "<env> TAB <login>" for each of <user>'s DB logins in the other envs behind
# <env>'s operator (one line per distinct login, <env>'s own login excluded)
other_env_logins() {
    local user="$1" env="$2" e l seen
    seen=" $(db_user_for "$user" "$env") "
    while IFS= read -r e; do
        l=$(db_user_for "$user" "$e")
        if [[ "$seen" != *" $l "* ]]; then
            seen+="$l "
            printf '%s\t%s\n' "$e" "$l"
        fi
    done < <(envs_on_operator "$env")
}

# USERNAME's DB logins behind ENV's operator, e.g. "dev-ali, stg-ali, uat-ali"
all_logins_text() {
    { db_user_for "$USERNAME" "$ENV"; echo; other_env_logins "$USERNAME" "$ENV" | cut -f2; } \
        | paste -sd, - | sed 's/,/, /g'
}

# Filters ledger rows (stdin) to the envs sharing <user>'s login with <env>
on_login_of() {
    awk -F'\t' -v g=" $(login_envs "$1" "$2" | paste -sd' ' -) " 'index(g, " " $2 " ")'
}

# ─── Validation / Input ──────────────────────────────────────────────────────
in_list() { local x="$1" i; shift; for i in "$@"; do [[ "$i" == "$x" ]] && return 0; done; return 1; }

validate_user() {
    [[ -n "$USERNAME" ]] || die "Username is required (-u)"
    [[ "$USERNAME" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] \
        || die "Invalid username '$USERNAME' (lowercase letters, digits, '_' and '-', max 32 chars)"
    if in_list "$USERNAME" "${PROTECTED_USERS[@]}" "$ACTOR" "$OPERATOR_SSH_USER"; then
        die "Refusing to touch protected account '$USERNAME'"
    fi
    local dbu e
    for e in "${!OPERATOR_HOST[@]}"; do
        dbu=$(db_user_for "$USERNAME" "$e")
        [[ "$dbu" =~ ^[A-Za-z_][A-Za-z0-9_-]{0,62}$ ]] || die "Invalid DB username '$dbu' (check DB_USER_FORMAT)"
    done
}

validate_env() {
    [[ -n "$ENV" ]] || die "Environment is required (-e)"
    ENV="${ENV,,}"
    [[ -n "${DB_HOST[$ENV]+x}" && -n "${OPERATOR_HOST[$ENV]+x}" ]] \
        || die "Unknown environment '$ENV' (expected: $(printf '%s\n' "${!OPERATOR_HOST[@]}" | sort | paste -sd' ' -))"
    use_env_operator "$ENV"
}

validate_roles() {
    ROLES="${ROLES//[[:space:]]/}"
    [[ -n "$ROLES" ]] || die "Roles are required (-r), or tables (-t) where TABLE_GRANT_ENVS allows"
    [[ "${ROLES^^}" == "ALL" ]] && return 0
    local r roles=()
    IFS=',' read -ra roles <<<"$ROLES"
    for r in "${roles[@]}"; do
        [[ "$r" =~ ^[A-Za-z_][A-Za-z0-9_.-]{0,62}$ ]] || die "Invalid role name '$r'"
    done
}

# Normalizes TABLES to schema.table,... (no schema = public)
validate_tables() {
    TABLES="${TABLES//[[:space:]]/}"
    [[ -n "$TABLES" ]] || die "Tables are required (-t schema.table[,...])"
    local t list=() out=()
    IFS=',' read -ra list <<<"$TABLES"
    for t in "${list[@]}"; do
        [[ "$t" == *.* ]] || t="public.$t"
        [[ "$t" =~ ^[A-Za-z_][A-Za-z0-9_]{0,62}\.[A-Za-z_][A-Za-z0-9_]{0,62}$ ]] \
            || die "Invalid table '$t' (use schema.table)"
        in_list "$t" "${out[@]}" || out+=("$t")
    done
    TABLES=$(IFS=,; echo "${out[*]}")
}

# Normalizes PRIVS to an upper-case list such as SELECT,UPDATE
validate_privs() {
    PRIVS="${PRIVS//[[:space:]]/}"
    PRIVS="${PRIVS^^}"
    case "${PRIVS:-READONLY}" in
        READONLY)  PRIVS="SELECT" ;;
        READWRITE) PRIVS="SELECT,INSERT,UPDATE,DELETE" ;;
    esac
    local p list=() out=()
    IFS=',' read -ra list <<<"$PRIVS"
    for p in "${list[@]}"; do
        in_list "$p" "${TABLE_PRIVS[@]}" \
            || die "Invalid privilege '$p' (use readonly, readwrite or a list of: ${TABLE_PRIVS[*]})"
        in_list "$p" "${out[@]}" || out+=("$p")
    done
    PRIVS=$(IFS=,; echo "${out[*]}")
}

resolve_expiry() {
    local now secs n
    now=$(date +%s)
    if [[ "$NO_EXPIRY" == true ]]; then
        [[ -z "$DURATION" && -z "$UNTIL" ]] || die "--no-expiry cannot be combined with --for or --until"
        UNTIL_EPOCH=0
        return 0
    elif [[ -n "$DURATION" ]]; then
        [[ "$DURATION" =~ ^([0-9]+)([mhdw])$ ]] || die "Invalid duration '$DURATION' (use e.g. 30m, 12h, 7d, 2w)"
        n=$((10#${BASH_REMATCH[1]}))
        case "${BASH_REMATCH[2]}" in
            m) secs=$(( n * 60 )) ;;
            h) secs=$(( n * 3600 )) ;;
            d) secs=$(( n * 86400 )) ;;
            w) secs=$(( n * 604800 )) ;;
        esac
        UNTIL_EPOCH=$(( now + secs ))
    elif [[ -n "$UNTIL" ]]; then
        UNTIL_EPOCH=$(date -d "$UNTIL" +%s 2>/dev/null) || die "Cannot parse date '$UNTIL' (use \"YYYY-MM-DD HH:MM\")"
    else
        die "Access duration is required (--for 7d, --until \"YYYY-MM-DD HH:MM\" or --no-expiry)"
    fi
    (( UNTIL_EPOCH > now )) || die "Expiry $(fmt_time "$UNTIL_EPOCH") is in the past"
    (( UNTIL_EPOCH - now <= MAX_DURATION_DAYS * 86400 )) || die "Access longer than $MAX_DURATION_DAYS days is not allowed"
}

load_pubkey() {
    local input="$PUBKEY_IN" tmp
    [[ -f "$input" ]] && input=$(head -n1 "$input")
    [[ "$input" != *$'\n'* ]] || die "SSH public key must be a single line"
    tmp=$(mktemp)
    printf '%s\n' "$input" >"$tmp"
    if ! ssh-keygen -l -f "$tmp" &>/dev/null; then
        rm -f "$tmp"
        die "Not a valid SSH public key"
    fi
    log "SSH public key: $(ssh-keygen -l -f "$tmp")"
    rm -f "$tmp"
    PUBKEY="$input"
}

confirm() {   # [text to type]
    [[ "$ASSUME_YES" == true ]] && return 0
    [[ -t 0 ]] || die "No terminal to confirm on: pass -y"
    local answer
    if [[ -n "${1:-}" ]]; then
        read -rp "Type '$1' to confirm: " answer
        [[ "$answer" == "$1" ]] || die "Confirmation did not match. Aborting."
    else
        read -rp "Proceed? (y/N): " answer
        [[ "$answer" =~ ^[Yy]$ ]] || { log "Aborted."; exit 0; }
    fi
}

confirm_env() {
    if in_list "$ENV" "${PROTECTED_ENVS[@]}"; then
        warn "$ENV is a protected environment"
        confirm "$ENV"
    else
        confirm
    fi
}

# Checks you can reach the current operator (OP_HOST); once per host per run
PREFLIGHT_DONE=" "
preflight() {
    [[ "$PREFLIGHT_DONE" == *" $OP_HOST "* ]] && return 0
    local tool
    for tool in ssh ssh-keygen flock awk; do
        command -v "$tool" &>/dev/null || die "Required tool not found: $tool"
    done
    if ! operator_ssh 'sudo -n true' &>>"$LOG_FILE"; then
        error "Cannot SSH to ${OPERATOR_SSH_USER}@${OP_HOST} with your ~/.ssh keys and passwordless sudo"
        error "  Check: ssh ${OP_HOST} 'sudo -n true'   (run as ${OPERATOR_SSH_USER} on this bastion)"
        return 1
    fi
    PREFLIGHT_DONE+="$OP_HOST "
}

# =============================================================================
# Commands
# =============================================================================

cmd_grant() {
    validate_user
    validate_env
    # Two kinds of grant: membership in group roles (-r), or privileges on
    # specific tables (-t). A user gets one kind per database, not both.
    local mode=roles
    if [[ -n "$TABLES" ]]; then
        [[ -z "$ROLES" ]] || die "Use either -r (group roles) or -t (tables), not both"
        in_list "$ENV" "${TABLE_GRANT_ENVS[@]}" \
            || die "Per-table grants are only allowed on: ${TABLE_GRANT_ENVS[*]} (see TABLE_GRANT_ENVS)"
        validate_tables
        validate_privs
        mode=tables
    else
        [[ -z "$PRIVS" ]] || die "-p/--privileges only applies to per-table grants (-t)"
        validate_roles
        [[ "${ROLES^^}" != "ALL" ]] || die "Name the role(s) to grant; ALL is only valid for revoke"
    fi
    resolve_expiry
    command -v python3 &>/dev/null || die "python3 is required on the bastion"
    [[ -z "$PUBKEY_IN" ]] || load_pubkey
    preflight
    acquire_lock

    # items = ledger keys: role names, or table:<schema>.<table>
    local dbuser roles=() tables=() items=() t b_state o_state other_logins=()
    dbuser=$(db_user_for "$USERNAME" "$ENV")
    # The user's DB logins in the other envs behind this operator (they are
    # included when the password is reset, so all passwords stay the same)
    mapfile -t other_logins < <(other_env_logins "$USERNAME" "$ENV" | cut -f2)
    if [[ "$mode" == tables ]]; then
        IFS=',' read -ra tables <<<"$TABLES"
        for t in "${tables[@]}"; do items+=("table:$t"); done
    else
        IFS=',' read -ra roles <<<"$ROLES"
        items=("${roles[@]}")
    fi

    section "Checks"
    if [[ "$mode" == tables ]]; then
        run_db "$ENV" db_check_tables "$dbuser" "$PRIVS" "${tables[@]}" || die "Fix the table(s) and run again"
    else
        run_db "$ENV" db_check_groups "$dbuser" "${roles[@]}" || die "Fix the role name(s) and run again"
    fi
    local db_login
    db_login=$(marker LOGIN)
    run_on bastion lx_state "$USERNAME" || die "Cannot check '$USERNAME' on the bastion"
    b_state=$(marker STATE)
    run_on operator lx_state "$USERNAME" || die "Cannot check '$USERNAME' on the operator"
    o_state=$(marker STATE)

    if [[ "$b_state" == "missing" && -z "$PUBKEY" ]]; then
        [[ "$INTERACTIVE" == true ]] || die "'$USERNAME' is a new user: pass their SSH public key with -k"
        read -rp "New user: paste their SSH public key (or path to the .pub file): " PUBKEY_IN
        load_pubkey
    fi

    # Menu: offer a password reset when any of the accounts already exists
    # (those keep their old password otherwise)
    if [[ "$INTERACTIVE" == true && "$RESET_PW" == false ]]; then
        local existing=()
        [[ "$b_state" == missing ]] || existing+=(bastion)
        [[ "$o_state" == missing ]] || existing+=(operator)
        [[ "$db_login" != exists ]] || existing+=("$dbuser")
        if (( ${#existing[@]} > 0 )); then
            local answer
            log "'$USERNAME' already has an account on: ${existing[*]} (its password is kept)"
            read -rp "Reset the password? One new password for bastion, operator and all DB logins ($(all_logins_text)) (y/N): " answer
            if [[ "$answer" =~ ^[Yy]$ ]]; then RESET_PW=true; fi
        fi
    fi

    # Expiry: the latest of this grant and the user's other active grants
    # (a re-granted role replaces its old ledger entry). 0 = never expires:
    # PostgreSQL gets VALID UNTIL 'infinity', Linux gets no expiry date.
    local db_until lin_until lin_date="" pg_until="infinity"
    db_until=$(ledger_rows_of "$USERNAME" "$ENV" "${items[@]}" | on_login_of "$USERNAME" "$ENV" | max_expiry "$UNTIL_EPOCH")
    lin_until=$(ledger_rows_of "$USERNAME" "$ENV" "${items[@]}" | on_operator_of "$ENV" | max_expiry "$UNTIL_EPOCH")
    (( lin_until == 0 )) || lin_date=$(date -d "$(date -d "@$lin_until" +%F) +1 day" +%F)
    (( db_until == 0 )) || pg_until=$(date -d "@$db_until" --iso-8601=seconds)

    section "Summary"
    log "User           : $USERNAME  (DB login: $dbuser)"
    log "Environment    : $ENV  (${DB_HOST[$ENV]}:${DB_PORT[$ENV]}/${DB_NAME[$ENV]})"
    log "Operator       : $OP_HOST  (connecting as $OPERATOR_SSH_USER)"
    if [[ "$mode" == tables ]]; then
        log "Tables         : ${tables[*]}"
        log "Privileges     : $PRIVS  (replaces any earlier privileges on these tables)"
    else
        log "Roles          : ${roles[*]}"
    fi
    log "Access until   : $(fmt_time "$UNTIL_EPOCH")"
    if (( db_until != UNTIL_EPOCH )); then
        log "DB login valid : until $(fmt_time "$db_until") (other grants run longer)"
    fi
    log "Bastion  Linux : $(plan_for "$b_state") account, expires ${lin_date:-never}"
    log "Operator Linux : $(plan_for "$o_state") account, expires ${lin_date:-never}"
    [[ "$RESET_PW" == true ]] && log "Password       : new password on bastion, operator and all DB logins ($(all_logins_text)) (reset)"
    if (( UNTIL_EPOCH == 0 )); then
        warn "No expiry: this access stays until someone runs 'revoke' or 'offboard'"
    fi
    local shared_envs
    shared_envs=$(login_envs "$USERNAME" "$ENV" | paste -sd/ -)
    if [[ "$mode" == roles && "$shared_envs" != "$ENV" ]]; then
        warn "$shared_envs share ONE DB login ($dbuser) on one PostgreSQL server,"
        warn "  so these roles also work in the other databases where they have privileges."
    fi
    confirm_env

    # One password for this run: every account that is created (or reset
    # with --reset-password) gets it, so Linux and DB passwords match
    local password hop_key set_on=() kept=()
    password=$(gen_password)

    # ── Server layer ──
    section "Bastion: Linux account"
    if [[ "$b_state" == "missing" ]]; then
        run_on bastion lx_create "$USERNAME" "$password" "$PUBKEY" "$lin_date" || die "Failed to create '$USERNAME' on the bastion"
        set_on+=(bastion)
    else
        run_on bastion lx_enable "$USERNAME" "$lin_date" || die "Failed to enable '$USERNAME' on the bastion"
        if [[ -n "$PUBKEY" ]]; then
            run_on bastion lx_add_key "$USERNAME" "$PUBKEY" || die "Failed to add the SSH key on the bastion"
        fi
        if [[ "$RESET_PW" == true ]]; then
            run_on bastion lx_set_password "$USERNAME" "$password" || die "Failed to set the password on the bastion"
            set_on+=(bastion)
        else
            kept+=(bastion)
        fi
    fi
    run_on bastion lx_keypair "$USERNAME" "${USERNAME}@$(hostname)" || die "Failed to prepare the hop key on the bastion"
    hop_key=$(marker PUBKEY)
    [[ -n "$hop_key" ]] || die "Could not read the bastion hop key of '$USERNAME'"

    section "Operator: Linux account"
    if [[ "$o_state" == "missing" ]]; then
        run_on operator lx_create "$USERNAME" "$password" "$hop_key" "$lin_date" || die "Failed to create '$USERNAME' on the operator"
        set_on+=(operator)
    else
        run_on operator lx_enable "$USERNAME" "$lin_date" || die "Failed to enable '$USERNAME' on the operator"
        run_on operator lx_add_key "$USERNAME" "$hop_key" || die "Failed to authorize the hop key on the operator"
        if [[ "$RESET_PW" == true ]]; then
            run_on operator lx_set_password "$USERNAME" "$password" || die "Failed to set the password on the operator"
            set_on+=(operator)
        else
            kept+=(operator)
        fi
    fi

    # ── Database layer ──
    section "Database ($ENV): login and $mode"
    local verifier reset=0
    verifier=$(printf '%s' "$password" | scram_verifier)
    [[ "$RESET_PW" == true ]] && reset=1
    if [[ "$mode" == tables ]]; then
        run_db "$ENV" db_grant_tables "$dbuser" "$pg_until" "$verifier" "$reset" "$PRIVS" "${tables[@]}" \
            || die "Database step failed; Linux accounts are ready, fix the error and rerun the same command"
    else
        run_db "$ENV" db_grant "$dbuser" "$pg_until" "$verifier" "$reset" "${roles[@]}" \
            || die "Database step failed; Linux accounts are ready, fix the error and rerun the same command"
    fi
    if has_marker PASSWORD_SET; then set_on+=("$dbuser"); else kept+=("$dbuser"); fi

    # Reset: the same new password on the user's logins in the other envs
    if [[ "$RESET_PW" == true ]] && (( ${#other_logins[@]} > 0 )); then
        section "Database: same password on the other DB logins"
        local e l
        while IFS=$'\t' read -r e l; do
            if run_db "$e" db_set_password "$l" "$verifier"; then
                has_marker PASSWORD_SET && set_on+=("$l")
            else
                warn "Could not set the password of '$l' ($e); it keeps its old password"
                kept+=("$l")
            fi
        done < <(other_env_logins "$USERNAME" "$ENV")
    fi

    local i detail=""
    for i in "${items[@]}"; do
        ledger_put "$USERNAME" "$ENV" "$i" "$UNTIL_EPOCH"
    done
    [[ "$mode" == tables ]] && detail="privileges $PRIVS; "
    if (( UNTIL_EPOCH == 0 )); then
        history_add grant "$USERNAME" "$ENV" "${items[*]}" "${detail}no expiry"
    else
        history_add grant "$USERNAME" "$ENV" "${items[*]}" "${detail}until $(date -d "@$UNTIL_EPOCH" -Iseconds)"
    fi

    section "Done"
    if [[ "$mode" == tables ]]; then
        log "✔ '$USERNAME' has $PRIVS on ${tables[*]} ($ENV) until $(fmt_time "$UNTIL_EPOCH")"
    else
        log "✔ '$USERNAME' has ${roles[*]} on $ENV until $(fmt_time "$UNTIL_EPOCH")"
    fi
    if (( UNTIL_EPOCH == 0 )); then
        log "  No expiry: not revoked by the sweep job; Linux accounts expire ${lin_date:-never}"
    else
        log "  Revoked automatically by the sweep job; Linux accounts expire ${lin_date:-never}"
    fi

    if (( ${#set_on[@]} > 0 )); then
        echo
        echo -e "${BOLD}Send to $USERNAME over a secure channel (shown once, not logged):${NC}"
        echo "  Server username : $USERNAME  (bastion and operator)"
        echo "  DB username     : $dbuser  (${DB_NAME[$ENV]})"
        echo "  Password        : $password"
        echo "  Password set on : $(IFS=,; echo "${set_on[*]}" | sed 's/,/, /g')"
        echo "  Connect:"
        echo "    ssh $USERNAME@$(bastion_address)"
        echo "    ssh $USERNAME@$OP_HOST"
        echo "    psql -h ${DB_HOST[$ENV]} -p ${DB_PORT[$ENV]} -U $dbuser -d ${DB_NAME[$ENV]}"
    fi
    if (( ${#kept[@]} > 0 && ${#set_on[@]} > 0 )); then
        warn "'$USERNAME' now has DIFFERENT passwords: the new one on ${set_on[*]}, the old one on ${kept[*]}."
        warn "  For one password everywhere, grant again with --reset-password (menu: answer y to the reset question)."
    elif (( ${#kept[@]} > 0 )); then
        log "  Password unchanged on: ${kept[*]} (existing accounts). Use --reset-password for one new password everywhere."
    fi
}

# Revokes roles / tables for one user in one env; locks Linux when no grants
# remain. With one DB login per env (DB_USER_FORMAT '{env}-{user}') only this
# env's login is touched, and it is disabled when nothing is left on this
# env. If envs share one login ('{user}' on a shared server), a role still
# granted on a sibling env is kept and the login is only disabled when
# nothing is left on any of them. Table privileges belong to one database,
# so they are always revoked.
# do_revoke <user> <env> <items...|ALL>   (item: role or table:<schema>.<table>)
do_revoke() {
    local user="$1" env="$2" dbuser disable=1 left r rest shared_envs
    shift 2
    dbuser=$(db_user_for "$user" "$env")
    use_env_operator "$env"
    preflight || return 1
    shared_envs=$(login_envs "$user" "$env" | paste -sd/ -)

    local to_revoke=() ledger_envs=("$env")
    if [[ "${1^^}" == "ALL" ]]; then
        to_revoke=(ALL)
        mapfile -t ledger_envs < <(login_envs "$user" "$env")
        [[ "$shared_envs" == "$env" ]] \
            || warn "$shared_envs share the DB login '$dbuser': revoking ALL ends its access on all of them"
    else
        rest=$(ledger_rows_of "$user" "$env" "$@" | on_login_of "$user" "$env")
        [[ -z "$rest" ]] || disable=0     # other grants on this login still running
        for r in "$@"; do
            if [[ "$r" == table:* ]]; then
                to_revoke+=("$r")
            elif awk -F'\t' -v r="$r" '$3==r {f=1} END {exit !f}' <<<"$rest"; then
                log "Keeping role '$r': '$dbuser' still has it on $(awk -F'\t' -v r="$r" '$3==r {print $2}' <<<"$rest" | paste -sd, -) (shared login)"
            else
                to_revoke+=("$r")
            fi
        done
    fi

    section "Database ($env): revoke from '$dbuser'"
    if (( ${#to_revoke[@]} > 0 )) || [[ "$disable" == 1 ]]; then
        run_db "$env" db_revoke "$dbuser" "$disable" "${to_revoke[@]}" \
            || { error "Database revoke failed for '$dbuser' on $env"; return 1; }
    else
        log "Nothing to change in the database"
    fi
    local e
    for e in "${ledger_envs[@]}"; do
        ledger_del "$user" "$e" "$@"
    done
    history_add revoke "$user" "$env" "$*" "$([[ $disable == 1 ]] && echo 'login disabled')"

    # Linux accounts are shared by all envs behind this operator
    left=$(ledger_rows_of "$user" | on_operator_of "$env" | wc -l)
    if (( left > 0 )); then
        log "'$user' still has $left active grant(s) on $(envs_on_operator "$env" | paste -sd/ -); Linux accounts stay active"
        return 0
    fi

    section "Linux: lock '$user' (no access left)"
    local rc=0
    run_on bastion lx_lock "$user" || rc=1
    run_on operator lx_lock "$user" || rc=1
    [[ $rc == 0 ]] || error "Locking the Linux account of '$user' failed (its expiry date still applies)"
    return "$rc"
}

cmd_revoke() {
    validate_user
    validate_env
    # Nothing named = ALL (every role and every table privilege)
    [[ -n "$ROLES" || -n "$TABLES" ]] || ROLES=ALL

    local items=() list=() x
    if [[ -n "$ROLES" ]]; then
        validate_roles
        if [[ "${ROLES^^}" == "ALL" ]]; then
            items=(ALL)
        else
            IFS=',' read -ra list <<<"$ROLES"
            items+=("${list[@]}")
        fi
    fi
    if [[ -n "$TABLES" && "${items[*]}" != "ALL" ]]; then
        validate_tables
        IFS=',' read -ra list <<<"$TABLES"
        for x in "${list[@]}"; do items+=("table:$x"); done
    fi
    preflight
    acquire_lock

    section "Summary"
    log "User        : $USERNAME  (DB login: $(db_user_for "$USERNAME" "$ENV"))"
    log "Environment : $ENV"
    if [[ "${items[*]}" == "ALL" ]]; then
        log "Revoke      : ALL roles and table privileges"
    else
        log "Revoke      : ${items[*]}"
    fi
    confirm_env

    do_revoke "$USERNAME" "$ENV" "${items[@]}" || die "Revoke finished with errors, see $LOG_FILE"
    section "Done"
    log "✔ Access revoked"
}

cmd_offboard() {
    validate_user
    validate_env
    preflight

    local envs=() env failed=false
    mapfile -t envs < <(envs_on_operator "$ENV")

    section "Offboard '$USERNAME'"
    log "Operator     : $OP_HOST"
    log "Environments : ${envs[*]} (all databases behind this operator)"
    log "DB logins    : $(all_logins_text)"
    log "Database     : revoke ALL roles and table privileges, kill sessions, then DROP the logins"
    log "              (objects they own are reassigned to the master user, not deleted)"
    log "Linux        : DELETE '$USERNAME' and home directory on bastion and operator"
    if [[ -f "$CRON_FILE" && "$(awk '$1 ~ /^\*/ {print $6; exit}' "$CRON_FILE")" == "$USERNAME" ]]; then
        warn "The sweep cron job runs as '$USERNAME'. Afterwards, another engineer must run: $SCRIPT_PATH install-cron"
    fi
    warn "This cannot be undone"
    confirm "$USERNAME"
    acquire_lock

    for env in "${envs[@]}"; do
        section "Database ($env): $(db_user_for "$USERNAME" "$env")"
        run_db "$env" db_revoke "$(db_user_for "$USERNAME" "$env")" 1 ALL || { error "Database revoke failed on $env"; failed=true; }
    done

    # Drop the logins. Dev/stg/uat share one server, so each login is first
    # cleared in every env's database (owned objects reassigned to the
    # master user, privileges dropped), then dropped once.
    local logins=() l seen=" "
    for env in "${envs[@]}"; do
        l=$(db_user_for "$USERNAME" "$env")
        [[ "$seen" == *" $l "* ]] || { logins+=("$l"); seen+="$l "; }
    done
    section "Database: drop DB logins (${logins[*]})"
    for env in "${envs[@]}"; do
        run_db "$env" db_cleanup_owned "${logins[@]}" || { error "Cleanup failed in ${DB_NAME[$env]}"; failed=true; }
    done
    seen=" "
    for env in "${envs[@]}"; do
        l=$(db_user_for "$USERNAME" "$env")
        [[ "$seen" != *" $l "* ]] || continue
        seen+="$l "
        run_db "$env" db_drop_login "$l" || failed=true
    done

    section "Bastion: delete Linux user"
    run_on bastion lx_delete "$USERNAME" || failed=true
    section "Operator: delete Linux user"
    run_on operator lx_delete "$USERNAME" || failed=true

    for env in "${envs[@]}"; do
        ledger_del "$USERNAME" "$env" ALL
    done
    history_add offboard "$USERNAME" "${envs[*]}" ALL "$([[ $failed == true ]] && echo 'with errors')"

    section "Done"
    [[ "$failed" == false ]] || die "Offboarding finished with errors, see $LOG_FILE"
    log "✔ '$USERNAME' offboarded from ${envs[*]}"
    log "  Repeat on the bastions of the other operators (non-prod, preprod, prod) where they had access."
}

cmd_status() {
    validate_user
    validate_env
    preflight
    section "Status of '$USERNAME' (operator $OP_HOST)"
    run_on bastion lx_state "$USERNAME" || true
    run_on operator lx_state "$USERNAME" || true
    local env
    for env in $(envs_on_operator "$ENV"); do
        run_db "$env" db_status "$(db_user_for "$USERNAME" "$env")" || true
    done
    local rows
    rows=$(ledger_rows_of "$USERNAME")
    if [[ -z "$rows" ]]; then
        log "No active grants in the ledger"
    else
        print_grants <<<"$rows"
    fi
}

print_grants() {
    local u e r x by
    printf "\n%-20s %-8s %-36s %-22s %s\n" USER ENV ROLE/TABLE EXPIRES GRANTED_BY
    while IFS=$'\t' read -r u e r x _ by; do
        printf "%-20s %-8s %-36s %-22s %s\n" "$u" "$e" "$r" "$(fmt_time "$x")" "$by"
    done
    echo
}

cmd_list() {
    local rows
    rows=$(ledger_rows | sort -t$'\t' -k4,4n)
    if [[ -z "$rows" ]]; then
        log "No active grants"
        return 0
    fi
    print_grants <<<"$rows"
}

cmd_sweep() {
    acquire_lock
    local now expired pairs=() pair u e roles failed=false
    now=$(date +%s)
    expired=$(ledger_rows | awk -F'\t' -v n="$now" '$4 > 0 && $4 <= n')   # 0 = never expires
    [[ -n "$expired" ]] || exit 0

    section "Sweep: revoking expired grants"
    mapfile -t pairs < <(cut -f1,2 <<<"$expired" | sort -u)
    for pair in "${pairs[@]}"; do
        IFS=$'\t' read -r u e <<<"$pair"
        mapfile -t roles < <(awk -F'\t' -v u="$u" -v e="$e" '$1==u && $2==e {print $3}' <<<"$expired")
        log "Expired: '$u' on $e: ${roles[*]}"
        if [[ -z "${DB_HOST[$e]+x}" || -z "${OPERATOR_HOST[$e]+x}" ]]; then
            error "Unknown environment '$e' in the ledger, skipping"
            failed=true
            continue
        fi
        do_revoke "$u" "$e" "${roles[@]}" || failed=true
    done
    [[ "$failed" == false ]] || die "Sweep finished with errors; failed grants stay in the ledger and are retried"
}

# Copies this script to a root-owned path (so cron never runs a file inside
# someone's clone) and schedules the sweep as the engineer running this,
# because the sweep SSHes to the operator with their ~/.ssh key.
cmd_install_cron() {
    if [[ ! -d "$(dirname "$CRON_FILE")" ]] || ! command -v crond cron &>/dev/null; then
        error "cron is not installed on this bastion ($(dirname "$CRON_FILE") is missing)"
        error "  Amazon Linux / RHEL : sudo dnf install -y cronie && sudo systemctl enable --now crond"
        error "  Ubuntu / Debian     : sudo apt-get install -y cron && sudo systemctl enable --now cron"
        die "Install cron, then run install-cron again"
    fi
    pgrep -x crond &>/dev/null || pgrep -x cron &>/dev/null \
        || warn "The cron daemon is not running: sudo systemctl enable --now crond (or cron)"
    install -m 755 -o root -g root "$SCRIPT_PATH" "$INSTALL_PATH"
    cat >"$CRON_FILE" <<EOF
# Managed by db_access.sh install-cron ($(date '+%F %T'), by $OPERATOR_SSH_USER):
# revokes expired database access grants. Runs as $OPERATOR_SSH_USER, whose
# ~/.ssh key reaches the operator. Rerun install-cron after a 'git pull', or
# if $OPERATOR_SSH_USER leaves.
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
*/${SWEEP_INTERVAL_MIN} * * * * $OPERATOR_SSH_USER sudo -n $INSTALL_PATH sweep >/dev/null 2>&1
EOF
    chmod 644 "$CRON_FILE"
    log "✔ Installed $INSTALL_PATH (copy of $SCRIPT_PATH)"
    log "✔ Installed $CRON_FILE: sweep every $SWEEP_INTERVAL_MIN minutes as '$OPERATOR_SSH_USER'"
    log "  Sweep output goes to $LOG_FILE"
}

# Warns when the copy the sweep runs differs from this script (after a pull)
check_installed_copy() {
    [[ "$SCRIPT_PATH" == "$INSTALL_PATH" ]] && return 0
    if [[ ! -f "$CRON_FILE" ]]; then
        warn "The sweep cron job is not installed on this bastion, so grants will not expire on time."
        warn "  Install it once with: $SCRIPT_PATH install-cron"
    elif [[ -f "$INSTALL_PATH" ]] && ! cmp -s "$SCRIPT_PATH" "$INSTALL_PATH"; then
        warn "The sweep cron job runs a different version ($INSTALL_PATH). Refresh it: $SCRIPT_PATH install-cron"
    fi
}

# ─── Interactive Menu ────────────────────────────────────────────────────────
ask() { local v; read -rp "$1" v; printf '%s' "$v"; }

ask_env() {
    ENV=$(ask "Environment ($(printf '%s\n' "${!OPERATOR_HOST[@]}" | sort | paste -sd/ -)): ")
}

# Lists the group roles of ENV's database and sets ROLES from the choice
# (numbers or names, comma-separated)
pick_roles() {
    local roles=() list=() out=() picks p i
    validate_env
    preflight || die "Cannot reach the operator of $ENV to list its roles"
    run_db "$ENV" db_list_groups || die "Cannot list the group roles of ${DB_NAME[$ENV]}"
    mapfile -t roles < <(sed -n 's/^@@ROLE=\(.*\)@@$/\1/p' <<<"$REMOTE_OUT")
    (( ${#roles[@]} > 0 )) || die "No group roles found in ${DB_NAME[$ENV]}"

    echo "Available group roles in ${DB_NAME[$ENV]}:"
    for i in "${!roles[@]}"; do
        printf '  %2d) %s\n' "$(( i + 1 ))" "${roles[$i]}"
    done
    picks=$(ask "Choose role(s) by number or name, comma-separated (e.g. 1,3): ")
    IFS=',' read -ra list <<<"${picks//[[:space:]]/}"
    for p in "${list[@]}"; do
        [[ -n "$p" ]] || continue
        if [[ "$p" =~ ^[0-9]+$ ]] && (( 10#$p >= 1 && 10#$p <= ${#roles[@]} )); then
            p="${roles[10#$p - 1]}"
        elif ! in_list "$p" "${roles[@]}"; then
            die "Invalid choice '$p'"
        fi
        in_list "$p" "${out[@]}" || out+=("$p")
    done
    (( ${#out[@]} > 0 )) || die "No role chosen"
    ROLES=$(IFS=,; echo "${out[*]}")
    log "Selected role(s): ${out[*]}"
}

# Ledger expiry of one item (role or table:<schema>.<table>) across the envs
# on ENV's DB server, e.g. "dev until 2026-12-05 18:00 UTC, stg no expiry"
ledger_note() {
    local e x out=()
    while IFS=$'\t' read -r e x; do
        if [[ "$x" == 0 ]]; then out+=("$e no expiry"); else out+=("$e until $(fmt_time "$x")"); fi
    done < <(ledger_rows_of "$USERNAME" | on_login_of "$USERNAME" "$ENV" | awk -F'\t' -v k="$1" '$3==k {print $2 "\t" $4}')
    if (( ${#out[@]} )); then (IFS=,; echo "${out[*]}" | sed 's/,/, /g'); else echo "not in the ledger"; fi
}

# Lists what USERNAME holds in ENV's database and sets ROLES / TABLES from
# the choice (numbers or names, comma-separated; empty or 0 = ALL)
pick_revoke() {
    local items=() labels=() list=() roles=() tables=() picks p i line all=false
    validate_user
    validate_env
    preflight || die "Cannot reach the operator of $ENV to read the user's access"
    run_db "$ENV" db_user_access "$(db_user_for "$USERNAME" "$ENV")" || die "Cannot read the access of '$USERNAME' in ${DB_NAME[$ENV]}"

    while IFS= read -r line; do
        items+=("$line")
        labels+=("$(printf '%-6s %s' role "$line")")
    done < <(sed -n 's/^@@ROLE=\(.*\)@@$/\1/p' <<<"$REMOTE_OUT")
    while IFS='|' read -r p line; do
        items+=("table:$p")
        labels+=("$(printf '%-6s %s (%s)' table "$p" "$line")")
    done < <(sed -n 's/^@@TABLE=\(.*\)@@$/\1/p' <<<"$REMOTE_OUT")

    echo "Current access of '$USERNAME' (DB login $(db_user_for "$USERNAME" "$ENV")) in ${DB_NAME[$ENV]}:"
    echo "   0) ALL    every role and table privilege; disables the DB login"
    for i in "${!items[@]}"; do
        printf '  %2d) %-48s [%s]\n' "$(( i + 1 ))" "${labels[$i]}" "$(ledger_note "${items[$i]}")"
    done
    (( ${#items[@]} )) || echo "      (no roles or table privileges; ALL still disables the login and locks Linux)"

    picks=$(ask "Choose what to revoke by number or name, comma-separated [0 = ALL]: ")
    picks="${picks//[[:space:]]/}"
    IFS=',' read -ra list <<<"${picks:-0}"
    for p in "${list[@]}"; do
        [[ -n "$p" ]] || continue
        if [[ "$p" == 0 || "${p^^}" == ALL ]]; then
            all=true; continue
        elif [[ "$p" =~ ^[0-9]+$ ]] && (( 10#$p >= 1 && 10#$p <= ${#items[@]} )); then
            p="${items[10#$p - 1]}"
        elif in_list "$p" "${items[@]}"; then
            :
        elif in_list "table:$p" "${items[@]}"; then
            p="table:$p"
        else
            die "Invalid choice '$p'"
        fi
        if [[ "$p" == table:* ]]; then
            in_list "${p#table:}" "${tables[@]}" || tables+=("${p#table:}")
        else
            in_list "$p" "${roles[@]}" || roles+=("$p")
        fi
    done

    if [[ "$all" == true ]]; then
        ROLES=ALL TABLES=""
        log "Selected: ALL"
    elif (( ${#roles[@]} + ${#tables[@]} == 0 )); then
        die "Nothing chosen"
    else
        ROLES=$(IFS=,; echo "${roles[*]}")
        TABLES=$(IFS=,; echo "${tables[*]}")
        log "Selected: ${roles[*]} ${tables[*]}"
    fi
}

interactive() {
    INTERACTIVE=true
    section "Database Access Management ($(hostname))"
    echo "  1) Grant access     (onboard, extend or re-enable)"
    echo "  2) Revoke access"
    echo "  3) Offboard user    (leaving the company)"
    echo "  4) User status"
    echo "  5) List active grants"
    local choice when
    choice=$(ask "Choose [1-5]: ")
    case "$choice" in
        1)  CMD=grant
            USERNAME=$(ask "Username: ")
            ask_env
            if in_list "${ENV,,}" "${TABLE_GRANT_ENVS[@]}" \
                && [[ "$(ask "Access type: 1) group role(s)  2) specific tables  [1]: ")" == 2 ]]; then
                TABLES=$(ask "Table(s), schema.table comma-separated: ")
                PRIVS=$(ask "Privileges: readonly, readwrite or e.g. SELECT,UPDATE [readonly]: ")
            else
                pick_roles
            fi
            when=$(ask "Duration (e.g. 12h, 7d, 2w), end time (YYYY-MM-DD HH:MM) or 'never': ")
            if [[ "${when,,}" == "never" ]]; then NO_EXPIRY=true
            elif [[ "$when" =~ ^[0-9]+[mhdw]$ ]]; then DURATION="$when"
            else UNTIL="$when"; fi
            ;;
        2)  CMD=revoke
            USERNAME=$(ask "Username: ")
            ask_env
            pick_revoke
            ;;
        3)  CMD=offboard; USERNAME=$(ask "Username: "); ask_env ;;
        4)  CMD=status;   USERNAME=$(ask "Username: "); ask_env ;;
        5)  CMD=list ;;
        *)  die "Invalid choice: '$choice'" ;;
    esac
}

# ─── Main ────────────────────────────────────────────────────────────────────
usage() {
    sed -n '/^# Usage:/,/^# Requires:/p' "$SCRIPT_PATH" | sed -e 's/^# \{0,1\}//' -e '/^Requires:/d'
}

parse_args() {
    CMD="$1"
    shift
    while (( $# )); do
        case "$1" in
            -y|--yes)          ASSUME_YES=true; shift; continue ;;
            --reset-password)  RESET_PW=true;   shift; continue ;;
            --no-expiry)       NO_EXPIRY=true;  shift; continue ;;
            -h|--help)         usage; exit 0 ;;
        esac
        [[ $# -ge 2 ]] || die "Option $1 needs a value"
        case "$1" in
            -u|--user)   USERNAME="$2" ;;
            -e|--env)    ENV="$2" ;;
            -r|--roles)  ROLES="$2" ;;
            -t|--tables) TABLES="$2" ;;
            -p|--privileges) PRIVS="$2" ;;
            --for)       DURATION="$2" ;;
            --until)     UNTIL="$2" ;;
            -k|--key)    PUBKEY_IN="$2" ;;
            *)           die "Unknown option: $1" ;;
        esac
        shift 2
    done
}

main() {
    case "${1:-}" in -h|--help|help) usage; exit 0 ;; esac

    if [[ $EUID -ne 0 ]]; then
        exec sudo -- "$SCRIPT_PATH" "$@"
    fi

    # The operator is reached as the engineer who ran the script
    if [[ -z "$OPERATOR_SSH_USER" || "$OPERATOR_SSH_USER" == "root" ]]; then
        echo "Run this script as your own user (it uses sudo itself), not as root or 'sudo su'." >&2
        exit 1
    fi

    install -d -m 700 "$STATE_DIR" "$LOG_DIR"
    LEDGER="$STATE_DIR/grants.tsv"
    HISTORY="$STATE_DIR/history.tsv"
    LOG_FILE="$LOG_DIR/db-access.log"
    touch "$LEDGER" "$HISTORY"
    chmod 600 "$LEDGER" "$HISTORY"

    if (( $# == 0 )); then
        interactive
    else
        parse_args "$@"
    fi
    [[ "$CMD" == "sweep" ]] && ACTOR="sweep:$ACTOR"
    _log INFO "command: $CMD user=${USERNAME:-} env=${ENV:-} roles=${ROLES:-} tables=${TABLES:-} privs=${PRIVS:-}"
    [[ "$CMD" == "sweep" || "$CMD" == "install-cron" ]] || check_installed_copy

    case "$CMD" in
        grant)        cmd_grant ;;
        revoke)       cmd_revoke ;;
        offboard)     cmd_offboard ;;
        status)       cmd_status ;;
        list)         cmd_list ;;
        sweep)        cmd_sweep ;;
        install-cron) cmd_install_cron ;;
        *)            usage; exit 1 ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi