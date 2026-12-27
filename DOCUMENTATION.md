# EV SmartCharge - Database Documentation

## 1. Entities (16 tables)

- app_user(user_id PK, full_name, email UNIQUE, phone, password_hash, role CHECK USER/OPERATOR/ADMIN, is_active, created_at)
- vehicle(vehicle_id PK, owner_id FK app_user, reg_no UNIQUE, make, model, year, battery_capacity_kwh, rated_range_km, connector_type)
- battery_log(vehicle_id FK, log_no, logged_at, battery_pct, odometer_km, soh_pct, source) PK(vehicle_id, log_no) - weak entity of vehicle
- station(station_id PK, operator_id FK app_user, name, address, city, latitude, longitude, open_time, close_time, is_verified)
- charger(charger_id PK, station_id FK, charger_code UNIQUE, connector_type, current_type, power_kw, status, qr_token UNIQUE, installed_on, last_maintenance_on)
- tariff_slot(station_id FK, slot_no, start_hour, end_hour, rate_per_kwh, label) PK(station_id, slot_no) - weak entity of station
- station_amenity(station_id FK, amenity_name, amenity_type, distance_m, latitude, longitude) - weak entity of station
- reservation(reservation_id PK, user_id FK, vehicle_id FK, charger_id FK, start_time, end_time, target_pct, est_cost, status)
- charging_queue(queue_id PK, station_id FK, user_id FK, vehicle_id FK, joined_at, status)
- charging_session(session_id PK, reservation_id FK null, user_id FK, vehicle_id FK, charger_id FK, start_time, end_time, start_pct, target_pct, end_pct, energy_kwh, rate_applied, amount, status)
- payment(payment_id PK, session_id FK UNIQUE, amount, points_redeemed, discount, paid_amount, method, status, txn_ref, created_at, paid_at)
- wallet_txn(txn_id PK, user_id FK, amount_delta, points_delta, txn_type, payment_id FK null, note, created_at)
- maintenance_record(maint_id PK, charger_id FK, kind, fault_code, description, reported_by FK, reported_at, scheduled_for, status, completed_at)
- complaint(complaint_id PK, complaint_code UNIQUE, user_id FK, station_id FK, charger_id FK null, category, priority, subject, description, image_path, latitude, longitude, status, resolution, handled_by FK, created_at, updated_at)
- notification(notif_id PK, user_id FK, kind, message, is_read, created_at)
- app_setting(setting_key PK, setting_value, description)

## 2. Relationships (cardinality)

- app_user 1 - N vehicle, station (as operator), reservation, charging_session, complaint, notification, wallet_txn
- vehicle 1 - N battery_log, reservation, charging_session
- station 1 - N charger, tariff_slot, station_amenity, charging_queue, complaint
- charger 1 - N reservation, charging_session, maintenance_record
- reservation 1 - 0..1 charging_session
- charging_session 1 - 0..1 payment
- payment 1 - N wallet_txn

## 3. ER diagram (text)

```
app_user --< vehicle --< battery_log
   |            |
   |            +--< reservation >-- charger >-- station --< tariff_slot
   |                      |             |            |  \--< station_amenity
   +--< station (operator)|             |            +--< charging_queue >-- app_user
   |                      v             +--< maintenance_record
   +--< charging_session >-- reservation (optional)
   |         |
   |         +-- payment --< wallet_txn
   +--< complaint >-- station / charger
   +--< notification
```

## 4. Normalisation

- 1NF: all columns atomic; no repeating groups (tariff slots, amenities and battery readings are separate tables).
- 2NF: weak-entity tables have composite keys (tariff_slot, battery_log) and every non-key column depends on the whole key.
- 3NF: no transitive dependencies. Station details are not repeated in charger; user details are not repeated in session. Derived values are the only intentional denormalisation: charging_session.amount/rate_applied (price snapshot, so later tariff changes do not rewrite history) and payment.paid_amount.
- BCNF: every determinant is a candidate key (email, reg_no, charger_code, qr_token, complaint_code).

## 5. Integrity

- PK, FK, NOT NULL, UNIQUE, CHECK (percentages 0-100, role/status enumerations, power > 0, end > start).
- Partial unique indexes: `uq_active_session_per_charger` (one active session per charger), `uq_live_queue_entry` (one live queue entry per user per station).
- Triggers: reservation overlap guard, charger status follows session, payment awards reward points, tariff slots may not overlap, complaint code generation and notification, fault auto-blocks the charger.
- Concurrency: `SELECT ... FOR UPDATE` on the charger row inside reservation/session procedures; the app retries deadlocks and serialization failures.

## 6. Stored logic

Functions: fn_authenticate (SECURITY DEFINER), fn_haversine_km, fn_estimate_cost, fn_rate_at, fn_recommend_stations, fn_stations_on_route, fn_compare_costs, fn_queue_position, fn_queue_wait_minutes, fn_demand_by_hour, fn_maintenance_risk, fn_battery_tips, fn_wallet_balance, fn_reward_points.
Procedures: sp_register_user, sp_make_reservation, sp_cancel_reservation, sp_start_session, sp_end_session, sp_pay_session, sp_join_queue, sp_file_complaint, sp_report_fault, sp_simulate_fault_scan, and the station/charger/tariff/vehicle management set.
Views: v_station_overview, v_user_charging_history, v_operator_revenue, v_charger_utilisation, v_open_complaints.

## 7. Security

- Passwords hashed (Werkzeug); the application role `ev_app` cannot SELECT `password_hash`; login goes through `fn_authenticate`.
- Role `ev_report` reads views only. Admin SQL console is SELECT-only, in a read-only transaction with a 3 s timeout.
- CSRF token on every POST, login lockout (5 attempts / 5 minutes), validated image uploads, security headers, parameterised queries throughout.

## 8. Simulation note

Charging progress is computed from the database clock: minutes elapsed since start multiplied by the `sim_minutes_per_second` setting (default 1).
