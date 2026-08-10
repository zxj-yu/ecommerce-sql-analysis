-- =====================================================================
-- 01_load.sql — load CSVs + build indexes + add constraints
-- =====================================================================
-- How to run (the /data path inside the container is mounted by docker-compose):
--   docker compose exec -T db psql -U olist -d olist -f /sql/01_load.sql
--
-- Order matters: load with NO constraints → build indexes → add constraints last.
-- Doing it the other way makes a 100k-row load 10x+ slower, and constraint
-- conflicts interrupt the load midway.
-- =====================================================================

SET search_path TO raw, public;

\timing on

-- ---------------------------------------------------------------------
-- 1. Load
-- ---------------------------------------------------------------------
-- COPY (server-side) not \copy: data is mounted on the server, so COPY
-- parses server-side and is faster. FORMAT csv correctly handles the
-- quoted, newline-containing review text.

COPY customers FROM '/data/olist_customers_dataset.csv'
    WITH (FORMAT csv, HEADER true);

COPY orders FROM '/data/olist_orders_dataset.csv'
    WITH (FORMAT csv, HEADER true);

COPY order_items FROM '/data/olist_order_items_dataset.csv'
    WITH (FORMAT csv, HEADER true);

COPY order_payments FROM '/data/olist_order_payments_dataset.csv'
    WITH (FORMAT csv, HEADER true);

COPY order_reviews FROM '/data/olist_order_reviews_dataset.csv'
    WITH (FORMAT csv, HEADER true);

COPY products FROM '/data/olist_products_dataset.csv'
    WITH (FORMAT csv, HEADER true);

COPY sellers FROM '/data/olist_sellers_dataset.csv'
    WITH (FORMAT csv, HEADER true);

COPY product_category_translation FROM '/data/product_category_name_translation.csv'
    WITH (FORMAT csv, HEADER true);

COPY geolocation FROM '/data/olist_geolocation_dataset.csv'
    WITH (FORMAT csv, HEADER true);


-- ---------------------------------------------------------------------
-- 2. Row-count reconciliation
-- ---------------------------------------------------------------------
-- These numbers must match the Kaggle page. If they don't, the load was
-- truncated — usually a CSV encoding or line-ending issue. Silently
-- dropping rows is the most dangerous bug of all.

SELECT 'customers'    AS tbl, count(*) AS n, 99441  AS expected FROM customers
UNION ALL SELECT 'orders',         count(*), 99441  FROM orders
UNION ALL SELECT 'order_items',    count(*), 112650 FROM order_items
UNION ALL SELECT 'order_payments', count(*), 103886 FROM order_payments
UNION ALL SELECT 'order_reviews',  count(*), 99224  FROM order_reviews
UNION ALL SELECT 'products',       count(*), 32951  FROM products
UNION ALL SELECT 'sellers',        count(*), 3095   FROM sellers
UNION ALL SELECT 'geolocation',    count(*), 1000163 FROM geolocation
ORDER BY tbl;


-- ---------------------------------------------------------------------
-- 3. Primary / unique constraints
-- ---------------------------------------------------------------------
-- Deliberately "only add what can be added." A table that can't take the
-- constraint is a finding, not a failure:
--   - order_reviews has no unique review_id → quantified in 02
--   - geolocation has no primary key → zip prefix is one-to-many

ALTER TABLE customers   ADD PRIMARY KEY (customer_id);
ALTER TABLE orders      ADD PRIMARY KEY (order_id);
ALTER TABLE order_items ADD PRIMARY KEY (order_id, order_item_id);
ALTER TABLE products    ADD PRIMARY KEY (product_id);
ALTER TABLE sellers     ADD PRIMARY KEY (seller_id);
ALTER TABLE product_category_translation ADD PRIMARY KEY (product_category_name);

-- (order_id, payment_sequential) is unique in theory, but don't hard-code
-- it — let the check in 02 prove it, then uncomment:
-- ALTER TABLE order_payments ADD PRIMARY KEY (order_id, payment_sequential);


-- ---------------------------------------------------------------------
-- 4. Foreign keys
-- ---------------------------------------------------------------------
-- The real value of a foreign key here isn't "guaranteeing the data is
-- right" — it's that if it FAILS to add, you've caught a batch of orphan
-- records, and that's an analytical finding.

ALTER TABLE orders
    ADD CONSTRAINT fk_orders_customer
    FOREIGN KEY (customer_id) REFERENCES customers(customer_id);

ALTER TABLE order_items
    ADD CONSTRAINT fk_items_order
    FOREIGN KEY (order_id) REFERENCES orders(order_id);

ALTER TABLE order_items
    ADD CONSTRAINT fk_items_product
    FOREIGN KEY (product_id) REFERENCES products(product_id);

ALTER TABLE order_items
    ADD CONSTRAINT fk_items_seller
    FOREIGN KEY (seller_id) REFERENCES sellers(seller_id);

ALTER TABLE order_payments
    ADD CONSTRAINT fk_payments_order
    FOREIGN KEY (order_id) REFERENCES orders(order_id);

ALTER TABLE order_reviews
    ADD CONSTRAINT fk_reviews_order
    FOREIGN KEY (order_id) REFERENCES orders(order_id);


-- ---------------------------------------------------------------------
-- 5. Indexes
-- ---------------------------------------------------------------------
-- Every index must justify itself against a query it serves. An index you
-- can't explain is a liability: it costs space, slows writes, and can
-- mislead the planner.

-- Serves: retention/repeat analysis, aggregating by real user
CREATE INDEX idx_customers_unique ON customers (customer_unique_id);

-- Serves: nearly every time-sliced analysis (GMV trend, cohort, funnel)
CREATE INDEX idx_orders_purchase_ts ON orders (order_purchase_timestamp);

-- Serves: filtering by status (definitions B/C exclude canceled)
-- Partial index: canceled+unavailable is only ~1.6%, a full index isn't worth it
CREATE INDEX idx_orders_status_bad ON orders (order_id)
    WHERE order_status IN ('canceled', 'unavailable');

-- Serves: orders → order_items joins (the PK covers the order_id prefix,
-- but line-item aggregation often groups by product_id / seller_id)
CREATE INDEX idx_items_product ON order_items (product_id);
CREATE INDEX idx_items_seller  ON order_items (seller_id);

-- Serves: payment-method analysis
CREATE INDEX idx_payments_order ON order_payments (order_id);


-- ---------------------------------------------------------------------
-- 6. Refresh statistics
-- ---------------------------------------------------------------------
-- Skip this and the planner still assumes "the table is empty," making
-- every later EXPLAIN experiment wrong. This is the most common beginner
-- pitfall.

ANALYZE;

\timing off
