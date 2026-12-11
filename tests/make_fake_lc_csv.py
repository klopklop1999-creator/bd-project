"""Генерирует мини-файл в формате Lending Club (форматы значений как в настоящем CSV) для проверки загрузчика.
Запуск: python tests/make_fake_lc_csv.py out.csv [N]"""
import sys, numpy as np, pandas as pd
n = int(sys.argv[2]) if len(sys.argv) > 2 else 3000
rng = np.random.default_rng(1)
m = ["Jan","Feb","Mar","Apr","May","Jun","Jul","Aug","Sep","Oct","Nov","Dec"]
dt = lambda: f"{m[rng.integers(12)]}-{rng.integers(2008, 2019)}"
amt = rng.integers(2, 40, n) * 1000
df = pd.DataFrame({
 "id": np.arange(5_000_000, 5_000_000 + n).astype(str), "loan_amnt": amt.astype(float), "funded_amnt": amt.astype(float),
 "funded_amnt_inv": amt.astype(float), "term": rng.choice([" 36 months", " 60 months"], n),
 "int_rate": rng.uniform(6, 30, n).round(2), "installment": (amt / 30).round(2),
 "grade": "C", "sub_grade": rng.choice(["A1","B2","C3","D4"], n), "emp_title": rng.choice(["teacher","nurse",None,"owner"], n),
 "emp_length": rng.choice(["10+ years","< 1 year","3 years",None], n), "home_ownership": rng.choice(["RENT","OWN","MORTGAGE"], n),
 "annual_inc": rng.integers(20000, 150000, n).astype(float), "verification_status": rng.choice(["Verified","Not Verified"], n),
 "issue_d": [dt() for _ in range(n)], "loan_status": rng.choice(["Fully Paid","Charged Off","Current"], n),
 "purpose": rng.choice(["car","other","credit_card"], n), "addr_state": rng.choice(["PA","CA","NY"], n),
 "zip_code": [f"{rng.integers(100,999)}xx" for _ in range(n)], "dti": rng.uniform(-1, 35, n).round(2),
 "delinq_2yrs": 0.0, "earliest_cr_line": [dt() for _ in range(n)], "fico_range_low": rng.integers(660, 800, n).astype(float), "fico_range_high": 0.0,
 "inq_last_6mths": 1.0, "open_acc": 8.0, "pub_rec": 0.0, "revol_bal": 5000.0, "revol_util": 40.0, "total_acc": 20.0,
 "initial_list_status": "w", "out_prncp": 0.0, "out_prncp_inv": 0.0, "total_pymnt": 100.0, "total_pymnt_inv": 100.0,
 "total_rec_prncp": 80.0, "total_rec_int": 20.0, "total_rec_late_fee": 0.0, "recoveries": 0.0, "collection_recovery_fee": 0.0,
 "last_pymnt_d": [dt() for _ in range(n)], "last_pymnt_amnt": 50.0, "next_pymnt_d": None, "last_credit_pull_d": [dt() for _ in range(n)],
 "last_fico_range_high": 700.0, "last_fico_range_low": 696.0, "collections_12_mths_ex_med": 0.0,
 "application_type": rng.choice(["Individual","Joint App"], n, p=[.9,.1]), "acc_now_delinq": 0.0, "tot_coll_amt": 0.0,
 "tot_cur_bal": 90000.0, "pub_rec_bankruptcies": 0.0, "tax_liens": 0.0, "disbursement_method": "Cash",
 "mort_acc": 1.0, "num_tl_90g_dpd_24m": 0.0, "hardship_type": [("INTEREST ONLY-3 MONTHS DEFERRAL" if i % 50 == 0 else None) for i in range(n)],
 "hardship_status": [("ACTIVE" if i % 50 == 0 else None) for i in range(n)],
 "settlement_status": [("COMPLETE" if i % 40 == 0 else None) for i in range(n)],
 "annual_inc_joint": [None]*n, "sec_app_fico_range_low": 700.0, "sec_app_fico_range_high": 704.0,
})
df["fico_range_high"] = df["fico_range_low"] + 4
df.loc[5, "fico_range_low"] = 900.0           # заведомо некорректная строка: должна быть отклонена
df.to_csv(sys.argv[1], index=False)
