/* ===========================================================================
   01_create_database.sql   (PostgreSQL)
   Creates the olistanalytics database, two schemas, and the small cast helpers
   the loads rely on:
     staging  : raw CSV landing zone, every column text, no constraints
     star     : the modeled dimensions and facts the analysis runs against

   Run this first with psql, connected to any existing database (e.g. postgres):
       psql -U postgres -f sql/01-ddl/01_create_database.sql
   It creates the database if needed, then reconnects into it with \c and builds
   the schemas and helper functions. Run every later file with -d olistanalytics.
   =========================================================================== */

-- Create the database only if it does not already exist. \gexec runs the text
-- produced by the SELECT, so nothing happens when the database is already there.
SELECT 'CREATE DATABASE olistanalytics'
WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = 'olistanalytics')
\gexec

-- Reconnect into the target database for everything below.
\c olistanalytics

CREATE SCHEMA IF NOT EXISTS staging;
CREATE SCHEMA IF NOT EXISTS star;

/* ---------------------------------------------------------------------------
   Cast helpers: the portable stand-in for SQL Server's TRY_CAST.
   Each returns NULL instead of raising when the text will not convert, so a
   single malformed value never aborts a load. Empty and whitespace-only
   strings (common in the raw date columns) are treated as NULL.
   --------------------------------------------------------------------------- */

CREATE OR REPLACE FUNCTION staging.to_int(txt text)
RETURNS integer AS $$
BEGIN
    RETURN CAST(NULLIF(btrim(txt), '') AS integer);
EXCEPTION WHEN others THEN
    RETURN NULL;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

CREATE OR REPLACE FUNCTION staging.to_num(txt text)
RETURNS numeric AS $$
BEGIN
    RETURN CAST(NULLIF(btrim(txt), '') AS numeric);
EXCEPTION WHEN others THEN
    RETURN NULL;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

CREATE OR REPLACE FUNCTION staging.to_ts(txt text)
RETURNS timestamp AS $$
BEGIN
    RETURN CAST(NULLIF(btrim(txt), '') AS timestamp);
EXCEPTION WHEN others THEN
    RETURN NULL;
END;
$$ LANGUAGE plpgsql IMMUTABLE;
