"""EV SmartCharge - Flask entry point.   Run:  python app.py   (after  python setup_db.py)"""
import io
import time
from datetime import datetime

from flask import Flask, render_template, request, redirect, url_for, session, flash, send_file, jsonify, abort
from werkzeug.security import check_password_hash, generate_password_hash

import config
import core
import db
from core import act, uid, login_required, to_int
from menus import HOME

app = Flask(__name__)
app.config.update(SECRET_KEY=config.SECRET_KEY, MAX_CONTENT_LENGTH=config.MAX_UPLOAD_BYTES + 200_000,
                  SESSION_COOKIE_HTTPONLY=True, SESSION_COOKIE_SAMESITE="Lax")
core.init_app(app)

_failed = {}          # email -> [timestamps]; stops password guessing (5 tries per 5 minutes)


# ---------- public pages ----------
@app.route("/")
def landing():
    stats = db.one("""SELECT (SELECT COUNT(*) FROM station WHERE is_verified) AS stations,
                             (SELECT COUNT(DISTINCT city) FROM station WHERE is_verified) AS cities,
                             (SELECT COUNT(*) FROM charger) AS chargers,
                             (SELECT COUNT(*) FROM charging_session) AS sessions""")
    cells = [r["status"] for r in db.q("SELECT c.status FROM charger c JOIN station s USING (station_id) WHERE s.is_verified ORDER BY c.station_id, c.charger_code")]
    network = dict(cells=cells, total=len(cells), free=cells.count("AVAILABLE"), busy=cells.count("OCCUPIED"),
                   fault=sum(1 for c in cells if c in ("FAULTY", "MAINTENANCE", "OFFLINE")))
    rows = db.q("""SELECT station_id, name, city, rate_now AS rate, tariff_label AS label, available_chargers AS free
                     FROM v_station_overview WHERE is_verified AND total_chargers >= 2
                    ORDER BY (city = 'Coimbatore') DESC, total_chargers DESC, name LIMIT 6""")
    chs = core.chargers_by_station([r["station_id"] for r in rows])
    for r in rows:
        r["chargers"] = chs.get(r["station_id"], [])
    t = db.one("""SELECT s.station_id, s.name, s.city, EXTRACT(HOUR FROM now())::INT AS h, EXTRACT(MINUTE FROM now())::INT AS m
                    FROM station s WHERE s.is_verified AND (SELECT COUNT(DISTINCT label) FROM tariff_slot t WHERE t.station_id = s.station_id) = 3
                   ORDER BY (s.city = 'Coimbatore') DESC, s.station_id LIMIT 1""")
    tariff = None
    if t:
        hours = [r["lab"] or "NORMAL" for r in db.q(
            "SELECT fn_label_at(%s, CURRENT_DATE + make_time(g, 0, 0)) AS lab FROM generate_series(0, 23) g ORDER BY g", (t["station_id"],))]
        rates = db.q("SELECT label, MIN(rate_per_kwh)::float AS rate FROM tariff_slot WHERE station_id = %s GROUP BY label", (t["station_id"],))
        order = {"OFF_PEAK": 0, "NORMAL": 1, "PEAK": 2}
        tariff = dict(station=t["name"], city=t["city"], hours=hours, slots=sorted(rates, key=lambda r: order[r["label"]]),
                      now_pct=round((t["h"] + t["m"] / 60) / 24 * 100, 1),
                      now_label=core.fmt_dt(datetime(2000, 1, 1, t["h"], t["m"])).split(", ")[1])
    return render_template("landing.html", stats=stats, network=network, board=rows, tariff=tariff)


# ---------- auth ----------
def _login_user(row):
    session.clear()
    session.update(user_id=row["user_id"], name=row["full_name"], role=row["role"])
    session.permanent = False


@app.route("/login", methods=["GET", "POST"])
def login():
    if uid():
        return redirect(url_for(HOME[session["role"]]))
    if request.method == "POST":
        email = request.form.get("email", "").strip().lower()
        now = time.time()
        tries = [t for t in _failed.get(email, []) if now - t < 300]
        if len(tries) >= 5:
            flash("Too many wrong attempts. Please wait a few minutes and try again.", "error")
            return render_template("auth/login.html")
        row = db.one("SELECT * FROM fn_authenticate(%s)", (email,))
        if row and row["is_active"] and check_password_hash(row["password_hash"], request.form.get("password", "")):
            _failed.pop(email, None)
            _login_user(row)
            nxt = request.args.get("next", "")
            return redirect(nxt if nxt.startswith("/") and not nxt.startswith("//") else url_for(HOME[row["role"]]))
        if row and not row["is_active"]:
            flash("This account has been deactivated. Contact an administrator.", "error")
        else:
            _failed[email] = tries + [now]
            flash("Email or password is not correct.", "error")
    return render_template("auth/login.html")


