# Проект ролей PostgreSQL

Реализация — `sql/roles.sql`; логика — `access_matrix.md`; проверка — `tests/check_roles.sql`.

## 1. Роли

Групповые роли создаются с `NOLOGIN`: сотрудник получает личную учётную запись (`CREATE ROLE anna LOGIN IN ROLE credit_analyst`), а права группы меняются в одном месте. Пароли в репозиторий не попадают.

| Роль | Атрибуты | Назначение |
|---|---|---|
| `credit_operator` | NOLOGIN | оформление заёмщиков, договоров, обеспечения |
| `loan_committee` | NOLOGIN | решения по займам и планам помощи |
| `collection_specialist` | NOLOGIN | взыскание, связь с должниками |
| `credit_analyst` | NOLOGIN | аналитика на обезличенных данных |
| `security_auditor` | NOLOGIN | чтение журнала |
| `db_admin` | NOLOGIN, `CREATEROLE`, член `pg_monitor` | управление учётными записями, справочники, статистика сервера |
| `etl_loader` | NOLOGIN | загрузка займов |
| `backup_service` | NOLOGIN, член `pg_read_all_data` | резервное копирование |
| `job_service` | NOLOGIN | плановые процедуры |

## 2. Схема и базовый запрет

- `REVOKE ALL` на схему, таблицы, последовательности, функции и процедуры у `PUBLIC`: по умолчанию PostgreSQL выдаёт `EXECUTE` на функции всем, это нужно снять явно.
- `GRANT USAGE ON SCHEMA lending` каждой из 9 ролей; без `USAGE` таблицы недоступны даже при наличии прав на них.
- Скрипт идемпотентен: перед выдачей права снимаются со всех ролей, поэтому устаревшие права не накапливаются.

## 3. Права по ролям

| Роль | Таблицы и представления | Функции и процедуры |
|---|---|---|
| `credit_operator` | `SELECT, INSERT, UPDATE`: `borrowers`, `borrower_pii`, `collaterals`, `guarantors`, `joint_applicants`; `SELECT, INSERT`: `loans`, `credit_profiles`, `loan_payments` + `UPDATE` столбцов платежей; `SELECT`: `hardship_plans`, `debt_settlements`, справочники | — |
| `loan_committee` | `SELECT`: заёмщики, договоры, профили, платежи, залог, планы, витрина, `v_loan_profit`; `guarantors` — 3 столбца; `UPDATE` только `loans.status_id`, `hardship_plans.hardship_status`, `debt_settlements.settlement_status` | `fn_borrower_risk_level` |
| `collection_specialist` | столбцовые `SELECT`: `borrowers` (2), `borrower_pii` (3), `loans` (8), `guarantors` (5); `SELECT`: `loan_payments`, `collaterals`; `UPDATE` `recoveries`, `collection_recovery_fee`; `SELECT, INSERT, UPDATE`: `hardship_plans`, `debt_settlements` | — |
| `credit_analyst` | `SELECT`: `v_borrower_anon`, `v_loan_analytics`, `v_risk_mart_anon`, `v_loan_profit`, `collaterals`, `hardship_plans`, `debt_settlements`, `credit_profiles`; `guarantors` — 3 столбца | — |
| `security_auditor` | `SELECT`: `audit_log` | — |
| `db_admin` | `SELECT, INSERT, UPDATE, DELETE`: только справочники | `sp_refresh_marts` |
| `etl_loader` | `SELECT, INSERT, UPDATE`: 7 таблиц договора и заёмщиков; `SELECT, INSERT`: справочники | — |
| `backup_service` | чтение всего через `pg_read_all_data` | — |
| `job_service` | нет прямых прав | `sp_purge_audit_log`, `sp_purge_expired_pii`, `sp_refresh_marts` |

## 4. Представления и функции

