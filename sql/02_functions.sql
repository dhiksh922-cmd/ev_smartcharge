-- =====================================================================
-- EV SmartCharge  |  02_functions.sql
-- User-defined functions (pure reads - no side effects)
-- =====================================================================

-- ---------------------------------------------------------------------
-- Great-circle distance in km
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_haversine_km(lat1 NUMERIC, lng1 NUMERIC, lat2 NUMERIC, lng2 NUMERIC)
RETURNS NUMERIC LANGUAGE sql IMMUTABLE AS $$
    SELECT ROUND((2 * 6371 * asin(sqrt(
        power(sin(radians(lat2 - lat1) / 2), 2) +
        cos(radians(lat1)) * cos(radians(lat2)) * power(sin(radians(lng2 - lng1) / 2), 2)
    )))::NUMERIC, 2);
$$;

-- ---------------------------------------------------------------------
-- Tariff applicable at a given timestamp (dynamic pricing)
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_rate_at(p_station INT, p_ts TIMESTAMP)
RETURNS NUMERIC LANGUAGE sql STABLE AS $$
    SELECT rate_per_kwh FROM tariff_slot
     WHERE station_id = p_station
       AND EXTRACT(HOUR FROM p_ts) >= start_hour
       AND EXTRACT(HOUR FROM p_ts) <  end_hour;
$$;

CREATE OR REPLACE FUNCTION fn_label_at(p_station INT, p_ts TIMESTAMP)
RETURNS VARCHAR LANGUAGE sql STABLE AS $$
    SELECT label FROM tariff_slot
     WHERE station_id = p_station
       AND EXTRACT(HOUR FROM p_ts) >= start_hour
       AND EXTRACT(HOUR FROM p_ts) <  end_hour;
$$;

-- ---------------------------------------------------------------------
-- Cost of p_kwh delivered evenly between start and end, pro-rated across
-- tariff slots in 15-minute steps
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_estimate_cost(p_station INT, p_start TIMESTAMP, p_end TIMESTAMP, p_kwh NUMERIC)
RETURNS NUMERIC LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_steps INT;
    v_cost  NUMERIC;
BEGIN
    IF p_end <= p_start THEN
        RAISE EXCEPTION 'End time must be after start time';
    END IF;
    SELECT COUNT(*) INTO v_steps
      FROM generate_series(p_start, p_end - INTERVAL '1 second', INTERVAL '15 minutes');
    SELECT SUM(p_kwh / v_steps * fn_rate_at(p_station, g)) INTO v_cost
      FROM generate_series(p_start, p_end - INTERVAL '1 second', INTERVAL '15 minutes') g;
    IF v_cost IS NULL THEN
        RAISE EXCEPTION 'No tariff defined for station % at this time', p_station;
    END IF;
    RETURN ROUND(v_cost, 2);
END $$;

-- ---------------------------------------------------------------------
-- Derived attributes
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_estimated_range(p_vehicle INT)
RETURNS NUMERIC LANGUAGE sql STABLE AS $$
    SELECT COALESCE((
        SELECT ROUND(b.battery_pct / 100 * v.rated_range_km * 0.9, 1)
          FROM battery_log b JOIN vehicle v USING (vehicle_id)
         WHERE b.vehicle_id = p_vehicle
         ORDER BY b.log_no DESC LIMIT 1), 0);
$$;

CREATE OR REPLACE FUNCTION fn_wallet_balance(p_user INT)
RETURNS NUMERIC LANGUAGE sql STABLE AS $$
    SELECT COALESCE(SUM(amount_delta), 0) FROM wallet_txn WHERE user_id = p_user;
$$;

CREATE OR REPLACE FUNCTION fn_reward_points(p_user INT)
RETURNS INT LANGUAGE sql STABLE AS $$
    SELECT COALESCE(SUM(points_delta), 0)::INT FROM wallet_txn WHERE user_id = p_user;
$$;

-- ---------------------------------------------------------------------
-- Rule-based station recommender ("AI")
--   Score = 0.40*distance + 0.25*availability + 0.20*speed + 0.15*price
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_recommend_stations(
    p_lat NUMERIC, p_lng NUMERIC, p_vehicle INT, p_battery_pct NUMERIC)
RETURNS TABLE (rank INT, station_id INT, name VARCHAR, city VARCHAR, latitude NUMERIC, longitude NUMERIC,
               distance_km NUMERIC, free_chargers INT, total_chargers INT, max_power_kw NUMERIC,
               rate_now NUMERIC, tariff_label VARCHAR, score NUMERIC, reason TEXT)
LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_conn   VARCHAR;
    v_range  NUMERIC;
