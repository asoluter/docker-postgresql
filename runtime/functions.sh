#!/bin/bash
set -e
shopt -s extglob
source ${PG_APP_HOME}/env-defaults.sh

PG_CONF=${PG_DATADIR}/postgresql.conf
PG_HBA_CONF=${PG_DATADIR}/pg_hba.conf
PG_IDENT_CONF=${PG_DATADIR}/pg_ident.conf
# directory with *.conf files provided by the user
PG_CONFDIR=/etc/postgresql/conf.d
PG_STANDBY_SIGNAL=${PG_DATADIR}/standby.signal
# exists while a major version migration is unfinished
PG_MIGRATION_MARKER=${PG_HOME}/${PG_VERSION}/.migration-in-progress

## Execute command as PG_USER
exec_as_postgres() {
  if [[ $(whoami) == ${PG_USER} ]]; then
    "$@"
  else
    sudo -Hu "${PG_USER}" env "$@"
  fi
}

map_uidgid() {
  USERMAP_ORIG_UID=$(id -u ${PG_USER})
  USERMAP_ORIG_GID=$(id -g ${PG_USER})
  USERMAP_GID=${USERMAP_GID:-${USERMAP_UID:-$USERMAP_ORIG_GID}}
  USERMAP_UID=${USERMAP_UID:-$USERMAP_ORIG_UID}
  if [[ ${USERMAP_UID} != ${USERMAP_ORIG_UID} ]] || [[ ${USERMAP_GID} != ${USERMAP_ORIG_GID} ]]; then
    echo "Mapping UID and GID for ${PG_USER}:${PG_USER} to $USERMAP_UID:$USERMAP_GID"
    groupmod -o -g ${USERMAP_GID} ${PG_USER}
    sed -i -e "s|:${USERMAP_ORIG_UID}:${USERMAP_GID}:|:${USERMAP_UID}:${USERMAP_GID}:|" /etc/passwd
    find ${PG_HOME} -path ${PG_HOME}/\* -prune -o -print0 | xargs -0 chown -h ${PG_USER}:${PG_USER}
  fi
}

create_datadir() {
  echo "Initializing homedir..."
  mkdir -p ${PG_HOME}
  chmod -R 755 ${PG_HOME}
  chown -R ${PG_USER}:${PG_USER} ${PG_HOME}
  
  echo "Initializing datadir..."
  mkdir -p ${PG_DATADIR}
  chmod 750 ${PG_DATADIR}
  find ${PG_DATADIR} -type d -exec chmod 0700 {} +
  find ${PG_DATADIR} -type f -exec chmod 0600 {} +
  chown -R ${PG_USER}:${PG_USER} ${PG_DATADIR}
}

create_certdir() {
  echo "Initializing certdir..."
  mkdir -p ${PG_CERTDIR}
  chmod -R 0750 ${PG_CERTDIR}
  [[ -f ${PG_CERTDIR}/server.crt ]] && chmod 0644 ${PG_CERTDIR}/server.crt
  [[ -f ${PG_CERTDIR}/server.key ]] && chmod 0640 ${PG_CERTDIR}/server.key
  # the server must be able to read the certificate and the key
  chown -R root:${PG_USER} ${PG_CERTDIR}
}

create_logdir() {
  echo "Initializing logdir..."
  mkdir -p ${PG_LOGDIR}
  chmod -R 1775 ${PG_LOGDIR}
  chown -R ${PG_USER}:${PG_USER} ${PG_LOGDIR}
}

create_rundir() {
  echo "Initializing rundir..."
  mkdir -p ${PG_RUNDIR} ${PG_RUNDIR}/${PG_VERSION}-main.pg_stat_tmp
  chmod -R 0750 ${PG_RUNDIR}
  chmod g+s ${PG_RUNDIR}
  chown -R ${PG_USER}:${PG_USER} ${PG_RUNDIR}
}

