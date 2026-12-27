-- =====================================================================
-- EV SmartCharge  |  05_views.sql
-- Views used by the dashboards (no hard-coded numbers anywhere)
-- =====================================================================

CREATE OR REPLACE VIEW v_station_overview AS
SELECT s.station_id, s.name, s.address, s.city, s.latitude, s.longitude, s.is_verified,
       s.open_time, s.close_time, s.operator_id, u.full_name AS operator_name,
       COUNT(c.charger_id)                                      AS total_chargers,
       COUNT(*) FILTER (WHERE c.status = 'AVAILABLE')           AS available_chargers,
       COUNT(*) FILTER (WHERE c.status = 'OCCUPIED')            AS occupied_chargers,
       COUNT(*) FILTER (WHERE c.status IN ('FAULTY','MAINTENANCE','OFFLINE')) AS unavailable_chargers,
       MAX(c.power_kw)                                          AS max_power_kw,
       fn_rate_at(s.station_id, now()::TIMESTAMP)               AS rate_now,
       fn_label_at(s.station_id, now()::TIMESTAMP)              AS tariff_label
  FROM station s
  JOIN app_user u ON u.user_id = s.operator_id
  LEFT JOIN charger c ON c.station_id = s.station_id
 GROUP BY s.station_id, u.full_name;

CREATE OR REPLACE VIEW v_user_charging_history AS
SELECT cs.session_id, cs.user_id, cs.start_time, cs.end_time, cs.start_pct, cs.end_pct,
       cs.energy_kwh, cs.rate_applied, cs.amount, cs.status AS session_status,
       EXTRACT(EPOCH FROM (cs.end_time - cs.start_time)) / 60 AS duration_min,
       ch.charger_code, ch.connector_type, ch.power_kw,
       st.station_id, st.name AS station_name, st.city,
       v.vehicle_id, v.make || ' ' || v.model AS vehicle, v.reg_no,
       p.payment_id, p.status AS payment_status, p.method, p.paid_amount, p.discount, p.txn_ref
  FROM charging_session cs
  JOIN charger ch ON ch.charger_id = cs.charger_id
  JOIN station st ON st.station_id = ch.station_id
  JOIN vehicle v  ON v.vehicle_id = cs.vehicle_id
  LEFT JOIN payment p ON p.session_id = cs.session_id;

CREATE OR REPLACE VIEW v_operator_revenue AS
SELECT st.operator_id, st.station_id, st.name AS station_name, st.city,
       cs.start_time::DATE AS day,
       COUNT(*)                          AS sessions,
       SUM(cs.energy_kwh)                AS energy_kwh,
       COALESCE(SUM(p.paid_amount) FILTER (WHERE p.status = 'SUCCESS'), 0) AS revenue
  FROM charging_session cs
  JOIN charger ch ON ch.charger_id = cs.charger_id
  JOIN station st ON st.station_id = ch.station_id
  LEFT JOIN payment p ON p.session_id = cs.session_id
 WHERE cs.status = 'COMPLETED'
 GROUP BY st.operator_id, st.station_id, st.name, st.city, cs.start_time::DATE;

CREATE OR REPLACE VIEW v_charger_utilisation AS
SELECT ch.charger_id, ch.charger_code, ch.station_id, st.name AS station_name, ch.status,
       COALESCE(ROUND(SUM(EXTRACT(EPOCH FROM (cs.end_time - cs.start_time)) / 60)::NUMERIC, 0), 0) AS busy_minutes_30d,
       COALESCE(ROUND((SUM(EXTRACT(EPOCH FROM (cs.end_time - cs.start_time)) / 60) / (30 * 24 * 60) * 100)::NUMERIC, 2), 0) AS utilisation_pct
  FROM charger ch
  JOIN station st ON st.station_id = ch.station_id
  LEFT JOIN charging_session cs ON cs.charger_id = ch.charger_id AND cs.status = 'COMPLETED'
       AND cs.start_time >= now() - INTERVAL '30 days'
 GROUP BY ch.charger_id, st.name;

CREATE OR REPLACE VIEW v_open_complaints AS
SELECT c.complaint_id, c.complaint_code, c.category, c.priority, c.subject, c.status,
       c.created_at, ROUND(EXTRACT(EPOCH FROM (now() - c.created_at)) / 3600, 1) AS age_hours,
       u.full_name AS complainant, c.station_id, s.name AS station_name, s.operator_id
  FROM complaint c
  JOIN app_user u ON u.user_id = c.user_id
  LEFT JOIN station s ON s.station_id = c.station_id
 WHERE c.status IN ('OPEN','IN_PROGRESS');
