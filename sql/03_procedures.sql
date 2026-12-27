-- =====================================================================
-- EV SmartCharge  |  03_procedures.sql
-- Stored procedures: every INSERT / UPDATE / DELETE issued by the GUI
-- goes through one of these. Each validates input and RAISEs a clear
-- message that Flask shows to the user. Ownership is re-checked here
-- (defence in depth on top of Flask's role decorators).
-- INOUT parameters return generated IDs: CALL sp_x(..., NULL)
-- =====================================================================

-- ---------------------------------------------------------------------
-- Private helpers
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_role(p_user INT) RETURNS VARCHAR
LANGUAGE sql STABLE AS $$ SELECT role FROM app_user WHERE user_id = p_user AND is_active; $$;

CREATE OR REPLACE FUNCTION fn_can_manage_station(p_actor INT, p_station INT) RETURNS BOOLEAN
LANGUAGE sql STABLE AS $$
    SELECT COALESCE(
        fn_role(p_actor) = 'ADMIN'
        OR EXISTS (SELECT 1 FROM station WHERE station_id = p_station AND operator_id = p_actor
                      AND fn_role(p_actor) = 'OPERATOR'), FALSE);
$$;

CREATE OR REPLACE FUNCTION fn_setting(p_key VARCHAR, p_default NUMERIC) RETURNS NUMERIC
LANGUAGE sql STABLE AS $$
    SELECT COALESCE((SELECT setting_value::NUMERIC FROM app_setting WHERE setting_key = p_key), p_default);
$$;

-- =====================================================================
-- USER
-- =====================================================================
CREATE OR REPLACE PROCEDURE sp_register_user(
    p_name VARCHAR, p_email VARCHAR, p_phone VARCHAR, p_hash VARCHAR, p_role VARCHAR,
    INOUT p_user_id INT)
LANGUAGE plpgsql AS $$
BEGIN
    IF length(trim(p_name)) < 2 THEN RAISE EXCEPTION 'Please enter your full name'; END IF;
    IF p_role NOT IN ('USER','OPERATOR') THEN
        RAISE EXCEPTION 'Only EV User or Station Operator accounts can be self-registered';
    END IF;
    INSERT INTO app_user(full_name, email, phone, password_hash, role)
    VALUES (trim(p_name), lower(trim(p_email)), trim(p_phone), p_hash, p_role)
    RETURNING user_id INTO p_user_id;
    INSERT INTO notification(user_id, kind, message)
    VALUES (p_user_id, 'INFO', 'Welcome to EV SmartCharge, ' || trim(p_name) || '!');
EXCEPTION
    WHEN unique_violation THEN
        RAISE EXCEPTION 'That email or phone number is already registered';
    WHEN check_violation THEN
        RAISE EXCEPTION 'Invalid email or phone number format';
END $$;

CREATE OR REPLACE PROCEDURE sp_update_profile(
    p_user INT, p_name VARCHAR, p_phone VARCHAR, p_hash VARCHAR DEFAULT NULL)
LANGUAGE plpgsql AS $$
BEGIN
    IF length(trim(p_name)) < 2 THEN RAISE EXCEPTION 'Please enter your full name'; END IF;
    UPDATE app_user SET full_name = trim(p_name), phone = trim(p_phone) WHERE user_id = p_user;
    IF NOT FOUND THEN RAISE EXCEPTION 'User not found'; END IF;
    IF p_hash IS NOT NULL THEN
        UPDATE app_user SET password_hash = p_hash WHERE user_id = p_user;
    END IF;
EXCEPTION
    WHEN unique_violation THEN RAISE EXCEPTION 'That phone number is already registered';
    WHEN check_violation THEN RAISE EXCEPTION 'Invalid phone number format';
END $$;

CREATE OR REPLACE PROCEDURE sp_set_user_active(p_actor INT, p_user INT, p_active BOOLEAN)
LANGUAGE plpgsql AS $$
BEGIN
    IF fn_role(p_actor) <> 'ADMIN' THEN RAISE EXCEPTION 'Only administrators can change account status'; END IF;
    IF p_actor = p_user THEN RAISE EXCEPTION 'You cannot deactivate your own account'; END IF;
    UPDATE app_user SET is_active = p_active WHERE user_id = p_user;
    IF NOT FOUND THEN RAISE EXCEPTION 'User not found'; END IF;
END $$;

-- =====================================================================
-- VEHICLE & BATTERY
-- =====================================================================
CREATE OR REPLACE PROCEDURE sp_add_vehicle(
    p_owner INT, p_reg VARCHAR, p_make VARCHAR, p_model VARCHAR, p_year INT,
    p_capacity NUMERIC, p_range INT, p_connector VARCHAR, INOUT p_vehicle_id INT)
LANGUAGE plpgsql AS $$
BEGIN
    IF fn_role(p_owner) <> 'USER' THEN RAISE EXCEPTION 'Only EV user accounts can register vehicles'; END IF;
    INSERT INTO vehicle(owner_id, reg_no, make, model, year, battery_capacity_kwh, rated_range_km, connector_type)
    VALUES (p_owner, upper(replace(trim(p_reg), ' ', '')), trim(p_make), trim(p_model), p_year, p_capacity, p_range, p_connector)
    RETURNING vehicle_id INTO p_vehicle_id;
EXCEPTION
    WHEN unique_violation THEN RAISE EXCEPTION 'A vehicle with registration % already exists', upper(trim(p_reg));
    WHEN check_violation THEN RAISE EXCEPTION 'Invalid vehicle details (check year, battery capacity, range, connector)';
END $$;

CREATE OR REPLACE PROCEDURE sp_update_vehicle(
    p_actor INT, p_vehicle INT, p_make VARCHAR, p_model VARCHAR, p_year INT,
    p_capacity NUMERIC, p_range INT, p_connector VARCHAR)
LANGUAGE plpgsql AS $$
BEGIN
    UPDATE vehicle SET make = trim(p_make), model = trim(p_model), year = p_year,
           battery_capacity_kwh = p_capacity, rated_range_km = p_range, connector_type = p_connector
     WHERE vehicle_id = p_vehicle AND owner_id = p_actor;
    IF NOT FOUND THEN RAISE EXCEPTION 'Vehicle not found'; END IF;
EXCEPTION
    WHEN check_violation THEN RAISE EXCEPTION 'Invalid vehicle details (check year, battery capacity, range, connector)';
END $$;

CREATE OR REPLACE PROCEDURE sp_delete_vehicle(p_actor INT, p_vehicle INT)
LANGUAGE plpgsql AS $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM vehicle WHERE vehicle_id = p_vehicle AND owner_id = p_actor) THEN
        RAISE EXCEPTION 'Vehicle not found';
    END IF;
    IF EXISTS (SELECT 1 FROM reservation WHERE vehicle_id = p_vehicle AND status IN ('BOOKED','ACTIVE')) THEN
        RAISE EXCEPTION 'Cancel the vehicle''s active reservations before deleting it';
    END IF;
    IF EXISTS (SELECT 1 FROM charging_session WHERE vehicle_id = p_vehicle)
       OR EXISTS (SELECT 1 FROM reservation WHERE vehicle_id = p_vehicle) THEN
        RAISE EXCEPTION 'This vehicle has booking or charging history and cannot be deleted';
    END IF;
    DELETE FROM vehicle WHERE vehicle_id = p_vehicle;      -- battery_log rows cascade
