-- =====================================================================
-- EV SmartCharge  |  01_schema.sql
-- DDL: tables, keys, integrity constraints, indexes
-- PostgreSQL 14+
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1. APP_USER  (generalisation of EV User / Operator / Admin via role)
-- ---------------------------------------------------------------------
CREATE TABLE app_user (
    user_id        SERIAL PRIMARY KEY,
    full_name      VARCHAR(100) NOT NULL,
    email          VARCHAR(120) NOT NULL UNIQUE,                -- candidate key
    phone          VARCHAR(15)  NOT NULL UNIQUE,                -- candidate key
    password_hash  VARCHAR(255) NOT NULL,
    role           VARCHAR(10)  NOT NULL DEFAULT 'USER'
                   CHECK (role IN ('USER','OPERATOR','ADMIN')),
    is_active      BOOLEAN      NOT NULL DEFAULT TRUE,
    created_at     TIMESTAMP    NOT NULL DEFAULT now(),
    CONSTRAINT chk_email_format CHECK (email ~* '^[^@\s]+@[^@\s]+\.[^@\s]+$'),
    CONSTRAINT chk_phone_format CHECK (phone ~ '^[0-9+][0-9]{9,14}$')
);

-- ---------------------------------------------------------------------
-- 2. STATION
-- ---------------------------------------------------------------------
CREATE TABLE station (
    station_id   SERIAL PRIMARY KEY,
    operator_id  INT          NOT NULL
                 REFERENCES app_user(user_id) ON UPDATE CASCADE ON DELETE RESTRICT,
    name         VARCHAR(100) NOT NULL,
    address      VARCHAR(200) NOT NULL,
    city         VARCHAR(50)  NOT NULL,
    latitude     NUMERIC(9,6) NOT NULL CHECK (latitude  BETWEEN -90  AND 90),
    longitude    NUMERIC(9,6) NOT NULL CHECK (longitude BETWEEN -180 AND 180),
    open_time    TIME         NOT NULL DEFAULT '00:00',
    close_time   TIME         NOT NULL DEFAULT '23:59',
    is_verified  BOOLEAN      NOT NULL DEFAULT FALSE,
    created_at   TIMESTAMP    NOT NULL DEFAULT now(),
    CONSTRAINT uq_station_name_city UNIQUE (name, city)
);

-- ---------------------------------------------------------------------
-- 3. STATION_AMENITY  (weak entity / multivalued attribute of station)
-- ---------------------------------------------------------------------
CREATE TABLE station_amenity (
    station_id    INT          NOT NULL
                  REFERENCES station(station_id) ON UPDATE CASCADE ON DELETE CASCADE,
    amenity_name  VARCHAR(80)  NOT NULL,
    amenity_type  VARCHAR(12)  NOT NULL
                  CHECK (amenity_type IN ('CAFE','RESTAURANT','RESTROOM','PARKING','ATM','LODGING')),
    distance_m    INT          NOT NULL DEFAULT 0 CHECK (distance_m >= 0),
    latitude      NUMERIC(9,6),
    longitude     NUMERIC(9,6),
    PRIMARY KEY (station_id, amenity_name)
);

-- ---------------------------------------------------------------------
-- 4. TARIFF_SLOT  (weak entity of station - dynamic pricing)
-- ---------------------------------------------------------------------
CREATE TABLE tariff_slot (
    station_id    INT          NOT NULL
                  REFERENCES station(station_id) ON UPDATE CASCADE ON DELETE CASCADE,
    slot_no       SMALLINT     NOT NULL CHECK (slot_no > 0),
    start_hour    SMALLINT     NOT NULL,
    end_hour      SMALLINT     NOT NULL,
    rate_per_kwh  NUMERIC(6,2) NOT NULL CHECK (rate_per_kwh > 0),
    label         VARCHAR(10)  NOT NULL CHECK (label IN ('PEAK','NORMAL','OFF_PEAK')),
    PRIMARY KEY (station_id, slot_no),
    CONSTRAINT chk_tariff_hours CHECK (start_hour >= 0 AND start_hour < end_hour AND end_hour <= 24)
);

