/* ===========================================================================
   01_views_functions_procs.sql   (PostgreSQL)
   A programmability layer over the star schema: reusable views, functions,
   and an audit trigger.

   The eight files in 04-business-questions answer one-off questions as scripts.
   This file packages the recurring pieces of that logic as named database
   objects, the way they would live in a real reporting database: a view other
   queries can sit on, functions that encapsulate a rule, set-returning
   functions the reporting layer can call with parameters, and a trigger that
   keeps an audit trail of manual edits.

   Postgres note: SQL Server's parameterized "stored procedures that return a
   result set" map most naturally onto set-returning functions here (a plain
   SELECT * FROM fn(args) call gets the rows). The input validation and
   TRY/CATCH re-raise are preserved with RAISE EXCEPTION and an EXCEPTION block.

   Run order: after the schema and loads (01-ddl, 02-staging-loads, 03-dim-fact).
       psql -d olistanalytics -f sql/05-programmability/01_views_functions_procs.sql
   Safe to re-run: objects use CREATE OR REPLACE, and the audit table is guarded
   with DROP ... IF EXISTS.
   =========================================================================== */

/* ===========================================================================
   1. VIEWS
   =========================================================================== */

/* Revenue per distinct customer. customer_unique_id is the real person; the
   per-order customer_id is not. This mirrors the grain used in Q5. */
CREATE OR REPLACE VIEW star.vw_customer_revenue AS
SELECT
    c.customer_unique_id,
    COUNT(DISTINCT fo.order_id)                AS orders,
    CAST(SUM(fo.order_value) AS DECIMAL(14,2)) AS revenue
FROM star.fact_orders  fo
JOIN star.dim_customer c ON c.customer_key = fo.customer_key
WHERE fo.order_value IS NOT NULL
GROUP BY c.customer_unique_id;

/* GMV per seller (item price plus freight), with the seller's state. This is
   the base aggregate behind the seller-concentration question (Q6). */
CREATE OR REPLACE VIEW star.vw_seller_gmv AS
SELECT
    s.seller_id,
    s.state                                                             AS seller_state,
    CAST(SUM(fi.price + COALESCE(fi.freight_value, 0)) AS DECIMAL(14,2)) AS gmv,
    COUNT(*)                                                            AS line_items
FROM star.fact_order_items fi
JOIN star.dim_seller       s ON s.seller_key = fi.seller_key
GROUP BY s.seller_id, s.state;

/* ===========================================================================
   2. FUNCTIONS
   =========================================================================== */

/* Scalar function: turn the signed delay (actual minus estimated delivery,
   where a positive number means late) into a readable bucket. Centralizing the
   rule here means every query labels delivery the same way. */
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

/* Set-returning function: the top N sellers by GMV. Parameterized so a caller
   asks for the depth it needs. Declared STABLE and written in plain SQL so the
   planner can inline it into the calling query. */
CREATE OR REPLACE FUNCTION star.fn_top_sellers_by_gmv(top_n int)
RETURNS TABLE (seller_id varchar, seller_state varchar, gmv numeric)
LANGUAGE sql STABLE
AS $$
    SELECT v.seller_id, v.seller_state, v.gmv
    FROM star.vw_seller_gmv v
    ORDER BY v.gmv DESC
    LIMIT top_n;
$$;

/* ===========================================================================
   3. "STORED PROCEDURES" (set-returning functions with validation + error handling)
   =========================================================================== */

/* Top N customers by revenue, ranked. Demonstrates a default parameter, input
   validation that fails loudly, and an EXCEPTION block that re-raises. */
CREATE OR REPLACE FUNCTION star.usp_top_customers_by_revenue(top_n int DEFAULT 100)
RETURNS TABLE (
    customer_unique_id varchar,
    orders             bigint,
    revenue            numeric,
    revenue_rank       bigint
)
LANGUAGE plpgsql
AS $$
BEGIN
    IF top_n IS NULL OR top_n < 1 THEN
        RAISE EXCEPTION 'Parameter top_n must be a positive integer.'
            USING ERRCODE = '22023';   -- invalid_parameter_value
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
    -- Re-raise so the caller sees the real error; a production version would
    -- also write to an error-log table here before re-raising.
    RAISE;
END;
$$;

/* RFM segmentation packaged as a callable function: the same NTILE-based
   scoring from Q5, callable by name instead of pasted as a script. */