END $$;

CREATE OR REPLACE PROCEDURE sp_log_battery(
    p_actor INT, p_vehicle INT, p_pct NUMERIC, p_odometer INT, p_soh NUMERIC,
    INOUT p_log_no INT, p_source VARCHAR DEFAULT 'MANUAL')
LANGUAGE plpgsql AS $$
BEGIN
    PERFORM 1 FROM vehicle WHERE vehicle_id = p_vehicle AND owner_id = p_actor FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Vehicle not found'; END IF;
    SELECT COALESCE(MAX(log_no), 0) + 1 INTO p_log_no FROM battery_log WHERE vehicle_id = p_vehicle;
    INSERT INTO battery_log(vehicle_id, log_no, battery_pct, odometer_km, soh_pct, source)
    VALUES (p_vehicle, p_log_no, p_pct, p_odometer, p_soh, p_source);
EXCEPTION
    WHEN check_violation THEN RAISE EXCEPTION 'Battery percentage must be between 0 and 100';
END $$;

-- =====================================================================
-- STATION / CHARGER / TARIFF / AMENITY   (operator ownership enforced)
-- =====================================================================
CREATE OR REPLACE PROCEDURE sp_add_station(
    p_actor INT, p_name VARCHAR, p_address VARCHAR, p_city VARCHAR, p_lat NUMERIC, p_lng NUMERIC,
    p_open TIME, p_close TIME, INOUT p_station_id INT)
LANGUAGE plpgsql AS $$
BEGIN
    IF fn_role(p_actor) <> 'OPERATOR' THEN RAISE EXCEPTION 'Only station operators can add stations'; END IF;
    INSERT INTO station(operator_id, name, address, city, latitude, longitude, open_time, close_time)
    VALUES (p_actor, trim(p_name), trim(p_address), trim(p_city), p_lat, p_lng, p_open, p_close)
    RETURNING station_id INTO p_station_id;
    -- default tariff so the station is bookable once verified; operator can edit
    INSERT INTO tariff_slot(station_id, slot_no, start_hour, end_hour, rate_per_kwh, label) VALUES
        (p_station_id, 1,  0,  6,  8.00, 'OFF_PEAK'),
        (p_station_id, 2,  6, 18, 12.00, 'NORMAL'),
        (p_station_id, 3, 18, 22, 18.00, 'PEAK'),
        (p_station_id, 4, 22, 24,  8.00, 'OFF_PEAK');
    INSERT INTO notification(user_id, kind, message)
    SELECT user_id, 'INFO', 'New station "' || trim(p_name) || '" in ' || trim(p_city) || ' awaits verification'
      FROM app_user WHERE role = 'ADMIN' AND is_active;
EXCEPTION
    WHEN unique_violation THEN RAISE EXCEPTION 'A station named "%" already exists in %', trim(p_name), trim(p_city);
    WHEN check_violation THEN RAISE EXCEPTION 'Invalid coordinates';
END $$;

CREATE OR REPLACE PROCEDURE sp_update_station(
    p_actor INT, p_station INT, p_name VARCHAR, p_address VARCHAR, p_city VARCHAR,
    p_lat NUMERIC, p_lng NUMERIC, p_open TIME, p_close TIME)
LANGUAGE plpgsql AS $$
BEGIN
    IF NOT fn_can_manage_station(p_actor, p_station) THEN
        RAISE EXCEPTION 'You are not authorised to manage this station';
    END IF;
    UPDATE station SET name = trim(p_name), address = trim(p_address), city = trim(p_city),
           latitude = p_lat, longitude = p_lng, open_time = p_open, close_time = p_close
     WHERE station_id = p_station;
EXCEPTION
    WHEN unique_violation THEN RAISE EXCEPTION 'A station with that name already exists in %', trim(p_city);
    WHEN check_violation THEN RAISE EXCEPTION 'Invalid coordinates';
END $$;

CREATE OR REPLACE PROCEDURE sp_delete_station(p_actor INT, p_station INT)
LANGUAGE plpgsql AS $$
BEGIN
    IF NOT fn_can_manage_station(p_actor, p_station) THEN
        RAISE EXCEPTION 'You are not authorised to manage this station';
    END IF;
    IF EXISTS (SELECT 1 FROM charger c
                WHERE c.station_id = p_station
                  AND (EXISTS (SELECT 1 FROM charging_session s WHERE s.charger_id = c.charger_id)
                    OR EXISTS (SELECT 1 FROM reservation r WHERE r.charger_id = c.charger_id))) THEN
        RAISE EXCEPTION 'Station has booking or charging history. Take its chargers offline instead of deleting';
    END IF;
    DELETE FROM station WHERE station_id = p_station;      -- chargers, tariffs, amenities, queue cascade
END $$;

CREATE OR REPLACE PROCEDURE sp_verify_station(p_actor INT, p_station INT, p_verified BOOLEAN)
LANGUAGE plpgsql AS $$
DECLARE v_op INT; v_name VARCHAR;
BEGIN
    IF fn_role(p_actor) <> 'ADMIN' THEN RAISE EXCEPTION 'Only administrators can verify stations'; END IF;
    UPDATE station SET is_verified = p_verified WHERE station_id = p_station
    RETURNING operator_id, name INTO v_op, v_name;
    IF NOT FOUND THEN RAISE EXCEPTION 'Station not found'; END IF;
    INSERT INTO notification(user_id, kind, message)
    VALUES (v_op, 'INFO', 'Your station "' || v_name || '" was ' ||
            CASE WHEN p_verified THEN 'verified and is now live' ELSE 'un-verified by an administrator' END);
