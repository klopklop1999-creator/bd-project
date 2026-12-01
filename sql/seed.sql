-- =====================================================================
-- seed.sql: справочники, демонстрационные данные и синтетика
-- СУБД: PostgreSQL 14+
--
-- Запуск (порядок: schema.sql -> triggers_functions.sql -> seed.sql):
--   psql -d <база> -f sql/seed.sql                      # только справочники + синтетика
--   psql -d <база> -v demo_loans=50000 -f sql/seed.sql  # + демо-портфель из 50 000 займов
--
-- Три части:
--   A. Справочники (всегда). Идемпотентно: повторный запуск ничего не дублирует.
--   B. Демо-портфель (только при -v demo_loans=N и пустой таблице loans).
--      Нужен, чтобы проверить SQL, роли и EXPLAIN без скачивания 1,6 ГБ датасета.
--      Реальные данные грузятся скриптом python/load_lending_club.py.
--   C. Синтетика для заёмщиков и займов, у которых её ещё нет: borrower_pii,
--      collaterals, guarantors (в датасете этих сведений нет). Работает и после
--      загрузки реальных данных. Правила генерации: docs/synthetic_data.md.
--
-- Генерация детерминирована: setseed(0.42) и расчёты от идентификаторов.
-- Все персональные данные вымышлены (домен example.com, номера вне реального плана).
-- =====================================================================

\set ON_ERROR_STOP on
SET search_path = lending, public;

\if :{?demo_loans}
\else
    \set demo_loans 0
\endif

SELECT setseed(0.42);

-- ---------------------------------------------------------------------
-- A. Справочники
-- ---------------------------------------------------------------------
INSERT INTO us_states (state_code, state_name) VALUES
 ('AK','Alaska'),('AL','Alabama'),('AR','Arkansas'),('AZ','Arizona'),('CA','California'),
 ('CO','Colorado'),('CT','Connecticut'),('DC','District of Columbia'),('DE','Delaware'),
 ('FL','Florida'),('GA','Georgia'),('HI','Hawaii'),('IA','Iowa'),('ID','Idaho'),
 ('IL','Illinois'),('IN','Indiana'),('KS','Kansas'),('KY','Kentucky'),('LA','Louisiana'),
 ('MA','Massachusetts'),('MD','Maryland'),('ME','Maine'),('MI','Michigan'),('MN','Minnesota'),
 ('MO','Missouri'),('MS','Mississippi'),('MT','Montana'),('NC','North Carolina'),
 ('ND','North Dakota'),('NE','Nebraska'),('NH','New Hampshire'),('NJ','New Jersey'),
 ('NM','New Mexico'),('NV','Nevada'),('NY','New York'),('OH','Ohio'),('OK','Oklahoma'),
 ('OR','Oregon'),('PA','Pennsylvania'),('RI','Rhode Island'),('SC','South Carolina'),
 ('SD','South Dakota'),('TN','Tennessee'),('TX','Texas'),('UT','Utah'),('VA','Virginia'),
 ('VT','Vermont'),('WA','Washington'),('WI','Wisconsin'),('WV','West Virginia'),('WY','Wyoming')
ON CONFLICT (state_code) DO NOTHING;

INSERT INTO loan_grades (sub_grade, grade)
SELECT g || n, g
  FROM unnest(ARRAY['A','B','C','D','E','F','G']) AS g,
       generate_series(1, 5) AS n
ON CONFLICT (sub_grade) DO NOTHING;

INSERT INTO loan_purposes (purpose_code) VALUES
 ('car'),('credit_card'),('debt_consolidation'),('educational'),('home_improvement'),
 ('house'),('major_purchase'),('medical'),('moving'),('other'),('renewable_energy'),
 ('small_business'),('vacation'),('wedding')
ON CONFLICT (purpose_code) DO NOTHING;

INSERT INTO loan_statuses (status_name) VALUES
 ('Fully Paid'),('Current'),('Charged Off'),('Default'),('In Grace Period'),
 ('Late (16-30 days)'),('Late (31-120 days)'),('Issued'),
 ('Does not meet the credit policy. Status:Fully Paid'),
 ('Does not meet the credit policy. Status:Charged Off')
ON CONFLICT (status_name) DO NOTHING;

