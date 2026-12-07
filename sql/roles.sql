-- =====================================================================
-- roles.sql: DCL — роли, обезличенные представления, права доступа
-- СУБД: PostgreSQL 14+
-- Запуск: psql -d <база> -f sql/roles.sql  (от владельца объектов или суперпользователя)
-- Порядок: ПОСЛЕ schema.sql, triggers_functions.sql и queries.sql
--          (нужны таблицы, процедуры и материализованная витрина).
--
-- Роли — групповые, без права входа (NOLOGIN). Сотрудники получают
-- личную учётную запись, входящую в нужную группу (пример — в конце файла).
-- Логика прав описана в docs/analysis/access_matrix.md и db_roles.md.
-- Скрипт идемпотентен: повторный запуск пересоздаёт представления и
-- заново выдаёт права.
-- =====================================================================

SET search_path = lending, public;
SET client_min_messages = warning;

-- ---------------------------------------------------------------------
-- 1. Роли
-- ---------------------------------------------------------------------
DO $$
DECLARE
    r text;
BEGIN
    FOREACH r IN ARRAY ARRAY['credit_operator', 'credit_analyst', 'loan_committee',
                             'collection_specialist', 'security_auditor', 'db_admin',
                             'etl_loader', 'backup_service', 'job_service']
    LOOP
        IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r) THEN
            EXECUTE format('CREATE ROLE %I NOLOGIN', r);
        END IF;
    END LOOP;
END;
$$;

-- Администратор управляет учётными записями и смотрит статистику сервера,
-- но данных таблиц не читает (разделение обязанностей, БП-3).
ALTER ROLE db_admin CREATEROLE;
GRANT pg_monitor TO db_admin;

-- Резервное копирование читает все таблицы для pg_dump; входа в интерактивном режиме нет.
GRANT pg_read_all_data TO backup_service;

-- ---------------------------------------------------------------------
-- 2. Обезличенные представления для аналитиков
-- ---------------------------------------------------------------------
-- security_barrier: условия запроса пользователя не могут «просочиться» внутрь
-- представления и выдать скрытые значения через сообщения об ошибках.
-- Представление работает с правами владельца, поэтому аналитику не нужен
-- доступ к базовым таблицам.

-- 2.1. Заёмщик без прямых и большинства косвенных идентификаторов.
-- borrower_id — суррогатный ключ (не вычисляется из данных человека), служит псевдонимом.
-- Не выдаются: identity_key (алгоритм связывания), zip3, emp_title, created_at.
-- earliest_cr_line огрубляется до периода, state_code остаётся как регион.
CREATE OR REPLACE VIEW v_borrower_anon WITH (security_barrier = true) AS
SELECT b.borrower_id,
       b.state_code,
       CASE WHEN b.earliest_cr_line IS NULL         THEN 'unknown'
            WHEN b.earliest_cr_line < DATE '1990-01-01' THEN 'before 1990'
            WHEN b.earliest_cr_line < DATE '1995-01-01' THEN '1990-1994'
            WHEN b.earliest_cr_line < DATE '2000-01-01' THEN '1995-1999'
            WHEN b.earliest_cr_line < DATE '2005-01-01' THEN '2000-2004'
            ELSE '2005 and later' END AS credit_history_start
  FROM borrowers b;

-- 2.2. Займ без точного дохода: доход заменён диапазоном, стаж — группой,
-- FICO — полосой в 20 пунктов.
CREATE OR REPLACE VIEW v_loan_analytics WITH (security_barrier = true) AS
SELECT l.loan_id,
       l.borrower_id,
       g.grade,
       l.sub_grade,
       pu.purpose_code,
       s.status_name,
       l.loan_amnt,
       l.funded_amnt,
       l.term_months,
       l.int_rate,
       l.installment,
       l.issue_date,
       CASE WHEN l.annual_inc <  30000  THEN '< 30k'
            WHEN l.annual_inc <  60000  THEN '30k-60k'
            WHEN l.annual_inc < 100000  THEN '60k-100k'
            WHEN l.annual_inc < 150000  THEN '100k-150k'
            ELSE '150k+' END                                  AS income_band,
       CASE WHEN l.emp_length_years IS NULL THEN 'unknown'
            WHEN l.emp_length_years <= 1    THEN '0-1'
            WHEN l.emp_length_years <= 4    THEN '2-4'
            WHEN l.emp_length_years <= 9    THEN '5-9'
            ELSE '10+' END                                    AS emp_length_group,
       l.home_ownership,
       l.verification_status,
       l.application_type,
       l.dti,
       CASE WHEN cp.fico_range_low IS NULL THEN NULL
            ELSE (cp.fico_range_low / 20 * 20)::text || '-' ||
                 (cp.fico_range_low / 20 * 20 + 19)::text END AS fico_band
  FROM loans l
  JOIN loan_grades   g  ON g.sub_grade   = l.sub_grade
  JOIN loan_purposes pu ON pu.purpose_id = l.purpose_id
  JOIN loan_statuses s  ON s.status_id   = l.status_id
  LEFT JOIN credit_profiles cp ON cp.loan_id = l.loan_id;

