"""Driver (role USER) pages: find, recommend, plan, compare, book, queue, scan, charge, pay, wallet, history..."""
import os
import uuid
from datetime import datetime, timedelta, date

from flask import render_template, request, redirect, url_for, flash, session, jsonify, abort
from werkzeug.utils import secure_filename

import config
import core
import db
from core import act, uid, login_required, to_int, to_num

U = ("USER",)


def register(app):
    # ------------------------------------------------------------ dashboard
    @app.route("/dashboard")
    @login_required(*U)
    def user_dashboard():
        vehicles = core.my_vehicles()
        if not vehicles:
            flash("Add your vehicle first. Recommendations and bookings need to know your connector.", "info")
            return redirect(url_for("vehicles"))
        v = core.pick_vehicle(vehicles)
        log = core.latest_battery(v["vehicle_id"])
        pct = float(log["battery_pct"]) if log else 50.0
        vehicle = dict(v, battery_pct=pct, soh=float(log["soh_pct"]) if log and log["soh_pct"] else None,
                       range_km=float(db.val("SELECT fn_estimated_range(%s)", (v["vehicle_id"],)) or 0),
                       read_ago=core.ago(log["logged_at"]) if log else "never")
        lat, lng, _ = core.get_loc()
        recos = db.q("SELECT * FROM fn_recommend_stations(%s, %s, %s, %s) LIMIT 4", (lat, lng, v["vehicle_id"], pct))
        chs = core.chargers_by_station([r["station_id"] for r in recos])
        for r in recos:
            r.update(free=r["free_chargers"], total=r["total_chargers"], label=r["tariff_label"], rate=float(r["rate_now"]),
                     score=round(float(r["score"])), distance_km=float(r["distance_km"]), chargers=chs.get(r["station_id"], []))
        bookings = db.q("""SELECT st.name AS station, ch.charger_code AS charger, r.start_time, r.status, r.est_cost AS cost
                             FROM reservation r JOIN charger ch USING (charger_id) JOIN station st ON st.station_id = ch.station_id
                            WHERE r.user_id = %s AND r.status = 'BOOKED' AND r.end_time > now() ORDER BY r.start_time LIMIT 3""", (uid(),))
        for b in bookings:
            b["when"] = core.fmt_dt(b["start_time"])
        queue = db.q("""SELECT q.queue_id, st.name AS station, q.status, fn_queue_position(q.station_id, q.user_id) AS pos,
                               fn_queue_wait_minutes(q.station_id, q.user_id) AS wait
                          FROM charging_queue q JOIN station st USING (station_id)
                         WHERE q.user_id = %s AND q.status IN ('WAITING','NOTIFIED') ORDER BY q.joined_at""", (uid(),))
        hist = db.q("""SELECT start_time, station_name AS station, city, energy_kwh AS kwh, start_pct, end_pct,
                               COALESCE(paid_amount, amount, 0) AS paid, COALESCE(payment_status, session_status) AS status
                          FROM v_user_charging_history WHERE user_id = %s AND session_status <> 'ACTIVE'
                         ORDER BY start_time DESC LIMIT 3""", (uid(),))
        for h in hist:
            h["when"] = core.fmt_dt(h["start_time"])
            h["kwh"] = h["kwh"] or 0
            h["start_pct"], h["end_pct"] = h["start_pct"] or 0, h["end_pct"] or 0
        s = core.active_session(uid())
        active = None
        if s:
            active = dict(station=s["station_name"], charger=s["charger_code"], progress=s["sim"]["progress"],
                          pct=round(s["sim"]["pct"]), kwh=s["sim"]["kwh"], cost=s["sim"]["cost"])
        hour = datetime.now().hour
        return render_template("user/dashboard.html", greeting="morning" if hour < 12 else "afternoon" if hour < 17 else "evening",
                               vehicle=vehicle, vehicles=vehicles, tips=db.q("SELECT * FROM fn_battery_tips(%s)", (v["vehicle_id"],)),
                               recos=recos, wallet=float(db.val("SELECT fn_wallet_balance(%s)", (uid(),))),
                               points=db.val("SELECT fn_reward_points(%s)", (uid(),)),
                               point_value=float(db.val("SELECT fn_setting('point_value', 0.5)")),
                               bookings=bookings, queue=queue, history=hist, active=active)

    @app.route("/battery/log", methods=["POST"])
    @login_required(*U)
    def battery_log():
        f = request.form
        pct, vid = to_num(f.get("pct")), to_int(f.get("vehicle_id"))
        if pct is None or not 0 <= pct <= 100:
            flash("Battery must be between 0 and 100%.", "error")
        else:
            act(lambda: db.call("sp_log_battery", uid(), vid, pct, to_int(f.get("odometer")), to_num(f.get("soh")), None),
                "Battery level saved.")
        return core.back("user_dashboard")

    # ------------------------------------------------------------ find chargers
    @app.route("/stations")
    @login_required(*U)
    def stations():
        lat, lng, place = core.get_loc()
        vehicles = core.my_vehicles()
        v = core.pick_vehicle(vehicles)
        f = request.args
        where, args = ["s.is_verified"], [lat, lng]
        if f.get("city"):
            where.append("s.city = %s"); args.append(f["city"])
        if f.get("q"):
            where.append("(s.name ILIKE %s OR s.address ILIKE %s)"); args += [f"%{f['q']}%"] * 2
        if f.get("free"):
            where.append("o.available_chargers > 0")
        if f.get("connector") in core.CONNECTORS:
            where.append("EXISTS (SELECT 1 FROM charger c WHERE c.station_id = s.station_id AND c.connector_type = %s)"); args.append(f["connector"])
        rows = db.q(f"""SELECT o.*, ROUND(fn_haversine_km(%s, %s, s.latitude, s.longitude), 1)::float AS distance_km
                          FROM v_station_overview o JOIN station s USING (station_id)
                         WHERE {' AND '.join(where)} ORDER BY distance_km, o.name LIMIT 60""", args)
        chs = core.chargers_by_station([r["station_id"] for r in rows])
        for r in rows:
            r["chargers"] = chs.get(r["station_id"], [])
        all_cities = [c["city"] for c in core.cities()]
        return render_template("user/stations.html", rows=rows, cities=all_cities, f=f, place=place, vehicle=v,
                               connectors=core.CONNECTORS, loc=(lat, lng))

    @app.route("/station/<int:sid>")
    @login_required(*U, "OPERATOR", "ADMIN")
    def station_detail(sid):
        st = db.one("SELECT * FROM v_station_overview WHERE station_id = %s", (sid,))
        if not st or (not st["is_verified"] and session["role"] == "USER"):
            abort(404)
        vehicles = core.my_vehicles() if session["role"] == "USER" else []
        v = core.pick_vehicle(vehicles)
        chargers = db.q("""SELECT c.*, (SELECT COUNT(*) FROM reservation r WHERE r.charger_id = c.charger_id AND r.status = 'BOOKED'
                                         AND r.end_time > now()) AS upcoming FROM charger c WHERE station_id = %s ORDER BY charger_code""", (sid,))
        for c in chargers:
            c["code"] = c["charger_code"]
            c["fit"] = bool(v) and c["connector_type"] == v["connector_type"]
        slots = db.q("SELECT * FROM tariff_slot WHERE station_id = %s ORDER BY start_hour", (sid,))
        hours = [r["lab"] for r in db.q("SELECT fn_label_at(%s, CURRENT_DATE + make_time(g, 0, 0)) AS lab FROM generate_series(0, 23) g ORDER BY g", (sid,))]
        amen = db.q("SELECT * FROM station_amenity WHERE station_id = %s ORDER BY distance_m", (sid,))
        demand = db.q("SELECT * FROM fn_demand_by_hour(%s) ORDER BY hour_of_day", (sid,))
        qlen = db.val("SELECT COUNT(*) FROM charging_queue WHERE station_id = %s AND status IN ('WAITING','NOTIFIED')", (sid,))
        my_q = db.one("SELECT queue_id FROM charging_queue WHERE station_id = %s AND user_id = %s AND status IN ('WAITING','NOTIFIED')", (sid, uid()))
        compat_free = bool(v) and any(c["fit"] and c["status"] == "AVAILABLE" for c in chargers)
        now = datetime.now()
        nxt = (now + timedelta(minutes=30 - now.minute % 30)).replace(second=0, microsecond=0)
        dist = None
        lat, lng, _ = core.get_loc()
        dist = float(db.val("SELECT ROUND(fn_haversine_km(%s, %s, %s, %s), 1)", (lat, lng, st["latitude"], st["longitude"])))
        return render_template("user/station.html", st=st, chargers=chargers, slots=slots, hours=hours, amen=amen, demand=demand,
                               qlen=qlen, my_q=my_q, vehicles=vehicles, vehicle=v, compat_free=compat_free, nxt=nxt, dist=dist,
                               can_manage=bool(db.val("SELECT fn_can_manage_station(%s, %s)", (uid(), sid))), now_hour=now.hour)

    @app.route("/book", methods=["POST"])
    @login_required(*U)
    def book():
        f = request.form
        start = core.parse_dt(f.get("date"), f.get("time"))
        mins = to_int(f.get("minutes"), 60, 15, 240)
        if not start:
            flash("Choose a valid date and time.", "error")
            return core.back("bookings")
        r = act(lambda: db.call("sp_make_reservation", uid(), to_int(f.get("vehicle_id")), to_int(f.get("charger_id")), start,
                                start + timedelta(minutes=mins), to_int(f.get("target"), 80, 1, 100), None),
                "Booked. We will remind you before your slot.", retry=True)
        return redirect(url_for("bookings") if r else core.back("bookings").location)

    @app.route("/bookings")
    @login_required(*U)
    def bookings():
        rows = db.q("""SELECT r.*, ch.charger_code, ch.connector_type, ch.power_kw, st.name AS station_name, st.city, st.station_id,
                              v.make || ' ' || v.model AS vehicle
                         FROM reservation r JOIN charger ch USING (charger_id) JOIN station st ON st.station_id = ch.station_id
                         JOIN vehicle v ON v.vehicle_id = r.vehicle_id
                        WHERE r.user_id = %s ORDER BY (r.status = 'BOOKED') DESC, r.start_time DESC LIMIT 80""", (uid(),))
        now = db.val("SELECT now()::TIMESTAMP")
        return render_template("user/bookings.html", rows=rows, now=now)

    @app.route("/booking/<int:rid>/cancel", methods=["POST"])
    @login_required(*U)
    def cancel_booking(rid):
        act(lambda: db.call("sp_cancel_reservation", uid(), rid), "Booking cancelled.")
        return redirect(url_for("bookings"))

    # ------------------------------------------------------------ queue
    @app.route("/queue")
    @login_required(*U)
    def queue_page():
        rows = db.q("""SELECT q.*, st.name AS station_name, st.city, v.make || ' ' || v.model AS vehicle,
                              fn_queue_position(q.station_id, q.user_id) AS pos, fn_queue_wait_minutes(q.station_id, q.user_id) AS wait
                         FROM charging_queue q JOIN station st USING (station_id) JOIN vehicle v ON v.vehicle_id = q.vehicle_id
                        WHERE q.user_id = %s ORDER BY (q.status IN ('WAITING','NOTIFIED')) DESC, q.joined_at DESC LIMIT 30""", (uid(),))
        busy = db.q("""SELECT o.station_id, o.name, o.city, o.available_chargers, o.total_chargers,
                              (SELECT COUNT(*) FROM charging_queue q WHERE q.station_id = o.station_id AND q.status IN ('WAITING','NOTIFIED')) AS waiting
                         FROM v_station_overview o WHERE o.is_verified AND o.available_chargers = 0 AND o.total_chargers > 0 ORDER BY o.city, o.name""")
        return render_template("user/queue.html", rows=rows, busy=busy, vehicles=core.my_vehicles())

    @app.route("/queue/join", methods=["POST"])
    @login_required(*U)
    def queue_join():
        act(lambda: db.call("sp_join_queue", uid(), to_int(request.form.get("station_id")), to_int(request.form.get("vehicle_id")), None),
            "You are in the queue. We will notify you when a bay opens.", retry=True)
        return redirect(url_for("queue_page"))

    @app.route("/queue/<int:qid>/leave", methods=["POST"])
    @login_required(*U)
    def queue_leave(qid):
        act(lambda: db.call("sp_leave_queue", uid(), qid), "You left the queue.")
        return redirect(url_for("queue_page"))

    # ------------------------------------------------------------ recommendations / route / compare
    @app.route("/recommend")
    @login_required(*U)
    def recommend():
        vehicles = core.my_vehicles()
        v = core.pick_vehicle(vehicles)
        lat, lng, place = core.get_loc()
        rows, pct = [], None
        if v:
            log = core.latest_battery(v["vehicle_id"])
            pct = to_num(request.args.get("pct"), float(log["battery_pct"]) if log else 50.0)
            pct = min(max(pct, 0), 100)
            rows = db.q("SELECT * FROM fn_recommend_stations(%s, %s, %s, %s)", (lat, lng, v["vehicle_id"], pct))
            chs = core.chargers_by_station([r["station_id"] for r in rows])
            for r in rows:
                r["chargers"] = chs.get(r["station_id"], [])
        return render_template("user/recommend.html", rows=rows, vehicles=vehicles, vehicle=v, pct=pct, place=place,
                               cities=[c["city"] for c in core.cities()], loc=(lat, lng))

    @app.route("/route", methods=["GET", "POST"])
    @login_required(*U)
    def route_plan():
        cs = {c["city"]: c for c in core.cities()}
        vehicles = core.my_vehicles()
        v = core.pick_vehicle(vehicles)
        res = None
        src, dst = request.values.get("src"), request.values.get("dst")
        if src in cs and dst in cs and src != dst and v:
            log = core.latest_battery(v["vehicle_id"])
            pct = min(max(to_num(request.values.get("pct"), float(log["battery_pct"]) if log else 80.0), 1), 100)
            buf = min(max(to_num(request.values.get("buffer"), 25.0), 5), 80)
            a, b = cs[src], cs[dst]
            ROAD = 1.25
            total = float(db.val("SELECT fn_haversine_km(%s, %s, %s, %s)", (a["lat"], a["lng"], b["lat"], b["lng"]))) * ROAD
            stops = db.q("SELECT * FROM fn_stations_on_route(%s, %s, %s, %s, %s) ORDER BY progress_km", (a["lat"], a["lng"], b["lat"], b["lng"], buf))
            fit = {r["station_id"]: r for r in db.q(
                """SELECT station_id, COUNT(*) FILTER (WHERE status = 'AVAILABLE') AS free, COUNT(*) AS n, MAX(power_kw) AS kw
                     FROM charger WHERE connector_type = %s AND station_id = ANY(%s) GROUP BY station_id""",
                (v["connector_type"], [s["station_id"] for s in stops] or [0]))}
            stops = [dict(s, road_km=round(float(s["progress_km"]) * ROAD), fit_free=fit[s["station_id"]]["free"], fit_n=fit[s["station_id"]]["n"],
                          fit_kw=fit[s["station_id"]]["kw"]) for s in stops if s["station_id"] in fit]
            rated = float(v["rated_range_km"]) * 0.85
            pos, reach, plan, warn = 0.0, rated * pct / 100, [], None
            while total - pos > reach:
                cand = [s for s in stops if pos < s["road_km"] <= pos + reach]
                if not cand:
                    warn = f"No compatible charger within reach after about {round(pos)} km. Start with a higher charge or widen the search."
                    break
                nxt = max(cand, key=lambda s: (s["fit_free"] > 0, s["road_km"]))
                plan.append(nxt)
                pos, reach = nxt["road_km"], rated * 0.8
            res = dict(total=round(total), stops=stops, plan=plan, warn=warn, a=a, b=b, pct=pct, buf=buf,
                       start_range=round(rated * pct / 100))
        return render_template("user/route.html", cities=list(cs), vehicles=vehicles, vehicle=v, res=res, src=src, dst=dst)

    @app.route("/compare")
    @login_required(*U)
    def compare():
        vehicles = core.my_vehicles()
        v = core.pick_vehicle(vehicles)
        lat, lng, place = core.get_loc()
        kwh = min(max(to_num(request.args.get("kwh"), 30.0), 1), 200)
        t = request.args.get("time") or datetime.now().strftime("%H:%M")
        ts = core.parse_dt(date.today().isoformat(), t) or datetime.now()
        rows = db.q("SELECT * FROM fn_compare_costs(%s, %s, %s, %s, %s) ORDER BY est_cost, distance_km LIMIT 12",
                    (lat, lng, v["vehicle_id"], kwh, ts)) if v else []
        return render_template("user/compare.html", rows=rows, vehicles=vehicles, vehicle=v, kwh=kwh, time=t, place=place)

    # ------------------------------------------------------------ scan / charge / pay
    @app.route("/scan", methods=["GET", "POST"])
    @login_required(*U)
    def scan():
        vehicles = core.my_vehicles()
        if core.active_session(uid()):
            return redirect(url_for("active_session"))
        if request.method == "POST":
            f = request.form
            raw = f.get("code", "").strip()
            token = raw
            try:
                uuid.UUID(raw)
            except ValueError:
                token = db.val("SELECT qr_token::text FROM charger WHERE charger_code = upper(%s)", (raw,))
                if not token:
                    flash("That charger code or QR was not recognised.", "error")
                    return redirect(url_for("scan"))
            r = act(lambda: db.call("sp_start_session", uid(), token, to_int(f.get("vehicle_id")), to_num(f.get("start_pct"), 20),
                                    to_int(f.get("target"), 80, 1, 100), None), "Charging started.", retry=True)
            return redirect(url_for("active_session") if r else url_for("scan"))
        v = core.pick_vehicle(vehicles)
        log = core.latest_battery(v["vehicle_id"]) if v else None
        demo = db.q("""SELECT ch.charger_code, ch.power_kw, ch.connector_type, st.name AS station FROM charger ch JOIN station st USING (station_id)
                        WHERE ch.status = 'AVAILABLE' AND st.is_verified AND ch.connector_type = %s
                          AND NOT EXISTS (SELECT 1 FROM reservation r WHERE r.charger_id = ch.charger_id AND r.status = 'BOOKED'
                                           AND r.user_id <> %s AND r.start_time <= now() + INTERVAL '30 minutes' AND r.end_time > now())
                        ORDER BY (st.city = %s) DESC, st.name, ch.charger_code LIMIT 8""",
                       (v["connector_type"] if v else "CCS2", uid(), core.get_loc()[2]))
        return render_template("user/scan.html", vehicles=vehicles, vehicle=v, start_pct=round(float(log["battery_pct"])) if log else 20, demo=demo,
                               code=request.args.get("code", ""))

    @app.route("/session")
    @login_required(*U)
    def active_session():
        s = core.active_session(uid())
        if not s:
            flash("You are not charging right now.", "info")
            return redirect(url_for("scan"))
        return render_template("user/session.html", s=s, speed=core.sim_speed())

    @app.route("/api/session")
    @login_required(*U)
    def api_session():
        s = core.active_session(uid())
        if not s:
            return jsonify(active=False)
        return jsonify(active=True, **s["sim"])

    @app.route("/session/stop", methods=["POST"])
    @login_required(*U)
    def session_stop():
        s = core.active_session(uid())
        if not s:
            return redirect(url_for("scan"))
        sim = s["sim"]
        r = act(lambda: db.call("sp_end_session", uid(), s["session_id"], sim["pct"], sim["sim_min"], not sim["done"], None),
                "Charging stopped. Your bill is ready.", retry=True)
        return redirect(url_for("pay", sid=s["session_id"]) if r else url_for("active_session"))

    @app.route("/pay/<int:sid>", methods=["GET", "POST"])
    @login_required(*U)
    def pay(sid):
        b = db.one("""SELECT h.*, p.amount, p.points_redeemed, p.discount FROM v_user_charging_history h
                      LEFT JOIN payment p USING (payment_id) WHERE h.session_id = %s AND h.user_id = %s""", (sid, uid()))
        if not b:
            abort(404)
        if request.method == "POST":
            if act(lambda: db.call("sp_pay_session", uid(), sid, request.form.get("method"), to_int(request.form.get("points"), 0, 0), None),
                   "Payment successful. Thank you!", retry=True):
                return redirect(url_for("receipt", sid=sid))
            return redirect(url_for("pay", sid=sid))
        if b["payment_status"] == "SUCCESS":
            return redirect(url_for("receipt", sid=sid))
        pt = float(db.val("SELECT fn_setting('point_value', 0.5)"))
        pts = db.val("SELECT fn_reward_points(%s)", (uid(),))
        amount = float(b["amount"] or 0)
        return render_template("user/pay.html", b=b, wallet=float(db.val("SELECT fn_wallet_balance(%s)", (uid(),))), points=pts, pt=pt,
                               max_points=min(pts, int(amount * 0.5 / pt)) if pt else 0)

    @app.route("/receipt/<int:sid>")
    @login_required(*U)
    def receipt(sid):
        b = db.one("SELECT * FROM v_user_charging_history WHERE session_id = %s AND user_id = %s", (sid, uid()))
        if not b:
            abort(404)
        gained = db.val("SELECT COALESCE(SUM(points_delta), 0) FROM wallet_txn WHERE payment_id = %s AND txn_type = 'REWARD'", (b["payment_id"],)) if b["payment_id"] else 0
        return render_template("user/receipt.html", b=b, gained=gained)

    # ------------------------------------------------------------ account: vehicles, battery, wallet, history
    @app.route("/vehicles", methods=["GET"])
    @login_required(*U)
    def vehicles():
        rows = db.q("""SELECT v.*, (SELECT battery_pct FROM battery_log b WHERE b.vehicle_id = v.vehicle_id ORDER BY log_no DESC LIMIT 1) AS pct,
                              (SELECT COUNT(*) FROM charging_session s WHERE s.vehicle_id = v.vehicle_id) AS sessions
                         FROM vehicle v WHERE owner_id = %s ORDER BY vehicle_id""", (uid(),))
        return render_template("user/vehicles.html", rows=rows, connectors=core.CONNECTORS, year=date.today().year)

    def _vehicle_args(f):
        return (f.get("make", "").strip(), f.get("model", "").strip(), to_int(f.get("year")), to_num(f.get("capacity")),
                to_int(f.get("range")), f.get("connector"))

    @app.route("/vehicles/add", methods=["POST"])
    @login_required(*U)
    def vehicle_add():
        f = request.form
        reg = f.get("reg", "").strip().upper().replace(" ", "")
        if len(reg) < 6:
            flash("Enter the registration number, for example TN31EV0001.", "error")
        else:
            act(lambda: db.call("sp_add_vehicle", uid(), reg, *_vehicle_args(f), None), "Vehicle added.")
        return redirect(url_for("vehicles"))

    @app.route("/vehicles/<int:vid>/edit", methods=["POST"])
    @login_required(*U)
    def vehicle_edit(vid):
        act(lambda: db.call("sp_update_vehicle", uid(), vid, *_vehicle_args(request.form)), "Vehicle updated.")
        return redirect(url_for("vehicles"))

    @app.route("/vehicles/<int:vid>/delete", methods=["POST"])
    @login_required(*U)
    def vehicle_delete(vid):
        act(lambda: db.call("sp_delete_vehicle", uid(), vid), "Vehicle removed.")
        return redirect(url_for("vehicles"))

    @app.route("/battery")
    @login_required(*U)
    def battery():
        vehicles = core.my_vehicles()
        v = core.pick_vehicle(vehicles)
        logs = db.q("SELECT * FROM battery_log WHERE vehicle_id = %s ORDER BY log_no DESC LIMIT 40", (v["vehicle_id"],)) if v else []
        tips = db.q("SELECT * FROM fn_battery_tips(%s)", (v["vehicle_id"],)) if v else []
        rng = float(db.val("SELECT fn_estimated_range(%s)", (v["vehicle_id"],)) or 0) if v else 0
        return render_template("user/battery.html", vehicles=vehicles, vehicle=v, logs=logs, tips=tips, range_km=rng)

    @app.route("/wallet", methods=["GET"])
    @login_required(*U)
    def wallet():
        txns = db.q("SELECT * FROM wallet_txn WHERE user_id = %s ORDER BY created_at DESC, txn_id DESC LIMIT 40", (uid(),))
        return render_template("user/wallet.html", txns=txns, wallet=float(db.val("SELECT fn_wallet_balance(%s)", (uid(),))),
                               points=db.val("SELECT fn_reward_points(%s)", (uid(),)), pt=float(db.val("SELECT fn_setting('point_value', 0.5)")))

    @app.route("/wallet/topup", methods=["POST"])
    @login_required(*U)
    def wallet_topup():
        amt = to_num(request.form.get("amount"))
        if amt is None:
            flash("Enter an amount.", "error")
        else:
            act(lambda: db.call("sp_topup_wallet", uid(), amt, request.form.get("method")), f"Added Rs.{amt:,.0f} to your wallet (simulated payment).")
        return redirect(url_for("wallet"))

    @app.route("/wallet/redeem", methods=["POST"])
    @login_required(*U)
    def wallet_redeem():
        act(lambda: db.call("sp_redeem_points", uid(), to_int(request.form.get("points"), 0)), "Points converted to wallet credit.")
        return redirect(url_for("wallet"))

    @app.route("/history")
    @login_required(*U)
    def history():
        f = request.args
        where, args = ["user_id = %s", "session_status <> 'ACTIVE'"], [uid()]
        if f.get("status") in ("SUCCESS", "PENDING"):
            where.append("payment_status = %s"); args.append(f["status"])
        if f.get("from"):
            where.append("start_time >= %s"); args.append(f["from"])
        if f.get("to"):
            where.append("start_time < (%s::DATE + 1)"); args.append(f["to"])
        rows = db.q(f"SELECT * FROM v_user_charging_history WHERE {' AND '.join(where)} ORDER BY start_time DESC LIMIT 200", args)
        tot = dict(kwh=sum(float(r["energy_kwh"] or 0) for r in rows), spent=sum(float(r["paid_amount"] or 0) for r in rows if r["payment_status"] == "SUCCESS"),
                   n=len(rows))
        return render_template("user/history.html", rows=rows, tot=tot, f=f)

    # ------------------------------------------------------------ complaints / emergency
    def _save_image(file):
        if not file or not file.filename:
            return None
        ext = os.path.splitext(secure_filename(file.filename))[1].lower()
        head = file.read(12)
        file.seek(0)
        magic = {".png": head.startswith(b"\x89PNG"), ".jpg": head[:3] == b"\xff\xd8\xff", ".jpeg": head[:3] == b"\xff\xd8\xff",
                 ".gif": head[:4] == b"GIF8", ".webp": head[:4] == b"RIFF" and head[8:12] == b"WEBP"}
        if not magic.get(ext):
            raise ValueError("Please attach a PNG, JPG, GIF or WEBP image.")
        os.makedirs(config.UPLOAD_DIR, exist_ok=True)
        name = f"{uuid.uuid4().hex}{ext}"
        file.save(os.path.join(config.UPLOAD_DIR, name))
        return "uploads/" + name

    @app.route("/complaints", methods=["GET", "POST"])
    @login_required(*U)
    def complaints():
        if request.method == "POST":
            f = request.form
            try:
                img = _save_image(request.files.get("image"))
            except ValueError as e:
                flash(str(e), "error")
                return redirect(url_for("complaints"))
            subject, desc = f.get("subject", "").strip(), f.get("description", "").strip()
            if len(subject) < 4 or len(desc) < 10:
                flash("Please add a short subject and describe the problem in a sentence or two.", "error")
                return redirect(url_for("complaints"))
            r = act(lambda: db.call("sp_file_complaint", uid(), to_int(f.get("station_id")), None, f.get("category"), f.get("priority"),
                                    subject, desc, img, None, None))
            if r:
                flash(f"Complaint {r['p_code']} filed. We will update you here.", "success")
            return redirect(url_for("complaints"))
        rows = db.q("""SELECT c.*, s.name AS station_name FROM complaint c LEFT JOIN station s USING (station_id)
                        WHERE c.user_id = %s ORDER BY c.created_at DESC""", (uid(),))
        sts = db.q("SELECT station_id, name, city FROM station WHERE is_verified ORDER BY city, name")
        return render_template("user/complaints.html", rows=rows, stations=sts)

    @app.route("/emergency", methods=["GET", "POST"])
    @login_required(*U)
    def emergency():
        if request.method == "POST":
            f = request.form
            desc = f.get("description", "").strip()
            if len(desc) < 5:
                flash("Tell us briefly what happened.", "error")
                return redirect(url_for("emergency"))
            r = act(lambda: db.call("sp_raise_emergency", uid(), to_int(f.get("station_id")), desc, to_num(f.get("lat")), to_num(f.get("lng")), None, None))
            if r:
                flash(f"Emergency {r['p_code']} raised. The station operator and admins have been alerted.", "success")
                return redirect(url_for("complaints"))
        sts = db.q("SELECT station_id, name, city FROM station WHERE is_verified ORDER BY city, name")
        return render_template("user/emergency.html", stations=sts)
