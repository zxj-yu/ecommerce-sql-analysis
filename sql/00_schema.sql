-- =====================================================================
-- 00_schema.sql — Olist 原始表建表 DDL
-- =====================================================================
-- 设计说明（面试时可以讲的点）：
--
-- 1) 原始层（raw schema）不加任何约束、不做任何清洗。
--    理由：约束加在原始层会导致导入失败，让你看不到"数据到底有多脏"。
--    脏数据本身是分析结论的一部分，必须先完整落地、再在 02 里量化。
--
-- 2) 主键 / 外键在导入完成后单独添加（见文件末尾），这样：
--    - 导入速度快一个数量级（无需逐行检查约束）
--    - 加约束失败时，失败信息本身就是一条数据质量发现
--
-- 3) customer_id vs customer_unique_id 是这个数据集最大的陷阱，
--    详见 04_cohort_retention.sql 开头的说明。
-- =====================================================================

DROP SCHEMA IF EXISTS raw CASCADE;
CREATE SCHEMA raw;

SET search_path TO raw, public;


-- ---------------------------------------------------------------------
-- 客户表
-- 注意：customer_id 是「订单级」的客户标识，一个真实的人每下一单
--       就会有一个新的 customer_id。customer_unique_id 才是人。
-- ---------------------------------------------------------------------
CREATE TABLE customers (
    customer_id              TEXT,   -- 订单级 ID，与 orders 一一对应
    customer_unique_id       TEXT,   -- 真实用户 ID，做留存/复购必须用这个
    customer_zip_code_prefix TEXT,   -- 用 TEXT 不用 INT：前导零有意义
    customer_city            TEXT,
    customer_state           TEXT
);


-- ---------------------------------------------------------------------
-- 订单主表
-- order_status 取值：delivered / shipped / canceled / unavailable /
--                    invoiced / processing / created / approved
-- 四个时间戳都可能为 NULL，NULL 的分布本身就是业务信号。
-- ---------------------------------------------------------------------
CREATE TABLE orders (
    order_id                      TEXT,
    customer_id                   TEXT,
    order_status                  TEXT,
    order_purchase_timestamp      TIMESTAMP,  -- 下单
    order_approved_at             TIMESTAMP,  -- 支付通过
    order_delivered_carrier_date  TIMESTAMP,  -- 交给物流
    order_delivered_customer_date TIMESTAMP,  -- 客户签收
    order_estimated_delivery_date TIMESTAMP   -- 承诺送达时间
);


-- ---------------------------------------------------------------------
-- 订单商品明细
-- 粒度：(order_id, order_item_id)。order_item_id 是订单内序号，不是全局 ID。
-- 重要：同一商品买 2 件 = 2 行，不是 quantity=2。算 GMV 时别乘错。
-- freight_value 是「该行分摊的运费」，不是整单运费。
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
-- 支付表
-- 粒度：(order_id, payment_sequential)。一单可拆多笔支付（如多张卡）。
-- 陷阱：SUM(payment_value) 通常 ≠ SUM(price + freight_value)，
--       因为有优惠券（payment_type='voucher'）。见 03。
-- ---------------------------------------------------------------------
CREATE TABLE order_payments (
    order_id             TEXT,
    payment_sequential   INT,
    payment_type         TEXT,   -- credit_card / boleto / voucher / debit_card / not_defined
    payment_installments INT,    -- 分期数
    payment_value        NUMERIC(12,2)
);


-- ---------------------------------------------------------------------
-- 评价表
-- 粒度陷阱：review_id 不唯一！同一个 review_id 可能关联多个 order_id。
--           直接当主键 join 会导致行数膨胀。02 里会量化这个问题。
-- ---------------------------------------------------------------------
CREATE TABLE order_reviews (
    review_id               TEXT,
    order_id                TEXT,
    review_score            INT,     -- 1-5
    review_comment_title    TEXT,
    review_comment_message  TEXT,    -- 含换行，导入时必须走 CSV 解析器
    review_creation_date    TIMESTAMP,
    review_answer_timestamp TIMESTAMP
);


-- ---------------------------------------------------------------------
-- 商品表
-- 注意原始 CSV 里 "lenght" 是拼写错误，这里保持原样以便直接 COPY。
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
-- 卖家表
-- ---------------------------------------------------------------------
CREATE TABLE sellers (
    seller_id              TEXT,
    seller_zip_code_prefix TEXT,
    seller_city            TEXT,
    seller_state           TEXT
);


-- ---------------------------------------------------------------------
-- 品类名翻译（葡萄牙语 → 英语）
-- ---------------------------------------------------------------------
CREATE TABLE product_category_translation (
    product_category_name         TEXT,
    product_category_name_english TEXT
);


-- ---------------------------------------------------------------------
-- 地理位置表
-- 粒度：zip 前缀不唯一，一个前缀有多条经纬度记录。
-- 直接 join 会造成笛卡尔膨胀 —— 必须先聚合成每个前缀一行。
-- ---------------------------------------------------------------------
CREATE TABLE geolocation (
    geolocation_zip_code_prefix TEXT,
    geolocation_lat             DOUBLE PRECISION,
    geolocation_lng             DOUBLE PRECISION,
    geolocation_city            TEXT,
    geolocation_state           TEXT
);
