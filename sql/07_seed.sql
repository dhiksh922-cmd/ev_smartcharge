-- =====================================================================
-- EV SmartCharge  |  07_seed.sql
-- Realistic SAMPLE data (all names/stations are invented).
-- Reproducible: setseed() fixes the random numbers.
-- Passwords are replaced by setup_db.py (Demo@123 for everyone).
-- Run as the table owner (needs to disable triggers while loading history).
-- =====================================================================
SELECT setseed(0.42);

INSERT INTO app_setting(setting_key, setting_value, description) VALUES
 ('point_value',            '0.5', 'Rupee value of one reward point'),
 ('points_per_10_rupees',   '1',   'Reward points earned per Rs.10 paid'),
 ('sim_minutes_per_second', '1',   'Charging simulation speed: simulated minutes per real second'),
 ('queue_notify_window_min','15',  'Minutes a notified queue user has to scan the charger');

-- ---------------------------------------------------------------------
-- USERS: 3 admins (ids 1-3), 6 operators (4-9), 30 EV users (10-39)
-- ---------------------------------------------------------------------
INSERT INTO app_user(full_name, email, phone, password_hash, role)
SELECT n, 'admin' || i || '@evsmartcharge.in', '90000000' || lpad(i::TEXT, 2, '0'), 'PLACEHOLDER', 'ADMIN'
  FROM unnest(ARRAY['Meenakshi Sundar','Praveen Kumar','Fatima Begum']) WITH ORDINALITY AS t(n, i);

INSERT INTO app_user(full_name, email, phone, password_hash, role)
SELECT n, 'op' || i || '@evsmartcharge.in', '90000001' || lpad(i::TEXT, 2, '0'), 'PLACEHOLDER', 'OPERATOR'
  FROM unnest(ARRAY['Ramesh Chandran','Sunitha Rao','Mohamed Imran','Joseph Mathew','Gayathri Devi','Abdul Rahman'])
       WITH ORDINALITY AS t(n, i);

INSERT INTO app_user(full_name, email, phone, password_hash, role)
SELECT f.n || ' ' || l.n,
       lower(f.n) || '.' || lower(l.n) || '@example.com',
       '9' || lpad((100000000 + f.i * 7919317)::TEXT, 9, '0'),
       'PLACEHOLDER', 'USER'
  FROM unnest(ARRAY['Arjun','Priya','Karthik','Divya','Rahul','Sneha','Vikram','Anjali','Suresh','Meena',
                    'Aditya','Kavya','Naveen','Lakshmi','Rohan','Deepa','Harish','Pooja','Manoj','Nithya',
                    'Sanjay','Revathi','Gokul','Swathi','Prakash','Keerthi','Ashwin','Bharathi','Dinesh','Shruthi'])
       WITH ORDINALITY AS f(n, i)
  JOIN unnest(ARRAY['Kumar','Raman','Subramanian','Iyer','Nair','Menon','Reddy','Krishnan','Sundaram','Pillai',
                    'Natarajan','Venkatesh','Balaji','Murugan','Selvam','Rajan','Gopal','Narayanan','Chandran','Das',
                    'Shetty','Hegde','Varma','Mohan','Kannan','Ravi','Shankar','Prasad','Anand','Ganesh'])
       WITH ORDINALITY AS l(n, j) ON l.j = ((f.i * 7) % 30) + 1
 ORDER BY f.i;

