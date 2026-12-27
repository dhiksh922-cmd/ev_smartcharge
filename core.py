"""Shared helpers: auth decorators, CSRF, formatting, charging simulation, small queries."""
import functools
import re
import secrets
from datetime import datetime, date, time, timedelta

import psycopg
from flask import session, redirect, url_for, request, flash, abort, g, jsonify

import config
import db
from menus import MENUS, HOME

EMAIL_RE = re.compile(r"^[^@\s]+@[^@\s]+\.[^@\s]+$")
CONNECTORS = ["CCS2", "TYPE2", "CHADEMO", "GBT", "BHARAT_AC001"]


# ---------- auth / csrf ----------
def csrf_token():
    if "csrf" not in session:
        session["csrf"] = secrets.token_hex(16)
    return session["csrf"]


def check_csrf():
    sent = request.form.get("csrf_token") or request.headers.get("X-CSRF-Token")
    if not sent or not secrets.compare_digest(sent, session.get("csrf", "")):
        abort(400, "Your form expired. Go back, refresh the page and try again.")


def uid():
    return session.get("user_id")


def login_required(*roles):
    def deco(fn):
        @functools.wraps(fn)
        def wrapper(*a, **kw):
            if not uid():
                flash("Please log in to continue.", "info")
                return redirect(url_for("login", next=request.path))
            if roles and session.get("role") not in roles:
                flash("That page is not available for your account type.", "error")
                return redirect(url_for(HOME[session["role"]]))
            return fn(*a, **kw)
        return wrapper
    return deco


def act(fn, ok=None, retry=False):
    """Run a database action. Flash success or the friendly error. Returns the result, or None on failure."""
    try:
        res = db.retry(fn) if retry else fn()
        if ok:
            flash(ok, "success")
        return res if res is not None else True
    except psycopg.Error as e:
        db.rollback()
        flash(db.friendly_error(e), "error")
        return None


def back(default):
    ref = request.referrer or ""
    host = request.host_url
    return redirect(ref if ref.startswith(host) else url_for(default))


# ---------- parsing ----------
def to_int(v, default=None, lo=None, hi=None):
    try:
        n = int(str(v).strip())
    except (TypeError, ValueError):
        return default
    if lo is not None and n < lo or hi is not None and n > hi:
        return default
    return n


def to_num(v, default=None):
    try:
        return float(str(v).strip())
    except (TypeError, ValueError):
        return default


def parse_dt(date_s, time_s):
    try:
        return datetime.strptime(f"{date_s} {time_s}", "%Y-%m-%d %H:%M")
    except (TypeError, ValueError):
        return None


# ---------- formatting ----------
def _ampm(d):
    h = d.hour % 12 or 12
    return f"{h}:{d.minute:02d} {'am' if d.hour < 12 else 'pm'}"


def fmt_dt(d):
    if not d:
        return "-"
    return f"{d:%a} {d.day} {d:%b}, {_ampm(d)}"


def fmt_date(d):
    return f"{d.day} {d:%b %Y}" if d else "-"


def fmt_time(t):
    if not t:
        return "-"
    return _ampm(t if isinstance(t, datetime) else datetime.combine(date.today(), t))


def hours_label(h):
    h = int(h) % 24
    return f"{h % 12 or 12} {'am' if h < 12 else 'pm'}"


