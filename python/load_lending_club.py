"""load_lending_club.py: загрузка accepted_2007_to_2018Q4.csv в схему lending.

Запуск:  DATABASE_URL="dbname=lending" python python/load_lending_club.py data/raw/accepted_2007_to_2018Q4.csv [--chunk 100000] [--limit N]
Предусловия: выполнены schema.sql, triggers_functions.sql, seed.sql (справочники).
Файл читается порциями; каждая порция грузится в одной транзакции через COPY во
временные таблицы и переливается INSERT ... ON CONFLICT DO NOTHING, поэтому
повторный запуск не создаёт дублей. Преобразования описаны в docs/analysis/data_map.md
(раздел «Допущения и преобразования при загрузке»). Строки, нарушающие ограничения
схемы (FICO вне 300–850, нет суммы или даты), пропускаются и считаются в отчёте.
Для скорости на полном файле триггеры отключаются: CALL sp_bulk_load_mode(true)
выполняется владельцем таблиц (флаг --bulk)."""
import argparse, hashlib, json, os
import numpy as np, pandas as pd, psycopg
from psycopg import sql

SCHEMA = "lending"
MONTH_COLS = ["issue_d", "earliest_cr_line", "last_pymnt_d", "next_pymnt_d", "last_credit_pull_d",
              "hardship_start_date", "hardship_end_date", "payment_plan_start_date",
              "debt_settlement_flag_date", "settlement_date", "sec_app_earliest_cr_line"]
BUREAU_EXTRA = ["open_acc_6m", "open_act_il", "open_il_12m", "open_il_24m", "mths_since_rcnt_il", "total_bal_il",
 "il_util", "open_rv_12m", "open_rv_24m", "max_bal_bc", "all_util", "total_rev_hi_lim", "inq_fi", "total_cu_tl",
 "inq_last_12m", "acc_open_past_24mths", "avg_cur_bal", "bc_open_to_buy", "bc_util", "chargeoff_within_12_mths",
 "delinq_amnt", "mo_sin_old_il_acct", "mo_sin_old_rev_tl_op", "mo_sin_rcnt_rev_tl_op", "mo_sin_rcnt_tl", "mort_acc",
 "mths_since_recent_bc", "mths_since_recent_bc_dlq", "mths_since_recent_inq", "mths_since_recent_revol_delinq",
 "num_accts_ever_120_pd", "num_actv_bc_tl", "num_actv_rev_tl", "num_bc_sats", "num_bc_tl", "num_il_tl",
 "num_op_rev_tl", "num_rev_accts", "num_rev_tl_bal_gt_0", "num_sats", "num_tl_120dpd_2m", "num_tl_30dpd",
 "num_tl_90g_dpd_24m", "num_tl_op_past_12m", "pct_tl_nvr_dlq", "percent_bc_gt_75", "tot_hi_cred_lim",
 "total_bal_ex_mort", "total_bc_limit", "total_il_high_credit_limit", "mths_since_last_major_derog"]
HARDSHIP = {"hardship_type": "hardship_type", "hardship_reason": "hardship_reason", "hardship_status": "hardship_status",
 "deferral_term": "deferral_term", "hardship_amount": "hardship_amount", "hardship_start_date": "hardship_start_date",
 "hardship_end_date": "hardship_end_date", "payment_plan_start_date": "payment_plan_start_date",
 "hardship_length": "hardship_length", "hardship_dpd": "hardship_dpd", "hardship_loan_status": "hardship_loan_status",
 "orig_projected_additional_accrued_interest": "orig_projected_additional_accrued_interest",
 "hardship_payoff_balance_amount": "hardship_payoff_balance_amount",
 "hardship_last_payment_amount": "hardship_last_payment_amount"}
SETTLE = ["debt_settlement_flag_date", "settlement_status", "settlement_date", "settlement_amount",
          "settlement_percentage", "settlement_term"]
