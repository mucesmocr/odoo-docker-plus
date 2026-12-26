#!/usr/bin/env bash
# Ejecuta scripts/odoo19_cr_not_loaded_invoice_fix.py dentro de odoo19docker.
#
#   ./scripts/odoo19_cr_not_loaded_invoice_fix_odoo_sh.sh
#
# Variables: DB (default mucesmo_alvaces_test_nofs), DRY_RUN (default 1),
# ONLY, MOVE_NAMES, LIMIT, INCLUDE_ACCEPTED. Con DRY_RUN=0 exige CONFIRM=1.
set -euo pipefail

DB="${DB:-mucesmo_alvaces_test_nofs}"
DRY_RUN="${DRY_RUN:-1}"
CONTAINER="${CONTAINER:-odoo19docker}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [ "$DRY_RUN" != "1" ] && [ "${CONFIRM:-0}" != "1" ]; then
    echo "ERROR: DRY_RUN=$DRY_RUN requiere CONFIRM=1 para escribir en $DB." >&2
    exit 1
fi

docker cp "$HERE/odoo19_cr_not_loaded_invoice_fix.py" "$CONTAINER:/tmp/not_loaded_fix.py" >/dev/null
docker exec -i \
    -e DRY_RUN="$DRY_RUN" \
    -e ONLY="${ONLY:-ambos}" \
    -e MOVE_NAMES="${MOVE_NAMES:-}" \
    -e LIMIT="${LIMIT:-0}" \
    -e INCLUDE_ACCEPTED="${INCLUDE_ACCEPTED:-0}" \
    "$CONTAINER" bash -c "odoo shell -c /etc/odoo/odoo.conf -d $DB --db_host=\"\$HOST\" --db_user=\"\$USER\" --db_password=\"\$PASSWORD\" --no-http --log-level=error < /tmp/not_loaded_fix.py"