-- ---------------------------------------------------------------------
-- STATIONS (26 verified, 2 pending verification: ids 23 and 24)
-- ---------------------------------------------------------------------
INSERT INTO station(operator_id, name, address, city, latitude, longitude, is_verified)
SELECT 3 + (((n - 1) % 6) + 1), name, addr, city, lat, lng, (n <= 22 OR n >= 25)
  FROM (VALUES
   ( 1,'GreenVolt Gandhipuram','Bus Stand Road, Gandhipuram','Coimbatore',11.018300,76.972500),
   ( 2,'ChargeHub RS Puram','DB Road, RS Puram','Coimbatore',11.006800,76.949600),
   ( 3,'Avinashi Road EV Point','Avinashi Road, Peelamedu','Coimbatore',11.024500,77.002000),
   ( 4,'Saibaba Colony Fast Charge','NSR Road, Saibaba Colony','Coimbatore',11.026200,76.944200),
   ( 5,'Knit Hub Charge','Kumaran Road','Tiruppur',11.108500,77.341100),
   ( 6,'Erode Junction Chargers','Perundurai Road','Erode',11.341000,77.717200),
   ( 7,'Steel City Charge','Five Roads Junction','Salem',11.664300,78.146000),
   ( 8,'Temple Town EV Station','West Masi Street','Madurai',9.919500,78.119300),
   ( 9,'Mattuthavani EV Hub','Arapalayam Road','Madurai',9.998500,78.162000),
   (10,'Rockfort Charge','Dindigul Road','Tiruchirappalli',10.827000,78.697000),
   (11,'Srirangam Fast Charge','Trichy-Chennai Highway','Tiruchirappalli',10.862500,78.693000),
   (12,'OMR Tech Corridor Charge','Old Mahabalipuram Road, Sholinganallur','Chennai',12.901000,80.227900),
   (13,'Anna Nagar Charge Point','2nd Avenue, Anna Nagar','Chennai',13.085000,80.210100),
   (14,'Guindy Industrial EV Hub','Mount Poonamallee Road','Chennai',13.006700,80.220600),
   (15,'Whitefield Volt Station','ITPL Main Road','Bengaluru',12.969800,77.750000),
   (16,'Electronic City Fast Charge','Hosur Road','Bengaluru',12.845200,77.660200),
   (17,'Hebbal Highway EV Point','Bellary Road, Hebbal','Bengaluru',13.035800,77.597000),
   (18,'Edappally Charge Hub','NH 66, Edappally','Kochi',10.026100,76.308000),
   (19,'Infopark Charge','Kakkanad','Kochi',10.015900,76.341900),
   (20,'Palakkad Gap Charge','Coimbatore-Palakkad Highway','Palakkad',10.786700,76.654800),
   (21,'Pollachi Highway Charge','Palghat Road','Pollachi',10.660900,77.004800),
   (22,'Lake Road Charge','Charing Cross','Udhagamandalam',11.410200,76.695000),
   (23,'Singanallur New Charge','Trichy Road, Singanallur','Coimbatore',10.998700,77.027000),
   (24,'Omalur Road Charge','Omalur Main Road','Salem',11.685000,78.050000),
   (25,'Krishnagiri Highway Charge','NH 44, Krishnagiri Bypass','Krishnagiri',12.518600,78.213700),
   (26,'Vellore Fort Charge','Katpadi Road','Vellore',12.916500,79.132500),
   (27,'Sriperumbudur Industrial Charge','Chennai-Bengaluru Highway','Sriperumbudur',12.967500,79.941900),
   (28,'Dindigul Bypass Charge','Madurai Road Bypass','Dindigul',10.367300,77.980300)
  ) AS t(n, name, addr, city, lat, lng);

-- tariff: 4 slots per station, price level varies by station
INSERT INTO tariff_slot(station_id, slot_no, start_hour, end_hour, rate_per_kwh, label)
SELECT s.station_id, t.slot, t.sh, t.eh, ROUND((10 + (s.station_id % 5) * 1.5) * t.mult, 2), t.lbl
  FROM station s
 CROSS JOIN (VALUES (1, 0, 6,'OFF_PEAK',0.7), (2, 6,18,'NORMAL',1.0),
                    (3,18,22,'PEAK',1.5),     (4,22,24,'OFF_PEAK',0.7)) AS t(slot, sh, eh, lbl, mult);

