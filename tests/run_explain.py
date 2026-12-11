"""Замеры EXPLAIN (ANALYZE, BUFFERS) до и после индексов для 5 запросов.
Запуск: python tests/run_explain.py "dbname=lending user=postgres"
Печатает markdown-таблицу для README. «До» — индексы из indexes.sql удалены
(и GIN из schema.sql для Q6); «после» — созданы. Каждый запрос выполняется 3 раза,
берётся минимум времени (первый прогон прогревает кэш)."""
import sys, json, psycopg

DSN = sys.argv[1] if len(sys.argv) > 1 else "dbname=lending"
Q = {
 "Q1 ТОП-5 по прибыли за год": ("""
  WITH bounds AS (SELECT max(issue_date) d FROM loans),
  y AS (SELECT v.borrower_id, sum(v.net_profit) p FROM v_loan_profit v, bounds b
        WHERE v.issue_date > b.d - interval '1 year' GROUP BY 1),
  t AS (SELECT * FROM y ORDER BY p DESC LIMIT 5)
  SELECT t.borrower_id, t.p, sum(pp.out_prncp) FROM t JOIN loans l ON l.borrower_id=t.borrower_id
  LEFT JOIN loan_payments pp ON pp.loan_id=l.loan_id GROUP BY 1,2""",
  ["idx_loans_issue_date_brin", "idx_loans_borrower_id"],
  "idx_loans_issue_date_brin (BRIN) + idx_loans_borrower_id (B-tree)"),
 "Q2 обеспечение < 80%": ("""
  SELECT * FROM (SELECT l.loan_id, l.loan_amnt, sum(c.market_value) OVER (PARTITION BY l.loan_id) tot,
         row_number() OVER (PARTITION BY l.loan_id ORDER BY c.market_value DESC) rn
         FROM loans l JOIN collaterals c ON c.loan_id=l.loan_id WHERE l.issue_date >= date '2018-09-01') t
  WHERE rn=1 AND tot < 0.8*loan_amnt""",
  ["idx_collaterals_loan_covering"], "idx_collaterals_loan_covering (B-tree INCLUDE)"),
 "Q6 JSONB бюро": ("""
  SELECT count(*) FROM credit_profiles WHERE bureau_extra @> '{"num_tl_90g_dpd_24m": 3}'""",
  ["idx_credit_profiles_bureau_gin"], "idx_credit_profiles_bureau_gin (GIN jsonb_path_ops)"),
 "Q8 списанные без защиты": ("""
  SELECT count(*) FROM loans l JOIN loan_statuses s ON s.status_id=l.status_id
  WHERE s.status_name ~* 'default$' AND NOT EXISTS (SELECT 1 FROM collaterals c WHERE c.loan_id=l.loan_id)""",
  ["idx_loans_status_id"], "idx_loans_status_id (B-tree)"),
 "QA заёмщик по id (Python)": ("""
  SELECT l.loan_id, l.loan_amnt, p.out_prncp FROM loans l LEFT JOIN loan_payments p ON p.loan_id=l.loan_id
  WHERE l.borrower_id = 123456""",
  ["idx_loans_borrower_id"], "idx_loans_borrower_id (B-tree)"),
}
DDL = {
 "idx_loans_issue_date_brin": "CREATE INDEX idx_loans_issue_date_brin ON loans USING brin (issue_date)",
 "idx_loans_borrower_id": "CREATE INDEX idx_loans_borrower_id ON loans (borrower_id)",
 "idx_collaterals_loan_covering": "CREATE INDEX idx_collaterals_loan_covering ON collaterals (loan_id) INCLUDE (market_value, collateral_type)",
 "idx_credit_profiles_bureau_gin": "CREATE INDEX idx_credit_profiles_bureau_gin ON credit_profiles USING gin (bureau_extra jsonb_path_ops)",
 "idx_loans_status_id": "CREATE INDEX idx_loans_status_id ON loans (status_id)",
}
def scans(n, acc):
    if "Scan" in n["Node Type"]: acc.append(n["Node Type"] + (" on " + n["Relation Name"] if "Relation Name" in n else ""))
    for c in n.get("Plans", []): scans(c, acc)
    return acc
def run(cur, sql):
    best = None
    for _ in range(3):
        cur.execute("EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) " + sql)
        p = cur.fetchone()[0][0]
        if best is None or p["Execution Time"] < best["Execution Time"]: best = p
    pl = best["Plan"]
    buf = pl.get("Shared Hit Blocks", 0) + pl.get("Shared Read Blocks", 0)
    return round(best["Execution Time"], 2), buf, sorted(set(scans(pl, [])))
with psycopg.connect(DSN, autocommit=True) as c, c.cursor() as cur:
    cur.execute("SET search_path = lending, public")
    all_idx = {i for v in Q.values() for i in v[1]}
    for i in all_idx: cur.execute(f"DROP INDEX IF EXISTS {i}")
    cur.execute("ANALYZE"); before = {k: run(cur, v[0]) for k, v in Q.items()}
    for i in all_idx: cur.execute(DDL[i])
    cur.execute("ANALYZE"); after = {k: run(cur, v[0]) for k, v in Q.items()}
    print("| Запрос | Индекс | До, мс | После, мс | Буферы до → после | Сканирование до → после |")
    print("|---|---|---|---|---|---|")
    for k, v in Q.items():
        b, a = before[k], after[k]
        print(f"| {k} | {v[2]} | {b[0]} | {a[0]} | {b[1]} → {a[1]} | {'; '.join(b[2])} → {'; '.join(a[2])} |")