END $$;

CREATE OR REPLACE PROCEDURE sp_add_charger(
    p_actor INT, p_station INT, p_code VARCHAR, p_connector VARCHAR, p_current VARCHAR,
    p_power NUMERIC, INOUT p_charger_id INT)
LANGUAGE plpgsql AS $$
BEGIN
    IF NOT fn_can_manage_station(p_actor, p_station) THEN
        RAISE EXCEPTION 'You are not authorised to manage this station';
    END IF;
    IF p_current = 'AC' AND p_connector IN ('CCS2','CHADEMO','GBT') AND p_power > 22 THEN
        RAISE EXCEPTION 'AC chargers cannot exceed 22 kW';
    END IF;
    INSERT INTO charger(station_id, charger_code, connector_type, current_type, power_kw)
    VALUES (p_station, upper(trim(p_code)), p_connector, p_current, p_power)
    RETURNING charger_id INTO p_charger_id;
EXCEPTION
    WHEN unique_violation THEN RAISE EXCEPTION 'Charger code % already exists', upper(trim(p_code));
    WHEN check_violation THEN RAISE EXCEPTION 'Invalid charger details (connector, current type or power)';
END $$;

CREATE OR REPLACE PROCEDURE sp_update_charger(
    p_actor INT, p_charger INT, p_connector VARCHAR, p_power NUMERIC, p_status VARCHAR)
LANGUAGE plpgsql AS $$
DECLARE v_station INT; v_cur VARCHAR;
BEGIN
    SELECT station_id, status INTO v_station, v_cur FROM charger WHERE charger_id = p_charger FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Charger not found'; END IF;
    IF NOT fn_can_manage_station(p_actor, v_station) THEN
        RAISE EXCEPTION 'You are not authorised to manage this station';
    END IF;
    IF p_status NOT IN ('AVAILABLE','OFFLINE','MAINTENANCE') THEN
        RAISE EXCEPTION 'Status can only be set to AVAILABLE, OFFLINE or MAINTENANCE manually';
    END IF;
    IF v_cur = 'OCCUPIED' AND p_status <> 'AVAILABLE' THEN
        RAISE EXCEPTION 'Charger is in use right now; wait for the session to end';
    END IF;
    IF v_cur = 'FAULTY' AND p_status = 'AVAILABLE' THEN
        RAISE EXCEPTION 'Faulty charger must be cleared by completing its maintenance record';
    END IF;
    IF v_cur = 'OCCUPIED' THEN p_status := 'OCCUPIED'; END IF;   -- ends via session only
    UPDATE charger SET connector_type = p_connector, power_kw = p_power, status = p_status
     WHERE charger_id = p_charger;
EXCEPTION
    WHEN check_violation THEN RAISE EXCEPTION 'Invalid charger details';
END $$;

CREATE OR REPLACE PROCEDURE sp_delete_charger(p_actor INT, p_charger INT)
LANGUAGE plpgsql AS $$
DECLARE v_station INT;
BEGIN
    SELECT station_id INTO v_station FROM charger WHERE charger_id = p_charger;
    IF NOT FOUND THEN RAISE EXCEPTION 'Charger not found'; END IF;
    IF NOT fn_can_manage_station(p_actor, v_station) THEN
        RAISE EXCEPTION 'You are not authorised to manage this station';
    END IF;
    IF EXISTS (SELECT 1 FROM charging_session WHERE charger_id = p_charger)
       OR EXISTS (SELECT 1 FROM reservation WHERE charger_id = p_charger) THEN
        RAISE EXCEPTION 'Charger has booking or charging history. Set it OFFLINE instead of deleting';
    END IF;
    DELETE FROM charger WHERE charger_id = p_charger;
END $$;

CREATE OR REPLACE PROCEDURE sp_set_tariff_slot(
    p_actor INT, p_station INT, p_slot INT, p_start INT, p_end INT, p_rate NUMERIC, p_label VARCHAR)
LANGUAGE plpgsql AS $$
BEGIN
    IF NOT fn_can_manage_station(p_actor, p_station) THEN
        RAISE EXCEPTION 'You are not authorised to manage this station';
    END IF;
    INSERT INTO tariff_slot(station_id, slot_no, start_hour, end_hour, rate_per_kwh, label)
    VALUES (p_station, p_slot, p_start, p_end, p_rate, p_label)
    ON CONFLICT (station_id, slot_no)
    DO UPDATE SET start_hour = EXCLUDED.start_hour, end_hour = EXCLUDED.end_hour,
                  rate_per_kwh = EXCLUDED.rate_per_kwh, label = EXCLUDED.label;
EXCEPTION
    WHEN check_violation THEN RAISE EXCEPTION 'Invalid tariff: hours must be 0-24 with start before end, rate above 0';
END $$;

CREATE OR REPLACE PROCEDURE sp_delete_tariff_slot(p_actor INT, p_station INT, p_slot INT)
LANGUAGE plpgsql AS $$
BEGIN
    IF NOT fn_can_manage_station(p_actor, p_station) THEN
        RAISE EXCEPTION 'You are not authorised to manage this station';
    END IF;
    DELETE FROM tariff_slot WHERE station_id = p_station AND slot_no = p_slot;
    IF NOT FOUND THEN RAISE EXCEPTION 'Tariff slot not found'; END IF;
END $$;

CREATE OR REPLACE PROCEDURE sp_add_amenity(
    p_actor INT, p_station INT, p_name VARCHAR, p_type VARCHAR, p_distance INT,
    p_lat NUMERIC DEFAULT NULL, p_lng NUMERIC DEFAULT NULL)
LANGUAGE plpgsql AS $$
BEGIN
    IF NOT fn_can_manage_station(p_actor, p_station) THEN
        RAISE EXCEPTION 'You are not authorised to manage this station';
    END IF;
    INSERT INTO station_amenity(station_id, amenity_name, amenity_type, distance_m, latitude, longitude)
    VALUES (p_station, trim(p_name), p_type, p_distance, p_lat, p_lng);
