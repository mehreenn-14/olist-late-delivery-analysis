# Late Deliveries, Lost Customers

A PostgreSQL investigation of the [Olist Brazilian e-commerce dataset](https://www.kaggle.com/datasets/olistbr/brazilian-ecommerce) (about 100,000 orders, 9 related tables). It asks what slow delivery really costs a marketplace: how big the problem is, where it is concentrated, what it does to reviews and repeat purchases, and what to do first.

By Mehreen Mahmud. All findings come from SQL in PostgreSQL. Charts are made from query output.

## Headline answer

Late delivery clearly hurts **reviews**. The data does **not** show it measurably hurts **repeat purchases**. Almost nobody returns, late or not.

| Question | Finding | Query |
|---|---|---|
| How big? | 6.77% of delivered orders arrive late (6,534 of 96,470); 4.83% are more than 3 days late | Q1, Q4 |
| Where? | 3 of 20 months (Nov 2017, Feb 2018, Mar 2018) hold 48.4% of all late orders | Q2b |
| Where? | Late share: MA 17.4%, CE 13.8%, RJ 12.1% vs SP 4.5%. Cross-state orders 8.0% vs same-state 4.5% | Q5, Q10 |
| Sellers? | 31 sellers with 50+ orders and double the average late share (16.4%) cause 8.6% of lateness | Q9b |
| Reviews | Late orders average 2.27 stars vs 4.29 on time. They are 6.7% of orders but 32.4% of 1-2 star reviews | Q11, Q17 |
| Repeat buyers | 1.61% return within 180 days after a late first order vs 2.00% after an on-time one. Gap 0.39 points, not significant (z = 1.65, 95% CI -0.03 to +0.82) | Q13, Q13b |
| Cost | Late orders carry R$986k (7.46% of R$13.2M revenue). Repeat revenue at risk is only R$0.5k to R$2.0k | Q15, Q16 |

![Late share vs review score](charts/late_share_vs_review_score.png)

## Recommendations

1. **Pad delivery promises in slow states and peak months.** Adding 6 days to every promise cuts the late share from 6.77% to 3.47% (average promise 24.4 to 30.4 days). *(Q20)*
2. **Plan carrier capacity for Nov and Feb-Mar.** Those months run 15.1% late against 4.5% in the other 17. *(Q2b)*
3. **Protect reviews with proactive contact once an order passes its promised date.** Late orders account for 32.4% of bad reviews, and the average score falls from 4.29 on time to 3.29 (1-3 days late) and 1.67 (8-14 days late). *(Q12, Q17)*

**What the data cannot tell us:** whether lateness *causes* customers to leave. That would need an experiment (for example, randomly varying delivery promises) or data on why customers do not return. It also cannot show how longer promises affect conversion.

## How to run

Requires PostgreSQL 14+ and the nine CSVs from Kaggle (the `data/` folder is not committed because the geolocation file alone is about 59 MB).

1. Download the dataset from Kaggle (free account): search "Brazilian E-Commerce Public Dataset by Olist", click **Download**, and unzip.
2. Put the 9 CSV files in a folder named `data/` in the repository root:
   `olist_customers_dataset.csv`, `olist_geolocation_dataset.csv`, `olist_order_items_dataset.csv`, `olist_order_payments_dataset.csv`, `olist_order_reviews_dataset.csv`, `olist_orders_dataset.csv`, `olist_products_dataset.csv`, `olist_sellers_dataset.csv`, `product_category_name_translation.csv`
   (If your copy of `product_category_name_translation.csv` starts with an invisible byte-order mark, remove it.)
3. From the repository root:

```bash
createdb olist
psql -d olist -v ON_ERROR_STOP=1 -f setup.sql        # schema + load (about 6 s)
psql -d olist -f data_quality.sql                    # data quality checks
psql -d olist -f analysis.sql                        # all analysis queries (about 15 s)
```

Run `psql` from the repository root, because `setup.sql` loads `data/...` by relative path. The scripts are re-runnable and were tested top to bottom on a fresh database with zero errors.

## Repository contents

| File | What it is |
|---|---|
| `setup.sql` | Schema (types, primary keys, foreign keys) and load of all 9 tables |
| `data_quality.sql` | 9 checks: duplicates, nulls, impossible dates, orphan keys, reconciliation |
| `analysis.sql` | Metric definitions, shared views, 25 labelled queries (Q0-Q20) and the performance section; every query has a comment naming its business question |
| `docs/erd.png`, `docs/erd.mmd` | Entity-relationship diagram (PNG and Mermaid source) |
| `docs/data_quality_notes.md` | What was checked, found and done about it |
| `docs/performance_notes.md` | EXPLAIN ANALYZE before and after |
| `charts/` | Chart built from query output (Q18) |
| `results/` | Saved output of `data_quality.sql` and `analysis.sql` as working proof |
| `report/` | One-page report (PDF) with the three recommendations |

## Metric definitions

Applied identically in every query through shared views at the top of `analysis.sql`.

- **Population:** orders with status `delivered` and a delivery date (96,470).
- **Late:** delivery *date* is after the estimated delivery *date* (day level). A stricter variant (more than 3 days late) is tested in Q4, and the conclusions hold.
- **Revenue:** sum of item `price`; freight is reported separately.
- **Customer:** `customer_unique_id` (Olist's `customer_id` changes with every order).
- **Repeat customer:** another delivered order on a later calendar day within 180 days of the first order. The cohort is limited to first orders before 2018-03-01, so everyone had the full 180 days to return.
- **Review score:** one per order (the latest); orders with no review are left out of review metrics, not scored as zero.

## Technique checklist

| Requirement | Where |
|---|---|
| 4+ CTE queries | Q2, Q2b, Q3, Q4, Q7, Q8, Q9, Q9b, Q10, Q12, Q13, Q13b, Q16, Q18 (and the views) |
| 3+ window-function queries | Q2 (rolling average), Q3 and Q18 (LAG), Q5 (RANK), Q6 (RANK), Q7 (ROW_NUMBER), Q8 (running total), Q9 (NTILE) |
| Cohort / repeat-purchase query | Q13 and the `first_order_cohort` view |
| Join of 4+ tables | Q10 (orders, customers, order_items, sellers) |
| Row-inflation protection | Every many-side table is reduced to one row per order before joining. Q0 and Q0b prove it (96,470 rows; revenue matches raw items to the cent) |
| Tune one query | Section F: Q10 from a median of 666 ms to 266 ms (2.5x) |

## Assumptions and limitations

- Timestamps have no time zone; day-level comparisons are unaffected.
- The repeat-purchase window is 180 days, and customers are identified by `customer_unique_id`, so anyone who bought under a different identity looks like a new customer.
- The 2018-03-01 cohort cutoff leaves out the final months of data, and the repeat rate is only about 2%, so the comparison has limited statistical power.
- "Revenue at risk" (Q16) rests on stated assumptions (100%, 50% and 25% of the repeat-rate gap attributed to lateness). It is an estimate, not a measurement.
- This is an observational analysis. It shows association, not causation.