-- ---------------------------------------------------------------------
-- 5. CHARGER
-- ---------------------------------------------------------------------
CREATE TABLE charger (
    charger_id          SERIAL PRIMARY KEY,
    station_id          INT          NOT NULL
                        REFERENCES station(station_id) ON UPDATE CASCADE ON DELETE CASCADE,
    charger_code        VARCHAR(20)  NOT NULL UNIQUE,
    connector_type      VARCHAR(12)  NOT NULL
                        CHECK (connector_type IN ('CCS2','TYPE2','CHADEMO','GBT','BHARAT_AC001')),
    current_type        CHAR(2)      NOT NULL CHECK (current_type IN ('AC','DC')),
    power_kw            NUMERIC(5,1) NOT NULL CHECK (power_kw > 0 AND power_kw <= 350),
    status              VARCHAR(12)  NOT NULL DEFAULT 'AVAILABLE'
                        CHECK (status IN ('AVAILABLE','OCCUPIED','FAULTY','MAINTENANCE','OFFLINE')),
    qr_token            UUID         NOT NULL UNIQUE DEFAULT gen_random_uuid(),
    installed_on        DATE         NOT NULL DEFAULT CURRENT_DATE,
    last_maintenance_on DATE
);

-- ---------------------------------------------------------------------
-- 6. VEHICLE
-- ---------------------------------------------------------------------
CREATE TABLE vehicle (
    vehicle_id            SERIAL PRIMARY KEY,
    owner_id              INT          NOT NULL
                          REFERENCES app_user(user_id) ON UPDATE CASCADE ON DELETE CASCADE,
    reg_no                VARCHAR(15)  NOT NULL UNIQUE,         -- candidate key
    make                  VARCHAR(40)  NOT NULL,
    model                 VARCHAR(40)  NOT NULL,
    year                  SMALLINT     NOT NULL CHECK (year BETWEEN 2010 AND 2035),
    battery_capacity_kwh  NUMERIC(5,1) NOT NULL CHECK (battery_capacity_kwh > 0),
    rated_range_km        INT          NOT NULL CHECK (rated_range_km > 0),
    connector_type        VARCHAR(12)  NOT NULL
                          CHECK (connector_type IN ('CCS2','TYPE2','CHADEMO','GBT','BHARAT_AC001'))
);

-- ---------------------------------------------------------------------
-- 7. BATTERY_LOG  (weak entity of vehicle)
-- ---------------------------------------------------------------------
CREATE TABLE battery_log (
    vehicle_id   INT          NOT NULL
                 REFERENCES vehicle(vehicle_id) ON UPDATE CASCADE ON DELETE CASCADE,
    log_no       INT          NOT NULL,
    logged_at    TIMESTAMP    NOT NULL DEFAULT now(),
    battery_pct  NUMERIC(5,2) NOT NULL CHECK (battery_pct BETWEEN 0 AND 100),
    odometer_km  INT          CHECK (odometer_km >= 0),
    soh_pct      NUMERIC(5,2) CHECK (soh_pct BETWEEN 0 AND 100),
    source       VARCHAR(10)  NOT NULL DEFAULT 'MANUAL'
                 CHECK (source IN ('MANUAL','SESSION','SIMULATED')),
    PRIMARY KEY (vehicle_id, log_no)
);

-- ---------------------------------------------------------------------
-- 8. RESERVATION
-- ---------------------------------------------------------------------
CREATE TABLE reservation (
    reservation_id  SERIAL PRIMARY KEY,
    user_id         INT          NOT NULL
                    REFERENCES app_user(user_id) ON UPDATE CASCADE ON DELETE RESTRICT,
    vehicle_id      INT          NOT NULL
                    REFERENCES vehicle(vehicle_id) ON UPDATE CASCADE ON DELETE RESTRICT,
    charger_id      INT          NOT NULL
                    REFERENCES charger(charger_id) ON UPDATE CASCADE ON DELETE RESTRICT,
    start_time      TIMESTAMP    NOT NULL,
    end_time        TIMESTAMP    NOT NULL,
    target_pct      SMALLINT     NOT NULL DEFAULT 80 CHECK (target_pct BETWEEN 1 AND 100),
    est_cost        NUMERIC(8,2) NOT NULL DEFAULT 0 CHECK (est_cost >= 0),
    status          VARCHAR(10)  NOT NULL DEFAULT 'BOOKED'
                    CHECK (status IN ('BOOKED','ACTIVE','COMPLETED','CANCELLED','NO_SHOW')),
    created_at      TIMESTAMP    NOT NULL DEFAULT now(),
    CONSTRAINT chk_res_window CHECK (end_time > start_time
                                     AND end_time - start_time <= INTERVAL '4 hours')
);

