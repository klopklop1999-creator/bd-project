-- =====================================================================
-- queries.sql: аналитические запросы и витрина данных
-- СУБД: PostgreSQL 14+
-- Запуск: psql -d <база> -f sql/queries.sql   (создаёт объекты и выполняет запросы)
-- Порядок: schema.sql -> triggers_functions.sql -> seed.sql / загрузка -> queries.sql
--
-- Содержание:
--   V1  представление v_loan_profit        финансовый результат по займу
--   Q1  ТОП-5 заёмщиков по прибыли за последний год (CTE + JOIN)
--   Q2  займы с обеспечением < 80% суммы (оконные функции)
--   Q3  дефолтность по рейтингу и цели займа (JOIN + GROUP BY + HAVING)
--   Q4  динамика по годам выдачи (CTE + оконные функции LAG / SUM OVER)
--   Q5  материализованная витрина mv_borrower_risk_mart + REFRESH
--   Q6  поиск по JSONB-показателям бюро (GIN)
--   Q7  реструктуризация и урегулирование по рейтингам (LEFT JOIN)
--   Q8  списанные займы без обеспечения и без поручителя (anti-join)
--
-- «Последний год» в датасете 2007–2018 означает последние 12 месяцев ПО ДАННЫМ,
-- а не календарный год запуска запроса: граница берётся как max(issue_date).
-- Для заёмщика-физлица «выручка» заменена на annual_inc, «чистая прибыль»
-- считается как результат кредитора по займу (см. V1 и data_map.md).
-- =====================================================================

SET search_path = lending, public;

-- ---------------------------------------------------------------------
-- V1. Финансовый результат кредитора по займу (VIEW)
-- ---------------------------------------------------------------------
-- net_profit = полученные проценты + штрафы + взыскания - комиссия за взыскание
--              - потери основного долга по списанным займам.
-- Потери основного долга: выдано минус возвращено, только для Charged Off / Default.
CREATE OR REPLACE VIEW v_loan_profit AS
SELECT l.loan_id,
       l.borrower_id,
       l.sub_grade,
       l.issue_date,
       l.loan_amnt,
       l.funded_amnt,
       s.status_name,
       p.out_prncp,
       p.total_rec_int,
       p.total_rec_late_fee,
       p.recoveries,
       p.collection_recovery_fee,
       CASE WHEN s.status_name ~* '(charged off|default)'
            THEN greatest(l.funded_amnt - p.total_rec_prncp, 0)
            ELSE 0 END                                              AS principal_loss,
       p.total_rec_int + p.total_rec_late_fee + p.recoveries - p.collection_recovery_fee
         - CASE WHEN s.status_name ~* '(charged off|default)'
                THEN greatest(l.funded_amnt - p.total_rec_prncp, 0)
                ELSE 0 END                                          AS net_profit
  FROM loans l
  JOIN loan_statuses s ON s.status_id = l.status_id
  JOIN loan_payments p ON p.loan_id = l.loan_id;

COMMENT ON VIEW v_loan_profit IS
    'Финансовый результат кредитора по займу. Категория: коммерческая тайна';

-- ---------------------------------------------------------------------
-- Q1. ТОП-5 заёмщиков по чистой прибыли за последний год + их непогашенный долг
-- ---------------------------------------------------------------------
-- Цель: выделить заёмщиков, принёсших платформе наибольший результат по займам,
-- выданным за последние 12 месяцев данных, и показать их текущую долговую нагрузку.
-- Приёмы: CTE; агрегат по представлению; долг считается только для 5 найденных
-- заёмщиков (а не для всех), поэтому дорогой join к loans выполняется по 5 ключам.
WITH bounds AS (
    SELECT max(issue_date) AS data_end FROM loans
),
yearly AS (
    SELECT v.borrower_id,
           sum(v.net_profit) AS net_profit_1y,
           count(*)          AS loans_1y
      FROM v_loan_profit v
      CROSS JOIN bounds b
     WHERE v.issue_date > b.data_end - INTERVAL '1 year'
     GROUP BY v.borrower_id
),
top5 AS (
    SELECT * FROM yearly ORDER BY net_profit_1y DESC, borrower_id LIMIT 5
)
SELECT t.borrower_id,
       t.loans_1y,
       round(t.net_profit_1y, 2)                       AS net_profit_1y,
       coalesce(sum(p.out_prncp), 0)                   AS outstanding_principal,
       count(l.loan_id)                                AS loans_total
  FROM top5 t
  JOIN loans l          ON l.borrower_id = t.borrower_id
  LEFT JOIN loan_payments p ON p.loan_id = l.loan_id
 GROUP BY t.borrower_id, t.loans_1y, t.net_profit_1y
 ORDER BY t.net_profit_1y DESC;

