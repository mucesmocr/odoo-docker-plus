#!/usr/bin/env bash
# Rellena "Numero de factura original no cargado" con el propio numero y fecha de
# cada factura electronica de compra (FEC) que lo tenga vacio.
#
# Un solo archivo: se pega completo en el terminal de Odoo.sh y se ejecuta.
# No necesita el repo, ni docker, ni argumentos.
#
#   bash not_loaded_fill.sh                 # diagnostico, no escribe nada
#   CONFIRM=1 DRY_RUN=0 bash not_loaded_fill.sh
#
# Variables: DRY_RUN (default 1), CONFIRM (obligatorio 1 si DRY_RUN=0),
# ONLY (default vacia), TIPO_DOCUMENTO (default FEC; TODOS = sin filtro),
# INCLUDE_ACCEPTED (default 1), BATCH_SIZE (default 500),
# LIMIT (default 0 = todas), MOVE_NAMES (lista por comas), DB (default $PGDATABASE),
# ODOO_BIN (default: se busca odoo-bin), ODOO_CONF (default: se busca odoo.conf).
#
# La configuracion se incrusta en el archivo Python temporal: no depende de que
# las variables de entorno lleguen al proceso `odoo shell`.
# La contrasena viaja solo en PGPASSWORD, nunca en la linea de comandos.
set -euo pipefail

DRY_RUN="${DRY_RUN:-1}"
ONLY="${ONLY:-vacia}"
TIPO_DOCUMENTO="${TIPO_DOCUMENTO:-FEC}"
INCLUDE_ACCEPTED="${INCLUDE_ACCEPTED:-1}"
BATCH_SIZE="${BATCH_SIZE:-500}"
LIMIT="${LIMIT:-0}"
MOVE_NAMES="${MOVE_NAMES:-}"
DB="${DB:-${PGDATABASE:-}}"

if [ "$DRY_RUN" != "1" ] && [ "${CONFIRM:-0}" != "1" ]; then
    echo "ERROR: DRY_RUN=$DRY_RUN requiere CONFIRM=1 para escribir." >&2
    exit 1
fi

# --- validacion: los valores se incrustan como literales Python -------------
case "$ONLY" in
    vacia|heredado|fecha|ambos) ;;
    *) echo "ERROR: ONLY debe ser vacia, heredado, fecha o ambos (recibido $ONLY)." >&2; exit 1 ;;
esac
case "$TIPO_DOCUMENTO" in
    TODOS|''|[A-Z]*) ;;
    *) echo "ERROR: TIPO_DOCUMENTO invalido: $TIPO_DOCUMENTO." >&2; exit 1 ;;
esac
case "$DRY_RUN" in 0|1) ;; *) echo "ERROR: DRY_RUN debe ser 0 o 1." >&2; exit 1 ;; esac
case "$INCLUDE_ACCEPTED" in 0|1) ;; *) echo "ERROR: INCLUDE_ACCEPTED debe ser 0 o 1." >&2; exit 1 ;; esac
case "$BATCH_SIZE" in ''|*[!0-9]*) echo "ERROR: BATCH_SIZE debe ser numerico." >&2; exit 1 ;; esac
case "$LIMIT" in ''|*[!0-9]*) echo "ERROR: LIMIT debe ser numerico." >&2; exit 1 ;; esac
if [ -n "$MOVE_NAMES" ] && printf '%s' "$MOVE_NAMES" | grep -q '[^A-Za-z0-9/_. ,-]'; then
    echo "ERROR: MOVE_NAMES contiene caracteres no permitidos." >&2
    exit 1
fi

PY=/tmp/not_loaded_fill_$$.py
trap 'rm -f "$PY"' EXIT

{
    echo "ONLY = '$ONLY'"
    echo "TIPO_DOCUMENTO = '$TIPO_DOCUMENTO'"
    echo "MOVE_NAMES = [n.strip() for n in '$MOVE_NAMES'.split(',') if n.strip()]"
    echo "LIMIT = $LIMIT"
    echo "INCLUDE_ACCEPTED = bool($INCLUDE_ACCEPTED)"
    echo "BATCH_SIZE = $BATCH_SIZE"
    echo "DRY_RUN = bool($DRY_RUN)"
} > "$PY"

cat >> "$PY" <<'PYEOF'