-- chargers: 2-4 per station
INSERT INTO charger(station_id, charger_code, connector_type, current_type, power_kw, installed_on, last_maintenance_on)
SELECT s.station_id,
       'EVSC' || lpad(s.station_id::TEXT, 2, '0') || '-' || i,
       CASE i WHEN 1 THEN 'CCS2' WHEN 2 THEN 'TYPE2' WHEN 3 THEN 'CCS2' ELSE 'CHADEMO' END,
       CASE WHEN i = 2 THEN 'AC' ELSE 'DC' END,
       CASE i WHEN 1 THEN 60 WHEN 2 THEN 22 WHEN 3 THEN 120 ELSE 50 END,
       CURRENT_DATE - (400 + (s.station_id * 37 + i * 53) % 600),
       CASE WHEN (s.station_id * i) % 11 = 0 THEN CURRENT_DATE - 330
            ELSE CURRENT_DATE - (30 + (s.station_id * i * 17) % 220) END
  FROM station s, generate_series(1, 4) i
 WHERE i <= 2 + (s.station_id % 3);

-- amenities: 3-5 per station
INSERT INTO station_amenity(station_id, amenity_name, amenity_type, distance_m, latitude, longitude)
SELECT s.station_id, a.nm, a.tp, 40 + ((s.station_id * a.k * 37) % 420),
       s.latitude  + (((a.k * 13 + s.station_id) % 9) - 4) * 0.0004,
       s.longitude + (((a.k * 7 + s.station_id) % 9) - 4) * 0.0004
  FROM station s
 CROSS JOIN (VALUES (1,'Bean There Cafe','CAFE'), (2,'Highway Tiffin Centre','RESTAURANT'),
                    (3,'Public Restroom','RESTROOM'), (4,'Covered Parking','PARKING'),
                    (5,'ATM Kiosk','ATM'), (6,'Budget Lodge','LODGING'),
                    (7,'Family Restaurant','RESTAURANT')) AS a(k, nm, tp)
 WHERE (s.station_id + a.k) % 7 < 3 + (s.station_id % 3);

-- ---------------------------------------------------------------------
-- VEHICLES: 40 (vehicle i belongs to user_id 9+i for i<=30, then 9+(i-30))
-- ---------------------------------------------------------------------
INSERT INTO vehicle(owner_id, reg_no, make, model, year, battery_capacity_kwh, rated_range_km, connector_type)
SELECT CASE WHEN i <= 30 THEN 9 + i ELSE 9 + (i - 30) END,
       'TN' || lpad((30 + i % 10)::TEXT, 2, '0') || 'EV' || lpad(i::TEXT, 4, '0'),
       m.make, m.model, 2022 + (i % 4), m.cap, m.rng, m.conn
  FROM generate_series(1, 40) i
  JOIN (VALUES (1,'Tata','Nexon EV',40.5,312,'CCS2'),   (2,'Tata','Tiago EV',24.0,250,'CCS2'),
               (3,'MG','ZS EV',50.3,461,'CCS2'),        (4,'Mahindra','XUV400',39.4,456,'CCS2'),
               (5,'MG','Comet EV',17.3,230,'TYPE2'),    (6,'BYD','Atto 3',60.5,521,'CCS2'),
               (7,'Hyundai','Kona Electric',39.2,452,'CCS2'), (8,'Tata','Punch EV',35.0,421,'CCS2'),
               (9,'Tata','Tigor EV',26.0,315,'CCS2'),   (10,'Nissan','Leaf',40.0,270,'CHADEMO')
       ) AS m(k, make, model, cap, rng, conn) ON m.k = ((i - 1) % 10) + 1;

-- battery history: 6 readings per vehicle over 30 days
INSERT INTO battery_log(vehicle_id, log_no, logged_at, battery_pct, odometer_km, soh_pct, source)
SELECT v.vehicle_id, k, now() - ((6 - k) * 5 || ' days')::INTERVAL,
       CASE WHEN k = 6 THEN 12 + (v.vehicle_id * 7) % 80
            ELSE 20 + floor(random() * 75) END,
       8000 + v.vehicle_id * 1000 + k * 400,
       CASE WHEN k % 2 = 0 THEN (CASE WHEN v.vehicle_id = 7 THEN 76 - (6 - k) * 0.5
                                      ELSE ROUND((90 + random() * 7)::NUMERIC, 1) END) END,
       'MANUAL'
  FROM vehicle v, generate_series(1, 6) k;