-- ---------------------------------------------------------------------
-- B. Демонстрационный портфель
-- ---------------------------------------------------------------------
SELECT (:demo_loans > 0) AND NOT EXISTS (SELECT 1 FROM loans) AS do_demo \gset

\if :do_demo
\echo Генерация демо-портфеля: :demo_loans займов

BEGIN;   -- весь блок B атомарен: при сбое полузагруженных данных не остаётся
CALL sp_bulk_load_mode(true);   -- без аудита и без проверки «≤ 50% дохода» на загрузке

-- B1. Заёмщики: ~85% от числа займов, часть заёмщиков получит несколько займов
INSERT INTO borrowers (borrower_id, identity_key, state_code, zip3, earliest_cr_line, emp_title)
SELECT i,
       md5('demo-borrower-' || i),
       st.a[1 + floor(random() * cardinality(st.a))::int],
       lpad((100 + floor(random() * 899))::int::text, 3, '0'),
       date_trunc('month', date '1985-01-01' + floor(random() * 9500)::int)::date,
       CASE WHEN random() < 0.074 THEN NULL
            ELSE (ARRAY['teacher','manager','driver','nurse','engineer','sales','owner',
                        'supervisor','clerk','technician','analyst','director'])[1 + floor(random() * 12)::int]
       END
  FROM generate_series(1, ceil(:demo_loans * 0.85)::int) AS i,
       (SELECT array_agg(state_code ORDER BY state_code) AS a FROM us_states) AS st;

SELECT setval(pg_get_serial_sequence('lending.borrowers', 'borrower_id'),
              (SELECT max(borrower_id) FROM borrowers));

-- B2. Займы. issue_date растёт вместе с номером строки (как в исходном файле,
-- отсортированном по id): физический порядок строк коррелирует с датой,
-- поэтому по issue_date эффективен BRIN.
INSERT INTO loans (loan_id, borrower_id, sub_grade, purpose_id, status_id, loan_amnt,
                   funded_amnt, funded_amnt_inv, term_months, int_rate, installment,
                   issue_date, annual_inc, emp_length_years, home_ownership,
                   verification_status, application_type, dti, initial_list_status,
                   disbursement_method)
WITH base AS (
    SELECT i,
           least(6, floor(power(random(), 1.6) * 7))::int           AS gi,
           1 + floor(random() * 5)::int                             AS sn,
           (1000 + 500 * floor(random() * 78))::numeric             AS amt,
           CASE WHEN random() < 0.75 THEN 36 ELSE 60 END            AS term,
           random()                                                  AS r_status,
           random()                                                  AS r_aux,
           1 + floor(random() * ceil(:demo_loans * 0.85))::int       AS bid,
           date_trunc('month', date '2007-06-01'
                      + (i::numeric / :demo_loans * 4150)::int)::date AS issued,
           sqrt(-2 * ln(1 - random())) * cos(2 * pi() * random())    AS z
      FROM generate_series(1, :demo_loans) AS i
), calc AS (
    SELECT b.*,
           round((6 + gi * 3.4 + sn * 0.55 + (random() - 0.5) * 1.5)::numeric, 2) AS rate,
           round(exp(10.85 + 0.55 * z)::numeric, 2)                              AS income,
           CASE WHEN issued >= date '2017-07-01' THEN
                    CASE WHEN r_status < 0.85 THEN 'Current'
                         WHEN r_status < 0.88 THEN 'Late (31-120 days)'
                         WHEN r_status < 0.90 THEN 'In Grace Period'
                         ELSE 'Fully Paid' END
                WHEN r_status < 0.05 + 0.04 * gi  THEN 'Charged Off'
                WHEN r_status < 0.052 + 0.04 * gi THEN 'Default'
                ELSE 'Fully Paid' END                                             AS status_name
      FROM base b
)
SELECT 1000000 + c.i,
       c.bid,
       chr(65 + c.gi) || c.sn,
       (SELECT purpose_id FROM loan_purposes ORDER BY purpose_id
         OFFSET floor(c.r_aux * 14)::int LIMIT 1),
       s.status_id,
       c.amt,
       CASE WHEN c.r_aux > 0.97 THEN round(c.amt * 0.9, 2) ELSE c.amt END,
       CASE WHEN c.r_aux > 0.97 THEN round(c.amt * 0.9, 2) ELSE c.amt END,
       c.term,
       c.rate,
       round(c.amt * (c.rate / 1200) / (1 - power(1 + c.rate / 1200, -c.term)), 2),
       c.issued,
       c.income,
       CASE WHEN c.r_aux < 0.07 THEN NULL ELSE floor(random() * 11)::int END,
       (ARRAY['MORTGAGE','RENT','OWN'])[1 + floor(random() * 3)::int],
       (ARRAY['Verified','Source Verified','Not Verified'])[1 + floor(random() * 3)::int],
       CASE WHEN c.issued >= date '2015-01-01' AND random() < 0.07 THEN 'Joint App' ELSE 'Individual' END,
       round((random() * 38)::numeric, 2),
       CASE WHEN random() < 0.8 THEN 'w' ELSE 'f' END,
       CASE WHEN random() < 0.95 THEN 'Cash' ELSE 'DirectPay' END
  FROM calc c
  JOIN loan_statuses s ON s.status_name = c.status_name;