EXCEPTION
    WHEN unique_violation THEN RAISE EXCEPTION 'This station already lists "%"', trim(p_name);
    WHEN check_violation THEN RAISE EXCEPTION 'Invalid amenity type or distance';
END $$;

CREATE OR REPLACE PROCEDURE sp_delete_amenity(p_actor INT, p_station INT, p_name VARCHAR)
LANGUAGE plpgsql AS $$
BEGIN
    IF NOT fn_can_manage_station(p_actor, p_station) THEN
        RAISE EXCEPTION 'You are not authorised to manage this station';
    END IF;
    DELETE FROM station_amenity WHERE station_id = p_station AND amenity_name = p_name;
    IF NOT FOUND THEN RAISE EXCEPTION 'Amenity not found'; END IF;
END $$;

-- =====================================================================
-- RESERVATION
-- =====================================================================
CREATE OR REPLACE PROCEDURE sp_make_reservation(
    p_user INT, p_vehicle INT, p_charger INT, p_start TIMESTAMP, p_end TIMESTAMP,
    p_target INT, INOUT p_res_id INT)
LANGUAGE plpgsql AS $$
DECLARE
    v_conn_v    VARCHAR; v_cap NUMERIC;
    v_conn_c    VARCHAR; v_station INT; v_power NUMERIC;
    v_cur_pct   NUMERIC; v_kwh NUMERIC; v_cost NUMERIC; v_hours NUMERIC;
    v_sname     VARCHAR;
BEGIN
    IF fn_role(p_user) <> 'USER' THEN RAISE EXCEPTION 'Only EV user accounts can book chargers'; END IF;
    SELECT connector_type, battery_capacity_kwh INTO v_conn_v, v_cap
      FROM vehicle WHERE vehicle_id = p_vehicle AND owner_id = p_user;
    IF NOT FOUND THEN RAISE EXCEPTION 'Vehicle not found'; END IF;

    -- serialise concurrent bookings on this charger
    SELECT c.connector_type, c.station_id, c.power_kw, s.name INTO v_conn_c, v_station, v_power, v_sname
      FROM charger c JOIN station s USING (station_id)
     WHERE c.charger_id = p_charger AND s.is_verified
       FOR UPDATE OF c;
    IF NOT FOUND THEN RAISE EXCEPTION 'Charger not found or station not verified'; END IF;
    IF v_conn_c <> v_conn_v THEN
        RAISE EXCEPTION 'Connector mismatch: your vehicle uses %, this charger has %', v_conn_v, v_conn_c;
    END IF;
    IF p_target < 1 OR p_target > 100 THEN RAISE EXCEPTION 'Target charge must be between 1 and 100%%'; END IF;

    SELECT battery_pct INTO v_cur_pct FROM battery_log WHERE vehicle_id = p_vehicle ORDER BY log_no DESC LIMIT 1;
    v_cur_pct := COALESCE(v_cur_pct, 20);
    v_hours := EXTRACT(EPOCH FROM (p_end - p_start)) / 3600;
    IF v_hours <= 0 THEN RAISE EXCEPTION 'End time must be after start time'; END IF;
    v_kwh := LEAST(GREATEST(p_target - v_cur_pct, 5) / 100 * v_cap, v_power * v_hours * 0.9);
    v_cost := fn_estimate_cost(v_station, p_start, p_end, v_kwh);

    INSERT INTO reservation(user_id, vehicle_id, charger_id, start_time, end_time, target_pct, est_cost)
    VALUES (p_user, p_vehicle, p_charger, p_start, p_end, p_target, v_cost)
    RETURNING reservation_id INTO p_res_id;                -- trg_reservation_guard validates

    INSERT INTO notification(user_id, kind, message)
    VALUES (p_user, 'BOOKING', 'Booking #' || p_res_id || ' confirmed at ' || v_sname || ' on ' ||
            to_char(p_start, 'DD Mon HH24:MI') || '. Estimated cost Rs.' || v_cost);
EXCEPTION
    WHEN check_violation THEN RAISE EXCEPTION 'Invalid booking window (maximum 4 hours, end after start)';
END $$;

CREATE OR REPLACE PROCEDURE sp_cancel_reservation(p_actor INT, p_res INT)
LANGUAGE plpgsql AS $$
DECLARE v_user INT; v_status VARCHAR; v_station INT;
BEGIN
    SELECT r.user_id, r.status, c.station_id INTO v_user, v_status, v_station
      FROM reservation r JOIN charger c USING (charger_id) WHERE r.reservation_id = p_res FOR UPDATE OF r;
    IF NOT FOUND THEN RAISE EXCEPTION 'Reservation not found'; END IF;
    IF v_user <> p_actor AND NOT fn_can_manage_station(p_actor, v_station) THEN
        RAISE EXCEPTION 'You are not allowed to cancel this reservation';
    END IF;
    IF v_status <> 'BOOKED' THEN RAISE EXCEPTION 'Only BOOKED reservations can be cancelled (current: %)', v_status; END IF;
    UPDATE reservation SET status = 'CANCELLED' WHERE reservation_id = p_res;
    IF v_user <> p_actor THEN
        INSERT INTO notification(user_id, kind, message)
        VALUES (v_user, 'BOOKING', 'Your booking #' || p_res || ' was cancelled by the station');
    END IF;
END $$;

CREATE OR REPLACE PROCEDURE sp_mark_no_show(p_actor INT, p_res INT)
LANGUAGE plpgsql AS $$
DECLARE v_user INT; v_status VARCHAR; v_start TIMESTAMP; v_station INT;
BEGIN
    SELECT r.user_id, r.status, r.start_time, c.station_id INTO v_user, v_status, v_start, v_station
      FROM reservation r JOIN charger c USING (charger_id) WHERE r.reservation_id = p_res FOR UPDATE OF r;
    IF NOT FOUND THEN RAISE EXCEPTION 'Reservation not found'; END IF;
    IF NOT fn_can_manage_station(p_actor, v_station) THEN
        RAISE EXCEPTION 'You are not authorised to manage this station';
    END IF;
    IF v_status <> 'BOOKED' THEN RAISE EXCEPTION 'Only BOOKED reservations can be marked no-show'; END IF;
    IF now()::TIMESTAMP < v_start + INTERVAL '15 minutes' THEN
        RAISE EXCEPTION 'A reservation can be marked no-show only 15 minutes after its start time';
    END IF;
    UPDATE reservation SET status = 'NO_SHOW' WHERE reservation_id = p_res;
    INSERT INTO notification(user_id, kind, message)
    VALUES (v_user, 'BOOKING', 'Booking #' || p_res || ' was marked as no-show');
