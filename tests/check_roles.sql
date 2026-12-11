-- =====================================================================
-- check_roles.sql: проверка матрицы доступа (разрешено / запрещено)
-- Запуск от суперпользователя или владельца объектов, ПОСЛЕ roles.sql:
--   psql -d <база> -f tests/check_roles.sql
--
-- Каждая проверка выполняется от имени роли (SET LOCAL ROLE) внутри блока,
-- который в конце откатывается, поэтому данные в базе не меняются.
-- Результат: таблица «роль | операция | ожидалось | получено | PASS/FAIL».
-- Для изменяющих команд используется WHERE false: права проверяются при
-- планировании запроса и не зависят от того, есть ли подходящие строки.
-- =====================================================================

SET search_path = lending, public;

CREATE TEMP TABLE check_result (
    n        serial,
    role_    text,
    action   text,
    expected text,
    actual   text,
    verdict  text
);

CREATE OR REPLACE FUNCTION pg_temp.try(p_role text, p_sql text, p_expected text)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE
    v_actual text;
BEGIN
    BEGIN
        EXECUTE format('SET LOCAL ROLE %I', p_role);
        EXECUTE p_sql;
        RAISE EXCEPTION 'undo' USING ERRCODE = 'P0099';       -- откат побочных эффектов
    EXCEPTION
        WHEN SQLSTATE 'P0099'        THEN v_actual := 'allowed';
        WHEN insufficient_privilege  THEN v_actual := 'denied';
        WHEN OTHERS                  THEN v_actual := 'error: ' || left(SQLERRM, 60);
    END;
    INSERT INTO check_result (role_, action, expected, actual, verdict)
    VALUES (p_role, p_sql, p_expected, v_actual,
            CASE WHEN v_actual = p_expected THEN 'PASS' ELSE 'FAIL' END);
END;
$$;

-- ---------------------- credit_analyst: только обезличенное -----------------
SELECT pg_temp.try('credit_analyst', 'SELECT * FROM v_loan_analytics LIMIT 1',               'allowed');
SELECT pg_temp.try('credit_analyst', 'SELECT * FROM v_borrower_anon LIMIT 1',                'allowed');
SELECT pg_temp.try('credit_analyst', 'SELECT * FROM v_risk_mart_anon LIMIT 1',               'allowed');
SELECT pg_temp.try('credit_analyst', 'SELECT * FROM borrower_pii',                           'denied');
SELECT pg_temp.try('credit_analyst', 'SELECT * FROM borrowers',                              'denied');
SELECT pg_temp.try('credit_analyst', 'SELECT annual_inc FROM loans',                         'denied');
SELECT pg_temp.try('credit_analyst', 'SELECT guarantee_amount FROM guarantors',              'allowed');
SELECT pg_temp.try('credit_analyst', 'SELECT passport_data FROM guarantors',                 'denied');
SELECT pg_temp.try('credit_analyst', 'SELECT * FROM guarantors',                             'denied');
SELECT pg_temp.try('credit_analyst', 'SELECT * FROM mv_borrower_risk_mart',                  'denied');
SELECT pg_temp.try('credit_analyst', 'SELECT * FROM audit_log',                              'denied');
SELECT pg_temp.try('credit_analyst', 'UPDATE hardship_plans SET hardship_status = ''x'' WHERE false', 'denied');
SELECT pg_temp.try('credit_analyst', 'SELECT fn_borrower_risk_level(1)',                     'denied');

-- ---------------------- credit_operator: оформление -------------------------
SELECT pg_temp.try('credit_operator', 'SELECT * FROM borrower_pii LIMIT 1',                  'allowed');
SELECT pg_temp.try('credit_operator', 'UPDATE borrower_pii SET phone = phone WHERE false',   'allowed');
SELECT pg_temp.try('credit_operator', 'INSERT INTO collaterals (loan_id, collateral_type, market_value, appraisal_date) VALUES (1000001, ''VEHICLE'', 1000, current_date)', 'allowed');
SELECT pg_temp.try('credit_operator', 'UPDATE loan_payments SET total_pymnt = total_pymnt WHERE false', 'allowed');
SELECT pg_temp.try('credit_operator', 'UPDATE loan_payments SET recoveries = 0 WHERE false', 'denied');
SELECT pg_temp.try('credit_operator', 'UPDATE loans SET status_id = status_id WHERE false',   'denied');
SELECT pg_temp.try('credit_operator', 'DELETE FROM loans WHERE false',                       'denied');
SELECT pg_temp.try('credit_operator', 'DELETE FROM borrower_pii WHERE false',                'denied');
SELECT pg_temp.try('credit_operator', 'SELECT * FROM audit_log',                             'denied');