def ago(d, now=None):
    if not d:
        return "never"
    s = ((now or datetime.now()) - d).total_seconds()
    if s < 90:
        return "just now"
    if s < 3600:
        return f"{int(s // 60)} min ago"
    if s < 86400:
        return f"{int(s // 3600)} hours ago"
    n = int(s // 86400)
    return "yesterday" if n == 1 else f"{n} days ago"


# ---------- location ----------
def get_loc():
    loc = session.get("loc")
    return tuple(loc) if loc else config.DEFAULT_LOCATION


def cities():
    """City centres (average of verified station coordinates) for the location picker and route planner."""
    return db.q("""SELECT city, ROUND(AVG(latitude), 4)::float AS lat, ROUND(AVG(longitude), 4)::float AS lng
                     FROM station WHERE is_verified GROUP BY city ORDER BY city""")


# ---------- vehicles / battery ----------
def my_vehicles():
    return db.q("SELECT * FROM vehicle WHERE owner_id = %s ORDER BY vehicle_id", (uid(),))


def pick_vehicle(vehicles):
    """The vehicle chosen with ?vehicle=, else the first one."""
    want = to_int(request.values.get("vehicle"))
    for v in vehicles:
        if v["vehicle_id"] == want:
            return v
    return vehicles[0] if vehicles else None


def latest_battery(vid):
    return db.one("SELECT * FROM battery_log WHERE vehicle_id = %s ORDER BY log_no DESC LIMIT 1", (vid,))


def chargers_by_station(station_ids):
    """{station_id: [charger dicts with status and live fill %]} for the little bay-cell graphics."""
    if not station_ids:
        return {}
    rows = db.q("""SELECT c.station_id, c.charger_id, c.charger_code AS code, c.status, c.connector_type, c.power_kw,
                          cs.start_time, cs.start_pct, cs.target_pct, cs.rate_applied, v.battery_capacity_kwh,
                          now()::TIMESTAMP AS now_ts
                     FROM charger c
                     LEFT JOIN charging_session cs ON cs.charger_id = c.charger_id AND cs.status = 'ACTIVE'
                     LEFT JOIN vehicle v ON v.vehicle_id = cs.vehicle_id
                    WHERE c.station_id = ANY(%s) ORDER BY c.charger_code""", (list(station_ids),))
    out = {}
    for r in rows:
        r["fill"] = round(sim_state(r)["progress"]) if r["start_time"] else 50
        out.setdefault(r["station_id"], []).append(r)
    return out


# ---------- charging simulation ----------
def sim_speed():
    """Simulated minutes per real second: an admin setting, cached for the request."""
    if "sim_speed" not in g:
        g.sim_speed = float(db.val("SELECT fn_setting('sim_minutes_per_second', %s)", (config.SIM_MINUTES_PER_SECOND,)))
    return g.sim_speed


def sim_state(s):
    """Where a live session is, by the simulated clock. Needs start_time, start_pct, target_pct,
    rate_applied, battery_capacity_kwh, power_kw and now_ts (database time) in the row."""
    cap, power = float(s["battery_capacity_kwh"]), float(s["power_kw"])
    start, target = float(s["start_pct"]), float(s["target_pct"])
    need = (target - start) / 100 * cap
    full_min = max(need / (power * 0.9) * 60, 1.0)
    real_sec = max((s["now_ts"] - s["start_time"]).total_seconds(), 0)
    sim_min = min(real_sec * sim_speed(), full_min)
    frac = sim_min / full_min
    kwh = round(need * frac, 2)
    return dict(progress=round(frac * 100, 1), pct=round(start + (target - start) * frac, 1), kwh=kwh,
                cost=round(kwh * float(s["rate_applied"] or 0), 2), sim_min=max(int(round(sim_min)), 1),
                done=frac >= 0.999, eta_min=max(int(round(full_min - sim_min)), 0))


def active_session(user_id):
    s = db.one("""SELECT cs.*, ch.charger_code, ch.power_kw, ch.connector_type, st.name AS station_name, st.city,
                         st.station_id, v.battery_capacity_kwh, v.make || ' ' || v.model AS vehicle,
                         now()::TIMESTAMP AS now_ts
                    FROM charging_session cs JOIN charger ch USING (charger_id)
                    JOIN station st ON st.station_id = ch.station_id JOIN vehicle v ON v.vehicle_id = cs.vehicle_id
                   WHERE cs.user_id = %s AND cs.status = 'ACTIVE'""", (user_id,))
    if s:
        s["sim"] = sim_state(s)
    return s


# ---------- request wiring ----------
def init_app(app):
    app.jinja_env.globals["csrf_token"] = csrf_token
    app.jinja_env.filters.update(dt=fmt_dt, dte=fmt_date, tm=fmt_time, hlabel=hours_label, ago=ago)

    @app.before_request
    def _csrf():
        if request.method == "POST":
            check_csrf()

    @app.context_processor
    def _ctx():
        role = session.get("role")
        out = dict(menu=MENUS.get(role, []), home_endpoint=HOME.get(role, "landing"), unread=0)
        if uid():
            try:
                out["unread"] = db.val("SELECT COUNT(*) FROM notification WHERE user_id = %s AND NOT is_read", (uid(),))
            except psycopg.Error:
                db.rollback()
        return out

    @app.teardown_request
    def _close(exc):
        db.close(exc)

    @app.after_request
    def _headers(r):
        r.headers.setdefault("X-Content-Type-Options", "nosniff")
        r.headers.setdefault("X-Frame-Options", "SAMEORIGIN")
        r.headers.setdefault("Referrer-Policy", "same-origin")
        return r
