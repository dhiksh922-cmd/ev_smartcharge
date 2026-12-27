# EV SmartCharge - EV Charging Station Management System

Flask + PostgreSQL 16 (psycopg 3, no ORM). 16 tables, 59 stored procedures/functions, 7 triggers, 5 views, role-based access (User, Operator, Admin).

## 1. Setup (Windows / VS Code)

1. Install PostgreSQL 16 and note the `postgres` password. Install Python 3.10+.
2. Open this folder in VS Code, then in the terminal:

```
python -m venv .venv
.\.venv\Scripts\Activate.ps1
python -m pip install -r requirements.txt
$env:EV_ADMIN_PASSWORD = Read-Host "Enter PostgreSQL password"
python setup_db.py
python app.py
```

For macOS/Linux, activate with `source .venv/bin/activate` and set the password with `export EV_ADMIN_PASSWORD=...`.

3. Open http://127.0.0.1:5071

Run `python setup_db.py` once for the initial database setup. On later runs, start with `python app.py`. The `--reset` option deletes and rebuilds the database, so use it only when you intend to discard existing data.

`setup_db.py` creates the database, runs `sql/01` to `sql/07` in order, and sets every demo password to `Demo@123`.
Internet is needed in the browser for maps (Leaflet), charts (Chart.js), fonts and the QR camera scanner.

Optional environment variables: `EV_DB_HOST`, `EV_DB_PORT`, `EV_DB_NAME`, `EV_APP_USER`, `EV_APP_PASSWORD`, `EV_ADMIN_USER`, `EV_ADMIN_PASSWORD`, `SECRET_KEY`.

## 2. Demo accounts (password `Demo@123`)

- Driver:   arjun.krishnan@example.com
- Operator: op1@evsmartcharge.in
- Admin:    admin1@evsmartcharge.in

## 3. Features by role

Driver: nearby stations with filters, station detail, booking, queue with wait estimate, recommender, route planner, cost comparison, QR/code scan, live charging simulation, payment with wallet/points, receipts, vehicles, battery log with tips, complaints with photo, emergency help, notifications.
Operator: own stations, chargers, tariff slots, amenities, bookings (cancel/no-show), stop sessions, fault reporting, maintenance scheduling, simulated fault scan, complaint handling.
Admin: user management, station verification, complaints, reports, database explorer (constraints, routines, triggers), EXPLAIN ANALYZE, read-only SQL console, concurrency demo, settings (including charging simulation speed).

## 4. Viva demo script (about 6 minutes)

1. Log in as driver, open Stations, filter by connector, open a station.
2. Book a charger, then try to book the same slot again: the trigger/constraint rejects it.
3. Scan a charger, start a session, watch progress, stop, pay, open the receipt. Show wallet points earned.
4. Log in as operator, report a fault on a charger: the trigger blocks it and notifies.
5. Log in as admin, Database page: show constraints, triggers, procedures. Run EXPLAIN ANALYZE. Run a SELECT in the SQL console and show that a write is refused.
6. Concurrency page: two connections race for one charger; one waits on `FOR UPDATE`, the other is rejected by the partial unique index.

## 5. Project layout

```
app.py core.py db.py config.py menus.py     application core
views_user.py views_ops.py views_admin.py   routes by role
sql/01_schema ... 07_seed                   database (run in order)
templates/ static/                          UI
DOCUMENTATION.md                            ER, normalisation, design notes
```