-- ---------------------- loan_committee: решения -----------------------------
SELECT pg_temp.try('loan_committee', 'UPDATE loans SET status_id = status_id WHERE false',   'allowed');
SELECT pg_temp.try('loan_committee', 'UPDATE loans SET loan_amnt = loan_amnt WHERE false',   'denied');
SELECT pg_temp.try('loan_committee', 'SELECT fn_borrower_risk_level(1)',                     'allowed');
SELECT pg_temp.try('loan_committee', 'SELECT * FROM mv_borrower_risk_mart LIMIT 1',          'allowed');
SELECT pg_temp.try('loan_committee', 'SELECT * FROM borrower_pii',                           'denied');
SELECT pg_temp.try('loan_committee', 'SELECT passport_data FROM guarantors',                 'denied');
SELECT pg_temp.try('loan_committee', 'INSERT INTO loans SELECT * FROM loans WHERE false',    'denied');

-- ---------------------- collection_specialist: взыскание --------------------
SELECT pg_temp.try('collection_specialist', 'SELECT full_name, phone FROM borrower_pii LIMIT 1', 'allowed');
SELECT pg_temp.try('collection_specialist', 'SELECT email FROM borrower_pii',                'denied');
SELECT pg_temp.try('collection_specialist', 'SELECT birth_date FROM borrower_pii',           'denied');
SELECT pg_temp.try('collection_specialist', 'SELECT int_rate FROM loans',                    'denied');
SELECT pg_temp.try('collection_specialist', 'SELECT loan_amnt, status_id FROM loans LIMIT 1', 'allowed');
SELECT pg_temp.try('collection_specialist', 'UPDATE loan_payments SET recoveries = recoveries WHERE false', 'allowed');
SELECT pg_temp.try('collection_specialist', 'UPDATE loan_payments SET total_pymnt = 0 WHERE false', 'denied');
SELECT pg_temp.try('collection_specialist', 'SELECT passport_data FROM guarantors',          'denied');
SELECT pg_temp.try('collection_specialist', 'SELECT full_name, phone FROM guarantors LIMIT 1', 'allowed');
SELECT pg_temp.try('collection_specialist', 'UPDATE hardship_plans SET hardship_status = hardship_status WHERE false', 'allowed');

-- ---------------------- security_auditor: журнал ----------------------------
SELECT pg_temp.try('security_auditor', 'SELECT * FROM audit_log LIMIT 1',                    'allowed');
SELECT pg_temp.try('security_auditor', 'DELETE FROM audit_log WHERE false',                  'denied');
SELECT pg_temp.try('security_auditor', 'UPDATE audit_log SET table_name = table_name WHERE false', 'denied');
SELECT pg_temp.try('security_auditor', 'INSERT INTO audit_log (table_name, operation) VALUES (''x'', ''I'')', 'denied');
SELECT pg_temp.try('security_auditor', 'SELECT * FROM loans',                                'denied');

-- ---------------------- db_admin: управление, но не данные ------------------
SELECT pg_temp.try('db_admin', 'SELECT count(*) FROM pg_stat_activity',                      'allowed');
SELECT pg_temp.try('db_admin', 'SELECT * FROM loans LIMIT 1',                                'denied');
SELECT pg_temp.try('db_admin', 'SELECT * FROM borrower_pii LIMIT 1',                         'denied');
SELECT pg_temp.try('db_admin', 'SELECT * FROM audit_log LIMIT 1',                            'denied');
SELECT pg_temp.try('db_admin', 'INSERT INTO loan_purposes (purpose_code) VALUES (''test'')', 'allowed');

-- ---------------------- служебные роли --------------------------------------
SELECT pg_temp.try('job_service', 'CALL sp_purge_audit_log(interval ''5 years'')',           'allowed');
SELECT pg_temp.try('job_service', 'DELETE FROM audit_log WHERE false',                       'denied');
SELECT pg_temp.try('job_service', 'DELETE FROM borrower_pii WHERE false',                    'denied');
SELECT pg_temp.try('job_service', 'SELECT * FROM loans LIMIT 1',                             'denied');
SELECT pg_temp.try('etl_loader',  'INSERT INTO loans SELECT * FROM loans WHERE false',       'allowed');
SELECT pg_temp.try('etl_loader',  'INSERT INTO borrower_pii SELECT * FROM borrower_pii WHERE false', 'denied');
SELECT pg_temp.try('etl_loader',  'SELECT * FROM audit_log',                                 'denied');
SELECT pg_temp.try('etl_loader',  'CALL sp_bulk_load_mode(true)',                            'denied');
SELECT pg_temp.try('backup_service', 'SELECT count(*) FROM loans',                           'allowed');
SELECT pg_temp.try('backup_service', 'INSERT INTO loan_purposes (purpose_code) VALUES (''t'')', 'denied');

-- ---------------------- итог -------------------------------------------------
SELECT n, role_, left(action, 70) AS action, expected, actual, verdict
  FROM check_result ORDER BY n;

SELECT count(*) FILTER (WHERE verdict = 'PASS') AS passed,
       count(*) FILTER (WHERE verdict = 'FAIL') AS failed
  FROM check_result;
