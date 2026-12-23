# Replicar y recalcular el tablero de un diario bancario en Odoo.sh (producción)

Runbook para llevar a producción el ajuste que se hizo en `mucesmo_alvaces_test_nofs`
sobre el diario `BCR CRC LP` (BNK5), cuyo tablero mostraba `-1.233.981,40` en lugar
de `1.547.070,66`.

Script: [`scripts/odoo19_bank_journal_dashboard.py`](../scripts/odoo19_bank_journal_dashboard.py)

---

## 1. Entender qué se recalcula (y qué no)

`current_statement_balance` y `account_balance` son campos **calculados y no
almacenados** (`account/models/account_journal_dashboard.py`). No existe una tabla
que "recalcular": el número se arma en cada lectura con esta fórmula:

```
account_balance = balance_end_real del último extracto
                + líneas de extracto sin extracto (internal_index >= first_line_index)
                + pagos directos (pagos conciliados cuyo outstanding_account_id
                                  es la cuenta por defecto del diario)
```

Por eso "recalcular el tablero" significa corregir esas tres entradas y limpiar
caché. Si el número sigue mal después de corregir datos, es caché del navegador o
del registro, no un campo almacenado desactualizado.

Las tres causas que se encontraron en la base de prueba:

| Causa | Efecto en el tablero |
|---|---|
| El diario no tenía ningún `account.bank.statement` | Arranca en 0 y suma las 278 líneas como no conciliadas (-4.460.638,61) |
| Líneas de método de pago con `payment_account_id` = cuenta de banco | Los pagos nacen con `outstanding_account_id` = banco |
| 161 pagos históricos con `outstanding_account_id` = cuenta de banco | Doble conteo: -2.781.052,06 sobre un saldo que ya los incluía |
| 12 líneas del diario MISC en la cuenta de banco | 6.421,61 de "operaciones diversas" y saldo contable inflado |

---

## 2. Antes de tocar producción

1. **Ensaya en staging.** En Odoo.sh: pestaña *Branches* → tu rama staging →
   *Restore* desde el backup de producción. Nunca estrenes el script en producción.
2. **Backup manual** de producción: *Backups* → *Create Backup* (dump + filestore).
   Anota el nombre; es el punto de retorno.
3. **Ventana sin usuarios.** El script escribe `account.payment` y
   `account.payment.method.line`. Con usuarios creando pagos a la vez puede haber
   bloqueos o carreras. Idealmente fuera de horario.
4. **Averigua el código del diario en producción.** No asumas que el id es 32:

   ```sql
   SELECT j.id, j.code, j.company_id, c.name, j.default_account_id
     FROM account_journal j JOIN res_company c ON c.id = j.company_id
    WHERE j.code = 'BNK5';
   ```

---

## 3. Ejecutar el script en Odoo.sh

### 3.1 Abrir el shell

**Opción A — shell web (recomendada).** Odoo.sh → tu proyecto → rama `production`
→ pestaña *Shell*. Ya viene autenticado contra la base de producción.

**Opción B — SSH.**

```bash
ssh <proyecto>@<host>.odoo.sh          # datos en Odoo.sh → Connect
odoo-bin shell -d "$PGDATABASE" --no-http --log-level=error
```

En Odoo.sh no hace falta `--db_host/--db_user/--db_password`: los toma del entorno.
No imprimas esas variables.

### 3.2 Subir el script

En el shell web, crea el archivo y pega el contenido del script:

```bash
cat > /tmp/fixdash.py <<'PYEOF'
# ... contenido de scripts/odoo19_bank_journal_dashboard.py ...
PYEOF
```

O por SSH:

```bash
scp scripts/odoo19_bank_journal_dashboard.py <proyecto>@<host>.odoo.sh:/tmp/fixdash.py
```

### 3.3 Dry-run (obligatorio primero)

```bash
JOURNAL_CODE=BNK5 COMPANY_ID=1 DRY_RUN=1 \
  odoo-bin shell -d "$PGDATABASE" --no-http --log-level=error < /tmp/fixdash.py
```

Termina con `DRY_RUN: rollback, no se escribio nada.` Revisa que:

- la cuenta por defecto mostrada sea la correcta del diario;
- las líneas de método de pago que va a cambiar sean las esperadas;
- el número de pagos a recalcular tenga sentido;
- `[despues] account_balance` sea el saldo que esperas.

### 3.4 Aplicar

```bash
JOURNAL_CODE=BNK5 COMPANY_ID=1 DRY_RUN=0 \
  odoo-bin shell -d "$PGDATABASE" --no-http --log-level=error < /tmp/fixdash.py
```

Debe terminar con `COMMIT OK.` y `[despues] account_balance=₡ 1,547,070.66`.

### 3.5 Si el diario no tiene extracto