-- wallet top-ups for every user (history starts ~60 days ago)
INSERT INTO wallet_txn(user_id, amount_delta, txn_type, note, created_at)
SELECT user_id, 5000, 'TOPUP', 'Simulated UPI top-up', now() - INTERVAL '61 days' FROM app_user WHERE role = 'USER';
INSERT INTO wallet_txn(user_id, amount_delta, txn_type, note, created_at)
SELECT user_id, 3000, 'TOPUP', 'Simulated UPI top-up', now() - INTERVAL '30 days' FROM app_user WHERE role = 'USER';

-- ---------------------------------------------------------------------
-- HISTORY: 680 completed sessions over 59 days with a peak-hour pattern,
-- each with a successful payment and reward points; ~25% were reserved.
-- ---------------------------------------------------------------------
ALTER TABLE complaint DISABLE TRIGGER trg_complaint_notify;
ALTER TABLE maintenance_record DISABLE TRIGGER trg_fault_autoblock;

DO $$
DECLARE
    hours INT[] := ARRAY[6,7,7,8,8,9,10,11,12,13,14,15,16,17,17,18,18,18,19,19,19,20,20,21,22,23];
    n INT; d INT; h INT; vid INT; ts TIMESTAMP; v RECORD; c RECORD;
    sp NUMERIC; ep NUMERIC; kwh NUMERIC; eff NUMERIC; dur INT; rate NUMERIC; amt NUMERIC;
    res_id INT; sess_id INT; pay_id INT; meth VARCHAR; methods TEXT[] := ARRAY['WALLET','UPI','CARD','WALLET','UPI'];
    t_end TIMESTAMP;