BEGIN
    SELECT connector_type, ROUND(p_battery_pct / 100 * rated_range_km * 0.9, 1)
      INTO v_conn, v_range FROM vehicle WHERE vehicle_id = p_vehicle;
    IF v_conn IS NULL THEN RAISE EXCEPTION 'Vehicle not found'; END IF;

    RETURN QUERY
    WITH cand AS (
        SELECT s.station_id, s.name, s.city, s.latitude, s.longitude,
               ROUND(fn_haversine_km(p_lat, p_lng, s.latitude, s.longitude) * 1.25, 1) AS dist,
               COUNT(*) FILTER (WHERE c.status <> 'FAULTY' AND c.status <> 'OFFLINE' AND c.status <> 'MAINTENANCE')::INT AS tot,
               COUNT(*) FILTER (WHERE c.status = 'AVAILABLE')::INT AS free,
               MAX(c.power_kw) AS maxp,
               fn_rate_at(s.station_id, now()::TIMESTAMP) AS rate,
               fn_label_at(s.station_id, now()::TIMESTAMP) AS lbl
          FROM station s
          JOIN charger c ON c.station_id = s.station_id AND c.connector_type = v_conn
         WHERE s.is_verified
         GROUP BY s.station_id
    ),
    reach AS (
        SELECT * FROM cand
         WHERE tot > 0 AND rate IS NOT NULL AND dist <= v_range * 0.85   -- keep a 15% reserve
    ),
    scored AS (
        SELECT r.*,
               ROUND((0.40 * (1 - LEAST(r.dist / GREATEST(v_range * 0.85, 1), 1))
                    + 0.25 * (r.free::NUMERIC / r.tot)
                    + 0.20 * LEAST(r.maxp / 120, 1)
                    + 0.15 * (MIN(r.rate) OVER () / r.rate)) * 100, 1) AS sc
          FROM reach r
    )
    SELECT (ROW_NUMBER() OVER (ORDER BY sc DESC, dist))::INT,
           sc_.station_id, sc_.name, sc_.city, sc_.latitude, sc_.longitude, sc_.dist,
           sc_.free, sc_.tot, sc_.maxp, sc_.rate, sc_.lbl, sc_.sc,
           (sc_.dist || ' km away, ' || sc_.free || ' of ' || sc_.tot || ' compatible chargers free, up to '
            || sc_.maxp || ' kW, Rs.' || sc_.rate || '/kWh (' || lower(replace(sc_.lbl, '_', '-')) || ')')::TEXT
      FROM scored sc_
     ORDER BY sc_.sc DESC, sc_.dist;
END $$;

-- ---------------------------------------------------------------------
-- Cost comparison across reachable stations
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_compare_costs(
    p_lat NUMERIC, p_lng NUMERIC, p_vehicle INT, p_kwh NUMERIC, p_ts TIMESTAMP)
RETURNS TABLE (station_id INT, name VARCHAR, city VARCHAR, distance_km NUMERIC, rate NUMERIC,
               tariff_label VARCHAR, est_cost NUMERIC, savings NUMERIC, is_cheapest BOOLEAN)
LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_conn  VARCHAR;
    v_range NUMERIC;
BEGIN
    SELECT connector_type,
           COALESCE(NULLIF(fn_estimated_range(p_vehicle), 0), rated_range_km * 0.9)
      INTO v_conn, v_range FROM vehicle WHERE vehicle_id = p_vehicle;
    IF v_conn IS NULL THEN RAISE EXCEPTION 'Vehicle not found'; END IF;

    RETURN QUERY
    WITH c AS (
        SELECT s.station_id, s.name, s.city,
               ROUND(fn_haversine_km(p_lat, p_lng, s.latitude, s.longitude) * 1.25, 1) AS dist,
               fn_rate_at(s.station_id, p_ts) AS rate,
               fn_label_at(s.station_id, p_ts) AS lbl
          FROM station s
         WHERE s.is_verified
           AND EXISTS (SELECT 1 FROM charger ch WHERE ch.station_id = s.station_id
                          AND ch.connector_type = v_conn AND ch.status NOT IN ('FAULTY','OFFLINE'))
    ), r AS (
        SELECT c.*, ROUND(c.rate * p_kwh, 2) AS cost FROM c
         WHERE c.rate IS NOT NULL AND c.dist <= v_range
    )
    SELECT r.station_id, r.name, r.city, r.dist, r.rate, r.lbl, r.cost,
           ROUND(AVG(r.cost) OVER () - r.cost, 2),
           (r.cost = MIN(r.cost) OVER ())
      FROM r ORDER BY r.cost, r.dist;
END $$;

-- ---------------------------------------------------------------------
-- Stations inside a corridor around the straight line A -> B
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_stations_on_route(
    p_lat1 NUMERIC, p_lng1 NUMERIC, p_lat2 NUMERIC, p_lng2 NUMERIC, p_buffer_km NUMERIC)
