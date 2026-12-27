#!/usr/bin/env bash
# Ejecuta scripts/odoo19_cr_not_loaded_invoice_fix_odoo_sh.py dentro de `odoo shell`.
#
#   ./scripts/odoo19_cr_not_loaded_invoice_fix_odoo_sh.sh
#
# Sirve en los dos entornos:
#   - Odoo.sh: usa el `odoo` del contenedor y la base de $PGDATABASE.
#   - Local: si existe el contenedor odoo19docker, copia el script y lo corre ahi.
#
# Variables: DB (default $PGDATABASE o mucesmo_alvaces_test_nofs), DRY_RUN (default 1),
# ONLY, MOVE_NAMES, LIMIT, INCLUDE_ACCEPTED, SYNC_FIELD_METADATA, CONTAINER, ODOO_BIN.
# Con DRY_RUN=0 exige CONFIRM=1.
set -euo pipefail

DB="${DB:-${PGDATABASE:-mucesmo_alvaces_test_nofs}}"
DRY_RUN="${DRY_RUN:-1}"
CONTAINER="${CONTAINER:-odoo19docker}"
ODOO_BIN="${ODOO_BIN:-}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

SCRIPT="$HERE/odoo19_cr_not_loaded_invoice_fix_odoo_sh.py"
if [ ! -f "$SCRIPT" ]; then
    SCRIPT="$HERE/odoo19_cr_not_loaded_invoice_fix.py"
fi
if [ ! -f "$SCRIPT" ]; then
    echo "ERROR: no se encontro el script de correccion junto a $0." >&2
    exit 1
fi

if [ "$DRY_RUN" != "1" ] && [ "${CONFIRM:-0}" != "1" ]; then
    echo "ERROR: DRY_RUN=$DRY_RUN requiere CONFIRM=1 para escribir en $DB." >&2
    exit 1
fi

export DRY_RUN
export ONLY="${ONLY:-ambos}"
export MOVE_NAMES="${MOVE_NAMES:-}"
export LIMIT="${LIMIT:-0}"
export INCLUDE_ACCEPTED="${INCLUDE_ACCEPTED:-0}"
export SYNC_FIELD_METADATA="${SYNC_FIELD_METADATA:-1}"
export BATCH_SIZE="${BATCH_SIZE:-500}"

if command -v docker >/dev/null 2>&1 \
   && docker inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null | grep -q true; then
    echo "entorno: docker ($CONTAINER) base=$DB" >&2
    docker cp "$SCRIPT" "$CONTAINER:/tmp/not_loaded_fix.py" >/dev/null
    docker exec -i \
        -e DRY_RUN -e ONLY -e MOVE_NAMES -e LIMIT -e INCLUDE_ACCEPTED -e SYNC_FIELD_METADATA \
        -e BATCH_SIZE \
        "$CONTAINER" bash -c "odoo shell -c /etc/odoo/odoo.conf -d $DB --db_host=\"\$HOST\" --db_user=\"\$USER\" --db_password=\"\$PASSWORD\" --no-http --log-level=error < /tmp/not_loaded_fix.py"
else
    # En Odoo.sh `odoo` no esta en el PATH: el binario vive en ~/odoo/odoo-bin.
    ODOO_BIN="${ODOO_BIN:-}"
    if [ -z "$ODOO_BIN" ]; then
        for candidato in "$HOME/odoo/odoo-bin" /home/odoo/odoo/odoo-bin \
                         /opt/odoo/odoo-bin "$HOME"/odoo*/odoo-bin; do
            if [ -f "$candidato" ]; then
                ODOO_BIN="$candidato"
                break
            fi
        done
    fi
    if [ -z "$ODOO_BIN" ]; then
        for candidato in odoo-bin odoo; do
            if command -v "$candidato" >/dev/null 2>&1; then
                ODOO_BIN="$(command -v "$candidato")"
                break
            fi
        done
    fi
    if [ -z "$ODOO_BIN" ]; then
        echo "ERROR: no se encontro odoo-bin. Defina ODOO_BIN=/ruta/a/odoo-bin." >&2
        exit 1
    fi
    if [ -x "$ODOO_BIN" ]; then
        RUNNER=("$ODOO_BIN")
    else
        RUNNER=(python3 "$ODOO_BIN")
    fi
    DB_ARGS=(-d "$DB")
    [ -n "${PGHOST:-}" ] && DB_ARGS+=(--db_host="$PGHOST")
    [ -n "${PGUSER:-}" ] && DB_ARGS+=(--db_user="$PGUSER")
    # La contrasena no va en argv (seria visible en ps): libpq lee PGPASSWORD.
    echo "entorno: odoo.sh (${RUNNER[*]}) base=$DB" >&2
    "${RUNNER[@]}" shell "${DB_ARGS[@]}" --no-http --log-level=error < "$SCRIPT"
fi