-- B3. Кредитный профиль (1:1)
-- Случайные величины, которые нужны в нескольких столбцах сразу (open_acc, fico),
-- считаются в CTE MATERIALIZED: так random() вызывается ровно один раз на строку.
-- (random() в LATERAL-подзапросе без ссылки на внешнюю строку вычислился бы один раз
-- на весь запрос, и все профили получили бы одинаковое значение.)
INSERT INTO credit_profiles (loan_id, fico_range_low, fico_range_high, delinq_2yrs, inq_last_6mths,
                             mths_since_last_delinq, mths_since_last_record, open_acc, pub_rec,
                             revol_bal, revol_util, total_acc, collections_12_mths_ex_med,
                             acc_now_delinq, tot_coll_amt, tot_cur_bal, pub_rec_bankruptcies,
                             tax_liens, bureau_extra)
WITH r AS MATERIALIZED (
    SELECT l.loan_id,
           5 * round((640 + (6 - (ascii(substr(l.sub_grade, 1, 1)) - 65)) * 14
                          + random() * 50) / 5)::int      AS low,
           3 + floor(random() * 22)::int                  AS open_acc
      FROM loans l
)
SELECT r.loan_id,
       r.low, r.low + 4,
       floor(power(random(), 4) * 4)::int,
       floor(power(random(), 2.5) * 5)::int,
       CASE WHEN random() < 0.6 THEN NULL ELSE 1 + floor(random() * 80)::int END,
       CASE WHEN random() < 0.85 THEN NULL ELSE 1 + floor(random() * 100)::int END,
       r.open_acc,
       CASE WHEN random() < 0.85 THEN 0 ELSE 1 END,
       round((random() * 30000)::numeric, 2),
       round((random() * 100)::numeric, 2),
       r.open_acc + floor(random() * 20)::int,
       CASE WHEN random() < 0.95 THEN 0 ELSE 1 END,
       0,
       CASE WHEN random() < 0.1 THEN round((random() * 2000)::numeric, 2) ELSE 0 END,
       round((random() * 300000)::numeric, 2),
       CASE WHEN random() < 0.9 THEN 0 ELSE 1 END,
       CASE WHEN random() < 0.97 THEN 0 ELSE 1 END,
       jsonb_build_object(
           'mort_acc',               floor(random() * 5)::int,
           'num_tl_30dpd',           CASE WHEN random() < 0.97 THEN 0 ELSE 1 END,
           'num_tl_90g_dpd_24m',     CASE WHEN random() < 0.9 THEN 0 ELSE 1 + floor(random() * 3)::int END,
           'num_accts_ever_120_pd',  floor(power(random(), 3) * 4)::int,
           'acc_open_past_24mths',   floor(random() * 8)::int,
           'pct_tl_nvr_dlq',         round((70 + random() * 30)::numeric, 1),
           'bc_util',                round((random() * 100)::numeric, 1),
           'total_bal_ex_mort',      round((random() * 80000)::numeric, 0))
  FROM r;

-- B4. Состояние платежей (1:1). Доли выплаченного зависят от статуса займа.
INSERT INTO loan_payments (loan_id, out_prncp, out_prncp_inv, total_pymnt, total_pymnt_inv,
                           total_rec_prncp, total_rec_int, total_rec_late_fee, recoveries,
                           collection_recovery_fee, last_pymnt_date, last_pymnt_amnt,
                           next_pymnt_date, last_credit_pull_date,
                           last_fico_range_low, last_fico_range_high)