-- ---------------------------------------------------------------------
-- Q2. Займы, где суммарное обеспечение меньше 80% суммы займа
-- ---------------------------------------------------------------------
-- Цель: найти недостаточно обеспеченные договоры для пересмотра условий.
-- Оконная функция sum() OVER (PARTITION BY loan_id) считает общую стоимость залога
-- по договору, не схлопывая строки; row_number() оставляет по одной строке на займ
-- и показывает самый дорогой объект. Рассматриваются только обеспеченные займы:
-- договоры вообще без залога выявляет Q8.
SELECT loan_id, borrower_id, loan_amnt, collateral_objects, total_collateral,
       round(100 * total_collateral / loan_amnt, 1) AS coverage_pct,
       main_collateral_type
  FROM (
        SELECT l.loan_id,
               l.borrower_id,
               l.loan_amnt,
               count(*)          OVER w AS collateral_objects,
               sum(c.market_value) OVER w AS total_collateral,
               c.collateral_type        AS main_collateral_type,
               row_number() OVER (PARTITION BY l.loan_id ORDER BY c.market_value DESC) AS rn
          FROM loans l
          JOIN collaterals c ON c.loan_id = l.loan_id
        WINDOW w AS (PARTITION BY l.loan_id)
       ) t
 WHERE rn = 1
   AND total_collateral < 0.8 * loan_amnt
 ORDER BY coverage_pct, loan_id
 LIMIT 100;

-- ---------------------------------------------------------------------
-- Q3. Дефолтность и доходность по рейтингу и цели займа
-- ---------------------------------------------------------------------
-- Цель: понять, в каких сегментах (рейтинг × цель) ставка не компенсирует потери.
-- Группы меньше 200 займов отбрасываются (HAVING): доля по малой группе шумит.
SELECT g.grade,
       pu.purpose_code,
       count(*)                                         AS loans,
       round(avg(l.int_rate), 2)                        AS avg_rate_pct,
       round(100.0 * count(*) FILTER (WHERE s.status_name ~* '(charged off|default)')
                   / count(*), 2)                       AS default_pct,
       round(sum(l.loan_amnt) / 1e6, 2)                 AS volume_mln
  FROM loans l
  JOIN loan_grades   g  ON g.sub_grade  = l.sub_grade
  JOIN loan_purposes pu ON pu.purpose_id = l.purpose_id
  JOIN loan_statuses s  ON s.status_id  = l.status_id
 GROUP BY g.grade, pu.purpose_code
HAVING count(*) >= 200
 ORDER BY g.grade, default_pct DESC;

-- ---------------------------------------------------------------------
-- Q4. Динамика портфеля по годам выдачи (винтажный анализ)
-- ---------------------------------------------------------------------
-- Цель: увидеть, как менялись объём и качество выдач, и нет ли ухудшения по годам.
-- LAG даёт разницу доли дефолтов к предыдущему году, SUM() OVER — накопленный объём,
-- вторая SUM() OVER () — долю года в портфеле.
WITH vintage AS (
    SELECT extract(year FROM l.issue_date)::int AS vintage_year,
           count(*)                              AS loans,
           sum(l.loan_amnt)                      AS volume,
           100.0 * count(*) FILTER (WHERE s.status_name ~* '(charged off|default)')
                 / count(*)                      AS default_pct
      FROM loans l
      JOIN loan_statuses s ON s.status_id = l.status_id
     GROUP BY 1
)
SELECT vintage_year,
       loans,
       round(volume / 1e6, 2)                                           AS volume_mln,
       round(100 * volume / sum(volume) OVER (), 1)                     AS share_pct,
       round(sum(volume) OVER (ORDER BY vintage_year) / 1e6, 2)         AS cumulative_mln,
       round(default_pct, 2)                                            AS default_pct,
       round(default_pct - lag(default_pct) OVER (ORDER BY vintage_year), 2) AS delta_vs_prev_year
  FROM vintage
 ORDER BY vintage_year;