END $$;

-- =====================================================================
-- VIRTUAL QUEUE
-- =====================================================================
CREATE OR REPLACE PROCEDURE sp_join_queue(p_user INT, p_station INT, p_vehicle INT, INOUT p_queue_id INT)
LANGUAGE plpgsql AS $$
DECLARE v_conn VARCHAR;
BEGIN
    IF fn_role(p_user) <> 'USER' THEN RAISE EXCEPTION 'Only EV user accounts can join queues'; END IF;
    SELECT connector_type INTO v_conn FROM vehicle WHERE vehicle_id = p_vehicle AND owner_id = p_user;
    IF NOT FOUND THEN RAISE EXCEPTION 'Vehicle not found'; END IF;
    IF NOT EXISTS (SELECT 1 FROM station WHERE station_id = p_station AND is_verified) THEN
        RAISE EXCEPTION 'Station not found';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM charger WHERE station_id = p_station AND connector_type = v_conn
                      AND status NOT IN ('FAULTY','OFFLINE','MAINTENANCE')) THEN
        RAISE EXCEPTION 'This station has no working charger for your connector (%)', v_conn;
    END IF;
    IF EXISTS (SELECT 1 FROM charger WHERE station_id = p_station AND connector_type = v_conn AND status = 'AVAILABLE') THEN
        RAISE EXCEPTION 'A compatible charger is free right now. Book or scan it directly';
    END IF;
    INSERT INTO charging_queue(station_id, user_id, vehicle_id) VALUES (p_station, p_user, p_vehicle)
    RETURNING queue_id INTO p_queue_id;
EXCEPTION
    WHEN unique_violation THEN RAISE EXCEPTION 'You are already in the queue at this station';
END $$;

CREATE OR REPLACE PROCEDURE sp_leave_queue(p_actor INT, p_queue INT)
LANGUAGE plpgsql AS $$
BEGIN
    UPDATE charging_queue SET status = 'LEFT', updated_at = now()
     WHERE queue_id = p_queue AND user_id = p_actor AND status IN ('WAITING','NOTIFIED');
    IF NOT FOUND THEN RAISE EXCEPTION 'Queue entry not found'; END IF;
END $$;

-- =====================================================================
-- CHARGING SESSION (QR scan -> start -> end)
-- =====================================================================
CREATE OR REPLACE PROCEDURE sp_start_session(
    p_user INT, p_qr UUID, p_vehicle INT, p_start_pct NUMERIC, p_target INT, INOUT p_session_id INT)
LANGUAGE plpgsql AS $$
DECLARE
    v_conn_v  VARCHAR;
    v_cid INT; v_station INT; v_conn_c VARCHAR; v_status VARCHAR; v_rate NUMERIC;
    v_res INT; v_other_start TIMESTAMP;
BEGIN
    IF fn_role(p_user) <> 'USER' THEN RAISE EXCEPTION 'Only EV user accounts can start charging'; END IF;
    SELECT connector_type INTO v_conn_v FROM vehicle WHERE vehicle_id = p_vehicle AND owner_id = p_user;
    IF NOT FOUND THEN RAISE EXCEPTION 'Vehicle not found'; END IF;
    IF p_target <= p_start_pct THEN RAISE EXCEPTION 'Target charge must be higher than the current charge'; END IF;
    IF EXISTS (SELECT 1 FROM charging_session WHERE user_id = p_user AND status = 'ACTIVE') THEN
        RAISE EXCEPTION 'You already have an active charging session';
    END IF;

    SELECT c.charger_id, c.station_id, c.connector_type, c.status INTO v_cid, v_station, v_conn_c, v_status
      FROM charger c JOIN station s USING (station_id)
     WHERE c.qr_token = p_qr AND s.is_verified FOR UPDATE OF c;
    IF NOT FOUND THEN RAISE EXCEPTION 'Invalid QR code - no such charger'; END IF;
    IF v_status <> 'AVAILABLE' THEN
        RAISE EXCEPTION 'Charger is not available right now (status: %)', v_status;
    END IF;
    IF v_conn_c <> v_conn_v THEN
        RAISE EXCEPTION 'Connector mismatch: your vehicle uses %, this charger has %', v_conn_v, v_conn_c;
    END IF;

    -- someone else's reservation about to begin?
    SELECT MIN(start_time) INTO v_other_start FROM reservation
     WHERE charger_id = v_cid AND status = 'BOOKED' AND user_id <> p_user
       AND start_time <= now() + INTERVAL '30 minutes' AND end_time > now();
    IF v_other_start IS NOT NULL THEN
        RAISE EXCEPTION 'Charger is reserved by another user from %', to_char(v_other_start, 'HH24:MI');
    END IF;

    -- link the user's own booking, if any
    SELECT reservation_id INTO v_res FROM reservation
     WHERE charger_id = v_cid AND user_id = p_user AND status = 'BOOKED'
       AND start_time <= now() + INTERVAL '15 minutes' AND end_time > now()
     ORDER BY start_time LIMIT 1;

    v_rate := fn_rate_at(v_station, now()::TIMESTAMP);
    IF v_rate IS NULL THEN RAISE EXCEPTION 'No tariff defined for this station right now'; END IF;

    INSERT INTO charging_session(reservation_id, user_id, vehicle_id, charger_id, start_pct, target_pct, rate_applied)
    VALUES (v_res, p_user, p_vehicle, v_cid, p_start_pct, p_target, v_rate)
    RETURNING session_id INTO p_session_id;                -- trg_session_charger_status flips the charger

    UPDATE charging_queue SET status = 'SERVED', updated_at = now()
     WHERE user_id = p_user AND station_id = v_station AND status IN ('WAITING','NOTIFIED');
EXCEPTION
    WHEN unique_violation THEN RAISE EXCEPTION 'Charger was just taken by someone else';
END $$;