-- ---------------------------------------------------------------------
-- 9. CHARGING_SESSION
-- ---------------------------------------------------------------------
CREATE TABLE charging_session (
    session_id      SERIAL PRIMARY KEY,
    reservation_id  INT UNIQUE
                    REFERENCES reservation(reservation_id) ON UPDATE CASCADE ON DELETE SET NULL,
    user_id         INT          NOT NULL
                    REFERENCES app_user(user_id) ON UPDATE CASCADE ON DELETE RESTRICT,
    vehicle_id      INT          NOT NULL
                    REFERENCES vehicle(vehicle_id) ON UPDATE CASCADE ON DELETE RESTRICT,
    charger_id      INT          NOT NULL
                    REFERENCES charger(charger_id) ON UPDATE CASCADE ON DELETE RESTRICT,
    start_time      TIMESTAMP    NOT NULL DEFAULT now(),
    end_time        TIMESTAMP,
    start_pct       NUMERIC(5,2) NOT NULL CHECK (start_pct BETWEEN 0 AND 100),
    target_pct      SMALLINT     NOT NULL DEFAULT 80 CHECK (target_pct BETWEEN 1 AND 100),
    end_pct         NUMERIC(5,2) CHECK (end_pct BETWEEN 0 AND 100),
    energy_kwh      NUMERIC(7,2) CHECK (energy_kwh >= 0),
    rate_applied    NUMERIC(6,2),
    amount          NUMERIC(8,2) CHECK (amount >= 0),
    status          VARCHAR(10)  NOT NULL DEFAULT 'ACTIVE'
                    CHECK (status IN ('ACTIVE','COMPLETED','ABORTED')),
    CONSTRAINT chk_session_end CHECK (
        (status = 'ACTIVE' AND end_time IS NULL) OR
        (status <> 'ACTIVE' AND end_time IS NOT NULL AND end_time >= start_time))
);

-- ---------------------------------------------------------------------
-- 10. PAYMENT  (1:1 with charging_session)
-- ---------------------------------------------------------------------
CREATE TABLE payment (
    payment_id       SERIAL PRIMARY KEY,
    session_id       INT          NOT NULL UNIQUE
                     REFERENCES charging_session(session_id) ON UPDATE CASCADE ON DELETE RESTRICT,
    amount           NUMERIC(8,2) NOT NULL CHECK (amount >= 0),
    points_redeemed  INT          NOT NULL DEFAULT 0 CHECK (points_redeemed >= 0),
    discount         NUMERIC(8,2) NOT NULL DEFAULT 0 CHECK (discount >= 0),
    paid_amount      NUMERIC(8,2) NOT NULL DEFAULT 0,
    method           VARCHAR(6)   CHECK (method IN ('WALLET','UPI','CARD')),
    status           VARCHAR(8)   NOT NULL DEFAULT 'PENDING'
                     CHECK (status IN ('PENDING','SUCCESS','FAILED','REFUNDED')),
    txn_ref          VARCHAR(30)  UNIQUE,
    created_at       TIMESTAMP    NOT NULL DEFAULT now(),
    paid_at          TIMESTAMP,
    CONSTRAINT chk_paid_amount CHECK (paid_amount = amount - discount AND discount <= amount),
    CONSTRAINT chk_success_fields CHECK (status <> 'SUCCESS' OR (method IS NOT NULL AND paid_at IS NOT NULL))
);

