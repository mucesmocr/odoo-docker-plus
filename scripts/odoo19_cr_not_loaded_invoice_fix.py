#!/usr/bin/env python3
"""Deja en cada factura de proveedor su propio numero y fecha de referencia.

Se ejecuta dentro de `odoo shell`, nunca con python suelto:

    odoo shell -c /etc/odoo/odoo.conf -d <base> --no-http --log-level=error < este_script.py

Configuracion por variables de entorno:

    ONLY=ambos            vacia | heredado | ambos
                          vacia    = not_loaded_invoice vacio
                          heredado = not_loaded_invoice apunta a otra factura
    MOVE_NAMES=           lista separada por comas de account.move.name a procesar;
                          vacio = todas las que cumplan ONLY
    LIMIT=0               maximo de facturas a procesar; 0 = sin limite
    INCLUDE_ACCEPTED=0    1 = incluye facturas ya aceptadas por Hacienda
    DRY_RUN=1             1 = solo diagnostico y rollback; 0 = aplica y commit

Ejemplo:

    ONLY=heredado DRY_RUN=1 odoo shell -d "$PGDATABASE" --no-http --log-level=error < este_script.py

Cada write va en su propio try/except: asientos historicos desbalanceados lanzan
"El asiento no esta balanceado" y se reportan sin abortar el resto.
"""

import os

ONLY = os.environ.get('ONLY', 'ambos').strip().lower() or 'ambos'
MOVE_NAMES = [n.strip() for n in os.environ.get('MOVE_NAMES', '').split(',') if n.strip()]
LIMIT = int(os.environ.get('LIMIT', '0') or 0)
INCLUDE_ACCEPTED = os.environ.get('INCLUDE_ACCEPTED', '0').strip() in ('1', 'true', 'True')
DRY_RUN = os.environ.get('DRY_RUN', '1').strip() not in ('0', 'false', 'False', '')

if ONLY not in ('vacia', 'heredado', 'ambos'):
    raise SystemExit('ERROR: ONLY debe ser vacia, heredado o ambos (recibido %r)' % ONLY)

domain = [
    ('move_type', 'in', ('in_invoice', 'in_refund')),
    ('state', '=', 'posted'),
]
if MOVE_NAMES:
    domain.append(('name', 'in', MOVE_NAMES))
if not INCLUDE_ACCEPTED:
    domain.append(('state_tributacion', '!=', 'aceptado'))

moves = env['account.move'].search(domain, order='id')
if LIMIT:
    moves = moves[:LIMIT]

print('DRY_RUN=%s ONLY=%s INCLUDE_ACCEPTED=%s LIMIT=%s MOVE_NAMES=%s'
      % (DRY_RUN, ONLY, INCLUDE_ACCEPTED, LIMIT or 'sin limite', MOVE_NAMES or 'todas'))
print('candidatas: %d' % len(moves))

reference_code = env['reference.code'].search([('code', '=', '04')], limit=1)
reference_document = env['reference.document'].search([('code', '=', '14')], limit=1)
if not reference_code or not reference_document:
    print('AVISO: falta reference.code 04 o reference.document 14; '
          'no se completaran esos campos')

fixed = 0
skipped = 0
failed = 0
for move in moves:
    vacia = not move.not_loaded_invoice
    heredada = bool(move.not_loaded_invoice) and move.not_loaded_invoice != move.name
    if ONLY == 'vacia' and not vacia:
        skipped += 1
        continue
    if ONLY == 'heredado' and not heredada:
        skipped += 1
        continue
    if not vacia and not heredada:
        skipped += 1
        continue

    caso = 'VACIA' if vacia else 'HEREDADO'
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
    except Exception as error:
        failed += 1
        print('    ERROR: %s' % error)

print('\ncorregidas=%d omitidas=%d fallidas=%d' % (fixed, skipped, failed))

if DRY_RUN:
    env.cr.rollback()
    print('DRY_RUN: rollback, no se escribio nada.')
else:
    env.cr.commit()
    print('COMMIT OK.')
