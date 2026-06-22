/* ===========================================================================
   01_copy_staging.sql   (PostgreSQL)
   Loads the nine raw CSVs into the staging schema.

   This is the one client-specific step in the project. \copy is a psql
   meta-command: it reads the file on the client side, as the user running psql,
   so it does NOT need superuser rights and does NOT hit the file-permission
   problems the server-side COPY (or SQL Server's BULK INSERT) run into. Each
   \copy must stay on a single line. FORMAT csv with HEADER handles quoted
   fields and embedded commas, so review text with commas in it loads correctly.

   BEFORE RUNNING:
     Run psql from the repository root so the relative data/raw/ paths resolve,
     for example:
         cd 03-olist-sql-analytics
         psql -d olistanalytics -f sql/02-staging-loads/01_copy_staging.sql
     If you run from elsewhere, edit the paths below to your data/raw folder.

   Re-running is safe: each table is truncated before load.
   =========================================================================== */

TRUNCATE TABLE staging.customers;
\copy staging.customers FROM 'data/raw/olist_customers_dataset.csv' WITH (FORMAT csv, HEADER true)

TRUNCATE TABLE staging.sellers;
\copy staging.sellers FROM 'data/raw/olist_sellers_dataset.csv' WITH (FORMAT csv, HEADER true)

TRUNCATE TABLE staging.products;
\copy staging.products FROM 'data/raw/olist_products_dataset.csv' WITH (FORMAT csv, HEADER true)

TRUNCATE TABLE staging.category_translation;
\copy staging.category_translation FROM 'data/raw/product_category_name_translation.csv' WITH (FORMAT csv, HEADER true)

TRUNCATE TABLE staging.orders;
\copy staging.orders FROM 'data/raw/olist_orders_dataset.csv' WITH (FORMAT csv, HEADER true)

TRUNCATE TABLE staging.order_items;
\copy staging.order_items FROM 'data/raw/olist_order_items_dataset.csv' WITH (FORMAT csv, HEADER true)

TRUNCATE TABLE staging.order_payments;
\copy staging.order_payments FROM 'data/raw/olist_order_payments_dataset.csv' WITH (FORMAT csv, HEADER true)

TRUNCATE TABLE staging.order_reviews;
\copy staging.order_reviews FROM 'data/raw/olist_order_reviews_dataset.csv' WITH (FORMAT csv, HEADER true)

/* Sanity check: row counts after load */
SELECT 'customers' AS table_name, COUNT(*) AS row_count FROM staging.customers
UNION ALL SELECT 'sellers',        COUNT(*) FROM staging.sellers
UNION ALL SELECT 'products',       COUNT(*) FROM staging.products
UNION ALL SELECT 'category_xlat',  COUNT(*) FROM staging.category_translation
UNION ALL SELECT 'orders',         COUNT(*) FROM staging.orders
UNION ALL SELECT 'order_items',    COUNT(*) FROM staging.order_items
UNION ALL SELECT 'order_payments', COUNT(*) FROM staging.order_payments
UNION ALL SELECT 'order_reviews',  COUNT(*) FROM staging.order_reviews;
