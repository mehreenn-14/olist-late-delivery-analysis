# Performance notes: tuning the slowest query

**Slowest query:** Q10, late share for same-state vs cross-state orders (joins orders, customers, order_items, sellers, plus the order_facts view). About 0.6 s in the timing run; the next slowest (Q0, Q13, Q14) were about 0.55 s, so the margin was small, but Q10 had the clearest fix.

**Why it was slow (from EXPLAIN ANALYZE):** the `order_facts` view is recomputed on every use: a 4-table join, an item aggregate and a DISTINCT ON sort of all 99k reviews (an external merge sort spilling 6.4 MB to disk). Two hash aggregates also spill to disk because `work_mem` is 4 MB.

**Method:** `EXPLAIN (ANALYZE)` run 9 times per variant, median reported. The machine is noisy (about +/-10%), so single runs are not trusted. Results were checked to be identical every time.

| Variant | Median execution time | Change vs baseline |
|---|---|---|
| Baseline (plain view) | 666 ms | n/a |
| Index on `order_reviews (order_id, review_creation_date DESC, review_answer_timestamp DESC NULLS LAST) INCLUDE (review_score)` | 673 ms vs 717 ms in the paired run | about 6% faster, within noise. Removed the sort (that step fell from about 85 ms to 22 ms) but the rest of the plan dominates. **Not kept.** |
| Rewrite: reuse `order_facts.customer_state` instead of re-joining orders and customers | 799 ms | **Slower.** The view is referenced twice, so it is computed twice. **Not kept.** |
| **Materialized view `order_facts_mat` + unique index on `order_id`** | **266 ms** | **2.5x faster. Kept.** |

**What I learned:** the first two ideas targeted symptoms (the sort, the extra join). The cost was repeated computation of a shared definition, so computing it once was the fix. The materialized view costs 22 MB and must be refreshed if the source tables change, which is acceptable for a static analysis dataset.

The materialized copy is built from the view (`SELECT * FROM order_facts`), so the metric definitions live in one place. Section F4 of `analysis.sql` proves the two are identical.