-- ---------------------------------------------------------------------
-- Q5. Материализованная витрина: заёмщик, доход, нагрузка, уровень риска
-- ---------------------------------------------------------------------
-- Одна строка на заёмщика. Правила risk_level совпадают с функцией
-- fn_borrower_risk_level (triggers_functions.sql), но считаются набором строк:
-- вызов функции для миллионов заёмщиков был бы на порядки медленнее.
-- Проверка согласованности с функцией — в конце раздела.
DROP MATERIALIZED VIEW IF EXISTS mv_borrower_risk_mart;
CREATE MATERIALIZED VIEW mv_borrower_risk_mart AS
WITH per_borrower AS (
    SELECT l.borrower_id,
           count(*)                                    AS loans_cnt,
           sum(l.funded_amnt)                          AS total_funded,
           coalesce(sum(p.out_prncp), 0)               AS outstanding_principal,
           max(l.annual_inc)                           AS annual_inc,
           round(avg(l.int_rate), 2)                   AS avg_int_rate,
           round(avg(l.dti), 2)                        AS avg_dti,
           count(*) FILTER (WHERE s.status_name ~* '(charged off|default)') AS bad_loans,
           min(cp.fico_range_low)                      AS min_fico
      FROM loans l
      JOIN loan_statuses s ON s.status_id = l.status_id
      LEFT JOIN loan_payments   p  ON p.loan_id  = l.loan_id
      LEFT JOIN credit_profiles cp ON cp.loan_id = l.loan_id
     GROUP BY l.borrower_id
)
SELECT pb.borrower_id,
       b.state_code,
       pb.annual_inc,
       pb.loans_cnt,
       pb.total_funded,
       pb.outstanding_principal,
       CASE WHEN pb.annual_inc > 0
            THEN round(pb.outstanding_principal / pb.annual_inc, 4) END AS debt_to_income,
       pb.avg_int_rate,
       pb.avg_dti,
       pb.bad_loans,
       pb.min_fico,
       CASE WHEN pb.bad_loans > 0                                   THEN 'HIGH'
            WHEN pb.outstanding_principal > 0 AND coalesce(pb.annual_inc, 0) = 0 THEN 'HIGH'
            WHEN pb.outstanding_principal = 0                       THEN 'LOW'
            WHEN pb.outstanding_principal / pb.annual_inc >= 0.40   THEN 'HIGH'
            WHEN pb.outstanding_principal / pb.annual_inc >= 0.20   THEN 'MEDIUM'
            ELSE 'LOW' END                                          AS risk_level,
       now()                                                        AS refreshed_at
  FROM per_borrower pb
  JOIN borrowers b ON b.borrower_id = pb.borrower_id
WITH DATA;

-- Уникальный индекс обязателен для REFRESH ... CONCURRENTLY
CREATE UNIQUE INDEX uq_mv_risk_mart_borrower ON mv_borrower_risk_mart (borrower_id);
CREATE INDEX idx_mv_risk_mart_level_state   ON mv_borrower_risk_mart (risk_level, state_code);

COMMENT ON MATERIALIZED VIEW mv_borrower_risk_mart IS
    'Витрина: заёмщик, доход, долговая нагрузка, уровень риска. Категория: ПДн (финансовые сведения) + коммерческая тайна';

-- Обновление витрины (по расписанию или после загрузки данных):
REFRESH MATERIALIZED VIEW CONCURRENTLY mv_borrower_risk_mart;
-- то же через процедуру: CALL sp_refresh_marts();

-- Использование витрины: распределение заёмщиков и долга по уровням риска
SELECT risk_level,
       count(*)                                  AS borrowers,
       round(avg(debt_to_income), 3)             AS avg_debt_to_income,
       round(sum(outstanding_principal) / 1e6, 2) AS outstanding_mln
  FROM mv_borrower_risk_mart
 GROUP BY risk_level
 ORDER BY CASE risk_level WHEN 'HIGH' THEN 1 WHEN 'MEDIUM' THEN 2 ELSE 3 END;