BEGIN
    FOR n IN 1..680 LOOP
        d  := 1 + floor(random() * 59)::INT;
        h  := hours[1 + floor(random() * array_length(hours, 1))::INT];
        ts := (CURRENT_DATE - d)::TIMESTAMP + h * INTERVAL '1 hour' + floor(random() * 60)::INT * INTERVAL '1 minute';
        vid := 1 + floor(random() * 40)::INT;
        SELECT vehicle_id, owner_id, battery_capacity_kwh AS cap, connector_type AS conn INTO v
          FROM vehicle WHERE vehicle_id = vid;
        SELECT ch.charger_id, ch.station_id, ch.power_kw, ch.current_type INTO c
          FROM charger ch JOIN station s USING (station_id)
         WHERE s.is_verified AND ch.connector_type = v.conn
         ORDER BY -ln(random()) / CASE WHEN ch.station_id IN (1,2,3,4,12,13,15,16) THEN 6 ELSE 1 END LIMIT 1;
        CONTINUE WHEN c.charger_id IS NULL;

        sp  := 5 + floor(random() * 40);
        ep  := LEAST(100, sp + 30 + floor(random() * 45));
        kwh := ROUND((ep - sp) / 100 * v.cap, 2);
        eff := CASE c.current_type WHEN 'AC' THEN LEAST(c.power_kw, 7.4) ELSE LEAST(c.power_kw, 50) END;
        dur := CEIL(kwh / eff * 60 * 1.1)::INT;
        t_end := ts + dur * INTERVAL '1 minute';
        rate := fn_rate_at(c.station_id, ts);
        amt  := ROUND(kwh * rate, 2);
        meth := methods[1 + floor(random() * 5)::INT];

        res_id := NULL;
        IF random() < 0.25 THEN
            INSERT INTO reservation(user_id, vehicle_id, charger_id, start_time, end_time, target_pct, est_cost, status, created_at)
            VALUES (v.owner_id, v.vehicle_id, c.charger_id, ts - INTERVAL '5 minutes',
                    LEAST(t_end + INTERVAL '10 minutes', ts - INTERVAL '5 minutes' + INTERVAL '4 hours'),
                    ep::INT, amt, 'COMPLETED', ts - INTERVAL '1 day')
            RETURNING reservation_id INTO res_id;
        END IF;

        INSERT INTO charging_session(reservation_id, user_id, vehicle_id, charger_id, start_time, end_time,
                                     start_pct, target_pct, end_pct, energy_kwh, rate_applied, amount, status)
        VALUES (res_id, v.owner_id, v.vehicle_id, c.charger_id, ts, t_end, sp, ep::INT, ep, kwh, rate, amt, 'COMPLETED')
        RETURNING session_id INTO sess_id;

        INSERT INTO payment(session_id, amount, paid_amount, method, status, txn_ref, created_at, paid_at)
        VALUES (sess_id, amt, amt, meth, 'SUCCESS', 'SIM-H' || lpad(n::TEXT, 5, '0'), t_end, t_end)
        RETURNING payment_id INTO pay_id;

        INSERT INTO wallet_txn(user_id, points_delta, txn_type, payment_id, note, created_at)
        VALUES (v.owner_id, FLOOR(amt / 10)::INT, 'REWARD', pay_id, 'Reward for bill #' || pay_id, t_end);
        IF meth = 'WALLET' THEN
            INSERT INTO wallet_txn(user_id, amount_delta, txn_type, payment_id, note, created_at)
            VALUES (v.owner_id, -amt, 'PAYMENT', pay_id, 'Charging bill #' || pay_id, t_end);
        END IF;
    END LOOP;

    -- cancelled / no-show bookings in the past
    FOR n IN 1..24 LOOP
        vid := 1 + floor(random() * 40)::INT;
        SELECT vehicle_id, owner_id, connector_type AS conn INTO v FROM vehicle WHERE vehicle_id = vid;
        SELECT ch.charger_id INTO c FROM charger ch JOIN station s USING (station_id)
         WHERE s.is_verified AND ch.connector_type = v.conn ORDER BY random() LIMIT 1;
        CONTINUE WHEN c.charger_id IS NULL;
        ts := (CURRENT_DATE - (1 + floor(random() * 50))::INT)::TIMESTAMP + (8 + floor(random() * 12))::INT * INTERVAL '1 hour';
        INSERT INTO reservation(user_id, vehicle_id, charger_id, start_time, end_time, target_pct, est_cost, status, created_at)
        VALUES (v.owner_id, v.vehicle_id, c.charger_id, ts, ts + INTERVAL '1 hour', 80,
                150 + floor(random() * 250), CASE WHEN n % 3 = 0 THEN 'NO_SHOW' ELSE 'CANCELLED' END, ts - INTERVAL '1 day');
    END LOOP;
END $$;

-- ---------------------------------------------------------------------
-- HISTORICAL FAULTS (all repaired). Chargers where (station*index) % 11 = 0
-- get two recent faults and a very old service date => HIGH maintenance risk
-- ---------------------------------------------------------------------
INSERT INTO maintenance_record(charger_id, kind, fault_code, description, reported_by, reported_at, scheduled_for, status, completed_at)
SELECT c.charger_id, 'FAULT', (ARRAY['E101','E205','E310','E412','E507'])[1 + (c.charger_id + k) % 5],
       (ARRAY['Ground fault detected','Over-temperature in connector','Communication loss with charger controller',
              'Contactor welded','Output voltage out of range'])[1 + (c.charger_id + k) % 5],
       s.operator_id, now() - (k * 22 + c.charger_id % 9 || ' days')::INTERVAL,
       now() - (k * 22 + c.charger_id % 9 - 1 || ' days')::INTERVAL, 'COMPLETED',
       now() - (k * 22 + c.charger_id % 9 - 1 || ' days')::INTERVAL + INTERVAL '5 hours'
  FROM charger c JOIN station s USING (station_id), generate_series(1, 2) k
 WHERE (c.station_id * (right(c.charger_code, 1))::INT) % 11 = 0;