CREATE OR REPLACE FUNCTION star.usp_customer_rfm()
RETURNS TABLE (
    segment         text,
    customers       bigint,
    segment_revenue numeric
)
LANGUAGE plpgsql
AS $$
BEGIN
    RETURN QUERY
    WITH anchor AS (
        SELECT MAX(purchase_ts) AS as_of
        FROM star.fact_orders
        WHERE purchase_ts IS NOT NULL
    ),
    customer_rfm AS (
        SELECT
            c.customer_unique_id,
            ((SELECT as_of FROM anchor)::date - MAX(fo.purchase_ts)::date) AS recency_days,
            COUNT(DISTINCT fo.order_id)                                    AS frequency,
            SUM(fo.order_value)                                            AS monetary
        FROM star.fact_orders  fo
        JOIN star.dim_customer c ON c.customer_key = fo.customer_key
        WHERE fo.purchase_ts IS NOT NULL AND fo.order_value IS NOT NULL
        GROUP BY c.customer_unique_id
    ),
    scored AS (
        SELECT
            NTILE(5) OVER (ORDER BY cr.recency_days DESC) AS r_score,
            NTILE(5) OVER (ORDER BY cr.frequency ASC)     AS f_score,
            NTILE(5) OVER (ORDER BY cr.monetary ASC)      AS m_score,
            cr.monetary
        FROM customer_rfm cr
    ),
    labelled AS (
        SELECT
            CASE
                WHEN r_score >= 4 AND f_score >= 4 AND m_score >= 4 THEN 'Champions'
                WHEN r_score >= 4 AND f_score >= 2                  THEN 'Loyal'
                WHEN r_score >= 4                                   THEN 'Recent / new'
                WHEN r_score <= 2 AND f_score >= 4                  THEN 'At risk, high value'
                WHEN r_score <= 2                                   THEN 'Lapsed'
                ELSE 'Mid'
            END AS segment,
            s.monetary
        FROM scored s
    )
    SELECT
        l.segment,
        COUNT(*)                             AS customers,
        CAST(SUM(l.monetary) AS DECIMAL(14,2)) AS segment_revenue
    FROM labelled l
    GROUP BY l.segment
    ORDER BY SUM(l.monetary) DESC;
EXCEPTION WHEN others THEN
    RAISE;
END;
$$;

/* ===========================================================================
   4. TRIGGER (audit trail)
   dim_product categories are sometimes corrected by hand. This captures the
   before/after of any such edit so the change is traceable.

   Scope is AFTER UPDATE only, on purpose: the bulk reload in 03-dim-fact uses
   TRUNCATE + INSERT, neither of which fires an UPDATE trigger, so a full
   rebuild stays clean and only genuine in-place corrections are logged.
   =========================================================================== */

DROP TABLE IF EXISTS star.dim_product_audit;
CREATE TABLE star.dim_product_audit (
    audit_id        INT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    product_key     INT,
    old_category_en VARCHAR(128),
    new_category_en VARCHAR(128),
    changed_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
    changed_by      TEXT        NOT NULL DEFAULT current_user
);

CREATE OR REPLACE FUNCTION star.trg_dim_product_audit_fn()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    -- Log only rows whose category actually changed.
    IF COALESCE(OLD.category_en, '') <> COALESCE(NEW.category_en, '') THEN
        INSERT INTO star.dim_product_audit (product_key, old_category_en, new_category_en)
        VALUES (OLD.product_key, OLD.category_en, NEW.category_en);
    END IF;
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_dim_product_audit ON star.dim_product;
CREATE TRIGGER trg_dim_product_audit
AFTER UPDATE ON star.dim_product
FOR EACH ROW
EXECUTE FUNCTION star.trg_dim_product_audit_fn();

/* ===========================================================================
   Quick demo (uncomment to try after loading the data):

   SELECT * FROM star.usp_top_customers_by_revenue(20);
   SELECT * FROM star.usp_customer_rfm();
   SELECT * FROM star.fn_top_sellers_by_gmv(10);
   SELECT order_id, delay_days, star.fn_delivery_bucket(delay_days) AS delivery
   FROM   star.fact_orders
   LIMIT  20;

   -- Fire the audit trigger with a manual correction:
   UPDATE star.dim_product SET category_en = 'electronics_corrected'
   WHERE  product_key = 1;
   SELECT * FROM star.dim_product_audit;
   =========================================================================== */