-- ---------------------------------------------------------------------
-- 11. CHARGING_QUEUE
-- ---------------------------------------------------------------------
CREATE TABLE charging_queue (
    queue_id    SERIAL PRIMARY KEY,
    station_id  INT         NOT NULL
                REFERENCES station(station_id) ON UPDATE CASCADE ON DELETE CASCADE,
    user_id     INT         NOT NULL
                REFERENCES app_user(user_id) ON UPDATE CASCADE ON DELETE CASCADE,
    vehicle_id  INT         NOT NULL
                REFERENCES vehicle(vehicle_id) ON UPDATE CASCADE ON DELETE CASCADE,
    joined_at   TIMESTAMP   NOT NULL DEFAULT now(),
    status      VARCHAR(8)  NOT NULL DEFAULT 'WAITING'
                CHECK (status IN ('WAITING','NOTIFIED','SERVED','LEFT')),
    updated_at  TIMESTAMP   NOT NULL DEFAULT now()
);

-- ---------------------------------------------------------------------
-- 12. MAINTENANCE_RECORD  (fault history + maintenance)
-- ---------------------------------------------------------------------
CREATE TABLE maintenance_record (
    maint_id       SERIAL PRIMARY KEY,
    charger_id     INT          NOT NULL
                   REFERENCES charger(charger_id) ON UPDATE CASCADE ON DELETE CASCADE,
    kind           VARCHAR(10)  NOT NULL CHECK (kind IN ('FAULT','PREVENTIVE')),
    fault_code     VARCHAR(10),
    description    VARCHAR(300) NOT NULL,
    reported_by    INT
                   REFERENCES app_user(user_id) ON UPDATE CASCADE ON DELETE SET NULL,
    reported_at    TIMESTAMP    NOT NULL DEFAULT now(),
    scheduled_for  TIMESTAMP,
    status         VARCHAR(12)  NOT NULL DEFAULT 'REPORTED'
                   CHECK (status IN ('REPORTED','SCHEDULED','IN_PROGRESS','COMPLETED')),
    completed_at   TIMESTAMP,
    CONSTRAINT chk_fault_code CHECK (kind <> 'FAULT' OR fault_code IS NOT NULL),
    CONSTRAINT chk_completed  CHECK (status <> 'COMPLETED' OR completed_at IS NOT NULL)
);

-- ---------------------------------------------------------------------
-- 13. COMPLAINT  (emergencies are category EMERGENCY)
-- ---------------------------------------------------------------------
CREATE TABLE complaint (
    complaint_id    SERIAL PRIMARY KEY,
    complaint_code  VARCHAR(20)  UNIQUE,                     -- set by trigger
    user_id         INT          NOT NULL
                    REFERENCES app_user(user_id) ON UPDATE CASCADE ON DELETE RESTRICT,
    station_id      INT
                    REFERENCES station(station_id) ON UPDATE CASCADE ON DELETE SET NULL,
    charger_id      INT
                    REFERENCES charger(charger_id) ON UPDATE CASCADE ON DELETE SET NULL,
    category        VARCHAR(14)  NOT NULL
                    CHECK (category IN ('BILLING','CHARGER_FAULT','BOOKING','SAFETY','EMERGENCY','OTHER')),
    priority        VARCHAR(8)   NOT NULL DEFAULT 'MEDIUM'
                    CHECK (priority IN ('LOW','MEDIUM','HIGH','CRITICAL')),
    subject         VARCHAR(120) NOT NULL,
    description     TEXT         NOT NULL,
    image_path      VARCHAR(200),
    latitude        NUMERIC(9,6),
    longitude       NUMERIC(9,6),
    status          VARCHAR(12)  NOT NULL DEFAULT 'OPEN'
                    CHECK (status IN ('OPEN','IN_PROGRESS','RESOLVED','CLOSED')),
    resolution      TEXT,
    handled_by      INT
                    REFERENCES app_user(user_id) ON UPDATE CASCADE ON DELETE SET NULL,
    created_at      TIMESTAMP    NOT NULL DEFAULT now(),
    updated_at      TIMESTAMP    NOT NULL DEFAULT now(),
    CONSTRAINT chk_resolution CHECK (status NOT IN ('RESOLVED','CLOSED') OR resolution IS NOT NULL)
);