WITH x AS (
    SELECT l.loan_id, l.funded_amnt, l.installment, l.term_months, l.issue_date,
           s.status_name, cp.fico_range_low,
           random()::numeric AS r1, random()::numeric AS r2, random()::numeric AS r3
      FROM loans l
      JOIN loan_statuses s  ON s.status_id = l.status_id
      JOIN credit_profiles cp ON cp.loan_id = l.loan_id
), y AS (
    SELECT x.*,
           CASE WHEN status_name LIKE '%Fully Paid' THEN 1.0
                WHEN status_name ~ '(Charged Off|Default)' THEN 0.7 * r1
                ELSE 0.8 * r1 END                                        AS share
      FROM x
), z AS (
    SELECT y.*,
           round(funded_amnt * share, 2)                                  AS rec_prncp,
           CASE WHEN status_name LIKE '%Fully Paid'
                     THEN round(greatest(installment * term_months - funded_amnt, 0) * (0.4 + 0.6 * r2), 2)
                WHEN status_name ~ '(Charged Off|Default)'
                     THEN round(funded_amnt * 0.25 * r2, 2)
                ELSE round(installment * term_months * share * 0.35, 2) END AS rec_int,
           CASE WHEN r3 < 0.08 THEN round((15 + r2 * 45)::numeric, 2) ELSE 0 END AS late_fee,
           CASE WHEN status_name ~ '(Charged Off|Default)' AND r3 < 0.30
                     THEN round(funded_amnt * 0.15 * r2, 2) ELSE 0 END    AS recov
      FROM y
)
SELECT loan_id,
       CASE WHEN status_name ~ '(Fully Paid|Charged Off|Default)' THEN 0
            ELSE round(funded_amnt - rec_prncp, 2) END,
       CASE WHEN status_name ~ '(Fully Paid|Charged Off|Default)' THEN 0
            ELSE round(funded_amnt - rec_prncp, 2) END,
       rec_prncp + rec_int + late_fee + recov,
       rec_prncp + rec_int + late_fee + recov,
       rec_prncp, rec_int, late_fee, recov,
       round(recov * 0.18, 2),
       least((issue_date + make_interval(months => greatest(1, (term_months * (CASE WHEN status_name LIKE '%Fully Paid' THEN 0.5 + 0.5 * r2
                                                                                    WHEN status_name ~ '(Charged Off|Default)' THEN 0.2 + 0.3 * r2
                                                                                    ELSE 0.8 END))::int)))::date,
             date '2019-03-01'),
       round(installment, 2),
       CASE WHEN status_name IN ('Current', 'In Grace Period') OR status_name LIKE 'Late%'
            THEN date '2019-04-01' END,
       date '2019-03-01',
       fico_range_low, fico_range_low + 4
  FROM z;

-- B5. Реструктуризация (~1,5% займов, чаще у проблемных) и урегулирование (часть списанных)
-- Отбор строк по случайному признаку делается в CTE MATERIALIZED, иначе планировщик
-- может перенести условие с random() на сканирование справочника статусов и вычислить
-- его один раз на статус, а не на займ.
INSERT INTO hardship_plans (loan_id, hardship_type, hardship_reason, hardship_status, deferral_term,
                            hardship_amount, hardship_start_date, hardship_end_date,
                            payment_plan_start_date, hardship_length, hardship_dpd,
                            hardship_loan_status, orig_projected_additional_accrued_interest,
                            hardship_payoff_balance_amount, hardship_last_payment_amount)
WITH c AS MATERIALIZED (
    SELECT l.loan_id, l.installment, l.loan_amnt, l.issue_date, s.status_name,
           random() AS r
      FROM loans l
      JOIN loan_statuses s ON s.status_id = l.status_id
     WHERE l.issue_date < date '2018-06-01'
)
SELECT c.loan_id,
       'INTEREST ONLY-3 MONTHS DEFERRAL',
       (ARRAY['UNEMPLOYMENT','MEDICAL','NATURAL_DISASTER','FAMILY_DEATH','DISABILITY'])[1 + floor(random() * 5)::int],
       (ARRAY['ACTIVE','COMPLETED','BROKEN'])[1 + floor(random() * 3)::int],
       3,
       round((c.installment * 3)::numeric, 2),
       (c.issue_date + interval '8 months')::date,
       (c.issue_date + interval '11 months')::date,
       (c.issue_date + interval '8 months')::date,
       3,
       floor(random() * 30)::int,
       'Late (31-120 days)',
       round((c.loan_amnt * 0.01)::numeric, 2),
       round((c.loan_amnt * 0.8)::numeric, 2),
       round(c.installment, 2)
  FROM c
 WHERE c.r < CASE WHEN c.status_name ~ '(Charged Off|Default|Late)' THEN 0.06 ELSE 0.004 END;

