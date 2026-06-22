/* ===========================================================================
   02_create_staging_tables.sql   (PostgreSQL)
   Landing tables that mirror the nine raw Olist CSVs one for one.

   Design choice: every column is text here. Loading text first and casting
   types later (in the dim/fact step) means a single malformed value or an empty
   date string never aborts the whole load. The real typing and validation
   happen on the way into the star schema, via the staging.to_* helpers.

   Run with:  psql -d olistanalytics -f sql/01-ddl/02_create_staging_tables.sql
   =========================================================================== */

DROP TABLE IF EXISTS staging.customers;
DROP TABLE IF EXISTS staging.sellers;
DROP TABLE IF EXISTS staging.products;
DROP TABLE IF EXISTS staging.category_translation;
DROP TABLE IF EXISTS staging.orders;
DROP TABLE IF EXISTS staging.order_items;
DROP TABLE IF EXISTS staging.order_payments;
DROP TABLE IF EXISTS staging.order_reviews;

CREATE TABLE staging.customers (
    customer_id              text,
    customer_unique_id       text,
    customer_zip_code_prefix text,
    customer_city            text,
    customer_state           text
);

CREATE TABLE staging.sellers (
    seller_id              text,
    seller_zip_code_prefix text,
    seller_city            text,
    seller_state           text
);

CREATE TABLE staging.products (
    product_id                 text,
    product_category_name      text,
    product_name_lenght        text,
    product_description_lenght text,
    product_photos_qty         text,
    product_weight_g           text,
    product_length_cm          text,
    product_height_cm          text,
    product_width_cm           text
);

CREATE TABLE staging.category_translation (
    product_category_name         text,
    product_category_name_english text
);

CREATE TABLE staging.orders (
    order_id                      text,
    customer_id                   text,
    order_status                  text,
    order_purchase_timestamp      text,
    order_approved_at             text,
    order_delivered_carrier_date  text,
    order_delivered_customer_date text,
    order_estimated_delivery_date text
);

CREATE TABLE staging.order_items (
    order_id            text,
    order_item_id       text,
    product_id          text,
    seller_id           text,
    shipping_limit_date text,
    price               text,
    freight_value       text
);

CREATE TABLE staging.order_payments (
    order_id             text,
    payment_sequential   text,
    payment_type         text,
    payment_installments text,
    payment_value        text
);

CREATE TABLE staging.order_reviews (
    review_id               text,
    order_id                text,
    review_score            text,
    review_comment_title    text,
    review_comment_message  text,
    review_creation_date    text,
    review_answer_timestamp text
);
