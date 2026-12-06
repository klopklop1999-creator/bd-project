-- =====================================================================
-- triggers_functions.sql: серверный код БД кредитного портфеля
-- СУБД: PostgreSQL 14+
-- Запуск: psql -d <база> -f sql/triggers_functions.sql
-- Порядок: после schema.sql, ДО seed.sql и загрузки данных.
--
-- Состав:
--   1. fn_borrower_risk_level      функция: уровень риска заёмщика (HIGH/MEDIUM/LOW)
--   2. tg_loans_income_limit       триггер BEFORE INSERT OR UPDATE: кредит <= 50% дохода
--   3. tg_audit_row (+ маскирование) триггер аудита на таблицах с ПДн и КТ
--   4. tg_audit_log_immutable      защита самого журнала от правок
--   5. sp_bulk_load_mode           процедура: отключение триггеров на время массовой загрузки
--   6. sp_purge_audit_log,
--      sp_purge_expired_pii        процедуры очистки по сроку хранения (5 лет)
--   7. sp_refresh_marts            процедура обновления витрины
-- =====================================================================

SET search_path = lending, public;
SET client_min_messages = warning;   -- без шума от DROP ... IF EXISTS при повторном запуске

-- ---------------------------------------------------------------------
-- 1. Уровень кредитного риска заёмщика
-- ---------------------------------------------------------------------
-- Правила (в порядке приоритета):
--   * есть хотя бы один займ в статусе Charged Off / Default  -> HIGH;
--   * долг > 0, а годовой доход неизвестен или равен 0        -> HIGH;
--   * отношение непогашенного основного долга к годовому доходу:
--         >= 0.40 -> HIGH,   >= 0.20 -> MEDIUM,   иначе LOW;
--   * займов нет                                              -> LOW.
-- Для заёмщика с несколькими займами берётся максимальный из заявленных
-- годовых доходов: он отражает последние сведения при росте дохода.
-- Если заёмщик не существует, функция выбрасывает исключение, а не
-- возвращает «LOW»: иначе опечатка в id выглядела бы как надёжный клиент.
CREATE OR REPLACE FUNCTION fn_borrower_risk_level(p_borrower_id bigint)
RETURNS text
LANGUAGE plpgsql
STABLE
AS $$
DECLARE
    v_loans   integer;
    v_bad     integer;
    v_debt    numeric(16,2);
    v_income  numeric(14,2);
    v_ratio   numeric;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM borrowers WHERE borrower_id = p_borrower_id) THEN
        RAISE EXCEPTION 'Заёмщик с идентификатором % не найден', p_borrower_id
            USING ERRCODE = 'no_data_found';
    END IF;

    SELECT count(*),
           count(*) FILTER (WHERE s.status_name ~* '(charged off|default)'),
           coalesce(sum(p.out_prncp), 0),
           max(l.annual_inc)
      INTO v_loans, v_bad, v_debt, v_income
      FROM loans l
      JOIN loan_statuses s ON s.status_id = l.status_id
      LEFT JOIN loan_payments p ON p.loan_id = l.loan_id
     WHERE l.borrower_id = p_borrower_id;

    IF v_loans = 0 THEN
        RETURN 'LOW';
    END IF;
    IF v_bad > 0 THEN
        RETURN 'HIGH';
    END IF;
    IF v_debt > 0 AND coalesce(v_income, 0) = 0 THEN
        RETURN 'HIGH';
    END IF;
    IF v_debt = 0 THEN
        RETURN 'LOW';
    END IF;

    v_ratio := v_debt / v_income;
    RETURN CASE WHEN v_ratio >= 0.40 THEN 'HIGH'
                WHEN v_ratio >= 0.20 THEN 'MEDIUM'
                ELSE 'LOW' END;
END;
$$;

COMMENT ON FUNCTION fn_borrower_risk_level(bigint) IS
    'Уровень риска заёмщика HIGH/MEDIUM/LOW по отношению непогашенного долга к годовому доходу и наличию дефолтных займов';

