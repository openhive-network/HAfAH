#! /bin/bash
set -euo pipefail

SCRIPTPATH="$( cd -- "$(dirname "$0")" >/dev/null 2>&1 || exit 1; pwd -P )"
ORIGINAL_ARGS=("$@")

APP_LOCK_NAME=hafah

# Under the install-lock wrapper (below) this script runs a second time, its output
# already going through the first run's log.
if [[ "${HAF_INSTALL_LOCK_HELD:-}" == "$APP_LOCK_NAME" ]]; then
  export LOG_FILE=/dev/null
else
  export LOG_FILE=install_app.log
fi
# shellcheck source-path=SCRIPTDIR source=common.sh
source "$SCRIPTPATH/common.sh"

log_exec_params "$@"

# Script reponsible for execution of all actions required to finish configuration of the database holding a HAF database to work correctly with HAfAH.

print_help () {
    echo "Usage: $0 [OPTION[=VALUE]]..."
    echo
    echo "Allows to setup a database already filled by HAF instance, to work with HAfAH application."
    echo "OPTIONS:"
    echo "  --host=VALUE         Allows to specify a PostgreSQL host location (defaults to /var/run/postgresql)"
    echo "  --port=NUMBER        Allows to specify a PostgreSQL operating port (defaults to 5432)"
    echo "  --postgres-url=URL   Allows to specify a PostgreSQL URL (in opposite to separate --host and --port options)"
    echo "  --swagger-url=URL    Allows to specify a server URL"
    echo "  --help               Display this help screen and exit"
    echo
}

POSTGRES_HOST="/var/run/postgresql"
POSTGRES_PORT=5432
POSTGRES_URL=""
SWAGGER_URL="{hafah-host}"

echo "Script parameters: $*"

while [ $# -gt 0 ]; do
  case "$1" in
    --host=*)
        POSTGRES_HOST="${1#*=}"
        ;;
    --port=*)
        POSTGRES_PORT="${1#*=}"
        ;;
    --postgres-url=*)
        POSTGRES_URL="${1#*=}"
        ;;
    --swagger-url=*)
        SWAGGER_URL="${1#*=}"
        ;;
    --help)
        print_help
        exit 0
        ;;
    -*)
        echo "ERROR: '$1' is not a valid option"
        echo
        print_help
        exit 1
        ;;
    *)
        echo "ERROR: '$1' is not a valid argument"
        echo
        print_help
        exit 2
        ;;
    esac
    shift
done

if [ -z "$POSTGRES_URL" ]; then
  POSTGRES_ACCESS="postgresql://haf_admin@$POSTGRES_HOST:$POSTGRES_PORT/haf_block_log"
else
  POSTGRES_ACCESS=$POSTGRES_URL
fi

# A HAF whose install lock reads its application registry treats the lock of an app
# with no row as unheld: it waits about 10 s, then installs without it. hafah has no
# context to register with hive.app_register, so where the HAF provides it (haf#501)
# it registers lock-only, as its owner, before the wrapper below takes the lock; the
# roles must exist for that. A HAF without the function needs no registration.
register_lock_only_app() {
  local provides
  provides="$(psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -Atc "SELECT to_regprocedure('hive.app_register_lock_only(text)') IS NOT NULL")"
  if [[ "$provides" != t ]]; then
    echo "This HAF has no hive.app_register_lock_only; $APP_LOCK_NAME is not registered."
    return 0
  fi
  psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../db/builtin_roles.sql"
  psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -c "SET ROLE hafah_owner;SELECT hive.app_register_lock_only('$APP_LOCK_NAME');"
  echo "Registered $APP_LOCK_NAME as a lock-only HAF application."
}

# Rerun the install under the wrapper, which holds HAF's exclusive install lock for
# hafah across every psql call below and exits 0 without running it while another
# session (a serving hafah-postgrest) holds the shared hafah lock. Where the wrapper
# is not installed (a run outside the hafah image) the install runs without the lock.
if [[ "${HAF_INSTALL_LOCK_HELD:-}" != "$APP_LOCK_NAME" ]]; then
  register_lock_only_app
  if command -v python3 >/dev/null 2>&1 && [[ -f /usr/local/bin/install_with_app_lock.py ]]; then
    export HAF_INSTALL_LOCK_HELD="$APP_LOCK_NAME"
    exec python3 /usr/local/bin/install_with_app_lock.py "$APP_LOCK_NAME" "$POSTGRES_ACCESS" "$0" "${ORIGINAL_ARGS[@]}"
  fi
  echo "WARNING: install_with_app_lock.py wrapper not found; running install without HAF advisory lock (expected outside the hafah image, not in production install images)." >&2
fi

echo "Installing app..."

# ===================================================================================
# SECTION 1: Database Setup
# ===================================================================================
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../db/builtin_roles.sql"
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../db/hafah_app.sql"

# ===================================================================================
# SECTION 2: OpenAPI Schema
# ===================================================================================
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -c "SET custom.swagger_url = '$SWAGGER_URL';" -f "$SCRIPTPATH/../endpoints/endpoint_schema.sql"

# ===================================================================================
# SECTION 3: Endpoint Types
# ===================================================================================
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../endpoints/types/sort_direction.sql"
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../endpoints/types/participation_mode.sql"
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../endpoints/types/op_types.sql"
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../endpoints/types/operation.sql"
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../endpoints/types/block.sql"
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../endpoints/types/transaction.sql"
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../endpoints/types/fill_order.sql"