-- 2.3. Витрина риска без точного дохода.
CREATE OR REPLACE VIEW v_risk_mart_anon WITH (security_barrier = true) AS
SELECT m.borrower_id,
       m.state_code,
       CASE WHEN m.annual_inc IS NULL      THEN 'unknown'
            WHEN m.annual_inc <  30000     THEN '< 30k'
            WHEN m.annual_inc <  60000     THEN '30k-60k'
            WHEN m.annual_inc < 100000     THEN '60k-100k'
            WHEN m.annual_inc < 150000     THEN '100k-150k'
            ELSE '150k+' END                AS income_band,
       m.loans_cnt,
       m.total_funded,
       m.outstanding_principal,
       m.debt_to_income,
       m.avg_int_rate,
       m.avg_dti,
       m.bad_loans,
       m.risk_level,
       m.refreshed_at
  FROM mv_borrower_risk_mart m;

COMMENT ON VIEW v_borrower_anon   IS 'Обезличенный заёмщик для аналитиков (псевдоним borrower_id, регион, период начала кредитной истории)';
COMMENT ON VIEW v_loan_analytics  IS 'Займ без точного дохода и стажа для аналитиков: диапазоны вместо значений';
COMMENT ON VIEW v_risk_mart_anon  IS 'Витрина риска без точного дохода для аналитиков';

-- ---------------------------------------------------------------------
-- 3. Базовый запрет: всё, что не выдано явно, закрыто
-- ---------------------------------------------------------------------
REVOKE ALL ON SCHEMA lending FROM PUBLIC;
REVOKE ALL ON ALL TABLES    IN SCHEMA lending FROM PUBLIC;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA lending FROM PUBLIC;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA lending FROM PUBLIC;
REVOKE ALL ON ALL PROCEDURES IN SCHEMA lending FROM PUBLIC;

-- Чтобы повторный запуск не оставлял устаревших прав, снимаем всё с групповых ролей
DO $$
DECLARE
    r text;
BEGIN
    FOREACH r IN ARRAY ARRAY['credit_operator', 'credit_analyst', 'loan_committee',
                             'collection_specialist', 'security_auditor', 'db_admin',
                             'etl_loader', 'backup_service', 'job_service']
    LOOP
        EXECUTE format('REVOKE ALL ON ALL TABLES    IN SCHEMA lending FROM %I', r);
        EXECUTE format('REVOKE ALL ON ALL FUNCTIONS IN SCHEMA lending FROM %I', r);
        EXECUTE format('REVOKE ALL ON ALL PROCEDURES IN SCHEMA lending FROM %I', r);
    END LOOP;
END;
$$;

-- ---------------------------------------------------------------------
-- 4. Схема (USAGE)
-- ---------------------------------------------------------------------
GRANT USAGE ON SCHEMA lending TO credit_operator, credit_analyst, loan_committee,
                                 collection_specialist, security_auditor, db_admin,
                                 etl_loader, backup_service, job_service;

-- ---------------------------------------------------------------------
-- 5. Справочники (открытые данные; loan_grades — методика скоринга, коммерческая тайна)
-- ---------------------------------------------------------------------
GRANT SELECT ON us_states, loan_purposes, loan_statuses, loan_grades
      TO credit_operator, credit_analyst, loan_committee, collection_specialist;
GRANT SELECT, INSERT, UPDATE, DELETE ON us_states, loan_purposes, loan_statuses, loan_grades
      TO db_admin;                                   -- справочники ведёт администратор
GRANT SELECT, INSERT ON us_states, loan_purposes, loan_statuses, loan_grades
      TO etl_loader;                                 -- загрузка находит или добавляет значения

-- ---------------------------------------------------------------------
-- 6. Оператор: оформляет заёмщиков, договоры, обеспечение, поручителей
-- ---------------------------------------------------------------------
GRANT SELECT, INSERT, UPDATE ON borrowers, borrower_pii, collaterals, guarantors,
                                 joint_applicants                        TO credit_operator;
GRANT SELECT, INSERT         ON loans, credit_profiles                   TO credit_operator;
GRANT SELECT, INSERT         ON loan_payments                            TO credit_operator;
GRANT UPDATE (out_prncp, out_prncp_inv, total_pymnt, total_pymnt_inv, total_rec_prncp,
              total_rec_int, total_rec_late_fee, last_pymnt_date, last_pymnt_amnt,
              next_pymnt_date, last_credit_pull_date)
      ON loan_payments TO credit_operator;           -- приём платежей; взыскание правит другая роль