print('base de datos: %s' % env.cr.dbname)
print('DRY_RUN=%s ONLY=%s TIPO_DOCUMENTO=%s INCLUDE_ACCEPTED=%s LIMIT=%s BATCH_SIZE=%s MOVE_NAMES=%s'
      % (DRY_RUN, ONLY, TIPO_DOCUMENTO or 'todos', INCLUDE_ACCEPTED, LIMIT or 'sin limite',
         BATCH_SIZE or 'un solo commit', MOVE_NAMES or 'todas'))

env.cr.execute("""
    SELECT name, copied FROM ir_model_fields
     WHERE model = 'account.move'
       AND name IN ('not_loaded_invoice', 'not_loaded_invoice_date')
     ORDER BY name
""")
metadatos = env.cr.fetchall()
desincronizados = [name for name, copied in metadatos if copied]
print('ir_model_fields.copied: %s'
      % ', '.join('%s=%s' % (name, copied) for name, copied in metadatos))
if desincronizados and not DRY_RUN:
    env.cr.execute("""
        UPDATE ir_model_fields
           SET copied = false
         WHERE model = 'account.move'
           AND name IN ('not_loaded_invoice', 'not_loaded_invoice_date')
           AND copied = true
    """)
    print('ir_model_fields.copied corregido en: %s' % ', '.join(desincronizados))
elif desincronizados:
    print('ir_model_fields.copied se corregiria en: %s' % ', '.join(desincronizados))

domain = [
    ('move_type', 'in', ('in_invoice', 'in_refund')),
    ('state', 'in', ('draft', 'posted')),
]
# Solo las facturas que se envian a Hacienda como FEC (boton "Send FEC").
# El resto (FE, CCE, TE) no usa esta referencia y no debe tocarse.
if TIPO_DOCUMENTO and TIPO_DOCUMENTO != 'TODOS':
    domain.append(('tipo_documento', '=', TIPO_DOCUMENTO))
if MOVE_NAMES:
    domain.append(('name', 'in', MOVE_NAMES))
if not INCLUDE_ACCEPTED:
    domain.append(('state_tributacion', 'not in', ('aceptado', 'na')))

# Desglose para que la corrida explique que encontro, aunque no corrija nada.
env.cr.execute("""
    SELECT coalesce(tipo_documento, '(sin tipo)'), state, count(*)
      FROM account_move
     WHERE move_type IN ('in_invoice', 'in_refund')
       AND state IN ('draft', 'posted')
       AND coalesce(not_loaded_invoice, '') = ''
     GROUP BY 1, 2
     ORDER BY 1, 2
""")
print('facturas de compra con la referencia vacia (tipo x estado):')
for tipo, estado, total in env.cr.fetchall():
    print('  %-12s %-8s %d' % (tipo, estado, total))

moves = env['account.move'].search(domain, order='id')
if LIMIT:
    moves = moves[:LIMIT]

print('candidatas: %d' % len(moves))

reference_code = env['reference.code'].search([('code', '=', '04')], limit=1)
reference_document = env['reference.document'].search([('code', '=', '14')], limit=1)
if not reference_code or not reference_document:
    print('AVISO: falta reference.code 04 o reference.document 14; '
          'no se completaran esos campos')

fixed = 0
skipped = 0
failed = 0
aceptadas = 0
fallidas = []
motivos = {}
for move in moves:
    vacia = not move.not_loaded_invoice
    heredada = bool(move.not_loaded_invoice) and move.not_loaded_invoice != move.name
    fecha_ajena = (not vacia and not heredada
                   and bool(move.not_loaded_invoice_date)
                   and move.not_loaded_invoice_date != move.invoice_date)
    if ONLY == 'vacia' and not vacia:
        skipped += 1
        motivos['ya tiene numero'] = motivos.get('ya tiene numero', 0) + 1
        continue
    if ONLY == 'heredado' and not heredada:
        skipped += 1
        motivos['no hereda numero'] = motivos.get('no hereda numero', 0) + 1
        continue
    if ONLY == 'fecha' and not fecha_ajena:
        skipped += 1
        motivos['fecha correcta'] = motivos.get('fecha correcta', 0) + 1
        continue
    if not vacia and not heredada and not fecha_ajena:
        skipped += 1
        motivos['ya correcta'] = motivos.get('ya correcta', 0) + 1
        continue
    # Sin numero asignado (name '/') no hay nada que referenciar todavia.
    if not move.name or move.name == '/':
        skipped += 1
        motivos['sin numero asignado'] = motivos.get('sin numero asignado', 0) + 1
        print('  id=%s (sin numero) [OMITIDA] no se puede referenciar un numero inexistente'
              % move.id)
        continue

    caso = 'VACIA' if vacia else ('HEREDADO' if heredada else 'FECHA')
    fecha = move.invoice_date or move.date
    vals = {}
    if move.not_loaded_invoice != move.name:
        vals['not_loaded_invoice'] = move.name
    if fecha and move.not_loaded_invoice_date != fecha:
        vals['not_loaded_invoice_date'] = fecha
    if not move.reference_code_id and reference_code:
        vals['reference_code_id'] = reference_code.id
    if not move.reference_document_id and reference_document:
        vals['reference_document_id'] = reference_document.id

    print('  id=%s %s [%s] %s/%s -> %s/%s'
          % (move.id, move.name, caso,
             move.not_loaded_invoice or '(vacio)', move.not_loaded_invoice_date or '(vacia)',
             vals.get('not_loaded_invoice', move.not_loaded_invoice),
             vals.get('not_loaded_invoice_date', move.not_loaded_invoice_date)))
    try:
        move.write(vals)
        fixed += 1
        if move.state_tributacion == 'aceptado':
            aceptadas += 1
        if not DRY_RUN and BATCH_SIZE and fixed % BATCH_SIZE == 0:
            env.cr.commit()
            print('    ... commit parcial: %d corregidas' % fixed)
    except Exception as error:
        failed += 1
        fallidas.append(move.name)
        print('    ERROR: %s' % error)

