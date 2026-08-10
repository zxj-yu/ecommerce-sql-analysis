-- =====================================================================
-- 01_load.sql — 导入 CSV + 建索引 + 加约束
-- =====================================================================
-- 运行方式（容器内路径 /data 由 docker-compose 挂载）：
--   docker compose exec -T db psql -U olist -d olist -f /sql/01_load.sql
--
-- 顺序很重要：先无约束导入 → 再建索引 → 最后加约束。
-- 反过来做，10 万行的导入会慢十几倍，而且约束冲突会中断导入过程。
-- =====================================================================

SET search_path TO raw, public;

\timing on

-- ---------------------------------------------------------------------
-- 1. 导入
-- ---------------------------------------------------------------------
-- 用 COPY 而非 \copy：数据挂载在服务端，COPY 走服务端解析，更快。
-- FORMAT csv 会正确处理引号包裹的、含换行的评论正文。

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
-- 2. 行数核对
-- ---------------------------------------------------------------------
-- 这个数字要和 Kaggle 页面对得上。对不上说明导入被截断了 ——
-- 常见原因是 CSV 编码或换行符问题，静默丢行是最危险的 bug。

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
-- 3. 主键 / 唯一约束
-- ---------------------------------------------------------------------
-- 注意这里刻意「只对能加的表加」。加不上的表是发现，不是失败：
--   - order_reviews 没有 review_id 唯一约束 → 见 02 的量化
--   - geolocation 没有主键 → zip 前缀一对多

ALTER TABLE customers   ADD PRIMARY KEY (customer_id);
ALTER TABLE orders      ADD PRIMARY KEY (order_id);
ALTER TABLE order_items ADD PRIMARY KEY (order_id, order_item_id);
ALTER TABLE products    ADD PRIMARY KEY (product_id);
ALTER TABLE sellers     ADD PRIMARY KEY (seller_id);
ALTER TABLE product_category_translation ADD PRIMARY KEY (product_category_name);

-- order_payments 的 (order_id, payment_sequential) 理论上唯一，
-- 但先别写死 —— 让 02 的校验去证明它，证明后再取消注释：
-- ALTER TABLE order_payments ADD PRIMARY KEY (order_id, payment_sequential);


-- ---------------------------------------------------------------------
-- 4. 外键
-- ---------------------------------------------------------------------
-- 加外键的真正价值不是"保证数据对"，而是：
-- 如果它加失败了，你就抓到了一批孤儿记录 —— 那是一条分析结论。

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
-- 5. 索引
-- ---------------------------------------------------------------------
-- 每个索引都要能说出「它服务于哪个查询」。说不出来的索引就是负债：
-- 占空间、拖慢写入、还可能把优化器带偏。

-- 服务：留存/复购分析，按真实用户聚合
CREATE INDEX idx_customers_unique ON customers (customer_unique_id);

-- 服务：几乎所有按时间切片的分析（GMV 趋势、cohort、漏斗）
CREATE INDEX idx_orders_purchase_ts ON orders (order_purchase_timestamp);

-- 服务：按状态过滤（口径 B/C 都要排除 canceled）
-- 用部分索引：canceled+unavailable 只占 ~1.6%，全量索引不划算
CREATE INDEX idx_orders_status_bad ON orders (order_id)
    WHERE order_status IN ('canceled', 'unavailable');

-- 服务：orders → order_items 的 join（PK 已覆盖 order_id 前缀，
-- 但明细聚合常用 product_id / seller_id 作为分组键）
CREATE INDEX idx_items_product ON order_items (product_id);
CREATE INDEX idx_items_seller  ON order_items (seller_id);

-- 服务：支付方式分析
CREATE INDEX idx_payments_order ON order_payments (order_id);


-- ---------------------------------------------------------------------
-- 6. 更新统计信息
-- ---------------------------------------------------------------------
-- 不做这步，优化器还在用「表是空的」这个假设，
-- 你后面所有的 EXPLAIN 实验结论都是错的。这是新手最常见的翻车点。

ANALYZE;

\timing off
