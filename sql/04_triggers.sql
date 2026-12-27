-- =====================================================================
-- EV SmartCharge  |  04_triggers.sql
-- Business rules enforced inside the database
-- =====================================================================

-- ---------------------------------------------------------------------
-- Helper: notify the first compatible WAITING user at a station when a
-- charger becomes free.  Used by two triggers below.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_notify_next_in_queue(p_charger INT) RETURNS VOID
LANGUAGE plpgsql AS $$
DECLARE v_station INT; v_conn VARCHAR; v_code VARCHAR; v_sname VARCHAR; q RECORD;
BEGIN
    SELECT c.station_id, c.connector_type, c.charger_code, s.name INTO v_station, v_conn, v_code, v_sname
      FROM charger c JOIN station s USING (station_id) WHERE c.charger_id = p_charger AND c.status = 'AVAILABLE';
    IF NOT FOUND THEN RETURN; END IF;
    -- skip if someone has already been notified and is still deciding
    IF EXISTS (SELECT 1 FROM charging_queue WHERE station_id = v_station AND status = 'NOTIFIED'
                  AND updated_at > now() - INTERVAL '15 minutes') THEN RETURN; END IF;
    SELECT q2.queue_id, q2.user_id INTO q
      FROM charging_queue q2 JOIN vehicle v USING (vehicle_id)
     WHERE q2.station_id = v_station AND q2.status = 'WAITING' AND v.connector_type = v_conn
     ORDER BY q2.joined_at LIMIT 1;
    IF FOUND THEN
        UPDATE charging_queue SET status = 'NOTIFIED', updated_at = now() WHERE queue_id = q.queue_id;
        INSERT INTO notification(user_id, kind, message)
        VALUES (q.user_id, 'QUEUE', 'A charger is free at ' || v_sname || ' (' || v_code || '). Scan its QR within 15 minutes.');
    END IF;
END $$;

-- =====================================================================
-- 1. RESERVATION GUARD
--    Rule: no overlapping bookings on a charger, none for the same user
--          at the same time, none in the past, none on unavailable chargers.
-- =====================================================================
CREATE OR REPLACE FUNCTION fn_trg_reservation_guard() RETURNS TRIGGER LANGUAGE plpgsql AS $$
DECLARE v_status VARCHAR; v_clash RECORD;
BEGIN
    IF NEW.status <> 'BOOKED' THEN RETURN NEW; END IF;
    IF TG_OP = 'UPDATE' AND OLD.status = 'BOOKED'
       AND OLD.start_time = NEW.start_time AND OLD.end_time = NEW.end_time AND OLD.charger_id = NEW.charger_id THEN
        RETURN NEW;                                         -- nothing relevant changed
    END IF;
    IF NEW.start_time < now() - INTERVAL '5 minutes' THEN
        RAISE EXCEPTION 'Cannot book a time slot in the past';
    END IF;
    IF NEW.start_time > now() + INTERVAL '14 days' THEN
        RAISE EXCEPTION 'Bookings can be made at most 14 days in advance';
    END IF;
    SELECT status INTO v_status FROM charger WHERE charger_id = NEW.charger_id;
    IF v_status IN ('FAULTY','MAINTENANCE','OFFLINE') THEN
        RAISE EXCEPTION 'This charger is currently % and cannot be booked', lower(v_status);
    END IF;
    SELECT reservation_id, start_time, end_time INTO v_clash FROM reservation
     WHERE charger_id = NEW.charger_id AND status IN ('BOOKED','ACTIVE')
       AND reservation_id <> COALESCE(NEW.reservation_id, -1)
       AND NEW.start_time < end_time AND NEW.end_time > start_time LIMIT 1;
    IF FOUND THEN
        RAISE EXCEPTION 'Slot already booked: this charger is reserved % - %',
            to_char(v_clash.start_time, 'HH24:MI'), to_char(v_clash.end_time, 'HH24:MI');
    END IF;
    IF EXISTS (SELECT 1 FROM reservation
                WHERE user_id = NEW.user_id AND status IN ('BOOKED','ACTIVE')
                  AND reservation_id <> COALESCE(NEW.reservation_id, -1)
                  AND NEW.start_time < end_time AND NEW.end_time > start_time) THEN
        RAISE EXCEPTION 'You already have another booking that overlaps this time';
    END IF;
    RETURN NEW;
END $$;

CREATE TRIGGER trg_reservation_guard
    BEFORE INSERT OR UPDATE ON reservation
    FOR EACH ROW EXECUTE FUNCTION fn_trg_reservation_guard();

