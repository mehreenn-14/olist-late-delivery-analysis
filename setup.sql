-- =====================================================================
-- setup.sql  |  Olist late-delivery analysis  |  PostgreSQL 14+
--
-- Creates the schema (types, primary keys, foreign keys) and loads all
-- 9 CSV files from ./data into a fresh database.
--
-- HOW TO RUN (from the repository root, so the relative data/ paths work):
--     createdb olist
--     psql -d olist -v ON_ERROR_STOP=1 -f setup.sql
--
-- Design notes (also summarised in docs/data_quality_notes.md):
--   * ZIP prefixes are CHAR(5) text, not integers, to keep leading zeros.
--   * Money is NUMERIC(10,2), never float.
--   * customer_id is generated PER ORDER in Olist. The real person is
--     customer_unique_id, so repeat purchases are only visible there.
--   * Two source column names were misspelled ("lenght"); they are
--     renamed to "length" here. Loading is positional, so this is safe.
--   * products.product_category_name is deliberately NOT a foreign key to
--     the translation table: 2 categories in products have no translation
--     row (see data quality notes). Queries use COALESCE for those.
--   * Geolocation has ~1M rows and several coordinates per ZIP prefix, so
--     it has no primary key and no foreign key into it.
-- =====================================================================

\set ON_ERROR_STOP on

-- Re-runnable: drop in reverse dependency order ----------------------
DROP TABLE IF EXISTS order_reviews                  CASCADE;
DROP TABLE IF EXISTS order_payments                 CASCADE;
DROP TABLE IF EXISTS order_items                    CASCADE;
DROP TABLE IF EXISTS orders                         CASCADE;
DROP TABLE IF EXISTS products                       CASCADE;
DROP TABLE IF EXISTS sellers                        CASCADE;
DROP TABLE IF EXISTS customers                      CASCADE;
DROP TABLE IF EXISTS product_category_translation   CASCADE;
DROP TABLE IF EXISTS geolocation                    CASCADE;

-- ---------------------------------------------------------------------
-- Reference / dimension tables
-- ---------------------------------------------------------------------
CREATE TABLE product_category_translation (
    product_category_name          TEXT PRIMARY KEY,
    product_category_name_english  TEXT NOT NULL
);

CREATE TABLE customers (
    customer_id               CHAR(32) PRIMARY KEY,   -- one per ORDER
    customer_unique_id        CHAR(32) NOT NULL,      -- one per PERSON
    customer_zip_code_prefix  CHAR(5)  NOT NULL,
    customer_city             TEXT     NOT NULL,
    customer_state            CHAR(2)  NOT NULL
);

CREATE TABLE sellers (
    seller_id               CHAR(32) PRIMARY KEY,
    seller_zip_code_prefix  CHAR(5)  NOT NULL,
    seller_city             TEXT     NOT NULL,
    seller_state            CHAR(2)  NOT NULL
);

CREATE TABLE products (
    product_id                  CHAR(32) PRIMARY KEY,
    product_category_name       TEXT,                 -- NULL for ~610 products
    product_name_length         INTEGER,
    product_description_length  INTEGER,
    product_photos_qty          INTEGER,
    product_weight_g            INTEGER,
    product_length_cm           INTEGER,
    product_height_cm           INTEGER,
    product_width_cm            INTEGER,
    CONSTRAINT products_dims_nonneg CHECK (
        COALESCE(product_weight_g, 0) >= 0 AND
        COALESCE(product_length_cm, 0) >= 0 AND
        COALESCE(product_height_cm, 0) >= 0 AND
        COALESCE(product_width_cm, 0) >= 0)
);

CREATE TABLE geolocation (
    geolocation_zip_code_prefix  CHAR(5)          NOT NULL,
    geolocation_lat              DOUBLE PRECISION NOT NULL,
    geolocation_lng              DOUBLE PRECISION NOT NULL,
    geolocation_city             TEXT,
    geolocation_state            CHAR(2)
);

-- ---------------------------------------------------------------------
-- Fact tables
-- ---------------------------------------------------------------------
CREATE TABLE orders (
    order_id                       CHAR(32) PRIMARY KEY,
    customer_id                    CHAR(32) NOT NULL REFERENCES customers (customer_id),
    order_status                   TEXT     NOT NULL,
    order_purchase_timestamp       TIMESTAMP NOT NULL,
    order_approved_at              TIMESTAMP,
    order_delivered_carrier_date   TIMESTAMP,
    order_delivered_customer_date  TIMESTAMP,        -- NULL until delivered
    order_estimated_delivery_date  TIMESTAMP NOT NULL,
    CONSTRAINT orders_status_valid CHECK (order_status IN (
        'created','approved','invoiced','processing','shipped',
        'delivered','unavailable','canceled'))
);

