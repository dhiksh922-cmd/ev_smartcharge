"""Administrator pages: overview, users, station verification, complaints, reports, DB explorer, settings."""
import re
import threading
import time

import psycopg
from flask import render_template, request, redirect, url_for, flash, session, abort

import config
import core
import db
from core import act, uid, login_required, to_int, to_num

A = ("ADMIN",)

# tables the explorer may show (never app_user.password_hash)
TABLES = ["app_user", "station", "station_amenity", "tariff_slot", "charger", "vehicle", "battery_log", "reservation",
          "charging_session", "payment", "charging_queue", "maintenance_record", "complaint", "wallet_txn", "notification", "app_setting"]
VIEWS = ["v_station_overview", "v_user_charging_history", "v_operator_revenue", "v_charger_utilisation", "v_open_complaints"]
PLANS = {
    "stations_city": ("Stations in one city (uses idx_station_city)", "SELECT station_id, name FROM station WHERE city = 'Coimbatore'"),
    "user_history": ("One driver's recent sessions (uses idx_session_user_time)", "SELECT session_id, start_time, energy_kwh FROM charging_session WHERE user_id = 10 ORDER BY start_time DESC LIMIT 10"),
    "active_session": ("Is a charger busy? (partial unique index)", "SELECT session_id FROM charging_session WHERE charger_id = 1 AND status = 'ACTIVE'"),
    "live_queue": ("Who is waiting at a station (idx_queue_station_status)", "SELECT queue_id, user_id FROM charging_queue WHERE station_id = 1 AND status = 'WAITING' ORDER BY joined_at"),
    "booking_clash": ("Booking clash check on one charger (idx_res_charger_time)", "SELECT reservation_id FROM reservation WHERE charger_id = 5 AND status = 'BOOKED' AND start_time < now() + INTERVAL '1 day'"),
    "revenue_join": ("Revenue per station, 4-table join", "SELECT st.name, SUM(p.paid_amount) FROM payment p JOIN charging_session cs USING (session_id) JOIN charger ch USING (charger_id) JOIN station st ON st.station_id = ch.station_id WHERE p.status = 'SUCCESS' GROUP BY st.name ORDER BY 2 DESC LIMIT 5"),
}