print('\ncorregidas=%d omitidas=%d fallidas=%d aceptadas=%d'
      % (fixed, skipped, failed, aceptadas))
if motivos:
    print('omitidas por motivo: %s'
          % ', '.join('%s=%d' % (k, v) for k, v in sorted(motivos.items())))
if fallidas:
    print('fallidas: %s' % ', '.join(fallidas))
if aceptadas:
    print('AVISO: %d ya estaban aceptadas por Hacienda; el XML enviado conserva la '
          'referencia anterior y solo se corrige el dato en Odoo.' % aceptadas)

if DRY_RUN:
    env.cr.rollback()
    print('DRY_RUN: rollback, no se escribio nada.')
else:
    env.cr.commit()
    print('COMMIT OK.')
PYEOF

# El archivo no lleva secretos (la contrasena va por PGPASSWORD), y el usuario
# `odoo` del contenedor debe poder leerlo tras docker cp.
chmod 644 "$PY"

if [ -z "$DB" ]; then
    echo "ERROR: defina DB o PGDATABASE." >&2
    exit 1
fi

if command -v docker >/dev/null 2>&1 \
   && docker inspect -f '{{.State.Running}}' "${CONTAINER:-odoo19docker}" 2>/dev/null | grep -q true; then
    echo "entorno: docker (${CONTAINER:-odoo19docker}) base=$DB" >&2
    docker cp "$PY" "${CONTAINER:-odoo19docker}:/tmp/not_loaded_fill.py" >/dev/null
    docker exec -i \
        "${CONTAINER:-odoo19docker}" bash -c "odoo shell -c /etc/odoo/odoo.conf -d $DB --db_host=\"\$HOST\" --db_user=\"\$USER\" --db_password=\"\$PASSWORD\" --no-http --log-level=error < /tmp/not_loaded_fill.py"
    exit $?
fi

# --- Odoo.sh ---------------------------------------------------------------
# `odoo` no esta en el PATH: el binario vive en ~/odoo/odoo-bin.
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

# Host, puerto y usuario no son secretos; la contrasena va solo por PGPASSWORD.
CONNECT=()
if [ -n "${PGHOST:-}" ]; then CONNECT+=(--db_host="$PGHOST"); fi
if [ -n "${PGPORT:-}" ]; then CONNECT+=(--db_port="$PGPORT"); fi
if [ -n "${PGUSER:-}" ]; then CONNECT+=(--db_user="$PGUSER"); fi

CONF=()
if [ -n "${ODOO_CONF:-}" ]; then
    CONF=(-c "$ODOO_CONF")
elif [ -f "$HOME/.odoorc" ]; then
    CONF=(-c "$HOME/.odoorc")
fi

echo "entorno: odoo.sh ($ODOO_BIN) base=$DB host=${PGHOST:-socket-local} usuario=${PGUSER:-actual}" >&2
if [ -z "${PGPASSWORD:-}" ] && [ ${#CONNECT[@]} -eq 0 ]; then
    echo "AVISO: sin PGHOST ni PGPASSWORD; se usara el socket local." >&2
fi

"$ODOO_BIN" shell ${CONF[@]+"${CONF[@]}"} -d "$DB" --no-http --log-level=error \
    ${CONNECT[@]+"${CONNECT[@]}"} < "$PY"
