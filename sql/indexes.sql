-- =====================================================================
-- indexes.sql: индексы под тяжёлые запросы (этап 7)
-- Запуск: после загрузки данных, psql -d <база> -f sql/indexes.sql
-- Базовые индексы (штат, поручители, GIN по bureau_extra, журнал) лежат в schema.sql.
-- Здесь индексы, эффект которых измеряется через EXPLAIN ANALYZE (README, раздел 6).
-- =====================================================================
SET search_path = lending, public;

-- FK не создаёт индекс автоматически: без него выборка займов заёмщика и join
-- loans -> borrowers читают всю таблицу. Используется в Q1, Q-A (python), витрине.
CREATE INDEX IF NOT EXISTS idx_loans_borrower_id ON loans (borrower_id);

-- Q1: фильтр по последнему году выдачи. Строки loans физически идут по дате выдачи
-- (файл отсортирован по id), поэтому BRIN компактнее B-tree.
CREATE INDEX IF NOT EXISTS idx_loans_issue_date_brin ON loans USING brin (issue_date);

-- Q2: покрывающий индекс. loan_id для join, market_value и тип читаются из индекса
-- без обращения к таблице (Index Only Scan).
CREATE INDEX IF NOT EXISTS idx_collaterals_loan_covering
    ON collaterals (loan_id) INCLUDE (market_value, collateral_type);

-- Q8: поиск списанных займов по статусу; индекс по status_id уменьшает чтение loans.
CREATE INDEX IF NOT EXISTS idx_loans_status_id ON loans (status_id);

ANALYZE;
