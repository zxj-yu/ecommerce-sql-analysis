-- =====================================================================
-- 00_schema.sql — DDL for the raw Olist tables
-- =====================================================================
-- Design notes (points worth discussing in an interview):
--
-- 1) The raw layer adds NO constraints and does NO cleaning.
--    Reason: constraints on the raw layer make loading fail and hide
--    just how dirty the data really is. The dirtiness is itself part of
--    the analysis — land everything intact first, quantify it in 02.
--
-- 2) Primary/foreign keys are added AFTER loading (end of 01), so that:
--    - loading is an order of magnitude faster (no per-row checks)
--    - when a constraint fails to add, the failure IS a data-quality finding
--
-- 3) customer_id vs customer_unique_id is the biggest trap in this
--    dataset — see the note at the top of 04_cohort_retention.sql.
-- =====================================================================

DROP SCHEMA IF EXISTS raw CASCADE;
CREATE SCHEMA raw;

SET search_path TO raw, public;


-- ---------------------------------------------------------------------
-- Customers
-- Note: customer_id is the ORDER-LEVEL customer key — a real person gets
--       a new customer_id on every order. customer_unique_id is the person.
-- ---------------------------------------------------------------------
CREATE TABLE customers (
    customer_id              TEXT,   -- order-level ID, 1:1 with orders
    customer_unique_id       TEXT,   -- real user ID; required for retention/repeat analysis
    customer_zip_code_prefix TEXT,   -- TEXT not INT: leading zeros are meaningful
    customer_city            TEXT,
    customer_state           TEXT
);


-- ---------------------------------------------------------------------
-- Orders
-- order_status values: delivered / shipped / canceled / unavailable /
--                      invoiced / processing / created / approved
-- All four timestamps can be NULL; the NULL pattern is itself a signal.
-- ---------------------------------------------------------------------
CREATE TABLE orders (
    order_id                      TEXT,
    customer_id                   TEXT,
    order_status                  TEXT,
    order_purchase_timestamp      TIMESTAMP,  -- purchase
    order_approved_at             TIMESTAMP,  -- payment approved
    order_delivered_carrier_date  TIMESTAMP,  -- handed to carrier
    order_delivered_customer_date TIMESTAMP,  -- delivered to customer
    order_estimated_delivery_date TIMESTAMP   -- promised delivery date
);


-- ---------------------------------------------------------------------
-- Order line items
-- Grain: (order_id, order_item_id). order_item_id is a within-order
--        sequence number, not a global ID.
-- Important: buying 2 of a product = 2 rows, not quantity=2. Don't
--            multiply when computing GMV.
-- freight_value is the freight allocated to THAT line, not the whole order.
-- ---------------------------------------------------------------------
CREATE TABLE order_items (
    order_id            TEXT,
    order_item_id       INT,
    product_id          TEXT,
    seller_id           TEXT,
    shipping_limit_date TIMESTAMP,
    price               NUMERIC(12,2),
    freight_value       NUMERIC(12,2)
);


-- ---------------------------------------------------------------------
-- Payments
-- Grain: (order_id, payment_sequential). One order can split across
--        multiple payments (e.g. several cards).
-- Trap: SUM(payment_value) usually != SUM(price + freight_value),
--       because of vouchers (payment_type='voucher'). See 03.
-- ---------------------------------------------------------------------
CREATE TABLE order_payments (
    order_id             TEXT,
    payment_sequential   INT,
    payment_type         TEXT,   -- credit_card / boleto / voucher / debit_card / not_defined
    payment_installments INT,    -- number of instalments
    payment_value        NUMERIC(12,2)
);


-- ---------------------------------------------------------------------
-- Reviews
-- Grain trap: review_id is NOT unique! The same review_id can be tied to
--             multiple order_ids. Joining on it as a key inflates rows.
--             02 quantifies this.
-- ---------------------------------------------------------------------
CREATE TABLE order_reviews (
    review_id               TEXT,
    order_id                TEXT,
    review_score            INT,     -- 1-5
    review_comment_title    TEXT,
    review_comment_message  TEXT,    -- contains newlines; must load via the CSV parser
    review_creation_date    TIMESTAMP,
    review_answer_timestamp TIMESTAMP
);


-- ---------------------------------------------------------------------
-- Products
-- Note: "lenght" is misspelled in the original CSV; kept as-is so COPY works.
-- ---------------------------------------------------------------------
CREATE TABLE products (
    product_id                 TEXT,
    product_category_name      TEXT,
    product_name_lenght        INT,
    product_description_lenght INT,
    product_photos_qty         INT,
    product_weight_g           INT,
    product_length_cm          INT,
    product_height_cm          INT,
    product_width_cm           INT
);


-- ---------------------------------------------------------------------
-- Sellers
-- ---------------------------------------------------------------------
CREATE TABLE sellers (
    seller_id              TEXT,
    seller_zip_code_prefix TEXT,
    seller_city            TEXT,
    seller_state           TEXT
);


-- ---------------------------------------------------------------------
-- Category-name translation (Portuguese → English)
-- ---------------------------------------------------------------------
CREATE TABLE product_category_translation (
    product_category_name         TEXT,
    product_category_name_english TEXT
);


-- ---------------------------------------------------------------------
-- Geolocation
-- Grain: the zip prefix is NOT unique — one prefix has many lat/lng rows.
-- Joining directly causes a Cartesian blow-up — must aggregate to one row
-- per prefix first.
-- ---------------------------------------------------------------------
CREATE TABLE geolocation (
    geolocation_zip_code_prefix TEXT,
    geolocation_lat             DOUBLE PRECISION,
    geolocation_lng             DOUBLE PRECISION,
    geolocation_city            TEXT,
    geolocation_state           TEXT
);