INSERT INTO maintenance_record(charger_id, kind, fault_code, description, reported_by, reported_at, scheduled_for, status, completed_at)
SELECT c.charger_id, 'FAULT', 'E205', 'Over-temperature in connector', s.operator_id,
       now() - (15 + (c.charger_id * 7) % 70 || ' days')::INTERVAL,
       now() - (14 + (c.charger_id * 7) % 70 || ' days')::INTERVAL, 'COMPLETED',
       now() - (14 + (c.charger_id * 7) % 70 || ' days')::INTERVAL + INTERVAL '4 hours'
  FROM charger c JOIN station s USING (station_id)
 WHERE c.charger_id % 8 = 3 AND (c.station_id * (right(c.charger_code, 1))::INT) % 11 <> 0;

-- ---------------------------------------------------------------------
-- COMPLAINTS (25, various states; two past emergencies)
-- ---------------------------------------------------------------------
DO $$
DECLARE
    n INT; cats TEXT[] := ARRAY['BILLING','CHARGER_FAULT','BOOKING','SAFETY','OTHER','CHARGER_FAULT','BILLING'];
    subj TEXT[] := ARRAY['Charged more than the displayed tariff','Charger stopped midway through the session',
                         'Booked slot was given to someone else','Exposed cable near the bay',
                         'Station signboard not visible at night','Connector would not release',
                         'Wallet was debited twice'];
    st INT; cat TEXT; stat TEXT; op INT; days_ago INT; uid INT;
BEGIN
    FOR n IN 1..25 LOOP
        st := 1 + floor(random() * 22)::INT;
        uid := 10 + floor(random() * 30)::INT;
        cat := CASE WHEN n IN (7, 19) THEN 'EMERGENCY' ELSE cats[1 + (n % 7)] END;
        stat := (ARRAY['OPEN','IN_PROGRESS','RESOLVED','CLOSED','RESOLVED'])[1 + (n % 5)];
        days_ago := 1 + floor(random() * 40)::INT;
        SELECT operator_id INTO op FROM station WHERE station_id = st;
        INSERT INTO complaint(user_id, station_id, category, priority, subject, description, status, resolution,
                              handled_by, created_at, updated_at)
        VALUES (uid, st, cat, (ARRAY['LOW','MEDIUM','HIGH','MEDIUM'])[1 + (n % 4)],
                CASE WHEN cat = 'EMERGENCY' THEN 'Emergency assistance request' ELSE subj[1 + (n % 7)] END,
                CASE WHEN cat = 'EMERGENCY' THEN 'Smoke seen from charger during session, moved vehicle away.'
                     ELSE 'Raised after a visit on the weekend. Details: ' || subj[1 + (n % 7)] || '. Please check and respond.' END,
                stat,
                CASE WHEN stat IN ('RESOLVED','CLOSED') THEN 'Inspected on site and fixed. Customer informed.' END,
                CASE WHEN stat <> 'OPEN' THEN op END,
                now() - (days_ago || ' days')::INTERVAL, now() - (GREATEST(days_ago - 2, 0) || ' days')::INTERVAL);
    END LOOP;
END $$;

ALTER TABLE complaint ENABLE TRIGGER trg_complaint_notify;
ALTER TABLE maintenance_record ENABLE TRIGGER trg_fault_autoblock;

-- =====================================================================
-- LIVE STATE (created through the real procedures so triggers fire)
-- =====================================================================
DO $$
DECLARE
    sid INT; qid INT; rid INT; mid INT; q UUID; cid INT; op INT; ecode VARCHAR;
    t0 TIMESTAMP := date_trunc('hour', now()) + INTERVAL '1 day';