INSERT INTO debt_settlements (loan_id, debt_settlement_flag_date, settlement_status, settlement_date,
                              settlement_amount, settlement_percentage, settlement_term)
WITH c AS MATERIALIZED (
    SELECT l.loan_id, l.issue_date, l.funded_amnt,
           random() AS r, (40 + random() * 40)::numeric AS pct
      FROM loans l
      JOIN loan_statuses s ON s.status_id = l.status_id
     WHERE s.status_name ~ 'Charged Off'
)
SELECT c.loan_id,
       (c.issue_date + interval '14 months')::date,
       (ARRAY['COMPLETE','ACTIVE','BROKEN'])[1 + floor(random() * 3)::int],
       (c.issue_date + interval '16 months')::date,
       round(c.funded_amnt * c.pct / 100, 2),
       round(c.pct, 2),
       1 + floor(random() * 12)::int
  FROM c
 WHERE c.r < 0.12;

-- B6. Созаёмщики для Joint App
INSERT INTO joint_applicants (loan_id, annual_inc_joint, dti_joint, verification_status_joint,
                              revol_bal_joint, sec_app_fico_range_low, sec_app_fico_range_high,
                              sec_app_earliest_cr_line, sec_app_inq_last_6mths, sec_app_mort_acc,
                              sec_app_open_acc, sec_app_revol_util, sec_app_open_act_il,
                              sec_app_num_rev_accts, sec_app_chargeoff_within_12_mths,
                              sec_app_collections_12_mths_ex_med, sec_app_mths_since_last_major_derog)
WITH c AS MATERIALIZED (
    SELECT l.loan_id, l.annual_inc,
           5 * round((650 + random() * 120) / 5)::int AS low
      FROM loans l
     WHERE l.application_type = 'Joint App'
)
SELECT c.loan_id,
       round((c.annual_inc * (1.3 + random() * 0.8))::numeric, 2),
       round((random() * 30)::numeric, 2),
       (ARRAY['Verified','Source Verified','Not Verified'])[1 + floor(random() * 3)::int],
       round((random() * 40000)::numeric, 2),
       c.low, c.low + 4,
       date_trunc('month', date '1988-01-01' + floor(random() * 9000)::int)::date,
       floor(random() * 3)::int, floor(random() * 3)::int, 3 + floor(random() * 12)::int,
       round((random() * 100)::numeric, 2), floor(random() * 5)::int, 2 + floor(random() * 10)::int,
       0, 0, CASE WHEN random() < 0.7 THEN NULL ELSE floor(random() * 60)::int END
  FROM c;

CALL sp_bulk_load_mode(false);
COMMIT;
\endif

-- ---------------------------------------------------------------------
-- C. Синтетика: borrower_pii, collaterals, guarantors
-- ---------------------------------------------------------------------
-- Триггеры на время генерации отключаются: иначе в audit_log попадут миллионы
-- «вставок» служебного характера.
CALL sp_bulk_load_mode(true);