-- One row per ITEM; an order with 3 items has 3 rows (watch row inflation).
CREATE TABLE order_items (
    order_id             CHAR(32)      NOT NULL REFERENCES orders   (order_id),
    order_item_id        INTEGER       NOT NULL,
    product_id           CHAR(32)      NOT NULL REFERENCES products (product_id),
    seller_id            CHAR(32)      NOT NULL REFERENCES sellers  (seller_id),
    shipping_limit_date  TIMESTAMP,
    price                NUMERIC(10,2) NOT NULL CHECK (price >= 0),
    freight_value        NUMERIC(10,2) NOT NULL CHECK (freight_value >= 0),
    PRIMARY KEY (order_id, order_item_id)
);

-- One row per payment instalment/method; an order can have several.
CREATE TABLE order_payments (
    order_id              CHAR(32)      NOT NULL REFERENCES orders (order_id),
    payment_sequential    INTEGER       NOT NULL,
    payment_type          TEXT          NOT NULL,
    payment_installments  INTEGER       NOT NULL,
    payment_value         NUMERIC(10,2) NOT NULL CHECK (payment_value >= 0),
    PRIMARY KEY (order_id, payment_sequential)
);

-- review_id is NOT unique in the source (the same review_id appears on
-- different orders) and an order can have more than one review, so the
-- natural key is the pair (review_id, order_id).
CREATE TABLE order_reviews (
    review_id                CHAR(32)  NOT NULL,
    order_id                 CHAR(32)  NOT NULL REFERENCES orders (order_id),
    review_score             SMALLINT  NOT NULL CHECK (review_score BETWEEN 1 AND 5),
    review_comment_title     TEXT,
    review_comment_message   TEXT,
    review_creation_date     TIMESTAMP NOT NULL,
    review_answer_timestamp  TIMESTAMP,
    PRIMARY KEY (review_id, order_id)
);

-- ---------------------------------------------------------------------
-- Load (client-side \copy: paths are relative to where psql is started).
-- FORCE_NULL turns quoted empty strings ("") into NULL for those columns.
-- Parents are loaded before children so foreign keys hold at every step.
-- ---------------------------------------------------------------------
\copy product_category_translation FROM 'data/product_category_name_translation.csv' WITH (FORMAT csv, HEADER true)

\copy customers FROM 'data/olist_customers_dataset.csv' WITH (FORMAT csv, HEADER true)

\copy sellers FROM 'data/olist_sellers_dataset.csv' WITH (FORMAT csv, HEADER true)

\copy products FROM 'data/olist_products_dataset.csv' WITH (FORMAT csv, HEADER true, FORCE_NULL (product_category_name, product_name_length, product_description_length, product_photos_qty, product_weight_g, product_length_cm, product_height_cm, product_width_cm))

\copy geolocation FROM 'data/olist_geolocation_dataset.csv' WITH (FORMAT csv, HEADER true)

\copy orders FROM 'data/olist_orders_dataset.csv' WITH (FORMAT csv, HEADER true, FORCE_NULL (order_approved_at, order_delivered_carrier_date, order_delivered_customer_date))

\copy order_items FROM 'data/olist_order_items_dataset.csv' WITH (FORMAT csv, HEADER true)

\copy order_payments FROM 'data/olist_order_payments_dataset.csv' WITH (FORMAT csv, HEADER true)

\copy order_reviews FROM 'data/olist_order_reviews_dataset.csv' WITH (FORMAT csv, HEADER true, FORCE_NULL (review_comment_title, review_comment_message, review_answer_timestamp))

-- Refresh planner statistics so later EXPLAIN output is meaningful.
ANALYZE;

-- ---------------------------------------------------------------------
-- Load check: row counts must match the CSVs (expected values in comments)
-- ---------------------------------------------------------------------
SELECT 'customers' AS tbl, COUNT(*) AS n FROM customers                     -- 99441
UNION ALL SELECT 'sellers',         COUNT(*) FROM sellers                   -- 3095
UNION ALL SELECT 'products',        COUNT(*) FROM products                  -- 32951
UNION ALL SELECT 'category_trans',  COUNT(*) FROM product_category_translation -- 71
UNION ALL SELECT 'geolocation',     COUNT(*) FROM geolocation               -- 1000163
UNION ALL SELECT 'orders',          COUNT(*) FROM orders                    -- 99441
UNION ALL SELECT 'order_items',     COUNT(*) FROM order_items               -- 112650
UNION ALL SELECT 'order_payments',  COUNT(*) FROM order_payments            -- 103886
UNION ALL SELECT 'order_reviews',   COUNT(*) FROM order_reviews             -- 99224 (see note below)
ORDER BY tbl;
-- Note: the reviews file has 99,224 records but 104,719 physical lines
-- because comment messages contain line breaks; \copy handles this.
-- If duplicate (review_id, order_id) pairs exist, the PK will reject the
-- load; that case is investigated in the data quality notes.
