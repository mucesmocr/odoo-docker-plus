#!/usr/bin/env bash
# Rellena "Numero de factura original no cargado" en las facturas de proveedor
# publicadas que lo tienen vacio, con su propio numero y fecha.
#
#   ./scripts/odoo19_cr_not_loaded_invoice_fill_odoo_sh.sh
#
# Es el mismo motor que odoo19_cr_not_loaded_invoice_fix_odoo_sh.sh, con los
# valores por defecto del relleno masivo: ONLY=vacia e INCLUDE_ACCEPTED=1.
# Sirve en Odoo.sh (usa el `odoo` local) y en local (usa odoo19docker).
#
# Variables: DB (default $PGDATABASE o mucesmo_alvaces_test_nofs), DRY_RUN (default 1),
# LIMIT (default 0 = todas), BATCH_SIZE (default 500), MOVE_NAMES, CONTAINER, ODOO_BIN.
# Con DRY_RUN=0 exige CONFIRM=1.
#
# Ejemplos:
#   ./scripts/odoo19_cr_not_loaded_invoice_fill_odoo_sh.sh
#   CONFIRM=1 DRY_RUN=0 ./scripts/odoo19_cr_not_loaded_invoice_fill_odoo_sh.sh
#   CONFIRM=1 DRY_RUN=0 LIMIT=200 ./scripts/odoo19_cr_not_loaded_invoice_fill_odoo_sh.sh
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

export ONLY="${ONLY:-vacia}"
export TIPO_DOCUMENTO="${TIPO_DOCUMENTO:-FEC}"
export INCLUDE_ACCEPTED="${INCLUDE_ACCEPTED:-1}"
export BATCH_SIZE="${BATCH_SIZE:-500}"
export LIMIT="${LIMIT:-0}"

exec "$HERE/odoo19_cr_not_loaded_invoice_fix_odoo_sh.sh"