def register(app):
    @app.route("/admin")
    @login_required(*A)
    def admin_dashboard():
        k = db.one("""SELECT (SELECT COUNT(*) FROM app_user WHERE role = 'USER') AS drivers,
                             (SELECT COUNT(*) FROM app_user WHERE role = 'OPERATOR') AS operators,
                             (SELECT COUNT(*) FROM station WHERE is_verified) AS stations,
                             (SELECT COUNT(*) FROM station WHERE NOT is_verified) AS pending,
                             (SELECT COUNT(*) FROM charger) AS chargers,
                             (SELECT COUNT(*) FROM charging_session WHERE status = 'ACTIVE') AS live,
                             (SELECT COUNT(*) FROM charging_session WHERE start_time::DATE = CURRENT_DATE) AS today,
                             (SELECT COALESCE(SUM(paid_amount), 0)::float FROM payment WHERE status = 'SUCCESS' AND paid_at >= now() - INTERVAL '30 days') AS revenue,
                             (SELECT COUNT(*) FROM v_open_complaints) AS complaints""")
        status = db.q("SELECT status, COUNT(*) AS n FROM charger GROUP BY status ORDER BY status")
        daily = db.q("""SELECT start_time::DATE AS day, COUNT(*) AS sessions FROM charging_session WHERE start_time >= CURRENT_DATE - 13
                         GROUP BY 1 ORDER BY 1""")
        urgent = db.q("""SELECT * FROM v_open_complaints WHERE priority IN ('HIGH','CRITICAL') OR category = 'EMERGENCY'
                          ORDER BY CASE priority WHEN 'CRITICAL' THEN 0 ELSE 1 END, created_at LIMIT 6""")
        pending = db.q("SELECT station_id, name, city, operator_name FROM v_station_overview WHERE NOT is_verified ORDER BY name LIMIT 6")
        return render_template("admin/dashboard.html", k=k, status=status, daily=daily, urgent=urgent, pending=pending)

    @app.route("/admin/users")
    @login_required(*A)
    def admin_users():
        f = request.args
        where, args = ["TRUE"], []
        if f.get("role") in ("USER", "OPERATOR", "ADMIN"):
            where.append("u.role = %s"); args.append(f["role"])
        if f.get("q"):
            where.append("(u.full_name ILIKE %s OR u.email ILIKE %s)"); args += [f"%{f['q']}%"] * 2
        rows = db.q(f"""SELECT u.user_id, u.full_name, u.email, u.phone, u.role, u.is_active, u.created_at,
                               (SELECT COUNT(*) FROM charging_session s WHERE s.user_id = u.user_id) AS sessions,
                               (SELECT COUNT(*) FROM station s WHERE s.operator_id = u.user_id) AS stations
                          FROM app_user u WHERE {' AND '.join(where)} ORDER BY u.role, u.user_id LIMIT 150""", args)
        return render_template("admin/users.html", rows=rows, f=f)

    @app.route("/admin/users/<int:user_id>/active", methods=["POST"])
    @login_required(*A)
    def admin_user_active(user_id):
        on = request.form.get("active") == "1"
        act(lambda: db.call("sp_set_user_active", uid(), user_id, on), "Account activated." if on else "Account deactivated.")
        return core.back("admin_users")

    @app.route("/admin/stations")
    @login_required(*A)
    def admin_stations():
        rows = db.q("SELECT * FROM v_station_overview ORDER BY is_verified, city, name")
        return render_template("admin/stations.html", rows=rows)

    @app.route("/admin/stations/<int:sid>/verify", methods=["POST"])
    @login_required(*A)
    def admin_verify(sid):
        on = request.form.get("verified") == "1"
        act(lambda: db.call("sp_verify_station", uid(), sid, on), "Station verified and live." if on else "Station hidden from drivers.")
        return redirect(url_for("admin_stations"))

    @app.route("/admin/complaints")
    @login_required(*A)
    def admin_complaints():
        f = request.args
        where, args = ["TRUE"], []
        if f.get("status") in ("OPEN", "IN_PROGRESS", "RESOLVED", "CLOSED"):
            where.append("c.status = %s"); args.append(f["status"])
        if f.get("category"):
            where.append("c.category = %s"); args.append(f["category"])
        rows = db.q(f"""SELECT c.*, s.name AS station_name, u.full_name AS complainant FROM complaint c LEFT JOIN station s USING (station_id)
                          JOIN app_user u ON u.user_id = c.user_id WHERE {' AND '.join(where)}
                         ORDER BY (c.status IN ('OPEN','IN_PROGRESS')) DESC,
                                  CASE c.priority WHEN 'CRITICAL' THEN 0 WHEN 'HIGH' THEN 1 WHEN 'MEDIUM' THEN 2 ELSE 3 END, c.created_at DESC LIMIT 100""", args)
        return render_template("operator/complaints.html", rows=rows, admin=True, f=f)

    @app.route("/admin/reports")
    @login_required(*A)
    def admin_reports():
        by_station = db.q("""SELECT station_name, city, SUM(revenue)::float AS revenue, SUM(sessions) AS sessions, SUM(energy_kwh)::float AS kwh
                               FROM v_operator_revenue WHERE day >= CURRENT_DATE - 29 GROUP BY station_name, city ORDER BY revenue DESC LIMIT 10""")
        daily = db.q("""SELECT day, SUM(revenue)::float AS revenue, SUM(sessions) AS sessions FROM v_operator_revenue
                         WHERE day >= CURRENT_DATE - 29 GROUP BY day ORDER BY day""")
        util = db.q("SELECT * FROM v_charger_utilisation ORDER BY utilisation_pct DESC")
        hours = db.q("""SELECT EXTRACT(HOUR FROM start_time)::INT AS h, COUNT(*) AS n FROM charging_session GROUP BY 1 ORDER BY 1""")
        methods = db.q("SELECT method, COUNT(*) AS n, SUM(paid_amount)::float AS total FROM payment WHERE status = 'SUCCESS' GROUP BY method ORDER BY n DESC")
        risk = db.q("SELECT * FROM fn_maintenance_risk() ORDER BY risk_score DESC LIMIT 8")
        return render_template("admin/reports.html", by_station=by_station, daily=daily, top=util[:8], low=util[-5:][::-1], hours=hours, methods=methods, risk=risk)

    # ------------------------------------------------------------------ DB explorer (viva helper)
    @app.route("/admin/db")
    @login_required(*A)
    def admin_db():
        counts = [dict(name=t, n=db.val(f'SELECT COUNT(*) FROM "{t}"')) for t in TABLES]
        name = request.args.get("table")
        sample = cols = None
        if name in TABLES + VIEWS:
            cols = db.q("""SELECT column_name, data_type, is_nullable, column_default FROM information_schema.columns
                            WHERE table_schema = 'public' AND table_name = %s ORDER BY ordinal_position""", (name,))
            visible = [c["column_name"] for c in cols if c["column_name"] != "password_hash"]
            sample = db.q("SELECT " + ", ".join(f'"{c}"' for c in visible) + f' FROM "{name}" LIMIT 25')
            cols = [c for c in cols if c["column_name"] != "password_hash"]
        cons = db.q("""SELECT conrelid::regclass::text AS tbl, conname, contype, pg_get_constraintdef(oid) AS def FROM pg_constraint
                        WHERE connamespace = 'public'::regnamespace AND contype IN ('p','f','c','u') ORDER BY 1, contype, 2""")
        routines = db.q("""SELECT p.proname AS name, CASE p.prokind WHEN 'p' THEN 'procedure' ELSE 'function' END AS kind
                             FROM pg_proc p WHERE p.pronamespace = 'public'::regnamespace ORDER BY 2, 1""")
        trigs = db.q("""SELECT tgrelid::regclass::text AS tbl, tgname FROM pg_trigger WHERE NOT tgisinternal ORDER BY 1, 2""")
        return render_template("admin/db.html", counts=counts, views=VIEWS, name=name, cols=cols, sample=sample, cons=cons, routines=routines,
                               trigs=trigs, plans=PLANS, sql=request.args.get("sql", ""), result=session.pop("sqlres", None))

    @app.route("/admin/db/plan", methods=["POST"])
    @login_required(*A)
    def admin_plan():
        key = request.form.get("plan")
        if key not in PLANS:
            abort(400)
        sql = PLANS[key][1]
        c = db.conn()
        try:
            plan = [list(r.values())[0] for r in c.execute("EXPLAIN (ANALYZE, BUFFERS, COSTS OFF) " + sql).fetchall()]
            c.rollback()
        except psycopg.Error as e:
            db.rollback()
            plan = [db.friendly_error(e)]
        session["sqlres"] = dict(kind="plan", title=PLANS[key][0], sql=sql, text="\n".join(plan))
        return redirect(url_for("admin_db") + "#console")

    @app.route("/admin/db/sql", methods=["POST"])
    @login_required(*A)
    def admin_sql():
        sql = request.form.get("sql", "").strip().rstrip(";")
        res = dict(kind="sql", sql=sql)
        if not re.match(r"(?is)^\s*(select|with|explain)\b", sql) or ";" in sql or re.search(r"(?i)\b(insert|update|delete|drop|alter|truncate|create|grant|revoke|call|copy|set|do)\b", sql):
            res["error"] = "Only a single read-only SELECT statement is allowed here."
        else:
            c = db.conn()
            try:
                c.execute("SET LOCAL transaction_read_only = on")
                c.execute("SET LOCAL statement_timeout = 3000")
                cur = c.execute(sql)
                rows = cur.fetchmany(100)
                res["cols"] = [d.name for d in cur.description]
                res["rows"] = [[("" if v is None else str(v)) for v in r.values()] for r in rows]
            except psycopg.Error as e:
                res["error"] = getattr(getattr(e, "diag", None), "message_primary", None) or "Query failed."
            finally:
                db.rollback()
        session["sqlres"] = res
        return redirect(url_for("admin_db") + "#console")

    @app.route("/admin/db/concurrency", methods=["POST"])
    @login_required(*A)
    def admin_concurrency():
        """Two drivers scan the same charger at the same moment. Everything is rolled back afterwards."""
        pair = db.q("""SELECT u.user_id, v.vehicle_id, v.connector_type FROM app_user u JOIN vehicle v ON v.owner_id = u.user_id
                        WHERE u.role = 'USER' AND NOT EXISTS (SELECT 1 FROM charging_session s WHERE s.user_id = u.user_id AND s.status = 'ACTIVE')
                          AND v.connector_type = 'CCS2' ORDER BY u.user_id LIMIT 2""")
        ch = db.one("""SELECT c.charger_code, c.qr_token::text AS token FROM charger c JOIN station s USING (station_id)
                        WHERE c.status = 'AVAILABLE' AND c.connector_type = 'CCS2' AND s.is_verified
                          AND NOT EXISTS (SELECT 1 FROM reservation r WHERE r.charger_id = c.charger_id AND r.status = 'BOOKED' AND r.start_time <= now() + INTERVAL '30 minutes' AND r.end_time > now())
                        ORDER BY c.charger_id LIMIT 1""")
        log = []
        if len(pair) < 2 or not ch:
            log.append("Could not find two idle CCS2 drivers and a free CCS2 charger for the demo.")
        else:
            t0 = time.time()
            stamp = lambda: f"{time.time() - t0:4.1f}s"
            a, b = db.connect(), db.connect()
            out = {}

            def second():
                try:
                    out["start"] = time.time() - t0
                    b.execute("CALL sp_start_session(%s, %s, %s, 20, 80, NULL)", (pair[1]["user_id"], ch["token"], pair[1]["vehicle_id"]))
                    out["ok"] = True
                except psycopg.Error as e:
                    out["ok"], out["msg"] = False, e.diag.message_primary
                out["end"] = time.time() - t0

            try:
                a.execute("CALL sp_start_session(%s, %s, %s, 20, 80, NULL)", (pair[0]["user_id"], ch["token"], pair[0]["vehicle_id"]))
                log.append(f"[{stamp()}] Driver A starts charging at {ch['charger_code']}. The charger row is now locked (SELECT ... FOR UPDATE).")
                th = threading.Thread(target=second)
                th.start()
                log.append(f"[{stamp()}] Driver B scans the same QR at the same moment. Their request has to wait for A's transaction.")
                time.sleep(1.2)
                log.append(f"[{stamp()}] B is still waiting: {'yes, blocked' if th.is_alive() else 'no'}.")
                a.commit()                                  # A commits so B sees the charger as OCCUPIED
                th.join(timeout=6)
                log.append(f"[{stamp()}] A commits. B's request continues and now sees the charger is taken.")
                if out.get("ok") is False:
                    log.append(f"[{stamp()}] B is rejected with: \"{out['msg']}\". Exactly one session exists, no double booking.")
                else:
                    log.append(f"[{stamp()}] Unexpected: B was not rejected.")
                n = a.execute("SELECT COUNT(*) AS n FROM charging_session WHERE charger_id = (SELECT charger_id FROM charger WHERE charger_code = %s) AND status = 'ACTIVE'", (ch["charger_code"],)).fetchone()["n"]
                log.append(f"[{stamp()}] Active sessions on this charger: {n} (the partial unique index uq_active_session_per_charger also guarantees this).")
            finally:
                # clean up: end A's demo session as an abort so the data stays tidy
                try:
                    sid = a.execute("SELECT session_id FROM charging_session WHERE user_id = %s AND status = 'ACTIVE'", (pair[0]["user_id"],)).fetchone()["session_id"]
                    a.execute("CALL sp_end_session(%s, %s, 20, 1, TRUE, NULL)", (pair[0]["user_id"], sid))
                    a.commit()
                    log.append(f"[{stamp()}] Demo session aborted and the charger released.")
                except psycopg.Error:
                    a.rollback()
                b.rollback(); a.close(); b.close()
        session["sqlres"] = dict(kind="plan", title="Concurrency demo: two drivers, one charger", sql="", text="\n".join(log))
        return redirect(url_for("admin_db") + "#console")

    @app.route("/admin/settings", methods=["GET", "POST"])
    @login_required(*A)
    def admin_settings():
        if request.method == "POST":
            for k, v in request.form.items():
                if k.startswith("s_"):
                    if not act(lambda: db.call("sp_set_setting", uid(), k[2:], v.strip())):
                        break
            else:
                flash("Settings saved.", "success")
            return redirect(url_for("admin_settings"))
        return render_template("admin/settings.html", rows=db.q("SELECT * FROM app_setting ORDER BY setting_key"))