BEGIN
    -- Station 1: both CCS2 chargers busy, two users waiting in the queue
    SELECT qr_token INTO q FROM charger WHERE charger_code = 'EVSC01-1';
    CALL sp_start_session(10, q, 1, 24, 80, sid);
    SELECT qr_token INTO q FROM charger WHERE charger_code = 'EVSC01-3';
    CALL sp_start_session(11, q, 2, 31, 85, sid);
    CALL sp_join_queue(12, 1, 3, qid);
    CALL sp_join_queue(13, 1, 4, qid);

    -- a few more charging sessions elsewhere
    SELECT qr_token INTO q FROM charger WHERE charger_code = 'EVSC03-1';
    CALL sp_start_session(15, q, 6, 18, 80, sid);
    SELECT qr_token INTO q FROM charger WHERE charger_code = 'EVSC04-3';
    CALL sp_start_session(16, q, 7, 40, 90, sid);
    SELECT qr_token INTO q FROM charger WHERE charger_code = 'EVSC05-2';
    CALL sp_start_session(14, q, 5, 22, 80, sid);

    -- upcoming reservations
    SELECT charger_id INTO cid FROM charger WHERE charger_code = 'EVSC02-1';
    CALL sp_make_reservation(17, 8, cid, t0 + INTERVAL '9 hours',  t0 + INTERVAL '10 hours', 80, rid);
    SELECT charger_id INTO cid FROM charger WHERE charger_code = 'EVSC02-3';
    CALL sp_make_reservation(18, 9, cid, t0 + INTERVAL '18 hours', t0 + INTERVAL '19 hours', 85, rid);
    SELECT charger_id INTO cid FROM charger WHERE charger_code = 'EVSC06-1';
    CALL sp_make_reservation(20, 11, cid, t0 + INTERVAL '8 hours',  t0 + INTERVAL '9 hours',  80, rid);
    SELECT charger_id INTO cid FROM charger WHERE charger_code = 'EVSC08-1';
    CALL sp_make_reservation(21, 12, cid, t0 + INTERVAL '19 hours', t0 + INTERVAL '20 hours', 90, rid);
    SELECT charger_id INTO cid FROM charger WHERE charger_code = 'EVSC13-3';
    CALL sp_make_reservation(22, 13, cid, t0 + INTERVAL '7 hours',  t0 + INTERVAL '8 hours',  80, rid);

    -- two chargers currently faulty (trigger blocks them), one in maintenance
    SELECT s.operator_id, c.charger_id INTO op, cid FROM charger c JOIN station s USING (station_id) WHERE c.charger_code = 'EVSC07-1';
    CALL sp_report_fault(op, cid, 'E310', 'Communication loss with charger controller', mid);
    SELECT s.operator_id, c.charger_id INTO op, cid FROM charger c JOIN station s USING (station_id) WHERE c.charger_code = 'EVSC12-1';
    CALL sp_report_fault(op, cid, 'E205', 'Over-temperature in connector', mid);
    SELECT s.operator_id, c.charger_id INTO op, cid FROM charger c JOIN station s USING (station_id) WHERE c.charger_code = 'EVSC09-1';
    CALL sp_schedule_maintenance(op, cid, 'Quarterly preventive service', (now() + INTERVAL '1 hour')::TIMESTAMP, mid);
    CALL sp_update_maintenance_status(op, mid, 'IN_PROGRESS');
    -- one upcoming preventive job
    SELECT s.operator_id, c.charger_id INTO op, cid FROM charger c JOIN station s USING (station_id) WHERE c.charger_code = 'EVSC11-1';
    CALL sp_schedule_maintenance(op, cid, 'Replace cooling fan (flagged by risk score)', (now() + INTERVAL '3 days')::TIMESTAMP, mid);

    -- a live emergency
    CALL sp_raise_emergency(22, 13, 'Charger display is sparking, please send help.', 13.0850, 80.2101, mid, ecode);
END $$;

-- pending-verification stations get a notification trail for the admin demo
INSERT INTO notification(user_id, kind, message)
SELECT 1, 'INFO', 'New station "' || name || '" in ' || city || ' awaits verification' FROM station WHERE NOT is_verified;
