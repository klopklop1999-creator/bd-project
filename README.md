# Проект по базам данных: портфель потребительских займов (Lending Club)

Групповая работа по дисциплине «Базы данных». БД на PostgreSQL по датасету Lending Club: от карты данных и нормализации до ролей, серверного кода, аналитических запросов, Python-доступа и оптимизации.

**Состав группы и роли:**

| Участник | Роль | Что сделал |
|---|---|---|
| Кутепов | разработчик | Python-доступ (`python/`), загрузка датасета, оптимизация и EXPLAIN ANALYZE (этапы 6–7) |
| Кузьмицкий | администратор | функции, триггеры, аудит, мониторинг, роли и права (этапы 4–5) |
| Сальков | аналитик | датасет, карта данных, классификация, матрица доступа, схема и запросы (этапы 0–3) |

---

## 1. Датасет (этап 0)

**Название:** Lending Club, файл `accepted_2007_to_2018Q4.csv` (Kaggle: «Lending Club Loan Data» / «All Lending Club loan data»).
**Объём:** 2 260 701 строка данных, 151 колонка (требование задания — не менее миллиона строк). В базу загружено 2 260 663 займа, 38 строк отклонены схемой (FICO вне 300–850, нет суммы или даты). Детали и проверка: `docs/load_report.md`, `docs/results/`.
**Предметная область:** P2P-кредитование физических лиц, займы 2007–2018: заявка, условия, кредитный профиль бюро, история погашения, реструктуризация и урегулирование. Подробно: `docs/analysis/domain_description.md`.

В датасете нет ФИО, обеспечения и поручителей: они генерируются (`sql/seed.sql`, правила в `docs/synthetic_data.md`).

## 2. Как получить данные

Файл около 1,6 ГБ в репозиторий не входит (`data/` в `.gitignore`).
1. Скачать датасет Lending Club с Kaggle (нужна учётная запись). Архив содержит `accepted_2007_to_2018Q4.csv` (нужен) и `rejected_2007_to_2018Q4.csv` (не нужен); `.csv.gz` читается напрямую.
2. Положить в `data/raw/accepted_2007_to_2018Q4.csv`.
3. Проверить: первая строка начинается с `id,member_id,loan_amnt,funded_amnt`; `wc -l` — около 2,26 млн строк.

## 3. Структура репозитория