- **Обезличенные представления** (`v_borrower_anon`, `v_loan_analytics`, `v_risk_mart_anon`) принадлежат владельцу, работают с его правами, поэтому аналитику не нужен доступ к базовым таблицам. Создаются `WITH (security_barrier = true)`.
- **Процедуры очистки и обновления** объявлены `SECURITY DEFINER` с зафиксированным `search_path`: `job_service` может их запустить, но не может сам удалить строку из `audit_log` или `borrower_pii`. Принцип: роли выдаётся право на действие, а не на данные.
- **`tg_audit_row`** (аудит) — `SECURITY DEFINER`, у `PUBLIC` отозван `EXECUTE`: пользователи не получают прав на журнал, но их изменения в нём фиксируются.
- **`fn_borrower_risk_level`** выполняется с правами вызывающего: комитет видит только то, что ему разрешено читать.
- **`sp_bulk_load_mode`** оставлена владельцу: роль, умеющая отключать триггеры, умеет отключить аудит и ограничение 50% дохода.

## 5. Особенности администратора

`db_admin` не читает данные: у него нет прав ни на одну таблицу, кроме справочников. Это разделение обязанностей: тот, кто управляет доступом, не должен пользоваться им для чтения ПДн. Изменения структуры выполняет владелец объектов по заявке. Статистику сервера (`pg_stat_statements`, `pg_stat_activity`) `db_admin` видит через `pg_monitor`; тексты запросов, выполненных другими, при этом показываются.

## 6. Обоснование выбора прав

| Решение | Почему |
|---|---|
| Оператор не может `UPDATE` договор | П3: оформленный договор изменяют только решением комитета; ошибку исправляет повторное оформление под контролем |
| Комитет обновляет только статус | комитет решает, а не редактирует условия; сумма и ставка защищены от случайной правки |
| Взыскание видит ФИО и телефон, но не email, дату рождения, паспорт | 230-ФЗ: для связи с должником нужны минимальные сведения |
| Столбцовые права на `guarantors` | сумма поручительства нужна комитету и аналитику, личные данные — нет; отдельная таблица не нужна, достаточно прав на столбцы |
| Аналитик работает с представлениями | вместо точного дохода и стажа — диапазоны; нельзя связать заёмщика с реальной личностью |
| Ни у кого нет `DELETE` на бизнес-таблицы | П5: история нужна для аудита и скоринга; удаление по сроку — процедурами |
| `etl_loader` без `borrower_pii`, `guarantors`, `audit_log` | загрузчику ПДн не нужны; компрометация его учётной записи не раскрывает личные данные |

## 7. Проверка запретов

`tests/check_roles.sql` выполняет 59 проверок под каждой ролью (SET ROLE) и сравнивает с ожидаемым; результат на демо-базе: **59 PASS, 0 FAIL**. Примеры реальных ответов сервера:

```text
-- credit_analyst
SELECT * FROM lending.borrower_pii;          ERROR: permission denied for table borrower_pii
SELECT passport_data FROM lending.guarantors; ERROR: permission denied for table guarantors
SELECT annual_inc FROM lending.loans;         ERROR: permission denied for table loans
SELECT * FROM lending.v_loan_analytics;       -- работает: income_band вместо annual_inc
-- collection_specialist
SELECT email FROM lending.borrower_pii;       ERROR: permission denied for table borrower_pii
-- credit_operator
DELETE FROM lending.loans;                    ERROR: permission denied for table loans
-- security_auditor
DELETE FROM lending.audit_log;                ERROR: permission denied for table audit_log
-- etl_loader
CALL lending.sp_bulk_load_mode(true);         ERROR: permission denied for procedure sp_bulk_load_mode
```

## 8. Допущения

1. Администратор не читает данные; смена структуры — через владельца объектов.
2. Роли создаются на уровне кластера: `roles.sql` повторяется в каждой базе, но роли общие.
3. Для строкового разграничения (например, оператор видит только «свои» займы) потребовался бы Row-Level Security; в проекте он не используется, так как признака «ответственный сотрудник» в данных нет.