-- ---------------------------------------------------------------------
-- 2. Триггер: сумма кредита не более 50% годового дохода
-- ---------------------------------------------------------------------
-- В датасете нет выручки, поэтому правило «≤ 50% выручки» читается как
-- «loan_amnt ≤ 50% annual_inc» (см. data_map.md, раздел «Адаптация заданий»).
-- На UPDATE проверка выполняется только при изменении суммы или дохода,
-- чтобы смена статуса исторического займа не блокировалась старым нарушением.
-- ERRCODE check_violation (23514) позволяет клиентскому коду отличить это
-- нарушение от прочих ошибок.
CREATE OR REPLACE FUNCTION tg_loans_income_limit()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF TG_OP = 'UPDATE'
       AND NEW.loan_amnt  IS NOT DISTINCT FROM OLD.loan_amnt
       AND NEW.annual_inc IS NOT DISTINCT FROM OLD.annual_inc THEN
        RETURN NEW;
    END IF;

    IF NEW.loan_amnt > 0.5 * NEW.annual_inc THEN
        RAISE EXCEPTION
            'Займ % отклонён: сумма % превышает 50%% годового дохода заёмщика (доход %, лимит %)',
            NEW.loan_id, NEW.loan_amnt, NEW.annual_inc, round(0.5 * NEW.annual_inc, 2)
            USING ERRCODE = 'check_violation',
                  HINT    = 'Уменьшите сумму займа или подтвердите больший доход заёмщика',
                  TABLE   = 'loans',
                  COLUMN  = 'loan_amnt';
    END IF;
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_loans_income_limit ON loans;
CREATE TRIGGER trg_loans_income_limit
    BEFORE INSERT OR UPDATE ON loans
    FOR EACH ROW EXECUTE FUNCTION tg_loans_income_limit();

-- ---------------------------------------------------------------------
-- 3. Аудит изменений таблиц с ПДн и коммерческой тайной
-- ---------------------------------------------------------------------
-- Маскирование: журнал читает служба безопасности, и копии паспортов
-- и телефонов в нём создали бы второй, менее защищённый экземпляр ПДн
-- (152-ФЗ ст. 19). Поэтому прямые идентификаторы пишутся в виде маски:
-- видно, что поле изменилось и в какой строке, но не его значение.
CREATE OR REPLACE FUNCTION fn_mask_text(p_value text, p_keep integer DEFAULT 2)
RETURNS text
LANGUAGE sql
IMMUTABLE
AS $$
    SELECT CASE WHEN p_value IS NULL THEN NULL
                WHEN length(p_value) <= p_keep THEN repeat('*', length(p_value))
                ELSE repeat('*', length(p_value) - p_keep) || right(p_value, p_keep)
           END;
$$;

CREATE OR REPLACE FUNCTION fn_mask_audit_row(p_table text, p_row jsonb)
RETURNS jsonb
LANGUAGE plpgsql
IMMUTABLE
AS $$
DECLARE
    v_col text;
    v_cols text[];
BEGIN
    IF p_row IS NULL THEN
        RETURN NULL;
    END IF;

    v_cols := CASE p_table
                  WHEN 'borrower_pii' THEN ARRAY['full_name', 'phone', 'email']
                  WHEN 'guarantors'   THEN ARRAY['full_name', 'phone', 'passport_data']
                  ELSE ARRAY[]::text[]
              END;
    FOREACH v_col IN ARRAY v_cols LOOP
        IF p_row ? v_col THEN
            p_row := jsonb_set(p_row, ARRAY[v_col],
                               to_jsonb(fn_mask_text(p_row ->> v_col)));
        END IF;
    END LOOP;
    RETURN p_row;
END;
$$;

-- Универсальная триггерная функция. Аргументы триггера (TG_ARGV) задают
-- столбцы первичного ключа; для составного ключа значения склеиваются через «|».
-- SECURITY DEFINER: пользователи бизнес-ролей не имеют INSERT на audit_log,
-- запись идёт от имени владельца функции. search_path зафиксирован, чтобы
-- подменой объектов нельзя было перехватить выполнение. Автор изменения берётся
-- из session_user: current_user внутри SECURITY DEFINER равен владельцу функции.
CREATE OR REPLACE FUNCTION tg_audit_row()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = lending, pg_temp
AS $$
DECLARE
    v_old jsonb;
    v_new jsonb;
    v_pk  text;