-- ---------------------------------------------------------------------
-- 14. WALLET_TXN  (ledger for money and reward points)
-- ---------------------------------------------------------------------
CREATE TABLE wallet_txn (
    txn_id        SERIAL PRIMARY KEY,
    user_id       INT          NOT NULL
                  REFERENCES app_user(user_id) ON UPDATE CASCADE ON DELETE RESTRICT,
    amount_delta  NUMERIC(9,2) NOT NULL DEFAULT 0,
    points_delta  INT          NOT NULL DEFAULT 0,
    txn_type      VARCHAR(8)   NOT NULL
                  CHECK (txn_type IN ('TOPUP','PAYMENT','REWARD','REDEEM','REFUND')),
    payment_id    INT
                  REFERENCES payment(payment_id) ON UPDATE CASCADE ON DELETE SET NULL,
    note          VARCHAR(120),
    created_at    TIMESTAMP    NOT NULL DEFAULT now(),
    CONSTRAINT chk_nonzero CHECK (amount_delta <> 0 OR points_delta <> 0)
);

-- ---------------------------------------------------------------------
-- 15. NOTIFICATION
-- ---------------------------------------------------------------------
CREATE TABLE notification (
    notif_id    SERIAL PRIMARY KEY,
    user_id     INT          NOT NULL
                REFERENCES app_user(user_id) ON UPDATE CASCADE ON DELETE CASCADE,
    kind        VARCHAR(12)  NOT NULL DEFAULT 'INFO'
                CHECK (kind IN ('INFO','QUEUE','FAULT','BOOKING','PAYMENT','EMERGENCY','COMPLAINT')),
    message     VARCHAR(300) NOT NULL,
    is_read     BOOLEAN      NOT NULL DEFAULT FALSE,
    created_at  TIMESTAMP    NOT NULL DEFAULT now()
);

-- ---------------------------------------------------------------------
-- APP_SETTING  (admin-managed key/value configuration)
-- ---------------------------------------------------------------------
CREATE TABLE app_setting (
    setting_key    VARCHAR(40)  PRIMARY KEY,
    setting_value  VARCHAR(100) NOT NULL,
    description    VARCHAR(200)
);

-- =====================================================================
-- INDEXES  (justified in the report)
-- =====================================================================
CREATE INDEX idx_station_city            ON station(city);
CREATE INDEX idx_station_operator        ON station(operator_id);
CREATE INDEX idx_charger_station_status  ON charger(station_id, status);
CREATE INDEX idx_vehicle_owner           ON vehicle(owner_id);
CREATE INDEX idx_res_charger_time        ON reservation(charger_id, start_time);
CREATE INDEX idx_res_user                ON reservation(user_id, start_time DESC);
CREATE INDEX idx_session_user_time       ON charging_session(user_id, start_time DESC);
CREATE INDEX idx_session_charger_time    ON charging_session(charger_id, start_time);
-- at most ONE active session per charger (concurrency guard)
CREATE UNIQUE INDEX uq_active_session_per_charger
       ON charging_session(charger_id) WHERE status = 'ACTIVE';
-- a user may hold only one live queue entry per station
CREATE UNIQUE INDEX uq_live_queue_entry
       ON charging_queue(station_id, user_id) WHERE status IN ('WAITING','NOTIFIED');
CREATE INDEX idx_queue_station_status    ON charging_queue(station_id, status, joined_at);
CREATE INDEX idx_maint_charger           ON maintenance_record(charger_id, reported_at DESC);
CREATE INDEX idx_complaint_status_prio   ON complaint(status, priority);
CREATE INDEX idx_complaint_user          ON complaint(user_id);
CREATE INDEX idx_wallet_user             ON wallet_txn(user_id);
CREATE INDEX idx_notif_user_unread       ON notification(user_id) WHERE is_read = FALSE;
