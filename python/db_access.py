"""db_access.py: программный доступ к БД кредитного портфеля (PostgreSQL, psycopg 3).

Подключение берётся из переменных окружения (пароль не хранится в репозитории):
    PGHOST, PGPORT, PGDATABASE, PGUSER, PGPASSWORD   либо одна строка DATABASE_URL.

Запуск демонстрации:  python python/db_access.py --demo
Зависимости:          pip install "psycopg[binary]" pandas

Что реализовано (этап 6 задания):
  1. connect()                  подключение; search_path = lending
  2. get_borrower_loans()       параметризованный SELECT по идентификатору заёмщика
  3. register_loan()            вставка договора и платежа в одной транзакции с откатом
  4. export_mart_to_csv()       витрина mv_borrower_risk_mart -> pandas -> CSV
  5. batch_insert()             пакетная загрузка в таблицы через COPY
  6. data_quality_report()      строки, пропуски, дубли по ключам
  7. staged_upsert_loans()      паттерн «переливка через staging + идемпотентный upsert»
"""
from __future__ import annotations

import argparse
import os
import sys
from datetime import date
from decimal import Decimal
from typing import Iterable, Sequence

import pandas as pd
import psycopg
from psycopg import errors, sql

SCHEMA = "lending"


# ---------------------------------------------------------------------------
# 1. Подключение
# ---------------------------------------------------------------------------
def connect(autocommit: bool = False) -> psycopg.Connection:
    """Открывает соединение. Параметры берутся из окружения, а не из кода."""
    dsn = os.environ.get("DATABASE_URL", "")
    conn = psycopg.connect(dsn, autocommit=True)
    # SET выполняется вне транзакции, иначе откат (rollback) отменил бы и его
    conn.execute(sql.SQL("SET search_path = {}, public").format(sql.Identifier(SCHEMA)))
    conn.autocommit = autocommit
    return conn


# ---------------------------------------------------------------------------
# 2. Параметризованный SELECT
# ---------------------------------------------------------------------------
def get_borrower_loans(conn: psycopg.Connection, borrower_id: int) -> pd.DataFrame:
    """Займы заёмщика с остатком долга. Значение передаётся параметром (%s), а не
    подставляется в строку: это защита от SQL-инъекции и повторное использование плана."""
    query = """
        SELECT l.loan_id, l.loan_amnt, l.int_rate, l.issue_date,
               s.status_name, coalesce(p.out_prncp, 0) AS out_prncp
          FROM loans l
          JOIN loan_statuses s ON s.status_id = l.status_id
          LEFT JOIN loan_payments p ON p.loan_id = l.loan_id
         WHERE l.borrower_id = %s
         ORDER BY l.issue_date
    """
    with conn.cursor() as cur:
        cur.execute(query, (borrower_id,))
        cols = [d.name for d in cur.description]
        return pd.DataFrame(cur.fetchall(), columns=cols)


# ---------------------------------------------------------------------------
# 3. Транзакция: договор + платёж, откат при ошибке
# ---------------------------------------------------------------------------
def register_loan(conn: psycopg.Connection, loan: dict) -> int:
    """Создаёт займ и пустую запись о платежах атомарно.

    Если сработал триггер «сумма не более 50% дохода» (SQLSTATE 23514) или любое
    другое ограничение, транзакция откатывается целиком: договор без записи о
    платежах (или наоборот) в базе не появится."""
    try:
        with conn.transaction():          # BEGIN ... COMMIT / ROLLBACK при исключении
            with conn.cursor() as cur:
                cur.execute(
                    """INSERT INTO loans (loan_id, borrower_id, sub_grade, purpose_id, status_id,
                                          loan_amnt, funded_amnt, term_months, int_rate, installment,
                                          issue_date, annual_inc, home_ownership,
                                          verification_status, application_type)
                       VALUES (%(loan_id)s, %(borrower_id)s, %(sub_grade)s, %(purpose_id)s,
                               %(status_id)s, %(loan_amnt)s, %(funded_amnt)s, %(term_months)s,
                               %(int_rate)s, %(installment)s, %(issue_date)s, %(annual_inc)s,
                               %(home_ownership)s, %(verification_status)s, %(application_type)s)
                       RETURNING loan_id""",
                    loan,
                )
                loan_id = cur.fetchone()[0]
                cur.execute(
                    """INSERT INTO loan_payments (loan_id, out_prncp, total_pymnt, total_rec_prncp,
                                                  total_rec_int, total_rec_late_fee, recoveries,
                                                  collection_recovery_fee)
                       VALUES (%s, %s, 0, 0, 0, 0, 0, 0)""",
                    (loan_id, loan["funded_amnt"]),
                )
        return loan_id
    except errors.CheckViolation as exc:   # правило 50% или CHECK-ограничение таблицы
        raise ValueError(f"Займ отклонён базой данных: {exc.diag.message_primary}") from exc
    except errors.UniqueViolation as exc:
        raise ValueError(f"Займ {loan['loan_id']} уже существует") from exc