-- Проверка согласованности витрины с функцией на выборке 1000 заёмщиков:
-- результат должен быть 0 расхождений.
SELECT count(*) AS mismatches
  FROM (SELECT borrower_id, risk_level FROM mv_borrower_risk_mart ORDER BY borrower_id LIMIT 1000) m
 WHERE fn_borrower_risk_level(m.borrower_id) IS DISTINCT FROM m.risk_level;

-- ---------------------------------------------------------------------
-- Q6. Займы заёмщиков с просрочками 90+ дней в бюро (поиск по JSONB, GIN)
-- ---------------------------------------------------------------------
-- Цель: выбрать займы, у которых в кредитной истории есть просрочка 90+ дней
-- за 24 месяца, и оценить, как часто такие займы в итоге списываются.
-- Оператор @> (содержит) использует GIN-индекс idx_credit_profiles_bureau_gin.
-- Условие «>= 1» в JSONB не выразить через @>, поэтому проверяются точные значения 1, 2, 3.
SELECT g.grade,
       count(*)                                         AS loans_with_90dpd,
       round(100.0 * count(*) FILTER (WHERE s.status_name ~* '(charged off|default)')
                   / count(*), 2)                       AS default_pct
  FROM credit_profiles cp
  JOIN loans l          ON l.loan_id = cp.loan_id
  JOIN loan_grades g    ON g.sub_grade = l.sub_grade
  JOIN loan_statuses s  ON s.status_id = l.status_id
 WHERE cp.bureau_extra @> '{"num_tl_90g_dpd_24m": 1}'
    OR cp.bureau_extra @> '{"num_tl_90g_dpd_24m": 2}'
    OR cp.bureau_extra @> '{"num_tl_90g_dpd_24m": 3}'
 GROUP BY g.grade
 ORDER BY g.grade;

-- ---------------------------------------------------------------------
-- Q7. Реструктуризация и урегулирование по рейтингам займа
-- ---------------------------------------------------------------------
-- Цель: оценить, как часто проблемные займы каждого рейтинга доходят до
-- реструктуризации или урегулирования и на какую долю долга соглашаются.
-- LEFT JOIN сохраняет займы без планов, поэтому доли считаются от всех займов рейтинга.
SELECT g.grade,
       count(DISTINCT l.loan_id)                                            AS loans,
       count(DISTINCT h.loan_id)                                            AS with_hardship,
       round(100.0 * count(DISTINCT h.loan_id) / count(DISTINCT l.loan_id), 2) AS hardship_pct,
       count(DISTINCT d.loan_id)                                            AS with_settlement,
       round(avg(d.settlement_percentage), 1)                               AS avg_settlement_pct
  FROM loans l
  JOIN loan_grades g           ON g.sub_grade = l.sub_grade
  LEFT JOIN hardship_plans h   ON h.loan_id = l.loan_id
  LEFT JOIN debt_settlements d ON d.loan_id = l.loan_id
 GROUP BY g.grade
 ORDER BY g.grade;

-- ---------------------------------------------------------------------
-- Q8. Списанные займы без обеспечения и без поручителя
-- ---------------------------------------------------------------------
-- Цель: найти потери, которые ничем не были защищены, и оценить размер риска
-- по штатам. NOT EXISTS (anti-join) эффективнее NOT IN: корректно работает с NULL
-- и позволяет выбрать hash anti join.
SELECT b.state_code,
       count(*)                                  AS unprotected_chargeoffs,
       round(sum(l.funded_amnt) / 1e6, 2)        AS funded_mln,
       round(sum(greatest(l.funded_amnt - p.total_rec_prncp, 0)) / 1e6, 2) AS principal_lost_mln
  FROM loans l
  JOIN loan_statuses s ON s.status_id = l.status_id
  JOIN loan_payments p ON p.loan_id   = l.loan_id
  JOIN borrowers b     ON b.borrower_id = l.borrower_id
 WHERE s.status_name ~* 'charged off'
   AND NOT EXISTS (SELECT 1 FROM collaterals c WHERE c.loan_id = l.loan_id)
   AND NOT EXISTS (SELECT 1 FROM guarantors  g WHERE g.loan_id = l.loan_id)
 GROUP BY b.state_code
 ORDER BY principal_lost_mln DESC
 LIMIT 15;