GRANT SELECT ON hardship_plans, debt_settlements TO credit_operator;

-- ---------------------------------------------------------------------
-- 7. Кредитный аналитик: только обезличенные данные
-- ---------------------------------------------------------------------
GRANT SELECT ON v_borrower_anon, v_loan_analytics, v_risk_mart_anon, v_loan_profit
      TO credit_analyst;
GRANT SELECT ON collaterals, hardship_plans, debt_settlements, credit_profiles
      TO credit_analyst;                             -- нет прямых идентификаторов; связь с человеком закрыта
GRANT SELECT (guarantor_id, loan_id, guarantee_amount) ON guarantors
      TO credit_analyst;                             -- ФИО, паспорт, телефон, дата рождения недоступны

-- ---------------------------------------------------------------------
-- 8. Кредитный комитет: решения по заявкам, реструктуризации, урегулированию
-- ---------------------------------------------------------------------
GRANT SELECT ON borrowers, loans, credit_profiles, loan_payments, collaterals,
                hardship_plans, debt_settlements, joint_applicants,
                mv_borrower_risk_mart, v_loan_profit  TO loan_committee;
GRANT SELECT (guarantor_id, loan_id, guarantee_amount) ON guarantors TO loan_committee;
GRANT UPDATE (status_id)          ON loans            TO loan_committee;   -- решение по договору
GRANT UPDATE (hardship_status)    ON hardship_plans   TO loan_committee;   -- одобрение реструктуризации
GRANT UPDATE (settlement_status)  ON debt_settlements TO loan_committee;   -- одобрение урегулирования

-- ---------------------------------------------------------------------
-- 9. Специалист по взысканию: связь с должником и работа с просрочкой
-- ---------------------------------------------------------------------
GRANT SELECT (borrower_id, state_code)                       ON borrowers    TO collection_specialist;
GRANT SELECT (borrower_id, full_name, phone)                 ON borrower_pii TO collection_specialist;
GRANT SELECT (loan_id, borrower_id, status_id, loan_amnt, funded_amnt, term_months,
              issue_date, installment)                       ON loans        TO collection_specialist;
GRANT SELECT                                                 ON loan_payments, collaterals TO collection_specialist;
GRANT UPDATE (recoveries, collection_recovery_fee)           ON loan_payments TO collection_specialist;
GRANT SELECT (guarantor_id, loan_id, full_name, phone, guarantee_amount)
                                                             ON guarantors   TO collection_specialist;
GRANT SELECT, INSERT, UPDATE ON hardship_plans, debt_settlements TO collection_specialist;

-- ---------------------------------------------------------------------
-- 10. Служба безопасности: только чтение журнала
-- ---------------------------------------------------------------------
GRANT SELECT ON audit_log TO security_auditor;

-- ---------------------------------------------------------------------
-- 11. Служебная роль загрузки данных (без ПДн и без права менять журнал)
-- ---------------------------------------------------------------------
GRANT SELECT, INSERT, UPDATE ON borrowers, loans, credit_profiles, loan_payments,
                                 hardship_plans, debt_settlements, joint_applicants
      TO etl_loader;

-- ---------------------------------------------------------------------
-- 12. Функции и процедуры
-- ---------------------------------------------------------------------
-- Для функций и процедур по умолчанию EXECUTE выдан PUBLIC — выше он снят.
GRANT EXECUTE ON FUNCTION fn_borrower_risk_level(bigint) TO loan_committee;

-- Плановые задачи: процедуры работают с правами владельца (SECURITY DEFINER),
-- а job_service получает только право их запускать.
GRANT EXECUTE ON PROCEDURE sp_purge_audit_log(interval, bigint)        TO job_service;
GRANT EXECUTE ON PROCEDURE sp_purge_expired_pii(integer, bigint, bigint) TO job_service;
GRANT EXECUTE ON PROCEDURE sp_refresh_marts()                          TO job_service, db_admin;
-- sp_bulk_load_mode (отключение триггеров) остаётся только у владельца таблиц.

-- ---------------------------------------------------------------------
-- 13. Примеры личных учётных записей (выполнять вручную, пароль не хранить в репозитории)
-- ---------------------------------------------------------------------
-- CREATE ROLE anna_analyst LOGIN PASSWORD :'analyst_pwd' IN ROLE credit_analyst;
-- CREATE ROLE oleg_operator LOGIN PASSWORD :'operator_pwd' IN ROLE credit_operator;
-- Передача пароля:  psql -v analyst_pwd='...' -f ...