# ---------------------------------------------------------------------------
# 4. Выгрузка витрины в pandas и CSV
# ---------------------------------------------------------------------------
def export_mart_to_csv(conn: psycopg.Connection, path: str, risk_level: str | None = None) -> pd.DataFrame:
    """Выгружает mv_borrower_risk_mart (или её обезличенную версию, если роль
    аналитика) в DataFrame и сохраняет CSV. Вид выбирается по правам текущего пользователя."""
    with conn.cursor() as cur:
        cur.execute("SELECT has_table_privilege(current_user, 'lending.mv_borrower_risk_mart', 'SELECT')")
        source = "mv_borrower_risk_mart" if cur.fetchone()[0] else "v_risk_mart_anon"
        query = sql.SQL("SELECT * FROM {} WHERE (%s::text IS NULL OR risk_level = %s::text)").format(
            sql.Identifier(source))
        cur.execute(query, (risk_level, risk_level))
        df = pd.DataFrame(cur.fetchall(), columns=[d.name for d in cur.description])
    df.to_csv(path, index=False)
    return df


# ---------------------------------------------------------------------------
# 5. Пакетная загрузка через COPY
# ---------------------------------------------------------------------------
def batch_insert(conn: psycopg.Connection, table: str, columns: Sequence[str],
                 rows: Iterable[Sequence]) -> int:
    """Загружает строки в таблицу через COPY: на порядки быстрее построчного INSERT.
    Имена таблицы и столбцов собираются через sql.Identifier, а не конкатенацией."""
    stmt = sql.SQL("COPY {} ({}) FROM STDIN").format(
        sql.Identifier(SCHEMA, table), sql.SQL(", ").join(map(sql.Identifier, columns)))
    n = 0
    with conn.cursor() as cur, cur.copy(stmt) as copy:
        for row in rows:
            copy.write_row(row)
            n += 1
    return n


def batch_load_dataframes(conn: psycopg.Connection, frames: dict[str, pd.DataFrame]) -> dict[str, int]:
    """Загружает набор таблиц в одной транзакции в порядке, учитывающем внешние ключи."""
    loaded = {}
    with conn.transaction():
        for table, df in frames.items():
            df = df.astype(object).where(df.notna(), None)
            loaded[table] = batch_insert(conn, table, list(df.columns), df.itertuples(index=False, name=None))
    return loaded


# ---------------------------------------------------------------------------
# 6. Проверка качества данных
# ---------------------------------------------------------------------------
KEYS = {  # таблица -> столбцы естественного/первичного ключа и обязательные поля
    "loans": (["loan_id"], ["borrower_id", "loan_amnt", "issue_date", "annual_inc"]),
    "borrowers": (["identity_key"], ["state_code", "zip3"]),
    "borrower_pii": (["phone"], ["full_name", "birth_date", "email"]),
    "loan_payments": (["loan_id"], ["total_pymnt", "out_prncp"]),
    "credit_profiles": (["loan_id"], ["fico_range_low"]),
}


def data_quality_report(conn: psycopg.Connection) -> pd.DataFrame:
    """Для каждой таблицы: число строк, пропуски в ключевых полях, дубли ключа."""
    out = []
    with conn.cursor() as cur:
        for table, (key, required) in KEYS.items():
            t = sql.Identifier(table)
            cur.execute(sql.SQL("SELECT count(*) FROM {}").format(t))
            rows = cur.fetchone()[0]
            nulls = {}
            for col in required:
                cur.execute(sql.SQL("SELECT count(*) FROM {} WHERE {} IS NULL").format(t, sql.Identifier(col)))
                nulls[col] = cur.fetchone()[0]
            keys = sql.SQL(", ").join(map(sql.Identifier, key))
            cur.execute(sql.SQL("SELECT count(*) FROM (SELECT 1 FROM {} GROUP BY {} HAVING count(*) > 1) d")
                        .format(t, keys))
            out.append({"table": table, "rows": rows, "null_cells": sum(nulls.values()),
                        "nulls_by_column": {k: v for k, v in nulls.items() if v},
                        "duplicate_keys": cur.fetchone()[0]})
    return pd.DataFrame(out)


# ---------------------------------------------------------------------------
# 7. Паттерн «переливка через staging + идемпотентный upsert»
# ---------------------------------------------------------------------------
LOAN_COLS = ["loan_id", "borrower_id", "sub_grade", "purpose_id", "status_id", "loan_amnt",
             "funded_amnt", "term_months", "int_rate", "installment", "issue_date", "annual_inc",
             "home_ownership", "verification_status", "application_type"]