CREATE OR REPLACE PROCEDURE sp_end_session(
    p_actor INT, p_session INT, p_end_pct NUMERIC, p_sim_minutes INT DEFAULT NULL,
    p_abort BOOLEAN DEFAULT FALSE, INOUT p_payment_id INT DEFAULT NULL)
LANGUAGE plpgsql AS $$
DECLARE
    s RECORD; v_cap NUMERIC; v_kwh NUMERIC; v_amount NUMERIC; v_station INT; v_end TIMESTAMP; v_odo INT;
BEGIN
    SELECT cs.*, c.station_id AS st INTO s FROM charging_session cs JOIN charger c USING (charger_id)
     WHERE cs.session_id = p_session FOR UPDATE OF cs;
    IF NOT FOUND THEN RAISE EXCEPTION 'Session not found'; END IF;
    v_station := s.st;
    IF s.user_id <> p_actor AND NOT fn_can_manage_station(p_actor, v_station) THEN
        RAISE EXCEPTION 'You are not allowed to stop this session';
    END IF;
    IF s.status <> 'ACTIVE' THEN RAISE EXCEPTION 'Session is already finished'; END IF;
    IF p_end_pct < s.start_pct OR p_end_pct > 100 THEN
        RAISE EXCEPTION 'End charge must be between the start charge and 100%%';
    END IF;

    SELECT battery_capacity_kwh INTO v_cap FROM vehicle WHERE vehicle_id = s.vehicle_id;
    v_kwh := ROUND((p_end_pct - s.start_pct) / 100 * v_cap, 2);
    v_amount := ROUND(v_kwh * s.rate_applied, 2);
    v_end := now()::TIMESTAMP;

    UPDATE charging_session
       SET end_time   = v_end,
           start_time = CASE WHEN p_sim_minutes IS NOT NULL
                             THEN v_end - (p_sim_minutes * INTERVAL '1 minute') ELSE start_time END,
           end_pct    = p_end_pct, energy_kwh = v_kwh, amount = v_amount,
           status     = CASE WHEN p_abort AND v_kwh = 0 THEN 'ABORTED' ELSE 'COMPLETED' END
     WHERE session_id = p_session;                          -- trg_session_charger_status frees the charger

    SELECT odometer_km INTO v_odo FROM battery_log WHERE vehicle_id = s.vehicle_id ORDER BY log_no DESC LIMIT 1;
    INSERT INTO battery_log(vehicle_id, log_no, battery_pct, odometer_km, source)
    SELECT s.vehicle_id, COALESCE(MAX(log_no), 0) + 1, p_end_pct, v_odo, 'SESSION'
      FROM battery_log WHERE vehicle_id = s.vehicle_id;

    IF v_amount > 0 THEN
        INSERT INTO payment(session_id, amount, paid_amount) VALUES (p_session, v_amount, v_amount)
        RETURNING payment_id INTO p_payment_id;
        INSERT INTO notification(user_id, kind, message)
        VALUES (s.user_id, 'PAYMENT', 'Charging complete: ' || v_kwh || ' kWh. Please pay Rs.' || v_amount);
    END IF;
END $$;

-- =====================================================================
-- PAYMENT / WALLET / REWARDS
-- =====================================================================
CREATE OR REPLACE PROCEDURE sp_pay_session(
    p_user INT, p_session INT, p_method VARCHAR, p_points INT, INOUT p_payment_id INT)
LANGUAGE plpgsql AS $$
DECLARE
    v_pay RECORD; v_pt_value NUMERIC := fn_setting('point_value', 0.5);
    v_discount NUMERIC; v_paid NUMERIC; v_max_pts INT; v_ref VARCHAR;
BEGIN
    IF p_method NOT IN ('WALLET','UPI','CARD') THEN RAISE EXCEPTION 'Choose a payment method'; END IF;
    PERFORM 1 FROM app_user WHERE user_id = p_user FOR UPDATE;       -- serialise this user's money movements
    SELECT p.* INTO v_pay FROM payment p JOIN charging_session cs USING (session_id)
     WHERE p.session_id = p_session AND cs.user_id = p_user FOR UPDATE OF p;
    IF NOT FOUND THEN RAISE EXCEPTION 'Bill not found'; END IF;
    p_payment_id := v_pay.payment_id;
    IF v_pay.status = 'SUCCESS' THEN RAISE EXCEPTION 'This bill is already paid'; END IF;

    p_points := COALESCE(p_points, 0);
    IF p_points < 0 THEN RAISE EXCEPTION 'Invalid points'; END IF;
    IF p_points > fn_reward_points(p_user) THEN RAISE EXCEPTION 'You only have % reward points', fn_reward_points(p_user); END IF;
    v_max_pts := FLOOR(v_pay.amount * 0.5 / v_pt_value);
    IF p_points > v_max_pts THEN
        RAISE EXCEPTION 'At most % points can be redeemed on this bill (50%% of the amount)', v_max_pts;
    END IF;
    v_discount := ROUND(p_points * v_pt_value, 2);
    v_paid := v_pay.amount - v_discount;

    IF p_method = 'WALLET' AND fn_wallet_balance(p_user) < v_paid THEN
        RAISE EXCEPTION 'Insufficient wallet balance (Rs.% available, Rs.% needed). Top up first',
                        fn_wallet_balance(p_user), v_paid;
    END IF;

    v_ref := 'SIM-' || to_char(now(), 'YYMMDDHH24MISS') || '-' || p_payment_id;
    UPDATE payment SET points_redeemed = p_points, discount = v_discount, paid_amount = v_paid,
                       method = p_method, status = 'SUCCESS', txn_ref = v_ref, paid_at = now()
     WHERE payment_id = p_payment_id;                       -- trg_payment_rewards awards points

    IF p_points > 0 THEN
        INSERT INTO wallet_txn(user_id, points_delta, txn_type, payment_id, note)
        VALUES (p_user, -p_points, 'REDEEM', p_payment_id, 'Points redeemed on bill #' || p_payment_id);
    END IF;
    IF p_method = 'WALLET' AND v_paid > 0 THEN
        INSERT INTO wallet_txn(user_id, amount_delta, txn_type, payment_id, note)
        VALUES (p_user, -v_paid, 'PAYMENT', p_payment_id, 'Charging bill #' || p_payment_id);
    END IF;
END $$;