BEGIN
    IF TG_OP IN ('UPDATE', 'DELETE') THEN
        v_old := fn_mask_audit_row(TG_TABLE_NAME, to_jsonb(OLD));
    END IF;
    IF TG_OP IN ('INSERT', 'UPDATE') THEN
        v_new := fn_mask_audit_row(TG_TABLE_NAME, to_jsonb(NEW));
    END IF;

    -- UPDATE без фактических изменений в журнал не пишем
    IF TG_OP = 'UPDATE' AND v_old IS NOT DISTINCT FROM v_new THEN
        RETURN NEW;
    END IF;

    SELECT string_agg(coalesce(v_new, v_old) ->> a, '|' ORDER BY ord)
      INTO v_pk
      FROM unnest(TG_ARGV) WITH ORDINALITY AS t(a, ord);

    INSERT INTO audit_log (table_name, operation, record_pk, changed_by, old_data, new_data)
    VALUES (TG_TABLE_NAME, left(TG_OP, 1), v_pk, session_user, v_old, v_new);

    RETURN COALESCE(NEW, OLD);
END;
$$;

REVOKE ALL ON FUNCTION tg_audit_row() FROM PUBLIC;

-- Подключение аудита к 10 таблицам: (таблица, столбец первичного ключа).
-- Справочники и сам audit_log не журналируются.
DO $$
DECLARE
    r record;
BEGIN
    FOR r IN
        SELECT * FROM (VALUES
            ('borrowers',        'borrower_id'),
            ('borrower_pii',     'borrower_id'),
            ('loans',            'loan_id'),
            ('credit_profiles',  'loan_id'),
            ('loan_payments',    'loan_id'),
            ('hardship_plans',   'hardship_id'),
            ('debt_settlements', 'settlement_id'),
            ('joint_applicants', 'loan_id'),
            ('collaterals',      'collateral_id'),
            ('guarantors',       'guarantor_id')
        ) AS v(tbl, pk)
    LOOP
        EXECUTE format('DROP TRIGGER IF EXISTS trg_audit_%1$s ON lending.%1$I', r.tbl);
        EXECUTE format(
            'CREATE TRIGGER trg_audit_%1$s
                 AFTER INSERT OR UPDATE OR DELETE ON lending.%1$I
                 FOR EACH ROW EXECUTE FUNCTION lending.tg_audit_row(%2$L)',
            r.tbl, r.pk);
    END LOOP;
END;
$$;

-- ---------------------------------------------------------------------
-- 4. Неизменяемость журнала аудита
-- ---------------------------------------------------------------------
-- Правки журнала запрещены всем, кроме процедуры очистки по сроку хранения,
-- которая на время работы выставляет служебный флаг lending.purge_mode.
-- Это вторая линия защиты: основная — отсутствие UPDATE/DELETE в GRANT.
CREATE OR REPLACE FUNCTION tg_audit_log_immutable()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF current_setting('lending.purge_mode', true) = 'on' AND TG_OP = 'DELETE' THEN
        RETURN OLD;
    END IF;
    RAISE EXCEPTION 'Журнал аудита неизменяем: операция % запрещена', TG_OP
        USING ERRCODE = 'insufficient_privilege';
END;
$$;

DROP TRIGGER IF EXISTS trg_audit_log_immutable ON audit_log;
CREATE TRIGGER trg_audit_log_immutable
    BEFORE UPDATE OR DELETE ON audit_log
    FOR EACH ROW EXECUTE FUNCTION tg_audit_log_immutable();

DROP TRIGGER IF EXISTS trg_audit_log_no_truncate ON audit_log;
CREATE TRIGGER trg_audit_log_no_truncate
    BEFORE TRUNCATE ON audit_log
    FOR EACH STATEMENT EXECUTE FUNCTION tg_audit_log_immutable();

-- ---------------------------------------------------------------------
-- 5. Режим массовой загрузки
-- ---------------------------------------------------------------------
-- При загрузке 2,26 млн займов триггер аудита записал бы миллионы строк
-- в audit_log, а правило «≤ 50% дохода» отклонило бы часть исторических
-- договоров. Процедура отключает пользовательские триггеры на время загрузки;
-- запускать её может только владелец таблиц. После загрузки — CALL ...(false).
-- Факт включения режима фиксируется в журнале сервера (RAISE WARNING).
CREATE OR REPLACE PROCEDURE sp_bulk_load_mode(p_enable boolean)
LANGUAGE plpgsql
AS $$
DECLARE
    v_tbl text;