-- =====================================================================
-- 2. SESSION <-> CHARGER STATUS
--    Rule: session start occupies the charger; session end frees it and
--          alerts the next compatible user in the queue.
-- =====================================================================
CREATE OR REPLACE FUNCTION fn_trg_session_charger_status() RETURNS TRIGGER LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'INSERT' AND NEW.status = 'ACTIVE' THEN
        UPDATE charger SET status = 'OCCUPIED' WHERE charger_id = NEW.charger_id;
        IF NEW.reservation_id IS NOT NULL THEN
            UPDATE reservation SET status = 'ACTIVE' WHERE reservation_id = NEW.reservation_id;
        END IF;
    ELSIF TG_OP = 'UPDATE' AND OLD.status = 'ACTIVE' AND NEW.status <> 'ACTIVE' THEN
        UPDATE charger SET status = 'AVAILABLE'
         WHERE charger_id = NEW.charger_id AND status = 'OCCUPIED';      -- a FAULTY charger stays FAULTY
        IF NEW.reservation_id IS NOT NULL THEN
            UPDATE reservation SET status = 'COMPLETED' WHERE reservation_id = NEW.reservation_id;
        END IF;
        PERFORM fn_notify_next_in_queue(NEW.charger_id);
    END IF;
    RETURN NULL;
END $$;

CREATE TRIGGER trg_session_charger_status
    AFTER INSERT OR UPDATE ON charging_session
    FOR EACH ROW EXECUTE FUNCTION fn_trg_session_charger_status();

-- =====================================================================
-- 3. AUTOMATIC FAULT HANDLING
--    Rule: a reported fault blocks the charger, cancels its future bookings
--          and alerts operator + affected users; completing the repair
--          restores the charger and records the service date.
-- =====================================================================
CREATE OR REPLACE FUNCTION fn_trg_fault_autoblock() RETURNS TRIGGER LANGUAGE plpgsql AS $$
DECLARE v_station INT; v_op INT; v_code VARCHAR; r RECORD;
BEGIN
    SELECT c.station_id, s.operator_id, c.charger_code INTO v_station, v_op, v_code
      FROM charger c JOIN station s USING (station_id) WHERE c.charger_id = NEW.charger_id;

    IF TG_OP = 'INSERT' AND NEW.kind = 'FAULT' THEN
        UPDATE charger SET status = 'FAULTY' WHERE charger_id = NEW.charger_id;
        FOR r IN UPDATE reservation SET status = 'CANCELLED'
                  WHERE charger_id = NEW.charger_id AND status = 'BOOKED' AND end_time > now()
              RETURNING reservation_id, user_id, start_time
        LOOP
            INSERT INTO notification(user_id, kind, message)
            VALUES (r.user_id, 'FAULT', 'Booking #' || r.reservation_id || ' (' || to_char(r.start_time, 'DD Mon HH24:MI')
                    || ') was cancelled: charger ' || v_code || ' developed a fault. Please rebook.');
        END LOOP;
        INSERT INTO notification(user_id, kind, message)
        VALUES (v_op, 'FAULT', 'Charger ' || v_code || ' marked FAULTY (' || COALESCE(NEW.fault_code, '?') || '): ' || NEW.description);

    ELSIF TG_OP = 'UPDATE' AND OLD.status <> NEW.status THEN
        IF NEW.status = 'IN_PROGRESS' THEN
            UPDATE charger SET status = 'MAINTENANCE'
             WHERE charger_id = NEW.charger_id AND status IN ('AVAILABLE','FAULTY');
        ELSIF NEW.status = 'COMPLETED' THEN
            IF NOT EXISTS (SELECT 1 FROM maintenance_record
                            WHERE charger_id = NEW.charger_id AND maint_id <> NEW.maint_id
                              AND kind = 'FAULT' AND status <> 'COMPLETED') THEN
                UPDATE charger SET status = 'AVAILABLE', last_maintenance_on = CURRENT_DATE
                 WHERE charger_id = NEW.charger_id AND status IN ('FAULTY','MAINTENANCE');
                PERFORM fn_notify_next_in_queue(NEW.charger_id);
            ELSE
                UPDATE charger SET last_maintenance_on = CURRENT_DATE WHERE charger_id = NEW.charger_id;
            END IF;
            INSERT INTO notification(user_id, kind, message)
            VALUES (v_op, 'INFO', 'Maintenance on ' || v_code || ' completed');
        END IF;
    END IF;
    RETURN NULL;
END $$;

CREATE TRIGGER trg_fault_autoblock
    AFTER INSERT OR UPDATE ON maintenance_record
    FOR EACH ROW EXECUTE FUNCTION fn_trg_fault_autoblock();