RETURNS TABLE (station_id INT, name VARCHAR, city VARCHAR, latitude NUMERIC, longitude NUMERIC,
               progress_km NUMERIC, off_route_km NUMERIC, max_power_kw NUMERIC, free_chargers INT, total_chargers INT)
LANGUAGE sql STABLE AS $$
    WITH seg AS (
        SELECT (p_lng2 - p_lng1) * cos(radians(p_lat1)) * 111.32 AS dx,
               (p_lat2 - p_lat1) * 110.57 AS dy
    ), pts AS (
        SELECT s.*, seg.dx, seg.dy,
               (s.longitude - p_lng1) * cos(radians(p_lat1)) * 111.32 AS px,
               (s.latitude  - p_lat1) * 110.57 AS py
          FROM station s, seg WHERE s.is_verified
    ), proj AS (
        SELECT pts.*,
               GREATEST(0, LEAST(1, (px * dx + py * dy) / NULLIF(dx * dx + dy * dy, 0))) AS t
          FROM pts
    )
    SELECT p.station_id, p.name, p.city, p.latitude, p.longitude,
           ROUND((p.t * sqrt(p.dx * p.dx + p.dy * p.dy))::NUMERIC, 1),
           ROUND(sqrt(power(p.px - p.t * p.dx, 2) + power(p.py - p.t * p.dy, 2))::NUMERIC, 1),
           (SELECT MAX(c.power_kw) FROM charger c WHERE c.station_id = p.station_id),
           (SELECT COUNT(*) FROM charger c WHERE c.station_id = p.station_id AND c.status = 'AVAILABLE')::INT,
           (SELECT COUNT(*) FROM charger c WHERE c.station_id = p.station_id)::INT
      FROM proj p
     WHERE sqrt(power(p.px - p.t * p.dx, 2) + power(p.py - p.t * p.dy, 2)) <= p_buffer_km
     ORDER BY 6;
$$;

-- ---------------------------------------------------------------------
-- Demand prediction: average sessions per hour of day over the last 60 days
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_demand_by_hour(p_station INT)
RETURNS TABLE (hour_of_day INT, avg_sessions NUMERIC, demand_level VARCHAR)
LANGUAGE sql STABLE AS $$
    WITH h AS (
        SELECT g AS hr,
               COUNT(cs.session_id)::NUMERIC / 60 AS avg_s
          FROM generate_series(0, 23) g
          LEFT JOIN charger c ON c.station_id = p_station
          LEFT JOIN charging_session cs ON cs.charger_id = c.charger_id
               AND EXTRACT(HOUR FROM cs.start_time) = g
               AND cs.start_time >= now() - INTERVAL '60 days'
         GROUP BY g
    ), m AS (SELECT AVG(avg_s) FILTER (WHERE avg_s > 0) AS mean_s FROM h)
    SELECT h.hr, ROUND(h.avg_s, 2),
           (CASE WHEN h.avg_s >= 1.25 * m.mean_s THEN 'PEAK'
                 WHEN h.avg_s <= 0.60 * m.mean_s THEN 'LOW'
                 ELSE 'NORMAL' END)::VARCHAR
      FROM h, m ORDER BY h.hr;
$$;

-- ---------------------------------------------------------------------
-- Waiting time (minutes) for a user in a station queue
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_queue_position(p_station INT, p_user INT)
RETURNS INT LANGUAGE sql STABLE AS $$
    SELECT pos::INT FROM (
        SELECT user_id, ROW_NUMBER() OVER (ORDER BY joined_at) AS pos
          FROM charging_queue WHERE station_id = p_station AND status IN ('WAITING','NOTIFIED')
    ) q WHERE user_id = p_user;
$$;

CREATE OR REPLACE FUNCTION fn_queue_wait_minutes(p_station INT, p_user INT)
RETURNS INT LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_pos      INT := fn_queue_position(p_station, p_user);
    v_avg      NUMERIC;
    v_working  INT;
    v_next     NUMERIC;
BEGIN
    IF v_pos IS NULL THEN RETURN NULL; END IF;
    SELECT COALESCE(AVG(EXTRACT(EPOCH FROM (cs.end_time - cs.start_time)) / 60), 40) INTO v_avg
      FROM charging_session cs JOIN charger c USING (charger_id)
     WHERE c.station_id = p_station AND cs.status = 'COMPLETED'
       AND cs.start_time >= now() - INTERVAL '60 days';
    SELECT COUNT(*) INTO v_working FROM charger
     WHERE station_id = p_station AND status NOT IN ('FAULTY','OFFLINE','MAINTENANCE');
    IF v_working = 0 THEN RETURN NULL; END IF;
    SELECT COALESCE(MIN(GREATEST(v_avg - EXTRACT(EPOCH FROM (now() - cs.start_time)) / 60, 2)), 0) INTO v_next
      FROM charging_session cs JOIN charger c USING (charger_id)
     WHERE c.station_id = p_station AND cs.status = 'ACTIVE';
    RETURN CEIL(v_next + ((v_pos - 1)::NUMERIC / v_working) * v_avg)::INT;
