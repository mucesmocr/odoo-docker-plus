cat > /tmp/fixbal_bac1_dm.py <<'PYEOF'
#!/usr/bin/env python3
"""Deja el saldo real de un diario bancario en el valor confirmado.

Se ejecuta dentro de `odoo shell`, nunca con python suelto:

    odoo shell -c /etc/odoo/odoo.conf -d <base> --no-http --log-level=error < este_script.py

Configuracion por variables de entorno:

    JOURNAL_CODE=          OBLIGATORIO. codigo del diario (account.journal.code).
                           Ej.: BAC1 = BAC CRC MR, BNK5 = BCR CRC LP.
    COMPANY_ID=            id de compañia; vacio = buscar por codigo en todas
    TARGET_BALANCE=0       saldo confirmado que debe quedar en la cuenta de banco
    ADJUST_DATE=           fecha del asiento de ajuste; vacio = hoy
    ADJUST_REF=            referencia del asiento; vacio = "Ajuste saldo <fecha>"
    COUNTERPART_CODE=0.380001   cuenta de contrapartida del ajuste (equity)
    INBOUND_ACCOUNT_CODE=0.1111   cuenta outstanding de cobros (se fuerza)
    OUTBOUND_ACCOUNT_CODE=0.1112  cuenta outstanding de pagos (se fuerza)
    FIX_PAYMENT_METHODS=1  1 = fuerza las lineas de metodo de pago a esos codigos
    CREATE_STATEMENT=1     1 = crea extracto con las lineas sin extracto
    DRY_RUN=1              1 = solo diagnostico y rollback; 0 = aplica y commit

Ejemplo BAC CRC MR de Grupo Alvaces:

    JOURNAL_CODE=BAC1 COMPANY_ID=2 DRY_RUN=1 \\
    odoo shell -d "$PGDATABASE" --no-http --log-level=error < este_script.py

Diferencia con odoo19_bank_journal_dashboard.py: aquel solo creaba el extracto
(no movia el mayor). Este ademas crea el asiento "Ajuste saldo" que lleva la
cuenta de banco al saldo confirmado, que es lo que se hizo en BAC1.

El tablero (`current_statement_balance`, `account_balance`) es un campo
calculado NO almacenado: no hay nada que "recalcular" de forma persistente.
Lo que se corrige son sus entradas y luego se limpia la cache.
"""

import os

from odoo import fields

JOURNAL_CODE = os.environ.get('JOURNAL_CODE', 'BAC1').strip()
COMPANY_ID = os.environ.get('COMPANY_ID', '7').strip()
TARGET_BALANCE = float(os.environ.get('TARGET_BALANCE', '0') or 0)
ADJUST_DATE = os.environ.get('ADJUST_DATE', '').strip()
ADJUST_REF = os.environ.get('ADJUST_REF', '').strip()
COUNTERPART_CODE = os.environ.get('COUNTERPART_CODE', '0.380001').strip()
INBOUND_CODE = os.environ.get('INBOUND_ACCOUNT_CODE', '0.1111').strip()
OUTBOUND_CODE = os.environ.get('OUTBOUND_ACCOUNT_CODE', '0.1112').strip()
FIX_PAYMENT_METHODS = os.environ.get('FIX_PAYMENT_METHODS', '1').strip() in ('1', 'true', 'True')
CREATE_STATEMENT = os.environ.get('CREATE_STATEMENT', '1').strip() in ('1', 'true', 'True')
DRY_RUN = os.environ.get('DRY_RUN', '1').strip() not in ('0', 'false', 'False', '')

TOLERANCE = 0.005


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


def account_balance(account):
    return sum(env['account.move.line'].with_company(account.company_ids[:1]).search([
        ('account_id', '=', account.id),
        ('parent_state', '=', 'posted'),
    ]).mapped('balance'))


# --------------------------------------------------------------------------
# 1. Localizar el diario
# --------------------------------------------------------------------------
if not JOURNAL_CODE:
    raise SystemExit(
        'ERROR: falta JOURNAL_CODE. Es obligatorio para no tocar el diario equivocado.\n'
        '  Ej.: JOURNAL_CODE=BAC1 COMPANY_ID=2 DRY_RUN=1 odoo shell ... < este_script.py\n'
        '  BAC1 = BAC CRC MR | BNK5 = BCR CRC LP'
    )