@app.route("/register", methods=["GET", "POST"])
def register():
    if uid():
        return redirect(url_for(HOME[session["role"]]))
    if request.method == "POST":
        f = request.form
        name, email, phone = f.get("name", "").strip(), f.get("email", "").strip().lower(), f.get("phone", "").strip()
        pw, role = f.get("password", ""), f.get("role", "USER")
        err = None
        if len(name) < 2:
            err = "Please enter your full name."
        elif not core.EMAIL_RE.match(email):
            err = "Enter a valid email address."
        elif not (phone.isdigit() and len(phone) == 10):
            err = "Mobile number must be 10 digits."
        elif len(pw) < 8 or not any(c.isalpha() for c in pw) or not any(c.isdigit() for c in pw):
            err = "Password needs at least 8 characters with a letter and a number."
        elif pw != f.get("confirm"):
            err = "The two passwords do not match."
        elif role not in ("USER", "OPERATOR"):
            err = "Choose a valid account type."
        if err:
            flash(err, "error")
        else:
            r = act(lambda: db.call("sp_register_user", name, email, phone, generate_password_hash(pw), role, None))
            if r:
                _login_user(dict(user_id=r["p_user_id"], full_name=name, role=role))
                flash("Welcome to EV SmartCharge!" + (" Add your first vehicle to get started." if role == "USER" else ""), "success")
                return redirect(url_for("vehicles" if role == "USER" else HOME[role]))
    return render_template("auth/register.html")


@app.route("/logout")
def logout():
    session.clear()
    flash("You have been logged out.", "info")
    return redirect(url_for("landing"))


# ---------- shared pages ----------
@app.route("/notifications", methods=["GET", "POST"])
@login_required()
def notifications():
    if request.method == "POST":
        act(lambda: db.call("sp_mark_notifications_read", uid()), "All caught up.")
        return redirect(url_for("notifications"))
    rows = db.q("SELECT * FROM notification WHERE user_id = %s ORDER BY created_at DESC LIMIT 60", (uid(),))
    return render_template("notifications.html", rows=rows)


@app.route("/profile", methods=["GET", "POST"])
@login_required()
def profile():
    if request.method == "POST":
        f = request.form
        pw = f.get("password", "")
        if pw and (len(pw) < 8 or not any(c.isdigit() for c in pw) or not any(c.isalpha() for c in pw)):
            flash("Password needs at least 8 characters with a letter and a number.", "error")
        elif not (f.get("phone", "").isdigit() and len(f.get("phone", "")) == 10):
            flash("Mobile number must be 10 digits.", "error")
        elif act(lambda: db.call("sp_update_profile", uid(), f.get("name", "").strip(), f.get("phone"),
                                 generate_password_hash(pw) if pw else None), "Profile updated."):
            session["name"] = f.get("name", "").strip()
        return redirect(url_for("profile"))
    me = db.one("SELECT user_id, full_name, email, phone, role, created_at FROM app_user WHERE user_id = %s", (uid(),))
    return render_template("profile.html", me=me)


@app.route("/api/location", methods=["POST"])
@login_required()
def api_location():
    lat, lng = core.to_num(request.form.get("lat")), core.to_num(request.form.get("lng"))
    if lat is None or lng is None or not (-90 <= lat <= 90 and -180 <= lng <= 180):
        return jsonify(ok=False), 400
    session["loc"] = [lat, lng, request.form.get("label") or "Your location"]
    return jsonify(ok=True)


@app.route("/location", methods=["POST"])
@login_required()
def set_city():
    c = db.one("SELECT city, AVG(latitude)::float AS lat, AVG(longitude)::float AS lng FROM station WHERE city = %s GROUP BY city", (request.form.get("city"),))
    if c:
        session["loc"] = [c["lat"], c["lng"], c["city"]]
    return core.back("user_dashboard")


@app.route("/qr/<token>.png")
@login_required("OPERATOR", "ADMIN", "USER")
def qr_png(token):
    try:
        import qrcode
    except ImportError:
        abort(404)
    ch = db.one("SELECT c.charger_id FROM charger c WHERE c.qr_token::text = %s", (token,))
    if not ch:
        abort(404)
    img = qrcode.make(token, box_size=8, border=2)
    buf = io.BytesIO()
    img.save(buf, format="PNG")
    buf.seek(0)
    return send_file(buf, mimetype="image/png", max_age=3600)


@app.errorhandler(400)
@app.errorhandler(403)
@app.errorhandler(404)
@app.errorhandler(413)
@app.errorhandler(500)
def error_page(e):
    code = getattr(e, "code", 500)
    text = {400: "That request could not be processed.", 403: "You do not have access to that page.",
            404: "We could not find that page.", 413: "That file is too large (3 MB maximum).",
            500: "Something went wrong on our side."}[code]
    if code == 400 and getattr(e, "description", None):
        text = e.description
    return render_template("error.html", code=code, text=text), code


import views_user, views_ops, views_admin          # noqa: E402  (register routes)
views_user.register(app)
views_ops.register(app)
views_admin.register(app)

if __name__ == "__main__":
    app.run(debug=True, port=5000)