# ===================================================================================
# SECTION 4: Shared Utilities
# ===================================================================================
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../backend/utilities/bit_operations.sql"
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../backend/utilities/validators.sql"
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../backend/utilities/exceptions.sql"
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../backend/utilities/account.sql"
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../backend/utilities/operation_types.sql"
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../backend/utilities/paging.sql"
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../backend/utilities/path_filters.sql"
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../backend/utilities/operation_body_filter.sql"
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../backend/utilities/helpers.sql"

# ===================================================================================
# SECTION 5: JSON-RPC Backend
# ===================================================================================
# Argument parsing and exceptions
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../backend/jsonrpc/argument_parsing.sql"
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../backend/jsonrpc/exception_parsing.sql"
# Methods first (define types and core functions)
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../backend/jsonrpc/methods/ops_in_block.sql"
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../backend/jsonrpc/methods/transaction.sql"
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../backend/jsonrpc/methods/virtual_ops.sql"
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../backend/jsonrpc/methods/account_history.sql"
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../backend/jsonrpc/methods/rendered_operation_cache.sql"
# Formatters second (depend on methods)
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../backend/jsonrpc/formatters/transaction.sql"
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../backend/jsonrpc/formatters/account_history.sql"
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../backend/jsonrpc/formatters/ops_in_block.sql"
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../backend/jsonrpc/formatters/virtual_ops.sql"

# ===================================================================================
# SECTION 6: REST Backend - Blocks
# ===================================================================================
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../backend/rest/blocks/block.sql"
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../backend/rest/blocks/block_header.sql"
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../backend/rest/blocks/block_range.sql"

# ===================================================================================
# SECTION 7: REST Backend - Operations
# ===================================================================================
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../backend/rest/operations/operation.sql"
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../backend/rest/operations/ops_in_block.sql"
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../backend/rest/operations/op_types.sql"
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../backend/rest/operations/acc_op_types.sql"

# ===================================================================================
# SECTION 8: REST Backend - Market History
# ===================================================================================
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../backend/rest/market_history/recent_trades.sql"
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../backend/rest/market_history/trade_history.sql"

# ===================================================================================
# SECTION 9: REST Backend - Account History
# ===================================================================================
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../backend/rest/account_history/default.sql"
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../backend/rest/account_history/by_operations.sql"
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../backend/rest/account_history/include_account.sql"
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../backend/rest/account_history/including_accounts.sql"
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../backend/rest/account_history/exclude_account.sql"
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../backend/rest/account_history/excluding_accounts.sql"
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../backend/rest/account_history/router.sql"

# ===================================================================================
# SECTION 10: JSON-RPC Dispatcher
# ===================================================================================
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../endpoints/dispatcher.sql"
# The commit /version reports: HAFAH_GIT_HASH (an AIDEV-published image carries it in
# its config), else set_version_in_sql.pgsql where the build generated it
# (generate_version_sql.bash), else db/hafah_app.sql's 'unspecified' row.
if [[ -n "${HAFAH_GIT_HASH:-}" ]]; then
  psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -v git_hash="$HAFAH_GIT_HASH" <<'SQL'
TRUNCATE TABLE hafah_backend.version;
INSERT INTO hafah_backend.version(git_hash) VALUES (:'git_hash');
SQL
elif [[ -f "$SCRIPTPATH/set_version_in_sql.pgsql" ]]; then
  psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/set_version_in_sql.pgsql"
else
  echo "No HAFAH_GIT_HASH and no set_version_in_sql.pgsql: the installed version stays unspecified."
fi

# ===================================================================================
# SECTION 11: REST Endpoints
# ===================================================================================
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../endpoints/blocks/get_block.sql"
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../endpoints/blocks/get_block_header.sql"
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../endpoints/blocks/get_block_range.sql"
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../endpoints/blocks/get_ops_by_block_paging.sql"
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../endpoints/transactions/get_transaction.sql"
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../endpoints/accounts/get_ops_by_account.sql"
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../endpoints/accounts/get_acc_op_types.sql"
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../endpoints/operations/get_operation.sql"
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../endpoints/operations/get_operations.sql"
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../endpoints/operation_types/get_op_types.sql"
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../endpoints/operation_types/get_operation_keys.sql"
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../endpoints/market_history/get_recent_trades.sql"
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../endpoints/market_history/get_trade_history.sql"
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../endpoints/other/get_block.sql"
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../endpoints/other/get_head_block_num.sql"
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../endpoints/other/get_sync_status.sql"
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPTPATH/../endpoints/other/get_version.sql"

# ===================================================================================
# SECTION 12: Permissions and Setup Completion
# ===================================================================================
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -c "SET ROLE hafah_owner;GRANT USAGE ON SCHEMA hafah_endpoints TO hafah_user;"
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -c "SET ROLE hafah_owner;GRANT USAGE ON SCHEMA hafah_backend TO hafah_user;"
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -c "SET ROLE hafah_owner;GRANT SELECT ON ALL TABLES IN SCHEMA hafah_endpoints TO hafah_user;"
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -c "SET ROLE hafah_owner;GRANT SELECT ON ALL TABLES IN SCHEMA hafah_backend TO hafah_user;"
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -c "SET ROLE hafah_owner;GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA hafah_backend TO hafah_user;"

# Render the huge irreversible operations get_account_history serves from
# hafah_backend.rendered_operation_cache; none exist below block 41818752.
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -c "SET ROLE hafah_owner;SELECT hafah_backend.refresh_rendered_operation_cache() AS cached_operations;"

# Create is_setup_completed function (must be at the very end - signals setup is complete)
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on <<EOF
SET ROLE hafah_owner;
CREATE OR REPLACE FUNCTION hafah_backend.is_setup_completed()
RETURNS BOOLEAN
IMMUTABLE
LANGUAGE PLPGSQL
AS \$\$
BEGIN
  RETURN TRUE;
END
\$\$;
EOF