CREATE OR REPLACE PROCEDURE sp_topup_wallet(p_user INT, p_amount NUMERIC, p_method VARCHAR)
LANGUAGE plpgsql AS $$
BEGIN
    IF p_amount < 10 OR p_amount > 50000 THEN RAISE EXCEPTION 'Top-up must be between Rs.10 and Rs.50,000'; END IF;
    IF p_method NOT IN ('UPI','CARD') THEN RAISE EXCEPTION 'Choose UPI or Card'; END IF;
    IF fn_role(p_user) <> 'USER' THEN RAISE EXCEPTION 'Only EV user accounts have a wallet'; END IF;
    INSERT INTO wallet_txn(user_id, amount_delta, txn_type, note)
    VALUES (p_user, p_amount, 'TOPUP', 'Simulated ' || p_method || ' top-up');
END $$;

-- convert reward points into wallet credit (100 points minimum)
CREATE OR REPLACE PROCEDURE sp_redeem_points(p_user INT, p_points INT)
LANGUAGE plpgsql AS $$
DECLARE v_val NUMERIC := fn_setting('point_value', 0.5);
BEGIN
    PERFORM 1 FROM app_user WHERE user_id = p_user FOR UPDATE;
    IF p_points < 100 OR p_points % 100 <> 0 THEN
        RAISE EXCEPTION 'Redeem in multiples of 100 points (minimum 100)';
    END IF;
    IF p_points > fn_reward_points(p_user) THEN
        RAISE EXCEPTION 'You only have % reward points', fn_reward_points(p_user);
    END IF;
    INSERT INTO wallet_txn(user_id, amount_delta, points_delta, txn_type, note)
    VALUES (p_user, p_points * v_val, -p_points, 'REDEEM', p_points || ' points converted to wallet credit');
END $$;

-- =====================================================================
-- MAINTENANCE & FAULTS
-- =====================================================================
CREATE OR REPLACE PROCEDURE sp_report_fault(
    p_actor INT, p_charger INT, p_code VARCHAR, p_desc VARCHAR, INOUT p_maint_id INT)
LANGUAGE plpgsql AS $$
DECLARE v_station INT;
BEGIN
    SELECT station_id INTO v_station FROM charger WHERE charger_id = p_charger;
    IF NOT FOUND THEN RAISE EXCEPTION 'Charger not found'; END IF;
    IF NOT fn_can_manage_station(p_actor, v_station) THEN
        RAISE EXCEPTION 'You are not authorised to manage this station';
    END IF;
    IF EXISTS (SELECT 1 FROM maintenance_record WHERE charger_id = p_charger AND kind = 'FAULT' AND status <> 'COMPLETED') THEN
        RAISE EXCEPTION 'An open fault already exists for this charger';
    END IF;
    INSERT INTO maintenance_record(charger_id, kind, fault_code, description, reported_by)
    VALUES (p_charger, 'FAULT', upper(trim(p_code)), trim(p_desc), p_actor)
    RETURNING maint_id INTO p_maint_id;                    -- trg_fault_autoblock does the rest
END $$;

CREATE OR REPLACE PROCEDURE sp_schedule_maintenance(
    p_actor INT, p_charger INT, p_desc VARCHAR, p_when TIMESTAMP, INOUT p_maint_id INT)
LANGUAGE plpgsql AS $$
DECLARE v_station INT;
BEGIN
    SELECT station_id INTO v_station FROM charger WHERE charger_id = p_charger;
    IF NOT FOUND THEN RAISE EXCEPTION 'Charger not found'; END IF;
    IF NOT fn_can_manage_station(p_actor, v_station) THEN
        RAISE EXCEPTION 'You are not authorised to manage this station';
    END IF;
    IF p_when < now() THEN RAISE EXCEPTION 'Schedule maintenance for a future time'; END IF;
    INSERT INTO maintenance_record(charger_id, kind, description, reported_by, scheduled_for, status)
    VALUES (p_charger, 'PREVENTIVE', trim(p_desc), p_actor, p_when, 'SCHEDULED')
    RETURNING maint_id INTO p_maint_id;
END $$;

CREATE OR REPLACE PROCEDURE sp_update_maintenance_status(
    p_actor INT, p_maint INT, p_status VARCHAR, p_when TIMESTAMP DEFAULT NULL)
LANGUAGE plpgsql AS $$
DECLARE m RECORD; v_station INT;
BEGIN
    SELECT mr.*, c.station_id AS st INTO m FROM maintenance_record mr JOIN charger c USING (charger_id)
     WHERE mr.maint_id = p_maint FOR UPDATE OF mr;
    IF NOT FOUND THEN RAISE EXCEPTION 'Maintenance record not found'; END IF;
    IF NOT fn_can_manage_station(p_actor, m.st) THEN
        RAISE EXCEPTION 'You are not authorised to manage this station';
    END IF;
    IF m.status = 'COMPLETED' THEN RAISE EXCEPTION 'This record is already completed'; END IF;
    IF p_status NOT IN ('SCHEDULED','IN_PROGRESS','COMPLETED') THEN RAISE EXCEPTION 'Invalid status'; END IF;
    IF p_status = 'SCHEDULED' AND COALESCE(p_when, m.scheduled_for) IS NULL THEN
        RAISE EXCEPTION 'Pick a date and time to schedule the repair';
    END IF;
    UPDATE maintenance_record
       SET status = p_status,
           scheduled_for = CASE WHEN p_status = 'SCHEDULED' THEN COALESCE(p_when, scheduled_for) ELSE scheduled_for END,
           completed_at = CASE WHEN p_status = 'COMPLETED' THEN now() ELSE NULL END
     WHERE maint_id = p_maint;
END $$;

-- SIMULATED telemetry: randomly flags chargers, weighted by their risk score
CREATE OR REPLACE PROCEDURE sp_simulate_fault_scan(p_actor INT, p_force BOOLEAN, INOUT p_count INT DEFAULT 0)
LANGUAGE plpgsql AS $$
DECLARE r RECORD; v_id INT; v_codes TEXT[] := ARRAY['E101','E205','E310','E412','E507']; v_msgs TEXT[] :=
    ARRAY['Ground fault detected','Over-temperature in connector','Communication loss with charger controller',
          'Contactor welded','Output voltage out of range'];
    v_i INT;
