/* ===========================================================================
   02_load_facts.sql   (PostgreSQL)
   Builds fact_orders (one row per order) and fact_order_items (one per line).

   fact_orders pre-computes the delivery measures the analysis leans on:
     delivery_days   purchase to actual customer delivery
     estimated_days  purchase to the promised date
     delay_days      actual minus promised (positive means late)
     is_late         true when delivered after the promised date
   Pre-computing these once keeps the business-question queries readable.

   Payments and reviews are folded onto the order grain. Where an order has
   several payment rows, the values are summed and the dominant type kept.
   Day counts use date subtraction, which matches SQL Server's DATEDIFF(DAY, ..)
   in counting calendar-day boundaries crossed.
   =========================================================================== */

/* ---- fact_orders -------------------------------------------------------- */
WITH pay AS (
    SELECT
        order_id,
        SUM(staging.to_num(payment_value))          AS payment_value,
        MAX(staging.to_int(payment_installments))   AS payment_installments,
        MIN(payment_type)                           AS payment_type
    FROM staging.order_payments
    GROUP BY order_id
),
rev AS (
    -- keep one review score per order (the first by creation date)
    SELECT order_id, review_score
    FROM (
        SELECT
            order_id,
            staging.to_int(review_score) AS review_score,
            ROW_NUMBER() OVER (PARTITION BY order_id
                               ORDER BY review_creation_date) AS rn
        FROM staging.order_reviews
    ) z
    WHERE rn = 1
),
items AS (
    SELECT
        order_id,
        COUNT(*)                                                      AS item_count,
        SUM(staging.to_num(price) + staging.to_num(freight_value))    AS items_value
    FROM staging.order_items
    GROUP BY order_id
),
ord AS (
    -- type the raw order timestamps once (replaces SQL Server's CROSS APPLY)
    SELECT
        o.*,
        staging.to_ts(o.order_purchase_timestamp)      AS purchase_ts,
        staging.to_ts(o.order_approved_at)             AS approved_ts,
        staging.to_ts(o.order_delivered_carrier_date)  AS carrier_ts,
        staging.to_ts(o.order_delivered_customer_date) AS delivered_ts,
        staging.to_ts(o.order_estimated_delivery_date) AS estimated_ts
    FROM staging.orders o
)
INSERT INTO star.fact_orders (
    order_id, customer_key, order_status, purchase_date_key,
    purchase_ts, approved_ts, delivered_carrier_ts, delivered_cust_ts, estimated_ts,
    delivery_days, estimated_days, delay_days, is_late,
    payment_type, payment_installments, payment_value,
    review_score, item_count, order_value
)
SELECT
    ord.order_id,
    c.customer_key,
    ord.order_status,
    CASE WHEN ord.purchase_ts IS NOT NULL
         THEN (EXTRACT(YEAR  FROM ord.purchase_ts)::int * 10000)
            + (EXTRACT(MONTH FROM ord.purchase_ts)::int * 100)
            +  EXTRACT(DAY   FROM ord.purchase_ts)::int END       AS purchase_date_key,
    ord.purchase_ts,
    ord.approved_ts,
    ord.carrier_ts,
    ord.delivered_ts,
    ord.estimated_ts,
    CASE WHEN ord.delivered_ts IS NOT NULL
         THEN (ord.delivered_ts::date - ord.purchase_ts::date) END AS delivery_days,
    CASE WHEN ord.estimated_ts IS NOT NULL
         THEN (ord.estimated_ts::date - ord.purchase_ts::date) END AS estimated_days,
    CASE WHEN ord.delivered_ts IS NOT NULL AND ord.estimated_ts IS NOT NULL
         THEN (ord.delivered_ts::date - ord.estimated_ts::date) END AS delay_days,
    CASE WHEN ord.delivered_ts IS NOT NULL AND ord.estimated_ts IS NOT NULL
         THEN ord.delivered_ts > ord.estimated_ts END              AS is_late,
    pay.payment_type,
    pay.payment_installments,
    pay.payment_value,
    rev.review_score,
    items.item_count,
    COALESCE(pay.payment_value, items.items_value)                 AS order_value
FROM ord
LEFT JOIN star.dim_customer c ON c.customer_id = ord.customer_id
LEFT JOIN pay   ON pay.order_id   = ord.order_id
LEFT JOIN rev   ON rev.order_id   = ord.order_id
LEFT JOIN items ON items.order_id = ord.order_id;

/* ---- fact_order_items --------------------------------------------------- */
INSERT INTO star.fact_order_items (
    order_id, order_key, order_item_id, product_key, seller_key,
    purchase_date_key, price, freight_value
)
SELECT
    i.order_id,
    fo.order_key,
    staging.to_int(i.order_item_id),
    dp.product_key,
    ds.seller_key,
    fo.purchase_date_key,
    staging.to_num(i.price),
    staging.to_num(i.freight_value)
FROM staging.order_items i
LEFT JOIN star.fact_orders fo ON fo.order_id   = i.order_id
LEFT JOIN star.dim_product dp ON dp.product_id = i.product_id
LEFT JOIN star.dim_seller  ds ON ds.seller_id  = i.seller_id;

\echo 'Facts loaded.'

SELECT 'fact_orders' AS table_name, COUNT(*) AS row_count FROM star.fact_orders
UNION ALL SELECT 'fact_order_items', COUNT(*) FROM star.fact_order_items;