domain = [('code', '=', JOURNAL_CODE)]
if COMPANY_ID:
    domain.append(('company_id', '=', int(COMPANY_ID)))
journals = env['account.journal'].search(domain)
if not journals:
    raise SystemExit('ERROR: no existe diario con code=%r company=%r'
                     % (JOURNAL_CODE, COMPANY_ID or 'cualquiera'))
if len(journals) > 1:
    print('AVISO: %d diarios con code=%s; se procesan todos:' % (len(journals), JOURNAL_CODE))
    for j in journals:
        print('   id=%s company=%s (%s)' % (j.id, j.company_id.id, j.company_id.name))

print('DRY_RUN=%s TARGET_BALANCE=%s FIX_PAYMENT_METHODS=%s CREATE_STATEMENT=%s'
      % (DRY_RUN, money(TARGET_BALANCE), FIX_PAYMENT_METHODS, CREATE_STATEMENT))

for journal in journals:
    # default_account_id tiene check_company: sin with_company devuelve False
    # cuando el usuario no esta en esa compañia.
    journal = journal.with_company(journal.company_id)
    company = journal.company_id
    bank_account = journal.default_account_id
    print('\n=== Diario %s %s | company %s (%s) | cuenta %s %s ==='
          % (journal.id, journal.code, company.id, company.name,
             bank_account.code or bank_account.id, bank_account.name or ''))
    if not bank_account:
        print('  ERROR: el diario no tiene cuenta por defecto; se omite.')
        continue

    Account = env['account.account'].with_company(company)
    show(journal, 'antes')
    balance_before = account_balance(bank_account)
    print('  saldo contable cuenta %s = %s | objetivo = %s'
          % (bank_account.code, money(balance_before), money(TARGET_BALANCE)))

    # ----------------------------------------------------------------------
    # 2. Lineas de metodo de pago: se fuerzan a los codigos configurados
    #    (INBOUND_ACCOUNT_CODE / OUTBOUND_ACCOUNT_CODE), no solo las que
    #    apuntan a la cuenta de banco. Asi tambien se corrigen las que quedaron
    #    en otra cuenta outstanding equivocada (p. ej. 0.1113 o 0.1115).
    #    Se resuelven por CODIGO, no por nombre traducido: con contexto es_CR
    #    "Outstanding Receipts" se llama "Recibos pendientes" y la busqueda
    #    por nombre devuelve 0 resultados.
    # ----------------------------------------------------------------------
    if FIX_PAYMENT_METHODS:
        pmls = env['account.payment.method.line'].with_company(company).search(
            [('journal_id', '=', journal.id)])
        print('  lineas de metodo de pago: %d' % len(pmls))
        fixed_pml = 0
        for line in pmls:
            inbound = line.payment_method_id.payment_type == 'inbound'
            code = INBOUND_CODE if inbound else OUTBOUND_CODE
            current = line.payment_account_id
            if current and current.code == code:
                print('    id=%s %s -> %s (sin cambio)'
                      % (line.id, line.payment_method_id.payment_type, current.code))
                continue
            target = Account.search([
                ('code', '=', code),
                ('account_type', '=', 'asset_current'),
            ], limit=1)
            if not target:
                print('    ERROR: no existe cuenta %s (asset_current) en company %s; '
                      'se omite la linea %s' % (code, company.id, line.id))
                continue
            print('    id=%s %s: %s -> %s %s'
                  % (line.id, line.payment_method_id.payment_type,
                     current.code or '(vacia)', target.code, target.name))
            line.payment_account_id = target
            fixed_pml += 1
    else:
        fixed_pml = 0
        print('  lineas de metodo de pago: omitidas (FIX_PAYMENT_METHODS=0)')

    # ----------------------------------------------------------------------
    # 3. Recalcular outstanding_account_id en los pagos historicos
    #    (campo calculado y almacenado: = payment_method_line_id.payment_account_id)
    # ----------------------------------------------------------------------
    pays = env['account.payment'].with_company(company).search([
        ('journal_id', '=', journal.id),
        ('outstanding_account_id', '=', bank_account.id),
    ])
    print('  pagos con outstanding_account_id = %s: %d' % (bank_account.code, len(pays)))
    if pays:
        pays._compute_outstanding_account_id()
        print('    recalculados: %d' % len(pays))

    # ----------------------------------------------------------------------
    # 4. Asiento "Ajuste saldo" para llevar la cuenta al saldo confirmado
    # ----------------------------------------------------------------------
    delta = round(TARGET_BALANCE - balance_before, 2)
    adjust_date = fields.Date.to_date(ADJUST_DATE) if ADJUST_DATE else fields.Date.context_today(journal)
    adjust_ref = ADJUST_REF or 'Ajuste saldo %s' % adjust_date
    created_stl = None

    if abs(delta) <= TOLERANCE:
        print('  ajuste: no hace falta, el saldo ya es %s' % money(balance_before))
    else:
        counterpart = Account.search([
            ('code', '=', COUNTERPART_CODE),
        ], limit=1)
        if not counterpart:
            print('  ERROR: no existe la cuenta de contrapartida %s en company %s; '
                  'no se crea el ajuste.' % (COUNTERPART_CODE, company.id))
        else:
            print('  ajuste: %s -> %s (delta %s) contra %s %s, fecha %s'
                  % (money(balance_before), money(TARGET_BALANCE), money(delta),
                     counterpart.code, counterpart.name, adjust_date))
            created_stl = env['account.bank.statement.line'].with_company(company).create({
                'journal_id': journal.id,
                'date': adjust_date,
                'payment_ref': adjust_ref,
                'amount': delta,
                'counterpart_account_id': counterpart.id,
            })
            print('    linea de extracto creada id=%s asiento=%s'
                  % (created_stl.id, created_stl.move_id.name))

    # ----------------------------------------------------------------------
    # 5. Extracto con las lineas sin extracto
    # ----------------------------------------------------------------------
    stl = env['account.bank.statement.line'].with_company(company).search(
        [('journal_id', '=', journal.id)])
    statements = env['account.bank.statement'].with_company(company).search(
        [('journal_id', '=', journal.id)])
    unlinked = stl.filtered(lambda s: not s.statement_id)
    print('  lineas de extracto: %d | extractos: %d | sin extracto: %d'
          % (len(stl), len(statements), len(unlinked)))

    if unlinked and CREATE_STATEMENT:
        lines_sum = sum(unlinked.mapped('amount'))
        balance_start = round(TARGET_BALANCE - lines_sum, 2)
        dates = [d for d in (unlinked.mapped('date') + unlinked.move_id.mapped('date')) if d]
        st_date = max(dates) if dates else fields.Date.context_today(journal)
        st = env['account.bank.statement'].with_company(company).create({
            'name': '%s %s' % (journal.code, st_date),
            'journal_id': journal.id,
            'company_id': company.id,
            'date': st_date,
            'balance_start': balance_start,
            'balance_end_real': TARGET_BALANCE,
            'first_line_index': min(unlinked.mapped('internal_index')),
        })
        unlinked.write({'statement_id': st.id})
        print('    extracto creado id=%s start=%s end_real=%s lineas=%d'
              % (st.id, money(balance_start), money(TARGET_BALANCE), len(unlinked)))
    elif unlinked:
        print('    AVISO: quedan %d lineas sin extracto (CREATE_STATEMENT=0)' % len(unlinked))

    # ----------------------------------------------------------------------
    # 6. Verificacion
    # ----------------------------------------------------------------------
    env.flush_all()
    env.invalidate_all()
    env.registry.clear_cache()
    journal = env['account.journal'].browse(journal.id).with_company(company)
    show(journal, 'despues')
    balance_after = account_balance(bank_account)
    remaining = env['account.payment'].with_company(company).search_count([
        ('journal_id', '=', journal.id),
        ('outstanding_account_id', '=', bank_account.id),
    ])
    print('  cuenta %s = %s | pagos con esa cuenta = %d | pml corregidas = %d'
          % (bank_account.code, money(balance_after), remaining, fixed_pml))
    if abs(balance_after - TARGET_BALANCE) > TOLERANCE:
        print('  AVISO: el saldo contable %s no coincide con el objetivo %s'
              % (money(balance_after), money(TARGET_BALANCE)))

if DRY_RUN:
    env.cr.rollback()
    print('\nDRY_RUN: rollback, no se escribio nada.')
else:
    env.cr.commit()
    print('\nCOMMIT OK.')
PYEOF
