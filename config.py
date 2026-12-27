"""Settings. Override any of them with environment variables (see README)."""
import os

DB_HOST = os.getenv("EV_DB_HOST", "localhost")
DB_PORT = int(os.getenv("EV_DB_PORT", "5432"))
DB_NAME = os.getenv("EV_DB_NAME", "ev_smartcharge")

# the web app connects as a least-privilege role (created by sql/06_security.sql)
APP_USER = os.getenv("EV_APP_USER", "ev_app")
APP_PASSWORD = os.getenv("EV_APP_PASSWORD", "ev_app_pw")

# only setup_db.py uses the superuser, to create the database and run the SQL files
ADMIN_USER = os.getenv("EV_ADMIN_USER", "postgres")
ADMIN_PASSWORD = os.getenv("EV_ADMIN_PASSWORD", "postgres")

SECRET_KEY = os.getenv("EV_SECRET_KEY", "change-me-in-production-ev-smartcharge")
TIMEZONE = "Asia/Kolkata"

# charging simulation: simulated minutes that pass per real second
SIM_MINUTES_PER_SECOND = float(os.getenv("EV_SIM_SPEED", "1"))

UPLOAD_DIR = os.path.join(os.path.dirname(os.path.abspath(__file__)), "static", "uploads")
MAX_UPLOAD_BYTES = 3 * 1024 * 1024
DEFAULT_LOCATION = (11.0168, 76.9558, "Coimbatore")      # used until the driver picks a place


def dsn(user=None, password=None, dbname=None):
    return (f"host={DB_HOST} port={DB_PORT} dbname={dbname or DB_NAME} "
            f"user={user or APP_USER} password={password or APP_PASSWORD} connect_timeout=5")