BEGIN
    IF fn_role(p_actor) NOT IN ('OPERATOR','ADMIN') THEN RAISE EXCEPTION 'Not authorised'; END IF;
    p_count := 0;
    FOR r IN
        SELECT m.charger_id, m.risk_score FROM fn_maintenance_risk() m
          JOIN charger c ON c.charger_id = m.charger_id
         WHERE c.status = 'AVAILABLE' AND fn_can_manage_station(p_actor, c.station_id)
           AND NOT EXISTS (SELECT 1 FROM maintenance_record x WHERE x.charger_id = c.charger_id
                              AND x.kind = 'FAULT' AND x.status <> 'COMPLETED')
         ORDER BY m.risk_score DESC
    LOOP
        IF random() < r.risk_score / 100.0 * 0.25 THEN
            v_i := 1 + floor(random() * 5)::INT;
            CALL sp_report_fault(p_actor, r.charger_id, v_codes[v_i], '[SIMULATED] ' || v_msgs[v_i], v_id);
            p_count := p_count + 1;
        END IF;
    END LOOP;
    IF p_count = 0 AND p_force THEN
        SELECT m.charger_id INTO v_id FROM fn_maintenance_risk() m JOIN charger c ON c.charger_id = m.charger_id
         WHERE c.status = 'AVAILABLE' AND fn_can_manage_station(p_actor, c.station_id)
           AND NOT EXISTS (SELECT 1 FROM maintenance_record x WHERE x.charger_id = c.charger_id
                              AND x.kind = 'FAULT' AND x.status <> 'COMPLETED')
         ORDER BY m.risk_score DESC LIMIT 1;
        IF v_id IS NOT NULL THEN
            v_i := 1 + floor(random() * 5)::INT;
            CALL sp_report_fault(p_actor, v_id, v_codes[v_i], '[SIMULATED] ' || v_msgs[v_i], v_id);
            p_count := 1;
        END IF;
    END IF;
END $$;

-- =====================================================================
-- COMPLAINTS & EMERGENCY
-- =====================================================================
CREATE OR REPLACE PROCEDURE sp_file_complaint(
    p_user INT, p_station INT, p_charger INT, p_category VARCHAR, p_priority VARCHAR,
    p_subject VARCHAR, p_desc TEXT, p_image VARCHAR,
    INOUT p_complaint_id INT, INOUT p_code VARCHAR)
LANGUAGE plpgsql AS $$
BEGIN
    IF p_category = 'EMERGENCY' THEN RAISE EXCEPTION 'Use the Emergency page to report emergencies'; END IF;
    IF length(trim(p_subject)) < 3 OR length(trim(p_desc)) < 10 THEN
        RAISE EXCEPTION 'Please give a subject and describe the problem (at least 10 characters)';
    END IF;
    IF p_charger IS NOT NULL AND p_station IS NULL THEN
        SELECT station_id INTO p_station FROM charger WHERE charger_id = p_charger;
    END IF;
    INSERT INTO complaint(user_id, station_id, charger_id, category, priority, subject, description, image_path)
    VALUES (p_user, p_station, p_charger, p_category, p_priority, trim(p_subject), trim(p_desc), p_image)
    RETURNING complaint_id, complaint_code INTO p_complaint_id, p_code;
EXCEPTION
    WHEN check_violation THEN RAISE EXCEPTION 'Invalid category or priority';
END $$;

CREATE OR REPLACE PROCEDURE sp_raise_emergency(
    p_user INT, p_station INT, p_desc TEXT, p_lat NUMERIC, p_lng NUMERIC,
    INOUT p_complaint_id INT, INOUT p_code VARCHAR)
LANGUAGE plpgsql AS $$
BEGIN
    IF length(trim(p_desc)) < 5 THEN RAISE EXCEPTION 'Please describe the emergency'; END IF;
    INSERT INTO complaint(user_id, station_id, category, priority, subject, description, latitude, longitude)
    VALUES (p_user, p_station, 'EMERGENCY', 'CRITICAL', 'Emergency assistance request', trim(p_desc), p_lat, p_lng)
    RETURNING complaint_id, complaint_code INTO p_complaint_id, p_code;   -- trigger notifies admins/operator
END $$;

CREATE OR REPLACE PROCEDURE sp_update_complaint(
    p_actor INT, p_complaint INT, p_status VARCHAR, p_resolution TEXT)
LANGUAGE plpgsql AS $$
DECLARE c RECORD;
BEGIN
    SELECT * INTO c FROM complaint WHERE complaint_id = p_complaint FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Complaint not found'; END IF;
    IF NOT (fn_role(p_actor) = 'ADMIN'
            OR (c.station_id IS NOT NULL AND fn_can_manage_station(p_actor, c.station_id))) THEN
        RAISE EXCEPTION 'You are not authorised to handle this complaint';
    END IF;
    IF p_status IN ('RESOLVED','CLOSED') AND length(trim(COALESCE(p_resolution, ''))) < 5 THEN
        RAISE EXCEPTION 'Enter a resolution note before resolving or closing';
    END IF;
    UPDATE complaint SET status = p_status, resolution = COALESCE(NULLIF(trim(p_resolution), ''), resolution),
                         handled_by = p_actor, updated_at = now()
     WHERE complaint_id = p_complaint;
    INSERT INTO notification(user_id, kind, message)
    VALUES (c.user_id, 'COMPLAINT', 'Complaint ' || c.complaint_code || ' is now ' || replace(p_status, '_', ' '));
EXCEPTION
    WHEN check_violation THEN RAISE EXCEPTION 'Invalid status';
END $$;

-- =====================================================================
-- MISC
-- =====================================================================
CREATE OR REPLACE PROCEDURE sp_mark_notifications_read(p_user INT)
LANGUAGE sql AS $$ UPDATE notification SET is_read = TRUE WHERE user_id = p_user AND NOT is_read; $$;

CREATE OR REPLACE PROCEDURE sp_set_setting(p_actor INT, p_key VARCHAR, p_value VARCHAR)
LANGUAGE plpgsql AS $$
BEGIN
    IF fn_role(p_actor) <> 'ADMIN' THEN RAISE EXCEPTION 'Only administrators can change settings'; END IF;
    UPDATE app_setting SET setting_value = p_value WHERE setting_key = p_key;
    IF NOT FOUND THEN RAISE EXCEPTION 'Unknown setting'; END IF;
END $$;
