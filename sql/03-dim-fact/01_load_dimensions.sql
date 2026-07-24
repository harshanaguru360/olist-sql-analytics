/* ===========================================================================
   01_load_dimensions.sql   (PostgreSQL)
   Transforms typed, de-duplicated rows out of staging into the dimensions.

   The staging.to_* helpers stand in for SQL Server's TRY_CAST: a single bad
   value yields NULL rather than aborting the load, and empty strings (common in
   the raw date columns) are treated as NULL inside the helper.

   Re-running is safe: the star tables are truncated (RESTART IDENTITY resets the
   generated key counters, CASCADE clears the dependent facts first), then the
   facts are rebuilt in the next script.
   =========================================================================== */

TRUNCATE TABLE
    star.fact_order_items,
    star.fact_orders,
    star.dim_customer,
    star.dim_seller,
    star.dim_product,
    star.dim_geography,
    star.dim_date
RESTART IDENTITY CASCADE;

/* ---- dim_date : one row per calendar day across the dataset window ------
   generate_series is the idiomatic Postgres way to spin up a calendar, in
   place of SQL Server's recursive CTE with OPTION (MAXRECURSION 0). */
INSERT INTO star.dim_date
    (date_key, full_date, year, quarter, month, month_name, day, day_of_week, is_weekend)
SELECT
    (EXTRACT(YEAR FROM d)::int * 10000) + (EXTRACT(MONTH FROM d)::int * 100) + EXTRACT(DAY FROM d)::int,
    d::date,
    EXTRACT(YEAR    FROM d)::smallint,
    EXTRACT(QUARTER FROM d)::smallint,
    EXTRACT(MONTH   FROM d)::smallint,
    btrim(to_char(d, 'Month')),
    EXTRACT(DAY     FROM d)::smallint,
    (EXTRACT(DOW FROM d)::int + 1)::smallint,   -- 1 = Sunday .. 7 = Saturday
    EXTRACT(DOW FROM d) IN (0, 6)               -- Sunday or Saturday
FROM generate_series(DATE '2016-01-01', DATE '2018-12-31', INTERVAL '1 day') AS g(d);

/* ---- dim_customer ------------------------------------------------------- */
INSERT INTO star.dim_customer (customer_id, customer_unique_id, zip_code_prefix, city, state)
SELECT
    customer_id,
    customer_unique_id,
    staging.to_int(customer_zip_code_prefix),
    customer_city,
    customer_state
FROM staging.customers;

/* ---- dim_seller --------------------------------------------------------- */
INSERT INTO star.dim_seller (seller_id, zip_code_prefix, city, state)
SELECT
    seller_id,
    staging.to_int(seller_zip_code_prefix),
    seller_city,
    seller_state
FROM staging.sellers;

/* ---- dim_product : join the English category translation in --------------- */
INSERT INTO star.dim_product (product_id, category_pt, category_en, weight_g, photos_qty)
SELECT
    p.product_id,
    p.product_category_name,
    t.product_category_name_english,
    staging.to_int(p.product_weight_g),
    staging.to_int(p.product_photos_qty)
FROM staging.products p
LEFT JOIN staging.category_translation t
       ON p.product_category_name = t.product_category_name;

/* ---- dim_geography : every zip prefix seen on a customer or a seller ------
   Built from the customer and seller records rather than a separate
   geolocation feed, so it reflects the locations that actually appear in the
   order history. One row per zip prefix. */
INSERT INTO star.dim_geography (zip_code_prefix, city, state)
SELECT zip_code_prefix, MIN(city) AS city, MIN(state) AS state
FROM (
    SELECT staging.to_int(customer_zip_code_prefix) AS zip_code_prefix,
           customer_city AS city, customer_state AS state
    FROM staging.customers
    UNION ALL
    SELECT staging.to_int(seller_zip_code_prefix),
           seller_city, seller_state
    FROM staging.sellers
) z
WHERE zip_code_prefix IS NOT NULL
GROUP BY zip_code_prefix;

\echo 'Dimensions loaded.'
