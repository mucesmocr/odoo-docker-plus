#!/usr/bin/env python3
"""Deja en cada factura de proveedor su propio numero y fecha de referencia.

Version para Odoo.sh. Se ejecuta dentro de `odoo shell`, nunca con python suelto:

    odoo shell -d "$PGDATABASE" --no-http --log-level=error < este_script.py

En Odoo.sh el shell ya trae la conexion a la base, por eso no se pasan
--db_host/--db_user/--db_password. Desde el terminal web:

    cd ~/src/user/<repo>
    DRY_RUN=1 ONLY=heredado odoo shell -d "$PGDATABASE" --no-http --log-level=error \
        < scripts/odoo19_cr_not_loaded_invoice_fix_odoo_sh.py

O con el envoltorio, que ademas exige CONFIRM=1 para escribir:

    ./scripts/odoo19_cr_not_loaded_invoice_fix_odoo_sh.sh

Configuracion por variables de entorno:

    ONLY=ambos            vacia | heredado | fecha | ambos
                          vacia    = not_loaded_invoice vacio
                          heredado = not_loaded_invoice apunta a otra factura
                          fecha    = el numero es propio pero la fecha no
                          ambos    = vacia + heredado + fecha (por defecto)
    MOVE_NAMES=           lista separada por comas de account.move.name a procesar;
                          vacio = todas las que cumplan ONLY
    LIMIT=0               maximo de facturas a procesar; 0 = sin limite
    INCLUDE_ACCEPTED=0    1 = incluye facturas ya aceptadas por Hacienda
    SYNC_FIELD_METADATA=1 1 = deja ir_model_fields.copied=False en los dos campos
    BATCH_SIZE=500        commit cada N facturas corregidas; 0 = un solo commit al final
    DRY_RUN=1             1 = solo diagnostico y rollback; 0 = aplica y commit

Ejemplo:

    ONLY=heredado DRY_RUN=1 odoo shell -d "$PGDATABASE" --no-http --log-level=error \
        < este_script.py

Cada write va en su propio try/except: asientos historicos desbalanceados lanzan
"El asiento no esta balanceado" y se reportan sin abortar el resto.

Ojo: corregir el dato no regenera el XML ya aceptado por Hacienda. Si la factura
esta en state_tributacion='aceptado', el comprobante enviado conserva la
referencia anterior; para cambiarla hay que reenviar el FEC aparte.
"""

import os

ONLY = os.environ.get('ONLY', 'ambos').strip().lower() or 'ambos'
TIPO_DOCUMENTO = os.environ.get('TIPO_DOCUMENTO', 'FEC').strip().upper()
MOVE_NAMES = [n.strip() for n in os.environ.get('MOVE_NAMES', '').split(',') if n.strip()]
LIMIT = int(os.environ.get('LIMIT', '0') or 0)
INCLUDE_ACCEPTED = os.environ.get('INCLUDE_ACCEPTED', '0').strip() in ('1', 'true', 'True')
SYNC_FIELD_METADATA = os.environ.get('SYNC_FIELD_METADATA', '1').strip() in ('1', 'true', 'True')
BATCH_SIZE = int(os.environ.get('BATCH_SIZE', '500') or 0)
DRY_RUN = os.environ.get('DRY_RUN', '1').strip() not in ('0', 'false', 'False', '')

if ONLY not in ('vacia', 'heredado', 'fecha', 'ambos'):
    raise SystemExit('ERROR: ONLY debe ser vacia, heredado, fecha o ambos (recibido %r)' % ONLY)

print('base de datos: %s' % env.cr.dbname)
print('DRY_RUN=%s ONLY=%s TIPO_DOCUMENTO=%s INCLUDE_ACCEPTED=%s SYNC_FIELD_METADATA=%s LIMIT=%s '
      'BATCH_SIZE=%s MOVE_NAMES=%s'
      % (DRY_RUN, ONLY, TIPO_DOCUMENTO or 'todos', INCLUDE_ACCEPTED, SYNC_FIELD_METADATA,
         LIMIT or 'sin limite', BATCH_SIZE or 'un solo commit', MOVE_NAMES or 'todas'))

# --- metadatos del campo ---------------------------------------------------
# `copied` en ir_model_fields se escribe al instalar/actualizar el modulo, no al
# reiniciar el servidor: puede quedar en True aunque el codigo ya diga copy=False.
if SYNC_FIELD_METADATA:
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

# --- facturas --------------------------------------------------------------
domain = [
    ('move_type', 'in', ('in_invoice', 'in_refund')),
    ('state', '=', 'posted'),
]
# Solo las facturas que se envian a Hacienda como FEC (boton "Send FEC").
# El resto (FE, CCE, TE) no usa esta referencia y no debe tocarse.
if TIPO_DOCUMENTO and TIPO_DOCUMENTO != 'TODOS':
    domain.append(('tipo_documento', '=', TIPO_DOCUMENTO))
if MOVE_NAMES:
    domain.append(('name', 'in', MOVE_NAMES))
if not INCLUDE_ACCEPTED:
    domain.append(('state_tributacion', '!=', 'aceptado'))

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
for move in moves:
    vacia = not move.not_loaded_invoice
    heredada = bool(move.not_loaded_invoice) and move.not_loaded_invoice != move.name
    fecha_ajena = (not vacia and not heredada
                   and bool(move.not_loaded_invoice_date)
                   and move.not_loaded_invoice_date != move.invoice_date)
    if ONLY == 'vacia' and not vacia:
        skipped += 1
        continue
    if ONLY == 'heredado' and not heredada:
        skipped += 1
        continue
    if ONLY == 'fecha' and not fecha_ajena:
        skipped += 1
        continue
    if not vacia and not heredada and not fecha_ajena:
        skipped += 1
        continue

    caso = 'VACIA' if vacia else ('HEREDADO' if heredada else 'FECHA')
    vals = {}
    if move.not_loaded_invoice != move.name:
        vals['not_loaded_invoice'] = move.name
    if move.not_loaded_invoice_date != move.invoice_date:
        vals['not_loaded_invoice_date'] = move.invoice_date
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