JOINT = {"annual_inc_joint": "annual_inc_joint", "dti_joint": "dti_joint",
 "verification_status_joint": "verification_status_joint", "revol_bal_joint": "revol_bal_joint",
 "sec_app_fico_range_low": "sec_app_fico_range_low", "sec_app_fico_range_high": "sec_app_fico_range_high",
 "sec_app_earliest_cr_line": "sec_app_earliest_cr_line", "sec_app_inq_last_6mths": "sec_app_inq_last_6mths",
 "sec_app_mort_acc": "sec_app_mort_acc", "sec_app_open_acc": "sec_app_open_acc",
 "sec_app_revol_util": "sec_app_revol_util", "sec_app_open_act_il": "sec_app_open_act_il",
 "sec_app_num_rev_accts": "sec_app_num_rev_accts",
 "sec_app_chargeoff_within_12_mths": "sec_app_chargeoff_within_12_mths",
 "sec_app_collections_12_mths_ex_med": "sec_app_collections_12_mths_ex_med",
 "sec_app_mths_since_last_major_derog": "sec_app_mths_since_last_major_derog"}
SMALLINT = {"deferral_term", "hardship_length", "hardship_dpd", "settlement_term", "sec_app_inq_last_6mths",
            "sec_app_mort_acc", "sec_app_open_acc", "sec_app_open_act_il", "sec_app_num_rev_accts",
            "sec_app_chargeoff_within_12_mths", "sec_app_collections_12_mths_ex_med",
            "sec_app_mths_since_last_major_derog", "sec_app_fico_range_low", "sec_app_fico_range_high"}


def prepare(df: pd.DataFrame) -> pd.DataFrame:
    """Приведение типов по правилам карты данных."""
    df = df.copy()
    for c in MONTH_COLS:                         # 'Dec-2015' -> 2015-12-01
        if c in df: df[c] = pd.to_datetime(df[c], format="%b-%Y", errors="coerce").dt.date
    df["term_months"] = pd.to_numeric(df["term"].astype(str).str.extract(r"(\d+)")[0], errors="coerce")
    e = df["emp_length"].astype(str)
    df["emp_length_years"] = np.where(e.str.startswith("<"), 0, pd.to_numeric(e.str.extract(r"(\d+)")[0], errors="coerce"))
    df["zip3"] = df["zip_code"].astype(str).str[:3]
    df["dti"] = df["dti"].where(df["dti"] >= 0)  # отрицательные -> NULL
    df["emp_title"] = df["emp_title"].where(df["emp_title"].notna(), None)
    key = (df["addr_state"].astype(str) + "|" + df["zip3"] + "|" + df["earliest_cr_line"].astype(str) + "|" +
           df["emp_title"].fillna("").astype(str))
    df["identity_key"] = key.map(lambda s: hashlib.md5(s.encode()).hexdigest())
    df["id"] = pd.to_numeric(df["id"], errors="coerce")
    return df


def valid_mask(df: pd.DataFrame) -> pd.Series:
    return (df["id"].notna() & df["loan_amnt"].gt(0) & df["annual_inc"].ge(0) & df["issue_d"].notna()
            & df["fico_range_low"].between(300, 850) & df["fico_range_high"].between(300, 850)
            & df["term_months"].isin([36, 60]) & df["int_rate"].gt(0) & df["installment"].gt(0)
            & df["addr_state"].notna() & df["zip3"].str.fullmatch(r"\d{3}") & df["sub_grade"].notna()
            & df["purpose"].notna() & df["loan_status"].notna() & df["funded_amnt"].le(df["loan_amnt"]))


def clean(v):
    if v is None or v is pd.NA or v is pd.NaT or (isinstance(v, float) and np.isnan(v)): return None
    if isinstance(v, (np.integer,)): return int(v)
    if isinstance(v, (float, np.floating)):
        v = float(v)
        return int(v) if v.is_integer() else v   # 3600.0 -> 3600: smallint/bigint не принимают «.0»
    return v


