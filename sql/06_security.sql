-- =====================================================================
-- EV SmartCharge  |  06_security.sql
-- DCL: least-privilege roles (the Flask app never connects as postgres)
-- =====================================================================
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'ev_app') THEN
        CREATE ROLE ev_app LOGIN PASSWORD 'ev_app_pw';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'ev_report') THEN
        CREATE ROLE ev_report LOGIN PASSWORD 'ev_report_pw';
    END IF;
END $$;

REVOKE ALL ON ALL TABLES    IN SCHEMA public FROM PUBLIC;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA public FROM PUBLIC;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA public FROM PUBLIC;

-- application role: data access + execute routines, but no DDL / no TRUNCATE
GRANT USAGE ON SCHEMA public TO ev_app, ev_report;
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO ev_app;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO ev_app;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA public TO ev_app;
GRANT EXECUTE ON ALL PROCEDURES IN SCHEMA public TO ev_app;

-- the password hash is not readable by the application role directly;
-- login goes through a SECURITY DEFINER function that returns it for one email only
REVOKE SELECT ON app_user FROM ev_app;
GRANT  SELECT (user_id, full_name, email, phone, role, is_active, created_at) ON app_user TO ev_app;

CREATE OR REPLACE FUNCTION fn_authenticate(p_email VARCHAR)
RETURNS TABLE (user_id INT, full_name VARCHAR, role VARCHAR, password_hash VARCHAR, is_active BOOLEAN)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
    SELECT u.user_id, u.full_name, u.role, u.password_hash, u.is_active
      FROM app_user u WHERE u.email = lower(trim(p_email));
$$;
REVOKE ALL ON FUNCTION fn_authenticate(VARCHAR) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION fn_authenticate(VARCHAR) TO ev_app;

-- reporting role: views only (cannot read base tables)
GRANT SELECT ON v_station_overview, v_user_charging_history, v_operator_revenue,
                v_charger_utilisation, v_open_complaints TO ev_report;