def staged_upsert_loans(conn: psycopg.Connection, df: pd.DataFrame) -> dict[str, int]:
    """1) данные копируются во временную staging-таблицу без ограничений боевой;
    2) валидируются (строки с нарушением уходят в отчёт, а не роняют загрузку);
    3) переливаются INSERT ... ON CONFLICT DO UPDATE: повторная загрузка того же файла
       не создаёт дублей и обновляет только реально изменившиеся строки.
    Загрузка идёт в одной транзакции: либо всё, либо ничего."""
    df = df[LOAN_COLS].astype(object).where(df[LOAN_COLS].notna(), None)
    cols = sql.SQL(", ").join(map(sql.Identifier, LOAN_COLS))
    with conn.transaction(), conn.cursor() as cur:
        cur.execute("DROP TABLE IF EXISTS pg_temp.stg_loans, pg_temp.stg_rejected")  # вызов внутри чужой транзакции
        cur.execute("CREATE TEMP TABLE stg_loans (LIKE loans INCLUDING DEFAULTS) ON COMMIT DROP")
        with cur.copy(sql.SQL("COPY stg_loans ({}) FROM STDIN").format(cols)) as copy:
            for row in df.itertuples(index=False, name=None):
                copy.write_row(row)
        cur.execute("""CREATE TEMP TABLE stg_rejected ON COMMIT DROP AS
                       SELECT s.loan_id,
                              CASE WHEN s.loan_amnt > 0.5 * s.annual_inc THEN 'amount > 50% income'
                                   WHEN NOT EXISTS (SELECT 1 FROM borrowers b WHERE b.borrower_id = s.borrower_id)
                                        THEN 'unknown borrower' END AS reason
                         FROM stg_loans s""")
        cur.execute("SELECT count(*) FROM stg_rejected WHERE reason IS NOT NULL")
        rejected = cur.fetchone()[0]
        sets = sql.SQL(", ").join(sql.SQL("{c} = EXCLUDED.{c}").format(c=sql.Identifier(c))
                                  for c in LOAN_COLS if c != "loan_id")
        changed = sql.SQL(" OR ").join(sql.SQL("loans.{c} IS DISTINCT FROM EXCLUDED.{c}").format(c=sql.Identifier(c))
                                       for c in LOAN_COLS if c != "loan_id")
        cur.execute(sql.SQL("""
            WITH ins AS (
                INSERT INTO loans ({cols})
                SELECT {cols} FROM stg_loans
                 WHERE loan_id NOT IN (SELECT loan_id FROM stg_rejected WHERE reason IS NOT NULL)
                ON CONFLICT (loan_id) DO UPDATE SET {sets} WHERE {changed}
                RETURNING (xmax = 0) AS inserted)
            SELECT count(*) FILTER (WHERE inserted), count(*) FILTER (WHERE NOT inserted) FROM ins
        """).format(cols=cols, sets=sets, changed=changed))
        inserted, updated = cur.fetchone()
    return {"inserted": inserted, "updated": updated, "rejected": rejected}


# ---------------------------------------------------------------------------
# Демонстрация
# ---------------------------------------------------------------------------
def _demo() -> None:
    with connect() as conn:
        print("== 2. SELECT по заёмщику 1")
        print(get_borrower_loans(conn, 1).to_string(index=False))

        print("\n== 3. Транзакция: займ выше 50% дохода откатывается")
        bad = dict(loan_id=9100001, borrower_id=1, sub_grade="B2", purpose_id=1, status_id=2,
                   loan_amnt=Decimal("30000"), funded_amnt=Decimal("30000"), term_months=36,
                   int_rate=Decimal("11.5"), installment=Decimal("990.12"), issue_date=date(2019, 1, 1),
                   annual_inc=Decimal("40000"), home_ownership="RENT",
                   verification_status="Verified", application_type="Individual")
        try:
            register_loan(conn, bad)
        except ValueError as exc:
            print("Отклонено:", exc)
        good = {**bad, "loan_id": 9100002, "annual_inc": Decimal("90000")}
        print("Создан займ", register_loan(conn, good))
        conn.rollback()

        print("\n== 4. Выгрузка витрины")
        df = export_mart_to_csv(conn, "mart_export.csv", risk_level="HIGH")
        print(len(df), "строк -> mart_export.csv")

        print("\n== 6. Качество данных")
        print(data_quality_report(conn).to_string(index=False))

        print("\n== 7. Staging + upsert (дважды: второй запуск ничего не меняет)")
        frame = pd.DataFrame([good])
        print(staged_upsert_loans(conn, frame))
        print(staged_upsert_loans(conn, frame))
        conn.rollback()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--demo", action="store_true", help="выполнить демонстрацию всех функций")
    args = parser.parse_args()
    if args.demo:
        _demo()
    else:
        parser.print_help()
        sys.exit(0)
