#!/usr/bin/env python3
"""Recalcula el tablero de un diario bancario en Odoo 19.

Se ejecuta dentro de `odoo shell`, nunca con python suelto:

    odoo shell -c /etc/odoo/odoo.conf -d <base> --no-http --log-level=error < este_script.py

Configuracion por variables de entorno:

    JOURNAL_CODE=         OBLIGATORIO. codigo del diario (account.journal.code).
                          Ej.: BNK5 = BCR CRC LP, BNK2 = BNCR CRC LP.
    COMPANY_ID=           id de compañia; vacio = buscar por codigo en todas
    DRY_RUN=1             1 = solo diagnostico y rollback; 0 = aplica y commit
    CREATE_STATEMENT=0    1 = crea extracto si el diario no tiene ninguno
    BALANCE_END_REAL=     saldo final confirmado, obligatorio si CREATE_STATEMENT=1
    BALANCE_START=        saldo inicial del extracto; vacio = se deduce

Ejemplo para BNCR CRC LP de LA PROVEEDURIA DIGITAL:

    JOURNAL_CODE=BNK2 COMPANY_ID=1 DRY_RUN=1 CREATE_STATEMENT=1 \\
    BALANCE_END_REAL=5598249.08 \\
    odoo shell -d "$PGDATABASE" --no-http --log-level=error < este_script.py

El tablero (`current_statement_balance`, `account_balance`) es un campo
calculado NO almacenado: no hay nada que "recalcular" de forma persistente.
Lo que se corrige son sus entradas y luego se limpia la cache.
"""

import os

from odoo import fields

JOURNAL_CODE = os.environ.get('JOURNAL_CODE', '').strip()
COMPANY_ID = os.environ.get('COMPANY_ID', '').strip()
DRY_RUN = os.environ.get('DRY_RUN', '1').strip() not in ('0', 'false', 'False', '')
CREATE_STATEMENT = os.environ.get('CREATE_STATEMENT', '0').strip() in ('1', 'true', 'True')
BALANCE_END_REAL = os.environ.get('BALANCE_END_REAL', '').strip()
BALANCE_START = os.environ.get('BALANCE_START', '').strip()


def money(value):
    return '{:,.2f}'.format(value or 0.0)


def dashboard(journal):
    """Devuelve el dict que renderiza la tarjeta del kanban."""
    journal.invalidate_recordset()
    env.registry.clear_cache()
    return journal._get_journal_dashboard_data_batched()[journal.id]


def show(journal, label):
    d = dashboard(journal)
    print('  [%s] account_balance=%s last_balance=%s misc=%s (%s) to_reconcile=%s'
          % (label, d['account_balance'], d['last_balance'],
             d['misc_operations_balance'], d['nb_misc_operations'],
             d['number_to_reconcile']))


# --------------------------------------------------------------------------
# 1. Localizar el diario
# --------------------------------------------------------------------------
if not JOURNAL_CODE:
    raise SystemExit(
        'ERROR: falta JOURNAL_CODE. Es obligatorio para no tocar el diario equivocado.\n'
        '  Ej.: JOURNAL_CODE=BNK2 COMPANY_ID=1 DRY_RUN=1 odoo shell ... < este_script.py\n'
        '  BNK5 = BCR CRC LP | BNK2 = BNCR CRC LP'
    )

domain = [('code', '=', JOURNAL_CODE)]
if COMPANY_ID:
    domain.append(('company_id', '=', int(COMPANY_ID)))
journals = env['account.journal'].search(domain)
if not journals:
    raise SystemExit('ERROR: no existe diario con code=%r company=%r' % (JOURNAL_CODE, COMPANY_ID or 'cualquiera'))
if len(journals) > 1:
    print('AVISO: %d diarios con code=%s; se procesan todos:' % (len(journals), JOURNAL_CODE))
    for j in journals:
        print('   id=%s company=%s (%s)' % (j.id, j.company_id.id, j.company_id.name))

print('DRY_RUN=%s CREATE_STATEMENT=%s' % (DRY_RUN, CREATE_STATEMENT))

