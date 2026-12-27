"""Operator pages (admins can use the station-management pages too)."""
from datetime import datetime, date, timedelta

from flask import render_template, request, redirect, url_for, flash, session, abort

import core
import db
from core import act, uid, login_required, to_int, to_num

OP = ("OPERATOR",)
OPA = ("OPERATOR", "ADMIN")


def my_scope():
    """SQL fragment + args limiting rows to the stations this account manages (admins see everything)."""
    if session["role"] == "ADMIN":
        return "TRUE", []
    return "st.operator_id = %s", [uid()]


def register(app):
    @app.route("/operator")
    @login_required(*OP)
    def operator_dashboard():
        cond, a = my_scope()
        k = db.one(f"""SELECT COUNT(DISTINCT st.station_id) AS stations, COUNT(ch.charger_id) AS chargers,
                              COUNT(*) FILTER (WHERE ch.status = 'AVAILABLE') AS free,
                              COUNT(*) FILTER (WHERE ch.status = 'OCCUPIED') AS busy,
                              COUNT(*) FILTER (WHERE ch.status IN ('FAULTY','MAINTENANCE','OFFLINE')) AS down
                         FROM station st LEFT JOIN charger ch ON ch.station_id = st.station_id WHERE {cond}""", a)
        rev = db.q("""SELECT day, SUM(revenue)::float AS revenue, SUM(sessions) AS sessions, SUM(energy_kwh)::float AS kwh
                        FROM v_operator_revenue WHERE operator_id = %s AND day >= CURRENT_DATE - 13 GROUP BY day ORDER BY day""", (uid(),))
        month = db.one("""SELECT COALESCE(SUM(revenue), 0)::float AS revenue, COALESCE(SUM(sessions), 0) AS sessions, COALESCE(SUM(energy_kwh), 0)::float AS kwh
                            FROM v_operator_revenue WHERE operator_id = %s AND day >= CURRENT_DATE - 29""", (uid(),))
        stations = db.q("SELECT * FROM v_station_overview WHERE operator_id = %s ORDER BY name", (uid(),))
        chs = core.chargers_by_station([s["station_id"] for s in stations])
        for s in stations:
            s["chargers"] = chs.get(s["station_id"], [])
        risk = [r for r in db.q("SELECT * FROM fn_maintenance_risk() ORDER BY risk_score DESC")
                if r["station_id"] in {s["station_id"] for s in stations}][:5]
        today = db.q(f"""SELECT r.*, ch.charger_code, st.name AS station_name, u.full_name FROM reservation r JOIN charger ch USING (charger_id)
                          JOIN station st ON st.station_id = ch.station_id JOIN app_user u ON u.user_id = r.user_id
                         WHERE {cond} AND r.status = 'BOOKED' AND r.start_time::DATE = CURRENT_DATE AND r.end_time > now() ORDER BY r.start_time LIMIT 8""", a)
        open_c = db.val("SELECT COUNT(*) FROM v_open_complaints WHERE operator_id = %s", (uid(),))
        live = db.val(f"""SELECT COUNT(*) FROM charging_session cs JOIN charger ch USING (charger_id) JOIN station st ON st.station_id = ch.station_id
                           WHERE cs.status = 'ACTIVE' AND {cond}""", a)
        return render_template("operator/dashboard.html", k=k, rev=rev, month=month, stations=stations, risk=risk, today=today,
                               open_c=open_c, live=live)

    # ---------------------------------------------------------------- stations
    @app.route("/operator/stations")
    @login_required(*OP)
    def op_stations():
        rows = db.q("SELECT * FROM v_station_overview WHERE operator_id = %s ORDER BY name", (uid(),))
        return render_template("operator/stations.html", rows=rows)

    @app.route("/operator/stations/add", methods=["POST"])
    @login_required(*OP)
    def op_station_add():
        f = request.form
        lat, lng = to_num(f.get("lat")), to_num(f.get("lng"))
        if lat is None or lng is None:
            flash("Latitude and longitude must be numbers, for example 11.0168 and 76.9558.", "error")
            return redirect(url_for("op_stations"))
        r = act(lambda: db.call("sp_add_station", uid(), f.get("name", "").strip(), f.get("address", "").strip(), f.get("city", "").strip(),
                                lat, lng, f.get("open") or "00:00", f.get("close") or "23:59", None),
                "Station created. It goes live after an administrator verifies it.")
        return redirect(url_for("manage_station", sid=r["p_station_id"]) if r else url_for("op_stations"))

    @app.route("/manage/<int:sid>")
    @login_required(*OPA)
    def manage_station(sid):
        st = db.one("SELECT * FROM v_station_overview WHERE station_id = %s", (sid,))
        if not st or not db.val("SELECT fn_can_manage_station(%s, %s)", (uid(), sid)):
            abort(404)
        chargers = db.q("""SELECT c.*, (SELECT COUNT(*) FROM charging_session cs WHERE cs.charger_id = c.charger_id) AS sessions
                             FROM charger c WHERE station_id = %s ORDER BY charger_code""", (sid,))
        slots = db.q("SELECT * FROM tariff_slot WHERE station_id = %s ORDER BY start_hour", (sid,))
        amen = db.q("SELECT * FROM station_amenity WHERE station_id = %s ORDER BY distance_m", (sid,))
        hours = [r["lab"] for r in db.q("SELECT fn_label_at(%s, CURRENT_DATE + make_time(g, 0, 0)) AS lab FROM generate_series(0, 23) g ORDER BY g", (sid,))]
        return render_template("operator/manage.html", st=st, chargers=chargers, slots=slots, amen=amen, hours=hours,
                               connectors=core.CONNECTORS, nxt_slot=(max([s["slot_no"] for s in slots]) + 1) if slots else 1)

    def _to(sid):
        return redirect(url_for("manage_station", sid=sid))

    @app.route("/manage/<int:sid>/edit", methods=["POST"])
    @login_required(*OPA)
    def station_edit(sid):
        f = request.form
        lat, lng = to_num(f.get("lat")), to_num(f.get("lng"))
        if lat is None or lng is None:
            flash("Latitude and longitude must be numbers.", "error")
        else:
            act(lambda: db.call("sp_update_station", uid(), sid, f.get("name", "").strip(), f.get("address", "").strip(), f.get("city", "").strip(),
                                lat, lng, f.get("open") or "00:00", f.get("close") or "23:59"), "Station updated.")
        return _to(sid)

    @app.route("/manage/<int:sid>/delete", methods=["POST"])
    @login_required(*OPA)
    def station_delete(sid):
        ok = act(lambda: db.call("sp_delete_station", uid(), sid), "Station deleted.")
        return redirect(url_for("op_stations" if session["role"] == "OPERATOR" else "admin_stations") if ok else url_for("manage_station", sid=sid))

    @app.route("/manage/<int:sid>/charger/add", methods=["POST"])
    @login_required(*OPA)
    def charger_add(sid):
        f = request.form
        act(lambda: db.call("sp_add_charger", uid(), sid, f.get("code", "").strip().upper(), f.get("connector"), f.get("current"),
                            to_num(f.get("power")), None), "Charger added.")
        return _to(sid)

    @app.route("/manage/<int:sid>/charger/<int:cid>/edit", methods=["POST"])
    @login_required(*OPA)
    def charger_edit(sid, cid):
        f = request.form
        act(lambda: db.call("sp_update_charger", uid(), cid, f.get("connector"), to_num(f.get("power")), f.get("status")), "Charger updated.")
        return _to(sid)

    @app.route("/manage/<int:sid>/charger/<int:cid>/delete", methods=["POST"])
    @login_required(*OPA)
    def charger_delete(sid, cid):
        act(lambda: db.call("sp_delete_charger", uid(), cid), "Charger removed.")
        return _to(sid)

    @app.route("/manage/<int:sid>/tariff", methods=["POST"])
    @login_required(*OPA)
    def tariff_set(sid):
        f = request.form
        act(lambda: db.call("sp_set_tariff_slot", uid(), sid, to_int(f.get("slot")), to_int(f.get("start")), to_int(f.get("end")),
                            to_num(f.get("rate")), f.get("label")), "Tariff slot saved.")
        return _to(sid)

    @app.route("/manage/<int:sid>/tariff/<int:slot>/delete", methods=["POST"])
    @login_required(*OPA)
    def tariff_delete(sid, slot):
        act(lambda: db.call("sp_delete_tariff_slot", uid(), sid, slot), "Tariff slot removed.")
        return _to(sid)

    @app.route("/manage/<int:sid>/amenity/add", methods=["POST"])
    @login_required(*OPA)
    def amenity_add(sid):
        f = request.form
        act(lambda: db.call("sp_add_amenity", uid(), sid, f.get("name", "").strip(), f.get("type"), to_int(f.get("distance"), 0, 0)), "Amenity added.")
        return _to(sid)

    @app.route("/manage/<int:sid>/amenity/delete", methods=["POST"])
    @login_required(*OPA)
    def amenity_delete(sid):
        act(lambda: db.call("sp_delete_amenity", uid(), sid, request.form.get("name")), "Amenity removed.")
        return _to(sid)

    # ---------------------------------------------------------------- bookings, sessions, queue
    @app.route("/operator/bookings")
    @login_required(*OP)
    def op_bookings():
        cond, a = my_scope()
        rows = db.q(f"""SELECT r.*, ch.charger_code, st.name AS station_name, u.full_name, v.reg_no, now()::TIMESTAMP AS now_ts
                          FROM reservation r JOIN charger ch USING (charger_id) JOIN station st ON st.station_id = ch.station_id
                          JOIN app_user u ON u.user_id = r.user_id JOIN vehicle v ON v.vehicle_id = r.vehicle_id
                         WHERE {cond} AND (r.status = 'BOOKED' OR r.start_time > now() - INTERVAL '2 days')
                         ORDER BY (r.status = 'BOOKED') DESC, r.start_time DESC LIMIT 60""", a)
        live = db.q(f"""SELECT cs.*, ch.charger_code, ch.power_kw, st.name AS station_name, u.full_name, v.battery_capacity_kwh, v.reg_no,
                               now()::TIMESTAMP AS now_ts
                          FROM charging_session cs JOIN charger ch USING (charger_id) JOIN station st ON st.station_id = ch.station_id
                          JOIN app_user u ON u.user_id = cs.user_id JOIN vehicle v ON v.vehicle_id = cs.vehicle_id
                         WHERE cs.status = 'ACTIVE' AND {cond} ORDER BY cs.start_time""", a)
        for s in live:
            s["sim"] = core.sim_state(s)
        queues = db.q(f"""SELECT q.*, st.name AS station_name, u.full_name, v.reg_no,
                                 fn_queue_position(q.station_id, q.user_id) AS pos
                            FROM charging_queue q JOIN station st USING (station_id) JOIN app_user u ON u.user_id = q.user_id
                            JOIN vehicle v ON v.vehicle_id = q.vehicle_id
                           WHERE {cond} AND q.status IN ('WAITING','NOTIFIED') ORDER BY st.name, q.joined_at""", a)
        return render_template("operator/bookings.html", rows=rows, live=live, queues=queues)

    @app.route("/operator/booking/<int:rid>/<what>", methods=["POST"])
    @login_required(*OP)
    def op_booking_action(rid, what):
        if what == "cancel":
            act(lambda: db.call("sp_cancel_reservation", uid(), rid), "Booking cancelled and the driver was notified.")
        elif what == "noshow":
            act(lambda: db.call("sp_mark_no_show", uid(), rid), "Marked as no-show.")
        return redirect(url_for("op_bookings"))

    @app.route("/operator/session/<int:sid>/stop", methods=["POST"])
    @login_required(*OP)
    def op_session_stop(sid):
        s = db.one("""SELECT cs.*, ch.power_kw, v.battery_capacity_kwh, now()::TIMESTAMP AS now_ts FROM charging_session cs
                        JOIN charger ch USING (charger_id) JOIN vehicle v ON v.vehicle_id = cs.vehicle_id WHERE cs.session_id = %s AND cs.status = 'ACTIVE'""", (sid,))
        if not s:
            flash("That session is no longer active.", "info")
        else:
            sim = core.sim_state(s)
            act(lambda: db.call("sp_end_session", uid(), sid, sim["pct"], sim["sim_min"], not sim["done"], None), "Session stopped. The driver has been billed.", retry=True)
        return redirect(url_for("op_bookings"))

    # ---------------------------------------------------------------- maintenance
    @app.route("/operator/maintenance")
    @login_required(*OP)
    def op_maintenance():
        mine = db.q("SELECT station_id FROM station WHERE operator_id = %s", (uid(),))
        ids = {r["station_id"] for r in mine}
        risk = [r for r in db.q("SELECT * FROM fn_maintenance_risk() ORDER BY risk_score DESC") if r["station_id"] in ids]
        recs = db.q("""SELECT m.*, ch.charger_code, st.name AS station_name FROM maintenance_record m JOIN charger ch USING (charger_id)
                         JOIN station st ON st.station_id = ch.station_id WHERE st.operator_id = %s
                        ORDER BY (m.status <> 'COMPLETED') DESC, m.reported_at DESC LIMIT 60""", (uid(),))
        chargers = db.q("""SELECT ch.charger_id, ch.charger_code, ch.status, st.name AS station_name FROM charger ch JOIN station st USING (station_id)
                            WHERE st.operator_id = %s ORDER BY st.name, ch.charger_code""", (uid(),))
        return render_template("operator/maintenance.html", risk=risk, recs=recs, chargers=chargers)

    @app.route("/operator/maintenance/fault", methods=["POST"])
    @login_required(*OP)
    def op_fault():
        f = request.form
        act(lambda: db.call("sp_report_fault", uid(), to_int(f.get("charger_id")), f.get("code", "E000"), f.get("desc", "").strip() or "Fault reported", None),
            "Fault logged. The charger is blocked, affected bookings were cancelled and drivers notified.")
        return redirect(url_for("op_maintenance"))

    @app.route("/operator/maintenance/schedule", methods=["POST"])
    @login_required(*OP)
    def op_schedule():
        f = request.form
        when = core.parse_dt(f.get("date"), f.get("time"))
        if not when:
            flash("Choose a valid date and time.", "error")
        else:
            act(lambda: db.call("sp_schedule_maintenance", uid(), to_int(f.get("charger_id")), f.get("desc", "").strip() or "Preventive service", when, None),
                "Maintenance scheduled.")
        return redirect(url_for("op_maintenance"))

    @app.route("/operator/maintenance/<int:mid>/status", methods=["POST"])
    @login_required(*OP)
    def op_maint_status(mid):
        f = request.form
        when = core.parse_dt(f.get("date"), f.get("time")) if f.get("date") else None
        act(lambda: db.call("sp_update_maintenance_status", uid(), mid, f.get("status"), when), "Maintenance record updated.")
        return redirect(url_for("op_maintenance"))

    @app.route("/operator/maintenance/scan", methods=["POST"])
    @login_required(*OPA)
    def op_scan():
        r = act(lambda: db.call("sp_simulate_fault_scan", uid(), True, None))
        if r:
            flash(f"Simulated telemetry scan flagged {r['p_count']} charger(s). Risky chargers are more likely to be flagged.", "info")
        return redirect(url_for("op_maintenance" if session["role"] == "OPERATOR" else "admin_dashboard"))

    # ---------------------------------------------------------------- complaints
    @app.route("/operator/complaints")
    @login_required(*OP)
    def op_complaints():
        rows = db.q("""SELECT c.*, s.name AS station_name, u.full_name AS complainant FROM complaint c JOIN station s USING (station_id)
                         JOIN app_user u ON u.user_id = c.user_id WHERE s.operator_id = %s
                        ORDER BY (c.status IN ('OPEN','IN_PROGRESS')) DESC,
                                 CASE c.priority WHEN 'CRITICAL' THEN 0 WHEN 'HIGH' THEN 1 WHEN 'MEDIUM' THEN 2 ELSE 3 END, c.created_at DESC LIMIT 80""", (uid(),))
        return render_template("operator/complaints.html", rows=rows, admin=False)

    @app.route("/complaint/<int:cid>/update", methods=["POST"])
    @login_required(*OPA)
    def complaint_update(cid):
        f = request.form
        act(lambda: db.call("sp_update_complaint", uid(), cid, f.get("status"), f.get("resolution")), "Complaint updated and the driver was notified.")
        return core.back("op_complaints" if session["role"] == "OPERATOR" else "admin_complaints")