-- C1. Прямые идентификаторы: по одной строке на заёмщика. Значения выводятся из
-- borrower_id детерминированно, поэтому повторный запуск даёт тот же результат,
-- а телефон и email уникальны по построению.
INSERT INTO borrower_pii (borrower_id, full_name, birth_date, phone, email)
SELECT b.borrower_id,
       f.fn || ' ' || f.ln,
       date '1940-01-01' + ((b.borrower_id * 2654435761) % 21000)::int,
       '+1' || (2000000000 + b.borrower_id)::text,
       lower(f.fn || '.' || f.ln) || b.borrower_id || '@example.com'
  FROM borrowers b
  CROSS JOIN LATERAL (
        SELECT (ARRAY['James','Mary','John','Patricia','Robert','Jennifer','Michael','Linda',
                      'William','Elizabeth','David','Barbara','Richard','Susan','Joseph','Jessica',
                      'Thomas','Sarah','Charles','Karen','Daniel','Nancy','Matthew','Lisa',
                      'Anthony','Betty','Mark','Margaret','Donald','Sandra','Steven','Ashley',
                      'Paul','Kimberly','Andrew','Emily','Joshua','Donna','Kenneth','Michelle'])
               [1 + (b.borrower_id % 40)::int] AS fn,
               (ARRAY['Smith','Johnson','Williams','Brown','Jones','Garcia','Miller','Davis',
                      'Rodriguez','Martinez','Hernandez','Lopez','Gonzalez','Wilson','Anderson',
                      'Thomas','Taylor','Moore','Jackson','Martin','Lee','Perez','Thompson',
                      'White','Harris','Sanchez','Clark','Ramirez','Lewis','Robinson','Walker',
                      'Young','Allen','King','Wright','Scott','Torres','Nguyen','Hill','Flores'])
               [1 + ((b.borrower_id / 40) % 40)::int] AS ln) f
 WHERE NOT EXISTS (SELECT 1 FROM borrower_pii p WHERE p.borrower_id = b.borrower_id);

-- C2. Обеспечение: ~35% займов обеспечены, у 20% из них два объекта.
-- Стоимость залога — случайная доля от суммы займа (40–160%), поэтому часть
-- договоров попадает в выборку «обеспечение < 80%» из queries.sql.
INSERT INTO collaterals (loan_id, collateral_type, market_value, appraisal_date, description)
SELECT l.loan_id,
       t.ctype,
       round((l.loan_amnt * (0.4 + 1.2 * random()) / n.cnt)::numeric, 2),
       l.issue_date - floor(random() * 60)::int,
       'Synthetic ' || lower(t.ctype)
  FROM loans l
  CROSS JOIN LATERAL (SELECT CASE WHEN (l.loan_id % 100) < 7 THEN 2 ELSE 1 END AS cnt) n
  CROSS JOIN LATERAL generate_series(1, n.cnt) AS k
  CROSS JOIN LATERAL (SELECT (ARRAY['REAL_ESTATE','VEHICLE','DEPOSIT','EQUIPMENT','SECURITIES'])
                              [1 + ((l.loan_id + k) % 5)::int] AS ctype) t
 WHERE (l.loan_id % 100) < 35
   AND NOT EXISTS (SELECT 1 FROM collaterals c WHERE c.loan_id = l.loan_id);

-- C3. Поручители: ~15% займов, у 20% из них два поручителя.
INSERT INTO guarantors (loan_id, full_name, birth_date, phone, passport_data, guarantee_amount)
SELECT l.loan_id,
       f.fn || ' ' || f.ln,
       date '1940-01-01' + ((l.loan_id * 40503 + k * 7919) % 20000)::int,
       '+1' || (3000000000 + l.loan_id * 3 + k)::text,
       lpad((1000 + (l.loan_id * 31 + k) % 9000)::text, 4, '0') || ' ' ||
       lpad(((l.loan_id * 7919 + k * 104729) % 1000000)::text, 6, '0'),
       round((l.loan_amnt * (0.3 + 0.7 * random()))::numeric, 2)
  FROM loans l
  CROSS JOIN LATERAL generate_series(1, CASE WHEN (l.loan_id % 100) BETWEEN 40 AND 43 THEN 2 ELSE 1 END) AS k
  CROSS JOIN LATERAL (
        SELECT (ARRAY['Brian','Helen','George','Deborah','Edward','Rachel','Ronald','Carolyn',
                      'Timothy','Janet','Jason','Maria','Jeffrey','Heather','Ryan','Diane'])
               [1 + ((l.loan_id + k) % 16)::int] AS fn,
               (ARRAY['Adams','Baker','Campbell','Carter','Collins','Edwards','Evans','Green',
                      'Hall','Mitchell','Morris','Nelson','Parker','Phillips','Roberts','Turner'])
               [1 + ((l.loan_id / 16 + k) % 16)::int] AS ln) f
 WHERE (l.loan_id % 100) BETWEEN 40 AND 54
   AND NOT EXISTS (SELECT 1 FROM guarantors g WHERE g.loan_id = l.loan_id);

CALL sp_bulk_load_mode(false);

ANALYZE;