for journal in journals:
    # default_account_id tiene check_company: sin with_company devuelve False
    # cuando el usuario no esta en esa compañia.
    journal = journal.with_company(journal.company_id)
    bank_account = journal.default_account_id
    print('\n=== Diario %s %s | company %s (%s) | cuenta %s ==='
          % (journal.id, journal.code, journal.company_id.id,
             journal.company_id.name, bank_account.code or bank_account.id))
    if not bank_account:
        print('  ERROR: el diario no tiene cuenta por defecto; se omite.')
        continue

    show(journal, 'antes')

    # ----------------------------------------------------------------------
    # 2. Lineas de metodo de pago que apuntan a la propia cuenta de banco
    # ----------------------------------------------------------------------
    pmls = env['account.payment.method.line'].with_company(journal.company_id).search(
        [('journal_id', '=', journal.id)])
    print('  lineas de metodo de pago: %d' % len(pmls))
    fixed_pml = 0
    Account = env['account.account'].with_company(journal.company_id)
    for line in pmls:
        if line.payment_account_id != bank_account:
            print('    id=%s %s -> %s (sin cambio)'
                  % (line.id, line.payment_method_id.payment_type, line.payment_account_id.code))
            continue
        inbound = line.payment_method_id.payment_type == 'inbound'
        target = Account.search([
            *Account._check_company_domain(journal.company_id),
            ('account_type', '=', 'asset_current'),
            ('name', 'ilike', 'Outstanding Receipts' if inbound else 'Outstanding Payments'),
        ], limit=1)
        if not target or not target.code:
            print('    ERROR: no hay cuenta outstanding con codigo para %s en company %s; se omite la linea %s'
                  % (line.payment_method_id.payment_type, journal.company_id.id, line.id))
            continue
        print('    id=%s %s: %s -> %s %s'
              % (line.id, line.payment_method_id.payment_type,
                 line.payment_account_id.code, target.code, target.name))
        line.payment_account_id = target
        fixed_pml += 1

    # ----------------------------------------------------------------------
    # 3. Recalcular outstanding_account_id en los pagos historicos
    #    (campo calculado y almacenado: = payment_method_line_id.payment_account_id)
    # ----------------------------------------------------------------------
    pays = env['account.payment'].with_company(journal.company_id).search([
        ('journal_id', '=', journal.id),
        ('outstanding_account_id', '=', bank_account.id),
    ])
    print('  pagos con outstanding_account_id = %s: %d' % (bank_account.code, len(pays)))
    if pays:
        pays._compute_outstanding_account_id()
        print('    recalculados: %d' % len(pays))

    # ----------------------------------------------------------------------
    # 4. Extracto: sin el, el tablero arranca en 0 y suma todo como no conciliado
    # ----------------------------------------------------------------------
    stl = env['account.bank.statement.line'].with_company(journal.company_id).search(
        [('journal_id', '=', journal.id)])
    statements = env['account.bank.statement'].with_company(journal.company_id).search(
        [('journal_id', '=', journal.id)])
    print('  lineas de extracto: %d | extractos: %d' % (len(stl), len(statements)))
    if not statements and stl and CREATE_STATEMENT:
        if not BALANCE_END_REAL:
            print('    ERROR: CREATE_STATEMENT=1 requiere BALANCE_END_REAL; se omite.')
        else:
            end_real = float(BALANCE_END_REAL)
            lines_sum = sum(stl.mapped('amount'))
            start = float(BALANCE_START) if BALANCE_START else round(end_real - lines_sum, 2)
            # Muchas lineas de extracto no tienen date propio: se usa la del asiento.
            dates = [d for d in (stl.mapped('date') + stl.move_id.mapped('date')) if d]
            st_date = max(dates) if dates else fields.Date.context_today(journal)
            st = env['account.bank.statement'].with_company(journal.company_id).create({
                'name': '%s %s' % (journal.code, st_date),
                'journal_id': journal.id,
                'company_id': journal.company_id.id,
                'date': st_date,
                'balance_start': start,
                'balance_end_real': end_real,
                'first_line_index': min(stl.mapped('internal_index')),
            })
            stl.write({'statement_id': st.id})
            print('    extracto creado id=%s start=%s end_real=%s lineas=%d'
                  % (st.id, money(start), money(end_real), len(stl)))
    elif not statements:
        print('    AVISO: el diario no tiene extractos; el tablero partira de 0.')

    # ----------------------------------------------------------------------
    # 5. Verificacion
    # ----------------------------------------------------------------------
    env.flush_all()
    env.invalidate_all()
    env.registry.clear_cache()
    journal = env['account.journal'].browse(journal.id).with_company(journal.company_id)
    show(journal, 'despues')
    acc_balance = sum(env['account.move.line'].with_company(journal.company_id).search([
        ('account_id', '=', bank_account.id),
        ('parent_state', '=', 'posted'),
    ]).mapped('balance'))
    remaining = env['account.payment'].with_company(journal.company_id).search_count([
        ('journal_id', '=', journal.id),
        ('outstanding_account_id', '=', bank_account.id),
    ])
    print('  cuenta %s = %s | pagos con esa cuenta = %d | pml corregidas = %d'
          % (bank_account.code, money(acc_balance), remaining, fixed_pml))

if DRY_RUN:
    env.cr.rollback()
    print('\nDRY_RUN: rollback, no se escribio nada.')
else:
    env.cr.commit()
    print('\nCOMMIT OK.')