BEGIN
    FOREACH v_tbl IN ARRAY ARRAY['borrowers', 'borrower_pii', 'loans', 'credit_profiles',
                                 'loan_payments', 'hardship_plans', 'debt_settlements',
                                 'joint_applicants', 'collaterals', 'guarantors']
    LOOP
        EXECUTE format('ALTER TABLE lending.%I %s TRIGGER USER', v_tbl,
                       CASE WHEN p_enable THEN 'DISABLE' ELSE 'ENABLE' END);
    END LOOP;
    RAISE WARNING 'Режим массовой загрузки: %, пользователь %, время %',
        CASE WHEN p_enable THEN 'ВКЛЮЧЁН (триггеры отключены)' ELSE 'выключен (триггеры включены)' END,
        session_user, clock_timestamp();
END;
$$;

-- ---------------------------------------------------------------------
-- 6. Очистка по сроку хранения (5 лет)
-- ---------------------------------------------------------------------
-- SECURITY DEFINER: роль job_service получает только EXECUTE на процедуру (roles.sql),
-- а прав DELETE на audit_log, borrower_pii и guarantors у неё нет.
CREATE OR REPLACE PROCEDURE sp_purge_audit_log(p_keep interval DEFAULT interval '5 years',
                                               INOUT p_deleted bigint DEFAULT 0)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = lending, pg_temp
AS $$
BEGIN
    PERFORM set_config('lending.purge_mode', 'on', true);   -- true: только до конца транзакции
    DELETE FROM audit_log WHERE changed_at < now() - p_keep;
    GET DIAGNOSTICS p_deleted = ROW_COUNT;
    PERFORM set_config('lending.purge_mode', 'off', true);
END;
$$;

-- Удаляет прямые идентификаторы (borrower_pii) и поручителей по договорам,
-- закрытым более p_years лет назад. Заёмщик (borrowers) остаётся без ПДн.
-- Закрытым считается займ в терминальном статусе (Fully Paid / Charged Off / Default)
-- с последним платежом старше срока.
CREATE OR REPLACE PROCEDURE sp_purge_expired_pii(p_years integer DEFAULT 5,
                                                 INOUT p_pii_deleted bigint DEFAULT 0,
                                                 INOUT p_guarantors_deleted bigint DEFAULT 0)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = lending, pg_temp
AS $$
DECLARE
    v_border date := (current_date - make_interval(years => p_years))::date;
BEGIN
    -- заёмщики, у которых нет ни одного «живого» займа
    DELETE FROM borrower_pii bp
     WHERE NOT EXISTS (
            SELECT 1
              FROM loans l
              JOIN loan_statuses s ON s.status_id = l.status_id
              LEFT JOIN loan_payments p ON p.loan_id = l.loan_id
             WHERE l.borrower_id = bp.borrower_id
               AND NOT (s.status_name ~* '(fully paid|charged off|default)'
                        AND coalesce(p.last_pymnt_date, l.issue_date) < v_border));
    GET DIAGNOSTICS p_pii_deleted = ROW_COUNT;

    DELETE FROM guarantors g
     USING loans l
      JOIN loan_statuses s ON s.status_id = l.status_id
      LEFT JOIN loan_payments p ON p.loan_id = l.loan_id
     WHERE g.loan_id = l.loan_id
       AND s.status_name ~* '(fully paid|charged off|default)'
       AND coalesce(p.last_pymnt_date, l.issue_date) < v_border;
    GET DIAGNOSTICS p_guarantors_deleted = ROW_COUNT;
END;
$$;

-- ---------------------------------------------------------------------
-- 7. Обновление витрины (материализованного представления)
-- ---------------------------------------------------------------------
-- Витрина mv_borrower_risk_mart создаётся в queries.sql. CONCURRENTLY не блокирует
-- чтение на время пересчёта и требует уникального индекса витрины.
CREATE OR REPLACE PROCEDURE sp_refresh_marts()
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = lending, pg_temp
AS $$
BEGIN
    REFRESH MATERIALIZED VIEW CONCURRENTLY lending.mv_borrower_risk_mart;
    RAISE NOTICE 'Витрина mv_borrower_risk_mart обновлена: %', clock_timestamp();
END;
$$;
