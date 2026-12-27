#!/usr/bin/env bash
# Actualiza un modulo en Odoo.sh (o en local) sin depender de que `odoo` este en el PATH.
#
#   ./scripts/odoo19_module_update_odoo_sh.sh
#   MODULE=cr_electronic_invoice ./scripts/odoo19_module_update_odoo_sh.sh
#
# En el terminal de Odoo.sh `odoo` no existe como comando y `/etc/odoo/odoo.conf`
# es la ruta del contenedor Docker, no la de Odoo.sh: el binario esta en
# ~/odoo/odoo-bin y la configuracion en ~/odoo.conf. Este script busca ambos.
#
# Variables: MODULE (default cr_electronic_invoice), DB (default $PGDATABASE),
# ODOO_BIN (ruta explicita al binario), CONF (ruta explicita al .conf).
# La contrasena no se pasa en argv: libpq la toma de PGPASSWORD.
set -euo pipefail

MODULE="${MODULE:-cr_electronic_invoice}"
DB="${DB:-${PGDATABASE:-}}"
[ -n "$DB" ] || { echo "ERROR: defina DB o PGDATABASE." >&2; exit 1; }

ODOO_BIN="${ODOO_BIN:-}"
if [ -z "$ODOO_BIN" ]; then
    for c in "$HOME/odoo/odoo-bin" /home/odoo/odoo/odoo-bin /opt/odoo/odoo-bin "$HOME"/odoo*/odoo-bin; do
        [ -f "$c" ] && { ODOO_BIN="$c"; break; }
    done
fi
if [ -z "$ODOO_BIN" ]; then
    for c in odoo-bin odoo; do
        command -v "$c" >/dev/null 2>&1 && { ODOO_BIN="$(command -v "$c")"; break; }
    done
fi
[ -n "$ODOO_BIN" ] || { echo "ERROR: no se encontro odoo-bin. Defina ODOO_BIN=/ruta/a/odoo-bin." >&2; exit 1; }

CONF="${CONF:-}"
if [ -z "$CONF" ]; then
    for c in "$HOME/odoo.conf" "$HOME/odoo/odoo.conf" /etc/odoo/odoo.conf /etc/odoo/odoo-server.conf; do
        [ -f "$c" ] && { CONF="$c"; break; }
    done
fi

if [ -x "$ODOO_BIN" ]; then RUNNER=("$ODOO_BIN"); else RUNNER=(python3 "$ODOO_BIN"); fi
ARGS=()
[ -n "$CONF" ] && ARGS+=(-c "$CONF")
ARGS+=(-d "$DB" -u "$MODULE" --stop-after-init --no-http --log-level=warn)
[ -n "${PGHOST:-}" ] && ARGS+=(--db_host="$PGHOST")
[ -n "${PGUSER:-}" ] && ARGS+=(--db_user="$PGUSER")

echo "binario: $ODOO_BIN" >&2
echo "config:  ${CONF:-ninguna}" >&2
echo "base:    $DB" >&2
"${RUNNER[@]}" "${ARGS[@]}"