-- =====================================================================
-- 4. REWARD POINTS
--    Rule: a successful payment earns points (default 1 point per Rs.10 paid).
-- =====================================================================
CREATE OR REPLACE FUNCTION fn_trg_payment_rewards() RETURNS TRIGGER LANGUAGE plpgsql AS $$
DECLARE v_user INT; v_pts INT;
BEGIN
    IF NEW.status = 'SUCCESS' AND OLD.status <> 'SUCCESS' THEN
        SELECT user_id INTO v_user FROM charging_session WHERE session_id = NEW.session_id;
        v_pts := FLOOR(NEW.paid_amount / 10 * fn_setting('points_per_10_rupees', 1))::INT;
        IF v_pts > 0 THEN
            INSERT INTO wallet_txn(user_id, points_delta, txn_type, payment_id, note)
            VALUES (v_user, v_pts, 'REWARD', NEW.payment_id, 'Reward for bill #' || NEW.payment_id);
        END IF;
        INSERT INTO notification(user_id, kind, message)
        VALUES (v_user, 'PAYMENT', 'Payment of Rs.' || NEW.paid_amount || ' received' ||
                CASE WHEN v_pts > 0 THEN '. You earned ' || v_pts || ' reward points.' ELSE '.' END);
    END IF;
    RETURN NULL;
END $$;

CREATE TRIGGER trg_payment_rewards
    AFTER UPDATE ON payment
    FOR EACH ROW EXECUTE FUNCTION fn_trg_payment_rewards();

-- =====================================================================
-- 5. COMPLAINT CODE & EMERGENCY ESCALATION
--    Rule: every complaint gets a unique readable ID; emergencies are
--          always CRITICAL and alert all admins and the station operator.
-- =====================================================================
CREATE OR REPLACE FUNCTION fn_trg_complaint_code() RETURNS TRIGGER LANGUAGE plpgsql AS $$
BEGIN
    NEW.complaint_code := 'CMP-' || to_char(now(), 'YYYY') || '-' || lpad(NEW.complaint_id::TEXT, 6, '0');
    IF NEW.category = 'EMERGENCY' THEN NEW.priority := 'CRITICAL'; END IF;
    RETURN NEW;
END $$;

CREATE TRIGGER trg_complaint_code
    BEFORE INSERT ON complaint
    FOR EACH ROW EXECUTE FUNCTION fn_trg_complaint_code();

CREATE OR REPLACE FUNCTION fn_trg_complaint_notify() RETURNS TRIGGER LANGUAGE plpgsql AS $$
DECLARE v_op INT;
BEGIN
    SELECT operator_id INTO v_op FROM station WHERE station_id = NEW.station_id;
    IF NEW.category = 'EMERGENCY' THEN
        INSERT INTO notification(user_id, kind, message)
        SELECT user_id, 'EMERGENCY', 'EMERGENCY ' || NEW.complaint_code || ': ' || left(NEW.description, 120)
          FROM app_user WHERE role = 'ADMIN' AND is_active;
        IF v_op IS NOT NULL THEN
            INSERT INTO notification(user_id, kind, message)
            VALUES (v_op, 'EMERGENCY', 'EMERGENCY ' || NEW.complaint_code || ' at your station: ' || left(NEW.description, 120));
        END IF;
    ELSIF v_op IS NOT NULL THEN
        INSERT INTO notification(user_id, kind, message)
        VALUES (v_op, 'COMPLAINT', 'New complaint ' || NEW.complaint_code || ': ' || NEW.subject);
    END IF;
    INSERT INTO notification(user_id, kind, message)
    VALUES (NEW.user_id, 'COMPLAINT', 'Your ' || CASE WHEN NEW.category = 'EMERGENCY' THEN 'emergency request' ELSE 'complaint' END
            || ' ' || NEW.complaint_code || ' was received');
    RETURN NULL;
END $$;

CREATE TRIGGER trg_complaint_notify
    AFTER INSERT ON complaint
    FOR EACH ROW EXECUTE FUNCTION fn_trg_complaint_notify();

-- =====================================================================
-- 6. TARIFF SLOTS MUST NOT OVERLAP
-- =====================================================================
CREATE OR REPLACE FUNCTION fn_trg_tariff_no_overlap() RETURNS TRIGGER LANGUAGE plpgsql AS $$
BEGIN
    IF EXISTS (SELECT 1 FROM tariff_slot
                WHERE station_id = NEW.station_id AND slot_no <> NEW.slot_no
                  AND NEW.start_hour < end_hour AND NEW.end_hour > start_hour) THEN
        RAISE EXCEPTION 'Tariff slot %-%h overlaps an existing slot', NEW.start_hour, NEW.end_hour;
    END IF;
    RETURN NEW;
END $$;

CREATE TRIGGER trg_tariff_no_overlap
    BEFORE INSERT OR UPDATE ON tariff_slot
    FOR EACH ROW EXECUTE FUNCTION fn_trg_tariff_no_overlap();
