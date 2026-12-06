-- =====================================================================
-- data_quality.sql  |  Run AFTER setup.sql:  psql -d olist -f data_quality.sql
-- Each block names the check and the decision it supports.
-- Findings and handling are written up in docs/data_quality_notes.md.
-- =====================================================================

-- DQ1 [Duplicates] Is customer_id a person? (No: one per order.)
-- Decision: use customer_unique_id as the customer for repeat-purchase work.
SELECT COUNT(*)                           AS customer_id_rows,
       COUNT(DISTINCT customer_unique_id) AS distinct_people
FROM customers;

-- DQ2 [Duplicates] Reviews: review_id repeats, and some orders have >1 review.
-- Decision: keep one review per order (the most recent) in analysis.
SELECT COUNT(*)                      AS review_rows,
       COUNT(DISTINCT review_id)     AS distinct_review_ids,
       COUNT(DISTINCT order_id)      AS orders_reviewed,
       (SELECT COUNT(*) FROM (SELECT order_id FROM order_reviews
                              GROUP BY order_id HAVING COUNT(*) > 1) m) AS orders_with_multiple_reviews
FROM order_reviews;

-- DQ3 [Duplicates] Geolocation: exact duplicate rows (table is not used for metrics).
SELECT COUNT(*) - (SELECT COUNT(*) FROM (SELECT DISTINCT * FROM geolocation) d) AS exact_duplicate_rows,
       COUNT(DISTINCT geolocation_zip_code_prefix)                              AS distinct_zip_prefixes
FROM geolocation;

-- DQ4 [Nulls] Which order statuses have missing timestamps?
-- Decision: lateness is measured only on delivered orders with a delivery date.
SELECT order_status,
       COUNT(*)                                                         AS orders,
       COUNT(*) FILTER (WHERE order_approved_at IS NULL)                AS missing_approved,
       COUNT(*) FILTER (WHERE order_delivered_carrier_date IS NULL)     AS missing_carrier_date,
       COUNT(*) FILTER (WHERE order_delivered_customer_date IS NULL)    AS missing_delivery_date
FROM orders
GROUP BY order_status
ORDER BY orders DESC;

-- DQ5 [Nulls] Products with no category or no weight.
SELECT COUNT(*) FILTER (WHERE product_category_name IS NULL) AS no_category,
       COUNT(*) FILTER (WHERE product_weight_g IS NULL)      AS no_weight
FROM products;

-- DQ6 [Impossible dates] Order timeline contradictions.
SELECT COUNT(*) FILTER (WHERE order_delivered_customer_date < order_purchase_timestamp)      AS delivered_before_purchase,
       COUNT(*) FILTER (WHERE order_delivered_customer_date < order_delivered_carrier_date)  AS delivered_before_carrier_pickup,
       COUNT(*) FILTER (WHERE order_approved_at < order_purchase_timestamp)                  AS approved_before_purchase,
       COUNT(*) FILTER (WHERE order_delivered_carrier_date < order_purchase_timestamp)       AS carrier_before_purchase,
       COUNT(*) FILTER (WHERE order_delivered_carrier_date < order_approved_at)              AS carrier_before_approval,
       COUNT(*) FILTER (WHERE order_estimated_delivery_date < order_purchase_timestamp)      AS estimate_before_purchase,
       COUNT(*) FILTER (WHERE order_status = 'delivered'
                          AND order_delivered_customer_date IS NULL)                         AS delivered_status_no_date,
       COUNT(*) FILTER (WHERE order_status <> 'delivered'
                          AND order_delivered_customer_date IS NOT NULL)                     AS other_status_has_delivery_date
FROM orders;

-- DQ7 [Impossible dates] Reviews written before the order was placed.
SELECT COUNT(*) AS review_before_purchase
FROM order_reviews r
JOIN orders o USING (order_id)
WHERE r.review_creation_date < o.order_purchase_timestamp;

-- DQ8 [Orphans] Coverage between tables (foreign keys guarantee no dangling
-- child rows; these count parents with no children).
SELECT 'orders without items'    AS check_name, COUNT(*) AS n
FROM orders o WHERE NOT EXISTS (SELECT 1 FROM order_items i WHERE i.order_id = o.order_id)
UNION ALL
SELECT 'orders without payments', COUNT(*)
FROM orders o WHERE NOT EXISTS (SELECT 1 FROM order_payments p WHERE p.order_id = o.order_id)
UNION ALL
SELECT 'orders without reviews', COUNT(*)
FROM orders o WHERE NOT EXISTS (SELECT 1 FROM order_reviews r WHERE r.order_id = o.order_id)
UNION ALL
SELECT 'delivered orders without items', COUNT(*)
FROM orders o WHERE o.order_status = 'delivered'
  AND NOT EXISTS (SELECT 1 FROM order_items i WHERE i.order_id = o.order_id)
UNION ALL
SELECT 'categories missing English translation', COUNT(DISTINCT product_category_name)
FROM products p
WHERE product_category_name IS NOT NULL
  AND NOT EXISTS (SELECT 1 FROM product_category_translation t
                  WHERE t.product_category_name = p.product_category_name)
UNION ALL
SELECT 'customer ZIPs not in geolocation', COUNT(*)
FROM customers c
WHERE NOT EXISTS (SELECT 1 FROM geolocation g
                  WHERE g.geolocation_zip_code_prefix = c.customer_zip_code_prefix);

-- DQ9 [Reconciliation] Do item totals (price + freight) match payments per order?
-- Decision: revenue is defined from order_items.price, not payments.
WITH item_tot AS (SELECT order_id, SUM(price + freight_value) AS total FROM order_items GROUP BY order_id),
     pay_tot  AS (SELECT order_id, SUM(payment_value)         AS total FROM order_payments GROUP BY order_id)
SELECT COUNT(*)                                          AS orders_compared,
       COUNT(*) FILTER (WHERE ABS(i.total - p.total) > 0.01) AS differ_by_more_than_1_cent,
       COUNT(*) FILTER (WHERE ABS(i.total - p.total) > 1)    AS differ_by_more_than_1_real
FROM item_tot i
JOIN pay_tot  p USING (order_id);
