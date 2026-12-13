-- =====================================================================
-- monitoring.sql: статистика использования таблиц, индексов и диска (этап 4)
-- Выполняет администратор (членство в pg_monitor достаточно для чтения статистики).
--
-- Подготовка (один раз, нужна перезагрузка сервера):
--   postgresql.conf:  shared_preload_libraries = 'pg_stat_statements'
--                     pg_stat_statements.track = all
--   затем:            CREATE EXTENSION pg_stat_statements;   -- в нужной базе
--   Для оценки времени чтения с диска:  track_io_timing = on
-- Расширения: pg_stat_statements (счётчики запросов), pgstattuple (раздутость таблиц).
-- Встроенные представления pg_stat_* работают без расширений.
-- =====================================================================
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;
CREATE EXTENSION IF NOT EXISTS pgstattuple;

-- M1. Самые ресурсоёмкие запросы по суммарному времени.
-- total_exec_time — сколько сервер потратил на запрос всего; именно он показывает,
-- что оптимизировать в первую очередь (частый быстрый запрос может «съесть» больше редкого медленного).
SELECT queryid,
       calls,
       round(total_exec_time::numeric, 1)           AS total_ms,
       round(mean_exec_time::numeric, 2)            AS mean_ms,
       round((100 * total_exec_time / sum(total_exec_time) OVER ())::numeric, 1) AS pct_of_all,
       rows,
       left(regexp_replace(query, '\s+', ' ', 'g'), 100) AS query
  FROM pg_stat_statements
 WHERE dbid = (SELECT oid FROM pg_database WHERE datname = current_database())
 ORDER BY total_exec_time DESC
 LIMIT 10;

-- M2. Самые частые запросы и их эффективность чтения буферов.
-- hit_pct — доля блоков, найденных в кэше shared_buffers; низкое значение у частого запроса — повод для индекса.
SELECT calls,
       round(mean_exec_time::numeric, 3) AS mean_ms,
       shared_blks_hit, shared_blks_read,
       round(100.0 * shared_blks_hit / nullif(shared_blks_hit + shared_blks_read, 0), 1) AS hit_pct,
       left(regexp_replace(query, '\s+', ' ', 'g'), 100) AS query
  FROM pg_stat_statements
 ORDER BY calls DESC
 LIMIT 10;

-- M3. Использование таблиц: последовательные чтения против индексных.
-- Большое seq_scan / seq_tup_read у крупной таблицы — кандидат на индекс.
SELECT relname,
       seq_scan, seq_tup_read,
       idx_scan, idx_tup_fetch,
       round(100.0 * idx_scan / nullif(seq_scan + idx_scan, 0), 1) AS idx_scan_pct,
       n_tup_ins, n_tup_upd, n_tup_del
  FROM pg_stat_user_tables
 WHERE schemaname = 'lending'
 ORDER BY seq_tup_read DESC;

-- M4. Использование индексов и размер. idx_scan = 0 при большом размере — индекс не работает,
-- а замедляет вставки и занимает диск (кандидат на удаление после проверки за разумный срок).
SELECT s.relname AS table_name, s.indexrelname AS index_name,
       s.idx_scan,
       pg_size_pretty(pg_relation_size(s.indexrelid)) AS index_size,
       pg_get_indexdef(s.indexrelid) AS definition
  FROM pg_stat_user_indexes s
 WHERE s.schemaname = 'lending'
 ORDER BY s.idx_scan, pg_relation_size(s.indexrelid) DESC;

-- M5. Использование диска: таблица, индексы, TOAST.
SELECT c.relname,
       pg_size_pretty(pg_table_size(c.oid))           AS table_size,
       pg_size_pretty(pg_indexes_size(c.oid))         AS indexes_size,
       pg_size_pretty(pg_total_relation_size(c.oid))  AS total_size,
       c.reltuples::bigint                            AS est_rows
  FROM pg_class c
  JOIN pg_namespace n ON n.oid = c.relnamespace
 WHERE n.nspname = 'lending' AND c.relkind IN ('r', 'm')
 ORDER BY pg_total_relation_size(c.oid) DESC;

-- M6. Эффективность кэша по таблицам (доля чтений из памяти).
SELECT relname,
       heap_blks_read, heap_blks_hit,
       round(100.0 * heap_blks_hit / nullif(heap_blks_hit + heap_blks_read, 0), 2) AS cache_hit_pct
  FROM pg_statio_user_tables
 WHERE schemaname = 'lending'
 ORDER BY heap_blks_read DESC;

-- M7. «Мёртвые» строки и автовакуум: раздутость после массовых UPDATE (loan_payments обновляется ежемесячно).
SELECT relname, n_live_tup, n_dead_tup,
       round(100.0 * n_dead_tup / nullif(n_live_tup + n_dead_tup, 0), 2) AS dead_pct,
       last_autovacuum, last_autoanalyze
  FROM pg_stat_user_tables
 WHERE schemaname = 'lending'
 ORDER BY n_dead_tup DESC;

-- M8. Точная оценка раздутости таблицы (читает всю таблицу, запускать вне пика).
SELECT * FROM pgstattuple('lending.loan_payments');

-- M9. Активные сессии и долгие запросы.
SELECT pid, usename, state, now() - query_start AS running_for,
       left(query, 80) AS query
  FROM pg_stat_activity
 WHERE datname = current_database() AND state <> 'idle' AND pid <> pg_backend_pid()
 ORDER BY query_start;

-- M10. Размер журнала аудита по таблицам и дням (контроль роста и срока хранения).
SELECT table_name, date_trunc('day', changed_at)::date AS day, operation, count(*) AS events
  FROM lending.audit_log
 GROUP BY 1, 2, 3
 ORDER BY 2 DESC, 4 DESC
 LIMIT 20;

-- Сброс накопленной статистики (перед чистым замером): SELECT pg_stat_statements_reset();