def copy_in(cur, table, cols, rows, conflict):
    """COPY в temp-таблицу и перелив с ON CONFLICT DO NOTHING; возвращает число вставленных строк."""
    stg = f"stg_{table}"
    cur.execute(sql.SQL("DROP TABLE IF EXISTS pg_temp.{}").format(sql.Identifier(stg)))
    cur.execute(sql.SQL("CREATE TEMP TABLE {} AS SELECT {} FROM {} WITH NO DATA").format(
        sql.Identifier(stg), sql.SQL(", ").join(map(sql.Identifier, cols)), sql.Identifier(SCHEMA, table)))
    with cur.copy(sql.SQL("COPY {} ({}) FROM STDIN").format(sql.Identifier(stg), sql.SQL(", ").join(map(sql.Identifier, cols)))) as cp:
        for r in rows: cp.write_row([clean(x) for x in r])
    cur.execute(sql.SQL("INSERT INTO {} ({cols}) SELECT {cols} FROM {} ON CONFLICT {} DO NOTHING").format(
        sql.Identifier(SCHEMA, table), sql.Identifier(stg), sql.SQL(conflict),
        cols=sql.SQL(", ").join(map(sql.Identifier, cols))))
    return cur.rowcount


def load_chunk(conn, raw: pd.DataFrame, stats: dict):
    df = prepare(raw)
    ok = valid_mask(df)
    stats["rejected"] += int((~ok).sum()); df = df[ok]
    if df.empty: return
    with conn.transaction(), conn.cursor() as cur:
        # справочники: добавляем значения, которых ещё нет
        for table, col, src in (("loan_purposes", "purpose_code", "purpose"), ("loan_statuses", "status_name", "loan_status")):
            for v in df[src].dropna().unique():
                cur.execute(sql.SQL("INSERT INTO {} ({}) VALUES (%s) ON CONFLICT DO NOTHING").format(
                    sql.Identifier(SCHEMA, table), sql.Identifier(col)), (v,))
        cur.execute("INSERT INTO lending.loan_grades (sub_grade, grade) SELECT DISTINCT s, left(s,1) FROM unnest(%s::text[]) s ON CONFLICT DO NOTHING",
                    (list(df["sub_grade"].unique()),))
        cur.execute("INSERT INTO lending.us_states (state_code, state_name) SELECT DISTINCT s, s FROM unnest(%s::text[]) s ON CONFLICT DO NOTHING",
                    (list(df["addr_state"].unique()),))
        cur.execute("SELECT purpose_code, purpose_id FROM lending.loan_purposes"); pmap = dict(cur.fetchall())
        cur.execute("SELECT status_name, status_id FROM lending.loan_statuses"); smap = dict(cur.fetchall())
        # заёмщики
        b = df.drop_duplicates("identity_key")
        copy_in(cur, "borrowers", ["identity_key", "state_code", "zip3", "earliest_cr_line", "emp_title"],
                zip(b["identity_key"], b["addr_state"], b["zip3"], b["earliest_cr_line"], b["emp_title"]), "(identity_key)")
        cur.execute("SELECT identity_key, borrower_id FROM lending.borrowers WHERE identity_key = ANY(%s)", (list(b["identity_key"]),))
        bmap = dict(cur.fetchall())
        df["borrower_id"] = df["identity_key"].map(bmap)
        df["purpose_id"] = df["purpose"].map(pmap); df["status_id"] = df["loan_status"].map(smap)
        L = ["loan_id", "borrower_id", "sub_grade", "purpose_id", "status_id", "loan_amnt", "funded_amnt", "funded_amnt_inv",
             "term_months", "int_rate", "installment", "issue_date", "annual_inc", "emp_length_years", "home_ownership",
             "verification_status", "application_type", "dti", "initial_list_status", "disbursement_method"]
        d = df.assign(loan_id=df["id"].astype("int64"), issue_date=df["issue_d"]).reindex(columns=L)
        stats["loans"] += copy_in(cur, "loans", L, d.itertuples(index=False, name=None), "(loan_id)")
        ids = d["loan_id"]
        C = ["loan_id", "fico_range_low", "fico_range_high", "delinq_2yrs", "inq_last_6mths", "mths_since_last_delinq",
             "mths_since_last_record", "open_acc", "pub_rec", "revol_bal", "revol_util", "total_acc",
             "collections_12_mths_ex_med", "acc_now_delinq", "tot_coll_amt", "tot_cur_bal", "pub_rec_bankruptcies", "tax_liens"]
        cp_ = df.assign(loan_id=ids).reindex(columns=C)
        extra = df.reindex(columns=BUREAU_EXTRA)
        cp_["bureau_extra"] = [json.dumps({k: clean(v) for k, v in r.items() if clean(v) is not None}) for r in extra.to_dict("records")]
        stats["profiles"] += copy_in(cur, "credit_profiles", C + ["bureau_extra"], cp_.itertuples(index=False, name=None), "(loan_id)")
        P = ["loan_id", "out_prncp", "out_prncp_inv", "total_pymnt", "total_pymnt_inv", "total_rec_prncp", "total_rec_int",
             "total_rec_late_fee", "recoveries", "collection_recovery_fee", "last_pymnt_date", "last_pymnt_amnt",
             "next_pymnt_date", "last_credit_pull_date", "last_fico_range_low", "last_fico_range_high"]
        pay = df.assign(loan_id=ids, last_pymnt_date=df["last_pymnt_d"], next_pymnt_date=df["next_pymnt_d"],
                        last_credit_pull_date=df["last_credit_pull_d"],
                        last_fico_range_low=df.get("last_fico_range_low"), last_fico_range_high=df.get("last_fico_range_high")).reindex(columns=P)
        stats["payments"] += copy_in(cur, "loan_payments", P, pay.itertuples(index=False, name=None), "(loan_id)")
        # необязательные таблицы
        h = df.assign(loan_id=ids)
        h = h[h.get("hardship_type", pd.Series(index=h.index, dtype=object)).notna()]
        if len(h):
            cols = ["loan_id"] + list(HARDSHIP.values())
            stats["hardship"] += copy_in(cur, "hardship_plans", cols, h.reindex(columns=cols).itertuples(index=False, name=None), "(loan_id)")
        s = df.assign(loan_id=ids)
        s = s[s.get("settlement_status", pd.Series(index=s.index, dtype=object)).notna()]
        if len(s):
            cols = ["loan_id"] + SETTLE
            stats["settlements"] += copy_in(cur, "debt_settlements", cols, s.reindex(columns=cols).itertuples(index=False, name=None), "(loan_id)")
        j = df.assign(loan_id=ids)[df["application_type"] == "Joint App"]
        if len(j):
            cols = ["loan_id"] + list(JOINT.values())
            jj = j.reindex(columns=cols)
            for c in SMALLINT & set(cols): jj[c] = jj[c].astype("Int64")
            stats["joint"] += copy_in(cur, "joint_applicants", cols, jj.itertuples(index=False, name=None), "(loan_id)")


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("csv"); ap.add_argument("--chunk", type=int, default=100_000)
    ap.add_argument("--limit", type=int, default=None, help="загрузить только первые N строк")
    ap.add_argument("--bulk", action="store_true", help="отключить триггеры на время загрузки (нужны права владельца)")
    a = ap.parse_args()
    stats = dict(read=0, rejected=0, loans=0, profiles=0, payments=0, hardship=0, settlements=0, joint=0)
    with psycopg.connect(os.environ.get("DATABASE_URL", ""), autocommit=True) as conn:
        conn.execute("SET search_path = lending, public")
        if a.bulk: conn.execute("CALL lending.sp_bulk_load_mode(true)")
        try:
            for chunk in pd.read_csv(a.csv, chunksize=a.chunk, nrows=a.limit, low_memory=False):
                stats["read"] += len(chunk); load_chunk(conn, chunk, stats)
                print(stats, flush=True)
        finally:
            if a.bulk: conn.execute("CALL lending.sp_bulk_load_mode(false)")
    print("ГОТОВО:", stats)


if __name__ == "__main__":
    main()