END $$;

-- ---------------------------------------------------------------------
-- Predictive maintenance risk (0-100) for every charger
--   score = sessions since last service + 15 per fault in 90 days
--           + 0.15 per day since last service      (capped at 100)
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_maintenance_risk()
RETURNS TABLE (charger_id INT, charger_code VARCHAR, station_id INT, station_name VARCHAR,
               sessions_since INT, faults_90d INT, days_since_service INT, risk_score INT, risk_level VARCHAR)
LANGUAGE sql STABLE AS $$
    WITH base AS (
        SELECT c.charger_id, c.charger_code, c.station_id, s.name AS station_name,
               COALESCE(c.last_maintenance_on, c.installed_on) AS last_service,
               (SELECT COUNT(*) FROM charging_session cs
                 WHERE cs.charger_id = c.charger_id
                   AND cs.start_time::DATE >= COALESCE(c.last_maintenance_on, c.installed_on))::INT AS sess,
               (SELECT COUNT(*) FROM maintenance_record m
                 WHERE m.charger_id = c.charger_id AND m.kind = 'FAULT'
                   AND m.reported_at >= now() - INTERVAL '90 days')::INT AS flt
          FROM charger c JOIN station s USING (station_id)
    )
    SELECT b.charger_id, b.charger_code, b.station_id, b.station_name, b.sess, b.flt,
           (CURRENT_DATE - b.last_service)::INT,
           LEAST(100, ROUND(b.sess + b.flt * 15 + (CURRENT_DATE - b.last_service) * 0.15))::INT AS score,
           (CASE WHEN LEAST(100, b.sess + b.flt * 15 + (CURRENT_DATE - b.last_service) * 0.15) >= 70 THEN 'HIGH'
                 WHEN LEAST(100, b.sess + b.flt * 15 + (CURRENT_DATE - b.last_service) * 0.15) >= 40 THEN 'MEDIUM'
                 ELSE 'LOW' END)::VARCHAR
      FROM base b ORDER BY score DESC;
$$;

-- ---------------------------------------------------------------------
-- Rule-based battery care tips from a vehicle's battery log
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_battery_tips(p_vehicle INT)
RETURNS TABLE (severity VARCHAR, tip TEXT) LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_last   NUMERIC;
    v_soh    NUMERIC;
    v_high   INT;
    v_low    INT;
BEGIN
    SELECT battery_pct INTO v_last FROM battery_log WHERE vehicle_id = p_vehicle ORDER BY log_no DESC LIMIT 1;
    SELECT soh_pct INTO v_soh FROM battery_log WHERE vehicle_id = p_vehicle AND soh_pct IS NOT NULL ORDER BY log_no DESC LIMIT 1;
    SELECT COUNT(*) FILTER (WHERE battery_pct >= 95), COUNT(*) FILTER (WHERE battery_pct <= 10)
      INTO v_high, v_low FROM (SELECT battery_pct FROM battery_log WHERE vehicle_id = p_vehicle
                                ORDER BY log_no DESC LIMIT 10) t;
    IF v_last IS NULL THEN
        RETURN QUERY SELECT 'INFO'::VARCHAR, 'No battery readings yet. Log your battery percentage to get tips.'::TEXT;
        RETURN;
    END IF;
    IF v_last < 20 THEN
        RETURN QUERY SELECT 'WARN'::VARCHAR, 'Battery is below 20%. Plan a charging stop soon.'::TEXT;
    END IF;
    IF v_high >= 3 THEN
        RETURN QUERY SELECT 'WARN'::VARCHAR, 'You often charge above 95%. Limit daily charging to 80-90% to slow battery ageing.'::TEXT;
    END IF;
    IF v_low >= 2 THEN
        RETURN QUERY SELECT 'WARN'::VARCHAR, 'Battery dropped to 10% or less several times. Avoid deep discharge.'::TEXT;
    END IF;
    IF v_soh IS NOT NULL AND v_soh < 80 THEN
        RETURN QUERY SELECT 'WARN'::VARCHAR, ('Battery state of health is ' || v_soh || '%. Get a battery check at a service centre.')::TEXT;
    END IF;
    IF v_last >= 20 AND v_high < 3 AND v_low < 2 AND (v_soh IS NULL OR v_soh >= 80) THEN
        RETURN QUERY SELECT 'OK'::VARCHAR, 'Charging habits look healthy. Keep the battery between 20% and 80% for daily use.'::TEXT;
    END IF;
END $$;
