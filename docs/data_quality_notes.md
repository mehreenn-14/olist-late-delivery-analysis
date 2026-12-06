# Data quality notes

All checks are in `data_quality.sql` (DQ1 to DQ9). Counts below come from running it on the full Olist dataset after `setup.sql`.

## What was checked, what was found, what I did

| # | Check | Finding | Handling |
|---|---|---|---|
| DQ1 | Duplicates: customers | 99,441 `customer_id` rows but only 96,096 distinct `customer_unique_id`. `customer_id` is created per order, not per person. | Use `customer_unique_id` as the customer for all repeat-purchase work. |
| DQ2 | Duplicates: reviews | `review_id` is not unique (98,410 distinct in 99,224 rows). 547 orders have more than one review. | Primary key is `(review_id, order_id)`. In analysis, keep one review per order (the latest) so joins do not duplicate orders. |
| DQ3 | Duplicates: geolocation | 261,831 exact duplicate rows out of 1,000,163. 19,015 distinct ZIP prefixes. | Loaded as is. Not used for any metric, so no cleaning needed. |
| DQ4 | Nulls: order timestamps | Only `delivered` orders should have a delivery date. 8 delivered orders have none. 6 non-delivered (cancelled) orders do have one. | Lateness is measured only on `order_status = 'delivered'` with a delivery date (96,470 orders). The 8 are excluded and the 6 are ignored. |
| DQ5 | Nulls: products | 610 products have no category, 2 have no weight. | Category falls back to `'unknown'`. Weight is not used. |
| DQ6 | Impossible dates | 0 delivered before purchase. 23 delivered before carrier pickup. 166 carrier pickup before purchase. 1,359 carrier pickup before approval. 0 estimate before purchase. | Lateness uses only delivered date vs estimated date, so none of these change it. Left in place and noted as source timestamp noise. |
| DQ7 | Impossible dates: reviews | 74 reviews are dated before the order was placed. | Only the score is used, never the review date, so these stay in. |
| DQ8 | Orphans and coverage | Foreign keys hold (no dangling child rows). 775 orders have no items (cancelled, unavailable or never completed). 0 delivered orders have no items. 768 orders have no review. 1 order has no payment. 2 categories have no English translation. 278 customer ZIPs are not in geolocation. | Orders without items never reach revenue or lateness. Orders without reviews are left out of review comparisons (not scored as zero). Untranslated categories fall back to the Portuguese name. |
| DQ9 | Reconciliation | For 98,665 orders compared, items + freight differ from payments by more than 1 cent in 303 (249 by more than R$1), likely vouchers and instalment interest. | Revenue is defined from `order_items.price`, not from payments. |

## Row-inflation risks (the join traps)

- `order_items` has one row per item. Joining orders to items and summing anything at order level multiplies it. Aggregate items to one row per order first.
- `order_payments` has one row per payment. Never join it alongside items.
- `order_reviews` can have two rows per order. Reduce to one per order before joining.
- Rule used throughout `analysis.sql`: reduce each many-side table to one row per order in a CTE, then join. Order counts are checked against `COUNT(*) FROM orders` after joins.

## Not fixed (and why)

- Timestamps are timezone-less. Assumed all in Brazilian local time, which does not affect day-level lateness.
- Order status is trusted as recorded. No attempt to repair mislabelled statuses.
