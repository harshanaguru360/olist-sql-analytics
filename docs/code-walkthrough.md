# Code walkthrough — line by line, for interview prep

This document explains the whole project the way you'd want to be able to talk
about it: what each file does, what every meaningful line does, *why* it's
written that way, and the PostgreSQL detail behind it. Read it top to bottom and
you should be able to defend any part of the codebase.

A running theme: **raw CSV → text staging → typed star schema → analytics.** The
staging layer never fails on bad data; all typing and validation happen once, on
the way into the model. Keep that sentence ready — it answers half the questions
an interviewer will ask.

---

## Table of contents

1. [Big picture & vocabulary](#1-big-picture--vocabulary)
2. [`01-ddl/01_create_database.sql`](#2-01-ddl01_create_databasesql)
3. [`01-ddl/02_create_staging_tables.sql`](#3-01-ddl02_create_staging_tablessql)
4. [`01-ddl/03_create_star_schema.sql`](#4-01-ddl03_create_star_schemasql)
5. [`02-staging-loads/01_copy_staging.sql`](#5-02-staging-loads01_copy_stagingsql)
6. [`03-dim-fact/01_load_dimensions.sql`](#6-03-dim-fact01_load_dimensionssql)
7. [`03-dim-fact/02_load_facts.sql`](#7-03-dim-fact02_load_factssql)
8. [The eight business questions](#8-the-eight-business-questions)
9. [`05-programmability/01_views_functions_procs.sql`](#9-05-programmability01_views_functions_procssql)
10. [Cheat sheet: concepts an interviewer will probe](#10-cheat-sheet)

---

## 1. Big picture & vocabulary

- **Star schema** — a modeling pattern with central *fact* tables (the events /
  measurements) surrounded by *dimension* tables (the descriptive context you
  filter and group by). Named "star" because the diagram looks like one.
- **Fact table** — one row per event, holding numeric *measures* (price, days,
  counts) and foreign keys to dimensions. Here: `fact_orders` (one row per
  order) and `fact_order_items` (one row per order line).
- **Dimension table** — descriptive attributes: `dim_customer`, `dim_seller`,
  `dim_product`, `dim_geography`, `dim_date`.
- **Grain** — the level of detail one row represents. Choosing the grain is the
  single most important modeling decision. We use *two* grains because the
  questions live at two levels (order-level for delivery/payment; line-level for
  seller/product economics).
- **Surrogate key** — an integer key the warehouse generates
  (`customer_key`, etc.), independent of the messy natural business IDs. Facts
  join to dimensions on these.
- **Staging** — a landing area where raw data arrives untouched (all text), so
  loading can never fail on a bad value. Typing happens later.

Why two schemas (`staging`, `star`)? Separation of concerns: `staging` mirrors
the source files exactly; `star` is the clean, typed, query-ready model. You can
wipe and reload either independently.

---

## 2. `01-ddl/01_create_database.sql`

Creates the database, the two schemas, and the small cast-helper functions the
loads depend on.

```sql
SELECT 'CREATE DATABASE olistanalytics'
WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = 'olistanalytics')
\gexec
```
- PostgreSQL **cannot** run `CREATE DATABASE` conditionally (`CREATE DATABASE IF
  NOT EXISTS` doesn't exist) and can't do it inside a function/transaction.
- The trick: this `SELECT` returns the literal text `'CREATE DATABASE
  olistanalytics'` **only if** the database isn't already listed in
  `pg_database` (the system catalog of all databases). If it exists, the
  `WHERE NOT EXISTS` is false and the query returns **zero rows**.
- `\gexec` is a **psql meta-command** (not SQL). It takes each row the previous
  query returned and runs it as a SQL command. Zero rows → nothing runs; one row
  → the `CREATE DATABASE` executes. This is the idiomatic "create if not exists"
  for databases.
- `SELECT FROM pg_database` with no column list is legal in Postgres inside
  `EXISTS` — we only care whether a row matches, not what it contains.

```sql
\c olistanalytics
```
- Another psql meta-command: `\connect`. Switches the session to the new
  database. Everything below runs *inside* `olistanalytics`. (Schemas and
  functions live inside a database, so we must connect first.)

```sql
CREATE SCHEMA IF NOT EXISTS staging;
CREATE SCHEMA IF NOT EXISTS star;
```
- Namespaces for the two layers. `IF NOT EXISTS` makes the script re-runnable
  without error.

### The cast helpers — the heart of the "defensive load"

```sql
CREATE OR REPLACE FUNCTION staging.to_int(txt text)
RETURNS integer AS $$
BEGIN
    RETURN CAST(NULLIF(btrim(txt), '') AS integer);
EXCEPTION WHEN others THEN
    RETURN NULL;
END;
$$ LANGUAGE plpgsql IMMUTABLE;
```
Line by line:
- `CREATE OR REPLACE FUNCTION` — define (or redefine) a function; re-runnable.
- `staging.to_int(txt text)` — takes one text argument.
- `RETURNS integer` — the output type.
- `AS $$ ... $$` — **dollar quoting**. Everything between the `$$` markers is the
  function body as a string. Dollar quoting avoids having to escape the single
  quotes that appear inside SQL. You can also use `$func$ ... $func$` tags.
- `BEGIN ... END;` — a PL/pgSQL block.
- `btrim(txt)` — trims leading/trailing whitespace ("both trim").
- `NULLIF(btrim(txt), '')` — if the trimmed text is an empty string, return
  `NULL`; otherwise return the text. This turns `''` (very common in the raw
  date columns) into `NULL` *before* we try to cast.
- `CAST(... AS integer)` — attempt the conversion.
- `EXCEPTION WHEN others THEN RETURN NULL;` — if the cast raises **any** error
  (non-numeric junk), swallow it and return `NULL` instead of aborting.
- `LANGUAGE plpgsql` — needed because we use procedural features (`BEGIN`,
  `EXCEPTION`). A plain `LANGUAGE sql` function can't catch exceptions.
- `IMMUTABLE` — a promise to the planner that the same input always yields the
  same output with no side effects, so results can be cached/inlined.

`to_num` and `to_ts` are the same pattern for `numeric` and `timestamp`.

> **This is the PostgreSQL replacement for SQL Server's `TRY_CAST`.** SQL Server
> has a built-in `TRY_CAST` that returns `NULL` on failure; Postgres doesn't, so
> we build the equivalent once and reuse it. Great thing to mention in an
> interview — it shows you understand *why* the function exists, not just that
> it does.

---

## 3. `01-ddl/02_create_staging_tables.sql`

Eight landing tables that mirror the raw CSVs one-for-one.

```sql
DROP TABLE IF EXISTS staging.customers;
...
```
- Dropped first so the script is fully re-runnable. `IF EXISTS` avoids an error
  on the first run.

```sql
CREATE TABLE staging.customers (
    customer_id              text,
    customer_unique_id       text,
    customer_zip_code_prefix text,
    customer_city            text,
    customer_state           text
);
```
- **Every column is `text`.** This is the deliberate design choice: if the raw
  file has an empty date, a non-numeric weight, or any surprise, the load still
  succeeds because text accepts anything. Typing is deferred to the star load.
- Column names match the CSV headers exactly, so the load lines up positionally.
- `customer_id` vs `customer_unique_id`: **remember this distinction** — it comes
  up in Q1, Q5, Q7. `customer_id` is unique *per order*; `customer_unique_id` is
  the stable identity of a real person. Counting `customer_id` overstates
  customers.

> In SQL Server these were `NVARCHAR(n)` (Unicode, length-bounded) and the review
> body was `NVARCHAR(MAX)`. Postgres `text` is unbounded and already Unicode
> (via the database encoding), so `text` covers all of them.

---

## 4. `01-ddl/03_create_star_schema.sql`

The modeled layer: five dimensions, two facts, and indexes.

```sql
DROP TABLE IF EXISTS star.fact_order_items;
DROP TABLE IF EXISTS star.fact_orders;
DROP TABLE IF EXISTS star.dim_customer;
...
```
- **Order matters.** Facts reference dimensions via foreign keys, so drop facts
  first, then dimensions — you can't drop a table another still points at.

### `dim_date`

```sql
CREATE TABLE star.dim_date (
    date_key     INT          NOT NULL PRIMARY KEY,   -- yyyymmdd
    full_date    DATE         NOT NULL,
    year         SMALLINT     NOT NULL,
    quarter      SMALLINT     NOT NULL,
    month        SMALLINT     NOT NULL,
    month_name   VARCHAR(12)  NOT NULL,
    day          SMALLINT     NOT NULL,
    day_of_week  SMALLINT     NOT NULL,
    is_weekend   BOOLEAN      NOT NULL
);
```
- A **date dimension** (a.k.a. calendar table): one row per calendar day, with
  the date pre-decomposed into parts. Lets you group by month/quarter/weekend
  without computing date functions in every query.
- `date_key INT ... -- yyyymmdd` — a **"smart" integer key**: 2017-03-09 becomes
  `20170309`. Compact, sorts chronologically, human-readable. Facts store this
  int instead of a full date.
- `SMALLINT` for year/quarter/month/day — small ranges, so the 2-byte type
  saves space. (These were `TINYINT`/`SMALLINT` in SQL Server; Postgres has no
  `TINYINT`, so `SMALLINT` is the smallest integer type.)
- `is_weekend BOOLEAN` — was a `BIT` in SQL Server; `BOOLEAN` is the natural
  Postgres type (`true`/`false`).

### `dim_customer` (and the other dimensions)

```sql
CREATE TABLE star.dim_customer (
    customer_key        INT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    customer_id         VARCHAR(64)  NOT NULL,
    customer_unique_id  VARCHAR(64)  NOT NULL,
    zip_code_prefix     INT          NULL,
    city                VARCHAR(128) NULL,
    state               VARCHAR(8)   NULL
);
```
- `customer_key INT GENERATED ALWAYS AS IDENTITY PRIMARY KEY` — the **surrogate
  key**. `GENERATED ALWAYS AS IDENTITY` is the SQL-standard auto-increment: the
  database assigns 1, 2, 3, … automatically on insert, and `ALWAYS` means you're
  not allowed to insert your own value by accident.
  - This is the Postgres replacement for SQL Server's `IDENTITY(1,1)`.
  - `ALWAYS` vs `BY DEFAULT`: `BY DEFAULT` would let you override with an
    explicit value; `ALWAYS` forbids it (safer for a generated key).
- `NOT NULL` vs `NULL` — natural IDs must exist; location fields may be missing.

The other dimensions (`dim_seller`, `dim_product`, `dim_geography`) follow the
same shape. `dim_product` also carries `category_pt` and `category_en` — the
Portuguese source category and its English translation, joined in at load time.

### `fact_orders` — one row per order

```sql
CREATE TABLE star.fact_orders (
    order_key            INT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    order_id             VARCHAR(64) NOT NULL,
    customer_key         INT NULL REFERENCES star.dim_customer(customer_key),
    order_status         VARCHAR(32) NULL,
    purchase_date_key    INT NULL REFERENCES star.dim_date(date_key),
    purchase_ts          TIMESTAMP NULL,
    approved_ts          TIMESTAMP NULL,
    delivered_carrier_ts TIMESTAMP NULL,
    delivered_cust_ts    TIMESTAMP NULL,
    estimated_ts         TIMESTAMP NULL,
    delivery_days        INT NULL,   -- purchase to customer delivery
    estimated_days       INT NULL,   -- purchase to estimated date
    delay_days           INT NULL,   -- actual minus estimated (positive = late)
    is_late              BOOLEAN NULL,
    payment_type         VARCHAR(32) NULL,
    payment_installments INT NULL,
    payment_value        DECIMAL(12,2) NULL,
    review_score         SMALLINT NULL,
    item_count           INT NULL,
    order_value          DECIMAL(12,2) NULL
);
```
- `REFERENCES star.dim_customer(customer_key)` — a **foreign key**: enforces that
  every `customer_key` in the fact actually exists in the dimension. Keeps the
  model referentially honest.
- The five `*_ts` columns are the raw lifecycle timestamps (`TIMESTAMP` =
  Postgres for SQL Server's `DATETIME2`).
- `delivery_days`, `estimated_days`, `delay_days`, `is_late` — **pre-computed
  measures**. Instead of recomputing "was it late?" in every query, we compute it
  once during the load. This is a classic warehouse trade-off: spend effort at
  load time to make the analytical queries short and fast. Great talking point.
- `payment_value DECIMAL(12,2)` — money is `DECIMAL` (exact), never `float`.
  `(12,2)` = up to 12 total digits, 2 after the decimal.
- `review_score SMALLINT` — 1–5. (Was `TINYINT`.)

### `fact_order_items` — one row per order line

- Finer grain than `fact_orders`. It carries `order_key` (link back to the order),
  `product_key`, `seller_key`, plus `price` and `freight_value`.
- **Why a second fact table?** One order can contain items from several sellers
  and several products. Seller GMV (Q6) and product economics can only be
  measured at the line level. Order-level questions (delivery, payment) use the
  coarser `fact_orders`. Choosing the right grain per question is the point.

### Indexes

```sql
CREATE INDEX ix_fact_orders_customer  ON star.fact_orders(customer_key);
...
```
- Indexes on the **foreign-key columns and common filters**, because those are
  the columns the business questions join and filter on. An index is a sorted
  lookup structure that turns a full-table scan into a targeted seek.
- You index what you *query by*, not every column (indexes cost space and slow
  writes).

---

## 5. `02-staging-loads/01_copy_staging.sql`

Loads the nine CSVs into staging. This is the one client-specific step.

```sql
TRUNCATE TABLE staging.customers;
\copy staging.customers FROM 'data/raw/olist_customers_dataset.csv' WITH (FORMAT csv, HEADER true)
```
- `TRUNCATE` — empties the table instantly (faster than `DELETE`, and resets it
  cleanly). Done before each load so re-running doesn't double up rows.
- `\copy` — a **psql meta-command** that bulk-loads a file. Crucial detail:
  - It runs **client-side** — psql reads the file as *you*, the user running the
    command, and streams it to the server.
  - Contrast with server-side `COPY` (plain SQL), which makes the *database
    server process* open the file, so it needs the file to be readable by the
    server account and often superuser rights. `\copy` sidesteps all of that.
  - This is also why it replaced SQL Server's `BULK INSERT`, which hit
    "Operating system error 5 (Access is denied)" because the SQL Server service
    account couldn't read the folder. `\copy` has no such problem.
- `FORMAT csv` — parse as CSV: handles quoted fields and commas *inside* quotes
  (important, because review text contains commas). Also handles newlines inside
  quoted fields.
- `HEADER true` — skip the first row (the column names). Equivalent to SQL
  Server's `FIRSTROW = 2`.
- Each `\copy` must be **on a single line** — meta-commands aren't terminated by
  `;` and can't span lines.
- Paths are **relative to where you run psql** (the repo root). That's why the
  README says to `cd` to the repo root first.

```sql
SELECT 'customers' AS table_name, COUNT(*) AS row_count FROM staging.customers
UNION ALL SELECT 'sellers', COUNT(*) FROM staging.sellers
...
```
- A **sanity check**: prints row counts per table so you can confirm the load
  worked. `UNION ALL` stacks the per-table counts into one result (`ALL` keeps
  duplicates and is cheaper than `UNION`, which would de-duplicate — we don't
  need de-duplication here).

---

## 6. `03-dim-fact/01_load_dimensions.sql`

Transforms typed rows out of staging into the dimensions.

```sql
TRUNCATE TABLE
    star.fact_order_items,
    star.fact_orders,
    star.dim_customer,
    star.dim_seller,
    star.dim_product,
    star.dim_geography,
    star.dim_date
RESTART IDENTITY CASCADE;
```
- Truncates all star tables in one statement.
- `RESTART IDENTITY` — resets the `GENERATED ... IDENTITY` counters back to 1, so
  a reload produces the same keys as a fresh build.
- `CASCADE` — because facts have foreign keys into dimensions, truncating a
  dimension normally errors; `CASCADE` truncates the dependent tables too. (We
  list them all anyway, but `CASCADE` makes the FK dependencies safe.)

### `dim_date` via `generate_series`

```sql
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
```
- `generate_series(start, stop, step)` — a **set-returning function** that emits
  one row per day from 2016-01-01 to 2018-12-31. This is the idiomatic Postgres
  way to build a calendar.
  - In SQL Server this was a **recursive CTE** with `OPTION (MAXRECURSION 0)`.
    `generate_series` is simpler and faster — good contrast to mention.
- `AS g(d)` — names the output column `d`.
- `EXTRACT(YEAR FROM d)` — pulls a field out of the date. `::int` / `::smallint`
  is Postgres shorthand for `CAST(... AS int)`.
- `date_key` — builds the `yyyymmdd` integer arithmetically:
  year×10000 + month×100 + day.
- `to_char(d, 'Month')` — formats the month name; Postgres pads it to 9 chars
  (`'March    '`), so `btrim` trims the trailing spaces.
- `day_of_week`: `EXTRACT(DOW ...)` returns 0=Sunday … 6=Saturday. We add 1 to
  get 1–7, matching SQL Server's `DATEPART(WEEKDAY)` convention.
- `is_weekend`: `EXTRACT(DOW ...) IN (0, 6)` is Sunday or Saturday. This
  expression **is a boolean**, which is exactly the column type — no CASE needed
  (Postgres treats comparisons as first-class booleans).

### Loading `dim_customer`, `dim_seller`, `dim_product`

```sql
INSERT INTO star.dim_customer (customer_id, customer_unique_id, zip_code_prefix, city, state)
SELECT
    customer_id,
    customer_unique_id,
    staging.to_int(customer_zip_code_prefix),
    customer_city,
    customer_state
FROM staging.customers;
```
- Straight copy from staging, **typing the zip via `staging.to_int`** (a bad zip
  becomes `NULL`, not a crash). `customer_key` is omitted — the identity column
  fills itself.

```sql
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
```
- `LEFT JOIN` to the translation table so products keep their row **even if no
  English translation exists** (the English column just comes out `NULL`). An
  inner join would silently drop untranslated products — the wrong behavior.

### `dim_geography` from a UNION

```sql
INSERT INTO star.dim_geography (zip_code_prefix, city, state)
SELECT zip_code_prefix, MIN(city) AS city, MIN(state) AS state
FROM (
    SELECT staging.to_int(customer_zip_code_prefix) AS zip_code_prefix,
           customer_city AS city, customer_state AS state
    FROM staging.customers
    UNION ALL
    SELECT staging.to_int(seller_zip_code_prefix), seller_city, seller_state
    FROM staging.sellers
) z
WHERE zip_code_prefix IS NOT NULL
GROUP BY zip_code_prefix;
```
- The inner query `UNION ALL`s every zip prefix that appears on a **customer or a
  seller** — geography is built from where people actually are, not a separate
  feed.
- `GROUP BY zip_code_prefix` + `MIN(city)/MIN(state)` collapses to **one row per
  zip**. `MIN` is just a deterministic way to pick a single city/state when a zip
  maps to slightly different spellings.
- `WHERE zip_code_prefix IS NOT NULL` drops rows where the zip failed to cast.

```sql
\echo 'Dimensions loaded.'
```
- `\echo` — psql meta-command that prints a message. (Replaces SQL Server's
  `PRINT`.)

---

## 7. `03-dim-fact/02_load_facts.sql`

The most complex file. Builds `fact_orders`, folding in payments, reviews, and
items, and pre-computing the delivery measures.

The statement is one big `INSERT ... SELECT` fed by several **CTEs** (Common
Table Expressions — the `WITH name AS (...)` blocks). A CTE is a named temporary
result you can reference later in the same statement; they make a long query
readable by naming its pieces.

```sql
WITH pay AS (
    SELECT
        order_id,
        SUM(staging.to_num(payment_value))        AS payment_value,
        MAX(staging.to_int(payment_installments)) AS payment_installments,
        MIN(payment_type)                         AS payment_type
    FROM staging.order_payments
    GROUP BY order_id
),
```
- `pay` collapses the payments table (which can have **several rows per order**)
  to **one row per order**: total value (`SUM`), max installments, and a
  representative type (`MIN` just picks one deterministically).

```sql
rev AS (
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
```
- An order can have multiple reviews; we keep **one**.
- `ROW_NUMBER() OVER (PARTITION BY order_id ORDER BY review_creation_date)` — a
  **window function**. It numbers rows 1, 2, 3… *within each order*
  (`PARTITION BY order_id`), ordered by review date. So the earliest review gets
  `rn = 1`.
- The outer `WHERE rn = 1` keeps only that first review. This
  "row_number then filter to 1" is the standard **de-duplication / pick-one-per-
  group** idiom — very common interview pattern.

```sql
items AS (
    SELECT
        order_id,
        COUNT(*)                                                   AS item_count,
        SUM(staging.to_num(price) + staging.to_num(freight_value)) AS items_value
    FROM staging.order_items
    GROUP BY order_id
),
```
- `items` aggregates order lines to order level: how many lines, and total value
  (price + freight).

```sql
ord AS (
    SELECT
        o.*,
        staging.to_ts(o.order_purchase_timestamp)      AS purchase_ts,
        staging.to_ts(o.order_approved_at)             AS approved_ts,
        staging.to_ts(o.order_delivered_carrier_date)  AS carrier_ts,
        staging.to_ts(o.order_delivered_customer_date) AS delivered_ts,
        staging.to_ts(o.order_estimated_delivery_date) AS estimated_ts
    FROM staging.orders o
)
```
- `ord` types the five text timestamps **once**, so the big SELECT below can use
  them by name.
- In SQL Server this used `CROSS APPLY (SELECT TRY_CAST(...) )` three times. A
  CTE that adds the typed columns is the cleaner Postgres equivalent. (Postgres
  *does* have `CROSS JOIN LATERAL`, the direct `CROSS APPLY` equivalent, but a
  CTE reads better here.)

### The main SELECT

```sql
    CASE WHEN ord.purchase_ts IS NOT NULL
         THEN (EXTRACT(YEAR  FROM ord.purchase_ts)::int * 10000)
            + (EXTRACT(MONTH FROM ord.purchase_ts)::int * 100)
            +  EXTRACT(DAY   FROM ord.purchase_ts)::int END       AS purchase_date_key,
```
- Builds the `yyyymmdd` key that links the order to `dim_date`. Guarded by
  `CASE WHEN ... IS NOT NULL` so a missing purchase date yields `NULL`, not a
  bogus key.

```sql
    CASE WHEN ord.delivered_ts IS NOT NULL
         THEN (ord.delivered_ts::date - ord.purchase_ts::date) END AS delivery_days,
```
- **Date subtraction**: in Postgres, `date - date` returns an **integer number of
  days**. This replaces SQL Server's `DATEDIFF(DAY, a, b)`. We cast the
  timestamps to `date` first so we count calendar-day boundaries (matching the
  original SQL Server semantics).

```sql
    CASE WHEN ord.delivered_ts IS NOT NULL AND ord.estimated_ts IS NOT NULL
         THEN ord.delivered_ts > ord.estimated_ts END              AS is_late,
```
- `is_late` is simply the boolean expression `delivered_ts > estimated_ts` —
  delivered after promised = late. If either timestamp is missing, the `CASE`
  returns `NULL` (unknown). In SQL Server this was a nested `CASE ... THEN 1 ELSE
  0`; Postgres booleans let us write the comparison directly.

```sql
    COALESCE(pay.payment_value, items.items_value) AS order_value
```
- `COALESCE` returns the first non-null argument: use the payment total if we
  have it, otherwise fall back to the items total. A defensive way to always get
  *some* order value.

```sql
FROM ord
LEFT JOIN star.dim_customer c ON c.customer_id = ord.customer_id
LEFT JOIN pay   ON pay.order_id   = ord.order_id
LEFT JOIN rev   ON rev.order_id   = ord.order_id
LEFT JOIN items ON items.order_id = ord.order_id;
```
- **`LEFT JOIN` throughout**: every order is kept even if it has no payment, no
  review, or (rarely) no matching customer. Those columns just come out `NULL`.
  Using inner joins here would silently drop orders — a subtle data-loss bug.

### `fact_order_items`

```sql
INSERT INTO star.fact_order_items (...)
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
```
- Loads the line grain, **resolving natural IDs to surrogate keys** by joining to
  the already-loaded `fact_orders`, `dim_product`, and `dim_seller`. Each line
  ends up carrying integer keys, not messy strings — which is what makes the
  analytical joins fast.
- Note the dependency: this runs *after* `fact_orders` exists, because it needs
  `fo.order_key`.

---

## 8. The eight business questions

Each file in `04-business-questions/` is a self-contained analytical query. Four
of them (Q1, Q2, Q4, Q6) were already written in portable standard SQL and
needed **no changes** for Postgres — a nice thing to point out (the analytical
layer was engine-neutral by design). Below, the key idea and the notable lines.

### Q1 — Repeat purchase by category
- **Idea:** for each category, what share of its line items come from customers
  who ordered more than once.
- `customer_orders` CTE counts distinct orders per `customer_unique_id`.
- `CASE WHEN co.order_count > 1 THEN 1 ELSE 0 END AS is_repeat_customer` flags a
  line as coming from a repeat customer.
- Final: `SUM(is_repeat_customer) / COUNT(*)` = repeat share.
- `HAVING COUNT(*) >= 30` — drop thin categories (a share from 4 items is noise).
  `HAVING` filters *after* `GROUP BY` (unlike `WHERE`, which filters rows before
  grouping). **Common interview question:** WHERE vs HAVING.
- `ORDER BY repeat_share_pct DESC OFFSET 0 ROWS FETCH FIRST 15 ROWS ONLY` — the
  SQL-standard "top 15". `FETCH FIRST n ROWS ONLY` is the portable form of
  `LIMIT`; Postgres supports both.

### Q2 — Delivery delays by geography
- **Idea:** late rate per (customer state → seller state) lane.
- `SELECT DISTINCT ... fo.order_id, ...` de-duplicates so a multi-seller order is
  counted once per originating state.
- `SUM(CAST(is_late AS INT))` — counts the late orders. In Postgres you can cast
  a boolean to int (`true→1, false→0`), so this sums the trues.
- `AVG(CASE WHEN delay_days > 0 THEN delay_days END)` — average lateness *among
  the late ones* (non-late rows are `NULL` and `AVG` ignores nulls).
- `HAVING COUNT(*) >= 20` — only lanes with enough volume to trust.

### Q3 — Review lift from on-time delivery
- **Idea:** within each category, average review score on-time vs late.
- `AVG(CASE WHEN is_late = false THEN CAST(review_score AS DECIMAL(4,2)) END)` —
  average score for on-time orders only; late orders are `NULL` here so they're
  excluded from this average. The mirror expression handles late.
  - Note `is_late = false` / `is_late = true`: because `is_late` is a **boolean**
    now, we compare against boolean literals (in SQL Server it was `= 0` / `= 1`).
- `on_time_lift = avg_score_on_time - avg_score_late` — the headline number.
- `WHERE n_on_time >= 20 AND n_late >= 5` — both groups need enough support for
  the comparison to mean anything.

### Q4 — Installments, basket size, dissatisfaction
- **Idea:** cross-tab of order-value buckets × installment bands, with the
  1-star rate in each cell.
- Two `CASE` ladders bucket `order_value` and `payment_installments` into labeled
  bands (the leading `'1. '`, `'2. '` prefixes force a sensible sort order).
- `SUM(CASE WHEN review_score = 1 THEN 1 ELSE 0 END)` — counts 1-star orders.
- `100.0 * one_star / NULLIF(count_with_score, 0)` — the rate. `NULLIF(x, 0)`
  guards against **divide-by-zero**: if the denominator is 0 it becomes `NULL`
  and the division yields `NULL` instead of erroring. **Classic interview trick.**

### Q5 — RFM segmentation + revenue concentration
- **RFM** = Recency, Frequency, Monetary — a standard customer-scoring method.
- `anchor` CTE finds the latest purchase date, so "recency" is measured against
  the data, not today (makes results reproducible).
- `((SELECT as_of FROM anchor)::date - MAX(fo.purchase_ts)::date) AS recency_days`
  — days since the customer's last order, via date subtraction. (SQL Server used
  `DATEDIFF(DAY, ...)`.)
- `NTILE(5) OVER (ORDER BY recency_days DESC)` — a **window function** that splits
  customers into 5 equal buckets (quintiles), scoring 1–5.
  - Recency is `DESC` because *lower* days-since is *better*, so we reverse it to
    give recent buyers the high score.
- `CASE ... THEN 'Champions' ... END` — turns the R/F/M scores into named
  segments.
- Second query: `NTILE(10) OVER (ORDER BY monetary DESC)` = deciles; then
  `SUM(monetary) / SUM(SUM(monetary)) OVER ()` gives each band's share of total.
  The `SUM(SUM(...)) OVER ()` is an aggregate **inside** a window — total across
  all groups — a neat way to compute "share of whole."

### Q6 — Seller concentration
- **Idea:** how much GMV runs through the top decile of sellers.
- `ROW_NUMBER() OVER (ORDER BY gmv DESC) AS gmv_rank` — ranks sellers by GMV.
- `SUM(gmv) OVER (ORDER BY gmv DESC ROWS UNBOUNDED PRECEDING) AS running_gmv` — a
  **running (cumulative) total**: for each seller, GMV of all sellers up to and
  including them. `ROWS UNBOUNDED PRECEDING` defines the window frame as "all
  rows from the start up to the current row."
- `SUM(gmv) OVER () AS total_gmv` — grand total (empty `OVER ()` = whole set).
- `running_gmv / total_gmv` = cumulative share; `WHERE gmv_rank <= total_sellers
  / 10` keeps the top 10% of sellers.

### Q7 — Cohort retention
- **Idea:** group customers by first-purchase month, then see how many return in
  months 1–3, 4–6, 7–12.
- `first_order` CTE gets each customer's first purchase (`MIN(purchase_ts)`).
- `date_trunc('month', f.first_ts)::date AS cohort_month` — snaps the first-order
  timestamp to the first of its month, defining the cohort. (SQL Server used
  `DATEFROMPARTS(YEAR(...), MONTH(...), 1)`.)
- The month gap:
  `(EXTRACT(YEAR FROM b) - EXTRACT(YEAR FROM a)) * 12 + (EXTRACT(MONTH FROM b) -
  EXTRACT(MONTH FROM a))` — number of whole months between two dates. This is the
  portable rebuild of SQL Server's `DATEDIFF(MONTH, a, b)`.
- `COUNT(DISTINCT CASE WHEN months_since_first BETWEEN 1 AND 3 THEN
  customer_unique_id END)` — counts distinct customers who returned in that
  window; customers outside the window are `NULL` and not counted.

### Q8 — Lifecycle & SLA
- **Idea:** average duration of each fulfilment leg, and how actual compares to
  the promise.
- `EXTRACT(EPOCH FROM (approved_ts - purchase_ts)) / 3600.0 AS approval_hours` —
  `timestamp - timestamp` gives an **interval**; `EXTRACT(EPOCH FROM interval)`
  gives its length in **seconds**; ÷3600 → hours. This is the portable rebuild of
  SQL Server's `DATEDIFF(HOUR, a, b)`.
  - Honest caveat to know: epoch-based hours measure true elapsed time, whereas
    `DATEDIFF(HOUR)` counted hour-boundary crossings, so the averages can differ
    by a rounding-sized amount from the original write-up.
- The `WHERE order_status = 'delivered' AND ... IS NOT NULL` filters to orders
  that completed every leg, so the averages aren't skewed by half-finished orders.

---

## 9. `05-programmability/01_views_functions_procs.sql`

Packages recurring logic as named database objects — the layer that makes this
look like a real reporting database rather than a pile of scripts.

### Views

```sql
CREATE OR REPLACE VIEW star.vw_customer_revenue AS
SELECT
    c.customer_unique_id,
    COUNT(DISTINCT fo.order_id)                AS orders,
    CAST(SUM(fo.order_value) AS DECIMAL(14,2)) AS revenue
FROM star.fact_orders  fo
JOIN star.dim_customer c ON c.customer_key = fo.customer_key
WHERE fo.order_value IS NOT NULL
GROUP BY c.customer_unique_id;
```
- A **view** is a saved query you can select from as if it were a table. It
  stores no data — it re-runs the query each time. Useful for encapsulating a
  common aggregate (here: revenue per real customer) so other queries/procedures
  sit on top of it and stay DRY.
- `CREATE OR REPLACE VIEW` — re-runnable.
- `vw_seller_gmv` is the same idea for seller GMV (price + freight per seller).

### Scalar function

```sql
CREATE OR REPLACE FUNCTION star.fn_delivery_bucket(delay_days int)
RETURNS varchar
LANGUAGE sql IMMUTABLE
AS $$
    SELECT CASE
        WHEN delay_days IS NULL THEN 'Unknown'
        WHEN delay_days < 0     THEN 'Early'
        WHEN delay_days = 0     THEN 'On time'
        ELSE                         'Late'
    END;
$$;
```
- Takes a signed delay and returns a label. Centralizing the rule means every
  query buckets delivery the same way.
- `LANGUAGE sql` (not plpgsql) — it's a single SELECT, no procedural logic
  needed. `IMMUTABLE` — pure function, so the planner can inline it.

### Set-returning function (parameterized)

```sql
CREATE OR REPLACE FUNCTION star.fn_top_sellers_by_gmv(top_n int)
RETURNS TABLE (seller_id varchar, seller_state varchar, gmv numeric)
LANGUAGE sql STABLE
AS $$
    SELECT v.seller_id, v.seller_state, v.gmv
    FROM star.vw_seller_gmv v
    ORDER BY v.gmv DESC
    LIMIT top_n;
$$;
```
- `RETURNS TABLE (...)` — the function returns a *result set*, callable with
  `SELECT * FROM star.fn_top_sellers_by_gmv(10)`.
- `top_n` parameterizes the depth. `LIMIT top_n` uses it directly.
- `STABLE` — weaker than `IMMUTABLE`: results can't change within a single query
  but may change between statements (it reads tables). Correct label for
  something that queries data.
- This is the Postgres equivalent of SQL Server's **inline table-valued
  function**.

### "Stored procedures" → PL/pgSQL functions with validation

```sql
CREATE OR REPLACE FUNCTION star.usp_top_customers_by_revenue(top_n int DEFAULT 100)
RETURNS TABLE (customer_unique_id varchar, orders bigint, revenue numeric, revenue_rank bigint)
LANGUAGE plpgsql
AS $$
BEGIN
    IF top_n IS NULL OR top_n < 1 THEN
        RAISE EXCEPTION 'Parameter top_n must be a positive integer.'
            USING ERRCODE = '22023';
    END IF;

    RETURN QUERY
        SELECT
            v.customer_unique_id,
            v.orders,
            v.revenue,
            RANK() OVER (ORDER BY v.revenue DESC) AS revenue_rank
        FROM star.vw_customer_revenue v
        ORDER BY v.revenue DESC
        LIMIT top_n;
EXCEPTION WHEN others THEN
    RAISE;
END;
$$;
```
- `top_n int DEFAULT 100` — a **default parameter**: call it with no argument and
  it uses 100.
- `IF top_n IS NULL OR top_n < 1 THEN RAISE EXCEPTION ...` — **input validation
  that fails loudly**. `RAISE EXCEPTION` is the Postgres equivalent of SQL
  Server's `THROW`; `USING ERRCODE = '22023'` sets the SQLSTATE for
  "invalid_parameter_value."
- `RETURN QUERY <select>` — how a PL/pgSQL `RETURNS TABLE` function emits its
  rows.
- `RANK() OVER (ORDER BY v.revenue DESC)` — ranks customers by revenue (ties share
  a rank; the next rank skips — that's `RANK` vs `DENSE_RANK`, a common question).
- `EXCEPTION WHEN others THEN RAISE;` — the Postgres equivalent of SQL Server's
  `TRY/CATCH ... THROW`: catch any error and re-raise it so the caller sees the
  real message. (A production version might log to an error table before
  re-raising.)
- All table columns are qualified with the alias `v.` — important in PL/pgSQL
  because the `RETURNS TABLE` output names (`orders`, `revenue`, …) also exist as
  variables, and qualifying avoids ambiguity.

`usp_customer_rfm()` is the same idea wrapping the Q5 RFM logic, so it's callable
by name instead of pasted as a script.

### Audit trigger

```sql
CREATE TABLE star.dim_product_audit (
    audit_id        INT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    product_key     INT,
    old_category_en VARCHAR(128),
    new_category_en VARCHAR(128),
    changed_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
    changed_by      TEXT        NOT NULL DEFAULT current_user
);
```
- The **audit table** records before/after of manual category edits.
- `TIMESTAMPTZ` — timestamp *with time zone*; `DEFAULT now()` stamps the change
  time automatically.
- `DEFAULT current_user` — records who made the change.

```sql
CREATE OR REPLACE FUNCTION star.trg_dim_product_audit_fn()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF COALESCE(OLD.category_en, '') <> COALESCE(NEW.category_en, '') THEN
        INSERT INTO star.dim_product_audit (product_key, old_category_en, new_category_en)
        VALUES (OLD.product_key, OLD.category_en, NEW.category_en);
    END IF;
    RETURN NEW;
END;
$$;
```
- In Postgres a trigger is **two objects**: a **trigger function** (the logic) and
  a **trigger** (what binds it to a table/event). This is the function.
- `OLD` and `NEW` are the row **before** and **after** the update. Available
  automatically inside a row-level trigger.
- `COALESCE(OLD.category_en, '') <> COALESCE(NEW.category_en, '')` — only log if
  the category **actually changed**. `COALESCE(x, '')` treats `NULL` as empty so
  a NULL→value change (or vice-versa) still counts, and NULL comparisons (which
  are normally `UNKNOWN`) behave sanely.
- `RETURN NEW` — required shape for a trigger function (ignored for `AFTER`
  triggers, but must be present).

```sql
DROP TRIGGER IF EXISTS trg_dim_product_audit ON star.dim_product;
CREATE TRIGGER trg_dim_product_audit
AFTER UPDATE ON star.dim_product
FOR EACH ROW
EXECUTE FUNCTION star.trg_dim_product_audit_fn();
```
- Binds the function to run **after each updated row** on `dim_product`.
- `AFTER UPDATE` (not INSERT/DELETE) on purpose: the reload in step 03 uses
  `TRUNCATE + INSERT`, which doesn't fire an `UPDATE` trigger — so a full rebuild
  stays clean and only genuine hand-corrections get logged. Good design detail to
  mention.
- `FOR EACH ROW` — row-level (vs `FOR EACH STATEMENT`). We need per-row OLD/NEW.

---

## 10. Cheat sheet

Quick answers to the questions most likely to come up:

- **Why a star schema?** Fewer joins, clear grain, fast aggregation, easy for
  analysts to reason about vs. a normalized OLTP schema.
- **Why two fact tables?** Two grains: order-level (delivery, payment) and
  line-level (seller/product economics). One order → many lines.
- **Surrogate vs natural key?** Surrogate = generated int, stable and fast to
  join; natural = the source business ID, messy and sometimes reused. Facts join
  on surrogates.
- **Why load text then cast?** A bad value can't abort the load; typing and
  validation are centralized in the `staging.to_*` helpers (the `TRY_CAST`
  equivalent).
- **WHERE vs HAVING?** `WHERE` filters rows before grouping; `HAVING` filters
  groups after aggregation.
- **Window function vs GROUP BY?** `GROUP BY` collapses rows; a window function
  (`OVER (...)`) adds a computed column while **keeping every row** — used here
  for `ROW_NUMBER`, `NTILE`, `RANK`, and running totals.
- **RANK vs DENSE_RANK vs ROW_NUMBER?** All rank within a window. `ROW_NUMBER` is
  always distinct (1,2,3,4); `RANK` lets ties share and skips (1,1,3); `DENSE_RANK`
  lets ties share without skipping (1,1,2).
- **NTILE?** Splits ordered rows into N equal buckets — quintiles for RFM,
  deciles for concentration.
- **INNER vs LEFT JOIN?** LEFT keeps all left-side rows even without a match
  (nulls fill the gaps). We use LEFT in the fact load so no order is silently
  dropped.
- **COALESCE / NULLIF?** `COALESCE` = first non-null; `NULLIF(x, y)` = NULL when
  `x = y` (used to turn `''`→NULL and to guard divide-by-zero).
- **Why DECIMAL for money?** Exact; `float`/`real` introduce rounding error.
- **`\copy` vs `COPY`?** `\copy` is client-side (reads the file as *you*, no
  special server permissions); `COPY` is server-side (server process reads the
  file, needs access + often superuser).
- **What changed moving off T-SQL?** `TRY_CAST`→helper functions; `IDENTITY`→
  `GENERATED ALWAYS AS IDENTITY`; `BIT`→`BOOLEAN`; `DATETIME2`→`TIMESTAMP`;
  `DATEDIFF/DATEADD/DATENAME/DATEFROMPARTS`→`EXTRACT`/date math/`to_char`/
  `date_trunc`; recursive CTE→`generate_series`; `CROSS APPLY`→CTE/LATERAL;
  `BULK INSERT`→`\copy`; `GO` batches removed; procedures→PL/pgSQL functions.
```