set_postgresql_param() {
  local key=${1}
  local value=${2}
  local verbosity=${3:-verbose}

  if [[ ${#} -lt 2 ]]; then
    echo "Error: set_postgresql_param requires both key and value arguments." >&2
    return 1
  fi

  # Escape backslashes and single quotes for valid PostgreSQL syntax
  # (e.g., "test's" -> "test''s", "a\b" -> "a\\b")
  local pg_value="${value//\\/\\\\}"
  pg_value="${pg_value//\'/\'\'}"
  # Escape sed replacement characters (\, &, |)
  local escaped_sed_value
  escaped_sed_value=$(printf '%s\n' "${pg_value}" | sed 's/[\\&|]/\\&/g')
  # Escape all ERE regex metacharacters for grep ( ] [ \ . * ^ $ ( ) + ? { } | )
  local escaped_regex_value
  escaped_regex_value=$(printf '%s\n' "${pg_value}" | sed 's/[][\\.*^$()+?{}|]/\\&/g')

  # Skip if key matches target value (allows inline comments)
  if exec_as_postgres grep -q -E "^[[:blank:]]*${key}[[:blank:]]*=[[:blank:]]*('?)${escaped_regex_value}\1[[:blank:]]*(#.*)?$" "${PG_CONF}"; then
    return 0
  fi

  if [[ ${verbosity} == "verbose" ]]; then
    echo "‣ Setting postgresql.conf parameter: ${key} = '${pg_value}'"
  fi

  # Update if key exists; append if missing/commented out
  if exec_as_postgres grep -q -E "^[[:blank:]]*${key}[[:blank:]]*=" "${PG_CONF}"; then
    # Note: Strips inline comments
    exec_as_postgres sed -i "s|^[[:blank:]]*${key}[[:blank:]]*=.*|${key} = '${escaped_sed_value}'|" "${PG_CONF}"
  else
    printf '%s = '\''%s'\''\n' "${key}" "${pg_value}" | exec_as_postgres tee -a "${PG_CONF}" > /dev/null
  fi
}

## Quote a value for use in a libpq connection string
quote_conninfo_value() {
  local value=${1//\\/\\\\}
  value=${value//\'/\\\'}
  printf "'%s'" "${value}"
}

set_hba_param() {
  local value=${1}
  if ! grep -q "$(sed "s| | \\\+|g" <<< ${value})" ${PG_HBA_CONF}; then
    echo "${value}" >> ${PG_HBA_CONF}
  fi
}

## Add or remove the rule that trusts the local network. The first matching rule
## wins, so it has to be above the rules that ask everyone for a password.
configure_localnet_trust() {
  local hba
  hba=$(awk -v trust="${PG_TRUST_LOCALNET}" '
    BEGIN { rule = "host all all samenet trust" }
    { line = $0; $1 = $1 }
    $0 == rule { next }
    trust == "true" && !added && /^host all all (0\.0\.0\.0\/0|::0?\/0|all) / { print rule; added = 1 }
    { print line }
    END { if (trust == "true" && !added) print rule }
  ' "${PG_HBA_CONF}")
  # written in place to keep the owner and permissions
  printf '%s\n' "${hba}" > "${PG_HBA_CONF}"
}

## Remove the line added by configure_confdir from the given file
remove_confdir() {
  # the last expression adds a missing newline at the end of the file
  exec_as_postgres sed -i -e "\\|^include_dir = '${PG_CONFDIR}'\$|d" -e '$a\' "${1}"
}

## Load the settings provided by the user, if there are any
configure_confdir() {
  remove_confdir "${PG_CONF}"
  if compgen -G "${PG_CONFDIR}/*.conf" >/dev/null; then
    echo "Loading settings from ${PG_CONFDIR}..."
    # the last value wins, so this has to be at the end
    echo "include_dir = '${PG_CONFDIR}'" >> "${PG_CONF}"
  fi
}

configure_ssl() {
  ## NOT SURE IF THIS IS A GOOD ALTERNATIVE TO ENABLE SSL SUPPORT BY DEFAULT ##
  ## BECAUSE USERS WHO PULL A PREBUILT IMAGE WILL HAVE THE SAME CERTIFICATES ##
  # if [[ ! -f ${PG_CERTDIR}/server.crt && ! -f ${PG_CERTDIR}/server.key ]]; then
  #   if [[ -f /etc/ssl/certs/ssl-cert-snakeoil.pem && -f /etc/ssl/private/ssl-cert-snakeoil.key ]]; then
  #     ln -sf /etc/ssl/certs/ssl-cert-snakeoil.pem ${PG_CERTDIR}/server.crt
  #     ln -sf /etc/ssl/private/ssl-cert-snakeoil.key ${PG_CERTDIR}/server.key
  #   fi
  # fi

  if [[ -f ${PG_CERTDIR}/server.crt && -f ${PG_CERTDIR}/server.key ]]; then
    PG_SSL=${PG_SSL:-on}
    set_postgresql_param "ssl_cert_file" "${PG_CERTDIR}/server.crt"
    set_postgresql_param "ssl_key_file" "${PG_CERTDIR}/server.key"
  fi
  PG_SSL=${PG_SSL:-off}
  set_postgresql_param "ssl" "${PG_SSL}"
}

configure_hot_standby() {
  case ${REPLICATION_MODE} in
    slave|snapshot|backup) ;;
    *)
      echo "Configuring hot standby..."
      set_postgresql_param "wal_level" "replica"
      set_postgresql_param "max_wal_senders" "16"
      set_postgresql_param "wal_keep_size" "512MB"
      set_postgresql_param "hot_standby" "on"
      ;;
  esac
}

## Undo a migration that failed or was interrupted, so that it is retried
## instead of starting with an empty database. The old cluster is never modified
## by pg_upgrade (copy mode), only the unfinished new one is discarded.
recover_interrupted_migration() {
  local saved original
  for saved in "${PG_HOME}"/+([0-9])?(.[0-9]).migrating; do
    [[ -f ${saved}/main/PG_VERSION ]] || continue
    original=${saved%.migrating}
    echo "Restoring ${original} from an interrupted migration..."
    # anything at the original path was created by apt, not by us
    rm -rf "${original}"
    mv "${saved}" "${original}"
  done

  if [[ -f ${PG_MIGRATION_MARKER} ]]; then
    echo "Discarding incomplete PostgreSQL ${PG_VERSION} data from an unfinished migration..."
    find "${PG_DATADIR}" -mindepth 1 -delete
    rm -f "${PG_MIGRATION_MARKER}"
  fi
}

initialize_database() {
  recover_interrupted_migration

  if [[ ! -f ${PG_DATADIR}/PG_VERSION ]]; then
    case ${REPLICATION_MODE} in
      slave|snapshot|backup)
        if [[ -z $REPLICATION_HOST ]]; then
          echo "ERROR! Cannot continue without the REPLICATION_HOST. Exiting..." >&2
          exit 1
        fi

        if [[ -z $REPLICATION_USER ]]; then
          echo "ERROR! Cannot continue without the REPLICATION_USER. Exiting..." >&2
          exit 1
        fi

        if [[ -z $REPLICATION_PASS ]]; then
          echo "ERROR! Cannot continue without the REPLICATION_PASS. Exiting..." >&2
          exit 1
        fi

        echo -n "Waiting for $REPLICATION_HOST to accept connections (60s timeout)"
        timeout=60
        while ! ${PG_BINDIR}/pg_isready -h $REPLICATION_HOST -p $REPLICATION_PORT -t 1 >/dev/null 2>&1
        do
          timeout=$(expr $timeout - 1)
          if [[ $timeout -eq 0 ]]; then
            echo "Timeout! Exiting..." >&2
            exit 1
          fi
          echo -n "."
          sleep 1
        done
        echo

        case ${REPLICATION_MODE} in
          slave)
            echo "Replicating initial data from $REPLICATION_HOST..."
            exec_as_postgres PGPASSWORD="${REPLICATION_PASS}" PGSSLMODE="${REPLICATION_SSLMODE}" ${PG_BINDIR}/pg_basebackup -D ${PG_DATADIR} \
              -h ${REPLICATION_HOST} -p ${REPLICATION_PORT} -U ${REPLICATION_USER} -X stream -w >/dev/null
            ;;
          snapshot)
            echo "Generating a snapshot data on $REPLICATION_HOST..."
            exec_as_postgres PGPASSWORD="${REPLICATION_PASS}" PGSSLMODE="${REPLICATION_SSLMODE}" ${PG_BINDIR}/pg_basebackup -D ${PG_DATADIR} \
              -h ${REPLICATION_HOST} -p ${REPLICATION_PORT} -U ${REPLICATION_USER} -X fetch -w >/dev/null
            ;;
          backup)
            echo "Backing up data on $REPLICATION_HOST..."
            exec_as_postgres PGPASSWORD="${REPLICATION_PASS}" PGSSLMODE="${REPLICATION_SSLMODE}" ${PG_BINDIR}/pg_basebackup -D ${PG_DATADIR} \
              -h ${REPLICATION_HOST} -p ${REPLICATION_PORT} -U ${REPLICATION_USER} -X fetch -w >/dev/null
            exit 0
            ;;
        esac

        # a copy from another major version can never start, discard it so that
        # it is copied again once the master is upgraded
        local master_version
        master_version=$(cat "${PG_DATADIR}/PG_VERSION")
        if [[ ${master_version} != "${PG_VERSION}" ]]; then
          echo "ERROR! $REPLICATION_HOST is running PostgreSQL ${master_version}, but this image is PostgreSQL ${PG_VERSION}. Exiting..." >&2
          find "${PG_DATADIR}" -mindepth 1 -delete
          exit 1
        fi
        ;;
      *)
        echo "Initializing database..."
        PG_OLD_VERSION=$(find ${PG_HOME}/+([0-9])?(.[0-9])/main -maxdepth 1 -name PG_VERSION 2>/dev/null | grep -v $PG_VERSION | sort -r | head -n1 | cut -d'/' -f5)
        if [[ -n ${PG_OLD_VERSION} ]]; then
          echo "‣ Migrating PostgreSQL ${PG_OLD_VERSION} data to ${PG_VERSION}..."

          # protect the existing data from being altered by apt
          chmod -R 750 ${PG_HOME}/${PG_OLD_VERSION}
          mv ${PG_HOME}/${PG_OLD_VERSION} ${PG_HOME}/${PG_OLD_VERSION}.migrating

          echo "‣ Installing PostgreSQL ${PG_OLD_VERSION}..."
          if ! ( apt update &&  DEBIAN_FRONTEND=noninteractive apt install -y postgresql-${PG_OLD_VERSION} postgresql-client-${PG_OLD_VERSION} "postgresql-${PG_OLD_VERSION}-pgvector=${PGVECTOR_VERSION}-*" postgresql-${PG_OLD_VERSION}-postgis-3 postgresql-${PG_OLD_VERSION}-postgis-3-scripts ) >/dev/null; then
            echo "ERROR! Failed to install PostgreSQL ${PG_OLD_VERSION}. Exiting..." >&2
            # first move the old data back
            rm -rf ${PG_HOME}/${PG_OLD_VERSION}
            mv ${PG_HOME}/${PG_OLD_VERSION}.migrating ${PG_HOME}/${PG_OLD_VERSION}
            exit 1
          fi
          rm -rf /var/lib/apt/lists/*

          # we're ready to migrate, move back the old data and remove the trap
          rm -rf ${PG_HOME}/${PG_OLD_VERSION}
          mv ${PG_HOME}/${PG_OLD_VERSION}.migrating ${PG_HOME}/${PG_OLD_VERSION}
        fi

        # pg_upgrade requires both clusters to have the same checksum setting,
        # if the old one has none they are enabled after the migration
        local checksums_opt="--data-checksums"
        local old_checksums=""
        if [[ -n ${PG_OLD_VERSION} ]]; then
          old_checksums=$(LC_ALL=C /usr/lib/postgresql/${PG_OLD_VERSION}/bin/pg_controldata -D ${PG_HOME}/${PG_OLD_VERSION}/main | awk -F': *' '/^Data page checksum version/ {print $2}')
          if [[ ${old_checksums} == 0 ]]; then
            echo "‣ PostgreSQL ${PG_OLD_VERSION} data has no checksums, they will be enabled after the migration..."
            # before PostgreSQL 18 they are off by default and the option doesn't exist
            checksums_opt=""
            if [[ ${PG_VERSION} -ge 18 ]]; then
              checksums_opt="--no-data-checksums"
            fi
          fi
          touch "${PG_MIGRATION_MARKER}"
        fi

        if [[ -n $PG_PASSWORD ]]; then
          echo "${PG_PASSWORD}" > /tmp/pwfile
        fi

        exec_as_postgres ${PG_BINDIR}/initdb --pgdata=${PG_DATADIR} \
          --username=${PG_USER} --encoding=unicode ${checksums_opt} --auth=trust ${PG_PASSWORD:+--pwfile=/tmp/pwfile} >/dev/null

        [[ -f /tmp/pwfile ]] && rm -f /tmp/pwfile

        if [[ -n ${PG_OLD_VERSION} ]]; then
          PG_OLD_BINDIR=/usr/lib/postgresql/${PG_OLD_VERSION}/bin
          PG_OLD_DATADIR=${PG_HOME}/${PG_OLD_VERSION}/main
          PG_OLD_CONF=${PG_OLD_DATADIR}/postgresql.conf
          PG_OLD_HBA_CONF=${PG_OLD_DATADIR}/pg_hba.conf
          PG_OLD_IDENT_CONF=${PG_OLD_DATADIR}/pg_ident.conf

          # the user settings are for the new version, the old server may not support them
          remove_confdir "${PG_OLD_CONF}"

          echo "‣ Migration in progress. Please be patient..."
          if exec_as_postgres ${PG_BINDIR}/pg_upgrade \
            -b ${PG_OLD_BINDIR} -B ${PG_BINDIR} \
            -d ${PG_OLD_DATADIR} -D ${PG_DATADIR} \
            -o "-c config_file=${PG_OLD_CONF} --hba_file=${PG_OLD_HBA_CONF} --ident_file=${PG_OLD_IDENT_CONF}" \
            -O "-c config_file=${PG_CONF} --hba_file=${PG_HBA_CONF} --ident_file=${PG_IDENT_CONF}"
          then
            if [[ ${old_checksums} == 0 ]]; then
              echo "‣ Enabling data checksums. This can take a while on large databases..."
              if ! exec_as_postgres ${PG_BINDIR}/pg_checksums --enable -D ${PG_DATADIR} >/dev/null; then
                echo "WARNING: Failed to enable data checksums, continuing without them. To retry, stop the database and run pg_checksums --enable." >&2
              fi
            fi
            rm -f "${PG_MIGRATION_MARKER}"
            echo
          else
            echo "‣ Migration failed. PostgreSQL ${PG_OLD_VERSION} data is unchanged and the migration will be retried on the next start. Exiting..." >&2
            exit 1
          fi
        fi
        ;;
    esac

    configure_hot_standby

    # Change DSM from `posix' to `sysv' if we are inside an lx-brand container
    if [[ $(uname -v) == "BrandZ virtual linux" ]]; then
      set_postgresql_param "dynamic_shared_memory_type" "sysv"
    fi
  fi

  # configure path to data_directory
  set_postgresql_param "data_directory" "${PG_DATADIR}"

  # configure logging
  set_postgresql_param "log_directory" "${PG_LOGDIR}"
  set_postgresql_param "log_filename" "postgresql-${PG_VERSION}-main.log"
  
  # configure password encryption
  set_postgresql_param "password_encryption" "scram-sha-256"

  # allow remote connections to postgresql database
  # use forward-compatible md5 option
  set_hba_param "host all all 0.0.0.0/0 md5"
  set_hba_param "host all all ::0/0 md5"

  # trust connections from local network
  if [[ ${PG_TRUST_LOCALNET} == true ]]; then
    echo "Trusting connections from the local network..."
  fi
  configure_localnet_trust
}

set_resolvconf_perms() {
  echo "Setting resolv.conf ACLs..."
  setfacl -m user:${PG_USER}:r /etc/resolv.conf || true
}

configure_recovery() {
  # not supported since PostgreSQL 12, the server refuses to start if it exists
  rm -f "${PG_DATADIR}/recovery.conf"

  if [[ ${REPLICATION_MODE} == slave ]]; then
    echo "Configuring recovery..."
    local conninfo=(
      "host=$(quote_conninfo_value "${REPLICATION_HOST}")"
      "port=$(quote_conninfo_value "${REPLICATION_PORT}")"
      "user=$(quote_conninfo_value "${REPLICATION_USER}")"
      "password=$(quote_conninfo_value "${REPLICATION_PASS}")"
      "sslmode=$(quote_conninfo_value "${REPLICATION_SSLMODE}")"
    )
    # quiet, because the value contains the password
    set_postgresql_param "primary_conninfo" "${conninfo[*]}" quiet
    exec_as_postgres touch "${PG_STANDBY_SIGNAL}"
  else
    # only a slave node may start in standby mode
    rm -f "${PG_STANDBY_SIGNAL}"
  fi
}

create_user() {
  if [[ -n ${DB_USER} ]]; then
    case $REPLICATION_MODE in
      slave|snapshot|backup)
        echo "INFO! Database user cannot be created on a $REPLICATION_MODE node. Skipping..."
        ;;
      *)
        if [[ -z ${DB_PASS} ]]; then
          echo "ERROR! Please specify a password for DB_USER in DB_PASS. Exiting..." >&2
          exit 1
        fi
        local SAFE_DB_PASS="${DB_PASS//\'/\'\'}"
        if [[ -z $(psql -U ${PG_USER} -Atc "SELECT 1 FROM pg_catalog.pg_user WHERE usename = '${DB_USER}'";) ]]; then
          echo "Creating database user: ${DB_USER}"
          printf '%s\n' "CREATE ROLE \"${DB_USER}\" WITH LOGIN CREATEDB PASSWORD '${SAFE_DB_PASS}';" | psql -U "${PG_USER}" >/dev/null
        else
          echo "Ensuring password is up to date for database user: ${DB_USER}"
          printf '%s\n' "ALTER ROLE \"${DB_USER}\" WITH PASSWORD '${SAFE_DB_PASS}';" | psql -U "${PG_USER}" >/dev/null
        fi
        ;;
    esac
  fi
}

load_extensions() {
  local database=${1?missing argument}

  for extension in $(awk -F',' '{for (i = 1 ; i <= NF ; i++) print $i}' <<< "${DB_EXTENSION}"); do
    echo "‣ Loading ${extension} extension..."
    psql -U ${PG_USER} -d ${database} -c "CREATE EXTENSION IF NOT EXISTS \"${extension}\";" >/dev/null
  done
}

create_database() {
  if [[ -n ${DB_NAME} ]]; then
    case $REPLICATION_MODE in
      slave|snapshot|backup)
        echo "INFO! Database cannot be created on a $REPLICATION_MODE node. Skipping..."
        ;;
      *)
        for database in $(awk -F',' '{for (i = 1 ; i <= NF ; i++) print $i}' <<< "${DB_NAME}"); do
          echo "Creating database: ${database}..."
          if [[ -z $(psql -U ${PG_USER} -Atc "SELECT 1 FROM pg_catalog.pg_database WHERE datname = '${database}'";) ]]; then
            psql -U ${PG_USER} -c "CREATE DATABASE \"${database}\" WITH TEMPLATE = \"${DB_TEMPLATE}\";" >/dev/null
          fi

          load_extensions ${database}

          if [[ -n ${DB_USER} ]]; then
            echo "‣ Granting access to ${DB_USER} user..."
            psql -U ${PG_USER} -c "GRANT ALL PRIVILEGES ON DATABASE \"${database}\" TO \"${DB_USER}\";" >/dev/null
            # Needed after PostgreSQL 15 release
            psql -U ${PG_USER} -d ${database} -c "GRANT ALL ON SCHEMA public TO \"${DB_USER}\";" >/dev/null
          fi
        done
        ;;
    esac
  fi
}

create_replication_user() {
  if [[ -n ${REPLICATION_USER} ]]; then
    case $REPLICATION_MODE in
      slave|snapshot|backup) ;; # replication user can only be created on the master
      *)
        if [[ -z ${REPLICATION_PASS} ]]; then
          echo "ERROR! Please specify a password for REPLICATION_USER in REPLICATION_PASS. Exiting..." >&2
          exit 1
        fi

        local SAFE_REPLICATION_PASS="${REPLICATION_PASS//\'/\'\'}"
        if [[ -z $(psql -U ${PG_USER} -Atc "SELECT 1 FROM pg_catalog.pg_user WHERE usename = '${REPLICATION_USER}'";) ]]; then
          echo "Creating replication user: ${REPLICATION_USER}"
          printf '%s\n' "CREATE ROLE \"${REPLICATION_USER}\" WITH REPLICATION LOGIN ENCRYPTED PASSWORD '${SAFE_REPLICATION_PASS}';" | psql -U "${PG_USER}" >/dev/null
        else
          echo "Ensuring password is up to date for replication user: ${REPLICATION_USER}"
          printf '%s\n' "ALTER ROLE \"${REPLICATION_USER}\" WITH ENCRYPTED PASSWORD '${SAFE_REPLICATION_PASS}';" | psql -U "${PG_USER}" >/dev/null
        fi

        set_hba_param "host replication ${REPLICATION_USER} 0.0.0.0/0 md5"
        ;;
    esac
  fi
}

update_extensions() {
  case $REPLICATION_MODE in
    slave|snapshot|backup)
      echo "INFO! Extensions cannot be updated on a $REPLICATION_MODE node. Skipping..."
      ;;
    *)
      echo "Updating installed extensions across all databases..."
      psql -U "${PG_USER}" -Atc "SELECT datname FROM pg_catalog.pg_database WHERE datallowconn = true AND datistemplate = false;" | while read -r database; do
        psql -U "${PG_USER}" -d "${database}" -Atc "SELECT extname FROM pg_extension WHERE extname != 'plpgsql';" | while read -r extension; do
          echo "‣ Attempting to update extension '${extension}' in database '${database}'..."
          if ! psql -U "${PG_USER}" -d "${database}" -c "ALTER EXTENSION \"${extension}\" UPDATE;" >/dev/null; then
            echo "WARNING: Failed to update extension '${extension}' in database '${database}'." >&2
          fi
        done
      done
      ;;
  esac
}

configure_postgresql() {
  initialize_database
  configure_recovery
  configure_ssl

  # start postgres server internally for the creation of users and databases
  rm -rf ${PG_DATADIR}/postmaster.pid
  set_postgresql_param "listen_addresses" "127.0.0.1" quiet
  configure_confdir
  
  # keep the server log, so that the reason is shown if the server fails to start
  local start_log
  start_log=$(exec_as_postgres mktemp)
  if ! exec_as_postgres ${PG_BINDIR}/pg_ctl -D ${PG_DATADIR} -l "${start_log}" -o "-c listen_addresses=127.0.0.1" -w start >/dev/null; then
    echo "ERROR! PostgreSQL failed to start. Server log:" >&2
    cat "${start_log}" >&2
    rm -f "${start_log}"
    exit 1
  fi

  if [[ -n ${PG_PASSWORD} ]]; then
    case $REPLICATION_MODE in
      slave|snapshot|backup) ;;
      *)
        local SAFE_PG_PASSWORD="${PG_PASSWORD//\'/\'\'}"
        echo "Ensuring password is up to date for postgres user: ${PG_USER}"
        printf '%s\n' "ALTER ROLE \"${PG_USER}\" WITH PASSWORD '${SAFE_PG_PASSWORD}';" | psql -U "${PG_USER}" >/dev/null
        ;;
    esac
  fi

  create_user
  create_database
  create_replication_user
  update_extensions

  # stop the postgres server
  exec_as_postgres ${PG_BINDIR}/pg_ctl -D ${PG_DATADIR} -w stop >/dev/null
  rm -f "${start_log}"

  # listen on all interfaces
  set_postgresql_param "listen_addresses" "*" quiet
}