Solo si el dry-run reporta `extractos: 0`, añade el extracto con el saldo final
confirmado por el banco:

```bash
JOURNAL_CODE=BNK5 COMPANY_ID=1 DRY_RUN=0 CREATE_STATEMENT=1 BALANCE_END_REAL=1547070.66 \
  odoo-bin shell -d "$PGDATABASE" --no-http --log-level=error < /tmp/fixdash.py
```

`BALANCE_START` se deduce (`end_real - suma de líneas`) si no lo pasas. Verifica
después que `balance_end = balance_end_real` en el extracto creado.

---

## 4. Verificación independiente (SQL)

Ejecuta en el mismo shell con `psql "$PGDATABASE"`:

```sql
-- 1. El tablero, replicado en SQL puro
WITH st AS (
  SELECT id, balance_end_real, first_line_index FROM account_bank_statement
   WHERE journal_id = 32 AND company_id = 1 AND first_line_index IS NOT NULL
   ORDER BY date DESC, id DESC LIMIT 1
), unlinked AS (
  SELECT COALESCE(SUM(stl.amount), 0) amt
    FROM account_bank_statement_line stl
    JOIN account_move mv ON mv.id = stl.move_id
   WHERE stl.statement_id IS NULL AND mv.state <> 'cancel'
     AND stl.journal_id = 32 AND stl.company_id = 1
     AND stl.internal_index >= COALESCE((SELECT first_line_index FROM st), '')
), direct AS (
  SELECT COALESCE(SUM(CASE WHEN p.payment_type = 'outbound' THEN -p.amount ELSE p.amount END), 0) amt
    FROM account_payment p
    JOIN account_move mv ON mv.origin_payment_id = p.id
    JOIN account_journal jj ON jj.id = mv.journal_id
   WHERE p.is_matched IS TRUE AND mv.state = 'posted'
     AND p.journal_id = 32 AND p.company_id = 1
     AND p.outstanding_account_id = jj.default_account_id
)
SELECT ROUND((SELECT balance_end_real FROM st)::numeric, 2) AS balance_end_real,
       ROUND((SELECT amt FROM unlinked)::numeric, 2)        AS unlinked,
       ROUND((SELECT amt FROM direct)::numeric, 2)          AS direct_payments,
       ROUND(((SELECT balance_end_real FROM st)
            + (SELECT amt FROM unlinked)
            + (SELECT amt FROM direct))::numeric, 2)        AS account_balance;

-- 2. Saldo contable de la cuenta de banco
SELECT ROUND(SUM(balance)::numeric, 2) FROM account_move_line
 WHERE account_id = 221 AND parent_state = 'posted';

-- 3. Pagos que aún apuntan a la cuenta de banco (debe ser 0)
SELECT COUNT(*) FROM account_payment
 WHERE journal_id = 32 AND outstanding_account_id = 221;

-- 4. Extracto consistente
SELECT id, balance_start, balance_end, balance_end_real,
       balance_end = balance_end_real AS ok
  FROM account_bank_statement WHERE journal_id = 32;
```

Esperado tras el ajuste: `account_balance = 1547070.66`, `unlinked = 0`,
`direct_payments = 0`, cuenta `221 = 1547070.66`, pagos restantes `0`.

---

## 5. Invalidar caché

El tablero se sirve desde `ir.ui.view`/assets y el kanban cachea en el navegador:

1. En el shell: `env.registry.clear_cache()` (el script ya lo hace).
2. En el navegador: recarga forzada (Cmd+Shift+R / Ctrl+F5).
3. Si persiste: *Ajustes → Técnico → Vistas* no aplica; prueba en ventana privada
   para descartar caché de sesión.

---

## 6. Reversión

| Cambio | Cómo revertir |
|---|---|
| `payment_account_id` de las líneas de método de pago | Volver a poner la cuenta de banco en *Diario → Configuración → Métodos de pago* |
| `outstanding_account_id` de los pagos | Es calculado: al revertir la línea de método de pago, recalcular con `pays._compute_outstanding_account_id()` |
| Extracto creado | Borrar el `account.bank.statement` (solo si no está conciliado) |
| Todo | Restaurar el backup del paso 2 |

El script es idempotente: una segunda ejecución no cambia nada y lo reporta como
`(sin cambio)` / `pagos ... : 0`.

---

## 7. Qué queda fuera de este script

- **Conciliación de las 271 líneas.** No se automatiza: 274 de 278 líneas tienen
  múltiples candidatos por importe. Requiere matching manual o asistido.
- **Reclasificación de líneas de otros diarios** en la cuenta de banco (los
  6.421,61 del diario MISC). Es un asiento contable, no un ajuste de tablero;
  hazlo con un asiento de reclasificación revisado por contabilidad.