```

project/
├── docs/
│   ├── analysis/
│   │   ├── access_matrix.md
│   │   ├── data_classification.md
│   │   ├── data_flow.png
│   │   ├── data_map.md
│   │   ├── data_protection.md
│   │   ├── db_roles.md
│   │   ├── domain_description.md
│   │   └── tables_overview.md
│   ├── diagrams/
│   │   ├── .gitkeep
│   │   └── er_diagram.png
│   └── synthetic_data.md
│
├── python/
│   ├── db_access.py
│   └── load_lending_club.py
│
├── sql/
│   ├── indexes.sql
│   ├── monitoring.sql
│   ├── queries.sql
│   ├── roles.sql
│   ├── schema.sql
│   ├── seed.sql
│   └── triggers_functions.sql
│
├── tests/
│   ├── check_roles.sql
│   ├── make_fake_lc_csv.py
│   └── run_explain.py
│
├── .gitignore
└── README.md
```
`

## 4. Схема БД

15 таблиц, схема `lending`:

| Группа | Таблицы |
|---|---|
| Справочники | `us_states`, `loan_grades`, `loan_purposes`, `loan_statuses` |
| Заёмщик | `borrowers` (косвенные идентификаторы), `borrower_pii` (прямые, синтетика) |
| Договор | `loans`, `credit_profiles`, `loan_payments`, `joint_applicants` |
| Проблемные займы | `hardship_plans`, `debt_settlements` |
| Обеспечение | `collaterals`, `guarantors` (синтетика) |
| Служебная | `audit_log` |

Ключевые решения: ПДн отдельно от финансовых данных; `loans` и `loan_payments` разделены (условия неизменны, платежи обновляются); 51 показатель бюро в `jsonb` с GIN-индексом; даты и деньги в типах `date`/`numeric`. Подробно: `docs/analysis/tables_overview.md`. ER-диаграмма: `docs/diagrams/er_diagram.png`.

## 5. Как развернуть

Требуется PostgreSQL 14+ и права владельца базы. Порядок важен:

```bash
createdb lending
psql -d lending -f sql/schema.sql                 # 1. таблицы
psql -d lending -f sql/triggers_functions.sql     # 2. функции, триггеры, аудит
# 3а. демо без датасета (быстро, 50 000 займов):
psql -d lending -v demo_loans=50000 -f sql/seed.sql
# 3б. либо реальные данные (справочники + загрузка + синтетика):
psql -d lending -f sql/seed.sql
python3 -m venv .venv && source .venv/bin/activate
pip install "psycopg[binary]" pandas numpy
# пробная загрузка на 100 000 строк (по желанию), затем полная:
DATABASE_URL="dbname=lending" python python/load_lending_club.py data/raw/accepted_2007_to_2018Q4.csv --bulk --limit 100000
DATABASE_URL="dbname=lending" python python/load_lending_club.py data/raw/accepted_2007_to_2018Q4.csv --bulk
psql -d lending -f sql/seed.sql                   #    повторно: ПДн, залоги, поручители для загруженных займов
psql -d lending -f sql/indexes.sql                # 4. индексы (после загрузки)
psql -d lending -f sql/queries.sql                # 5. представление, витрина, запросы
psql -d lending -f sql/roles.sql                  # 6. роли и права
psql -d lending -f tests/check_roles.sql          # 7. проверка прав: ожидается 0 FAIL
bash tests/collect_evidence.sh lending            # 8. результаты на полной базе -> docs/results/
DATABASE_URL="dbname=lending" python python/db_access.py --demo
```

Режим `--bulk` отключает триггеры на время загрузки (иначе аудит запишет миллионы строк, а правило «заём ≤ 50% дохода» отклонит часть исторических договоров); после загрузки триггеры включаются автоматически.

## 6. Результаты EXPLAIN ANALYZE

### 6.1. Замеры на полном датасете (2 260 663 займа)

Снимаются командой `python tests/run_explain.py "dbname=lending"` (вывод сохранён в `docs/results/08_explain_full.txt`). Перед замерами «до» сервер перезапускается, чтобы кэш был холодным (требование задания); индексы из `indexes.sql` удаляются, затем создаются заново.

### 6.2.Замеры 

Замеры сняты на PostgreSQL 16 в песочнице, кэш прогрет, лучшее из 3 запусков. Сохранены как контрольные: показывают тот же эффект индексов на меньшем объёме.

| Запрос | Индекс | До, мс | После, мс | Буферы до → после | Тип сканирования до → после |
|---|---|---|---|---|---|
| Q1 ТОП-5 заёмщиков по прибыли за год | `idx_loans_issue_date_brin` (BRIN), `idx_loans_borrower_id` | 524 | 214 | 44 192 → 10 581 | Seq Scan on loans → Bitmap Heap Scan (BRIN) + Index Scan по `borrower_id` |
| Q2 обеспечение < 80% (займы с 09.2018) | `idx_collaterals_loan_covering` (INCLUDE) | 50,0 | 15,4 | 7 194 → 8 999 | Seq Scan on loans + collaterals → Bitmap Heap Scan on loans + Index Only Scan on collaterals |
| Q6 JSONB-показатели бюро | `idx_credit_profiles_bureau_gin` | 93,9 | 15,2 | 13 637 → 7 184 | Seq Scan → Bitmap Heap Scan (GIN) |
| Q8 списанные без залога и поручителя | `idx_loans_status_id` | 70,0 | 17,2 | 7 180 → 1 917 | Seq Scan on loans → Bitmap Heap Scan |
| QA займы заёмщика по id (Python) | `idx_loans_borrower_id` | 37,6 | 0,02 | 5 679 → 3 | Seq Scan on loans → Index Scan |

### Разбор статистики

- **QA (×1800).** Внешний ключ `loans.borrower_id` не создаёт индекса автоматически. Без него выборка займов одного заёмщика читала всю таблицу (5 679 буферов); с B-tree — 3 буфера. Это самый частый запрос системы (Python, функция риска, витрина).
- **Q6 (×6, GIN).** Оператор `@>` с `jsonb_path_ops` ищет значение по инвертированному индексу; `Bitmap Heap Scan` читает только страницы, где есть совпадения. Блоков вдвое меньше, потому что остальные страницы таблицы не читаются.
- **Q8 (×4).** Условие по статусу отбирает малую долю строк; индекс по `status_id` даёт Bitmap Scan вместо полного прохода. Блоки: 7 180 → 1 917.
- **Q1 (×2,5, BRIN).** `loans` хранится в порядке выдачи, поэтому BRIN по `issue_date` отсекает старые блоки; размер индекса 24 КБ против 2,1 МБ у B-tree по той же колонке (в 87 раз меньше на 300 тыс. строк). Буферов в 4 раза меньше.
- **Q2 (×3).** Время упало за счёт выбора плана (Bitmap по займам + Index Only Scan по залогу), но число буферов выросло: индекс-only читает собственные страницы индекса, а не таблицу `collaterals`. Выигрыш — в отсутствии прохода по всей `collaterals` (после `VACUUM` `Heap Fetches: 0`, проверено); на больших объёмах разница будет заметнее.

**Применённая оптимизация:** индексы (B-tree, BRIN, GIN, покрывающий). Планы снимались после `ANALYZE`; для «до» индексы удалялись. Кэш не сбрасывался: берётся лучшее из трёх запусков, поэтому сравнение идёт по планам и числу буферов, а не по «холодному» чтению с диска. 

## 7. Роли и права

| Роль | Что видит и делает |
|---|---|
| `credit_operator` | оформляет заёмщиков, договоры, залог, поручителей, платежи; договор после создания не меняет |
| `loan_committee` | читает договоры и витрину риска; обновляет только статусы (займ, реструктуризация, урегулирование) |
| `collection_specialist` | ФИО и телефон должника и поручителя (без паспорта и email); взыскание; планы помощи |
| `credit_analyst` | только обезличенные представления (диапазон дохода, полоса FICO, залог без описания); ПДн, `credit_profiles` и `collaterals` напрямую недоступны |
| `security_auditor` | только чтение `audit_log` |
| `db_admin` | учётные записи, справочники, статистика сервера; данных не читает |
| `etl_loader`, `backup_service`, `job_service` | загрузка; копии; очистка по сроку хранения (только процедуры) |

Матрица: `docs/analysis/access_matrix.md`, проект: `docs/analysis/db_roles.md`. Автопроверка `tests/check_roles.sql`: **65 PASS / 0 FAIL** (результат на полной базе: `docs/results/07_check_roles.txt`).

## 8. Статистика использования (расширения)

`sql/monitoring.sql`: `pg_stat_statements` (требует `shared_preload_libraries` и перезапуска сервера) для самых частых и дорогих запросов; встроенные `pg_stat_user_tables/indexes`, `pg_statio_user_tables` — использование таблиц, индексов, кэша; `pgstattuple` — раздутость таблиц; `pg_relation_size` — диск.

## 9. Что проверено

- **На реальном датасете Lending Club (2 260 701 строка):** загрузчик (`--bulk`, порциями по 100 000, повторный запуск не создаёт дублей), схема, триггеры, аудит с маскированием, функция риска, роли и права (`check_roles.sql`), запросы и витрина. Счётчики, размеры, состояние триггеров и распределение статусов — `docs/results/`.
- **Допущение по правилу «заём ≤ 50% дохода»:** исторические займы загружаются с отключёнными триггерами (`--bulk`), поэтому часть из них правило нарушает; их число — `docs/results/05_income_rule_violators.txt`. Для новых займов триггер действует.