"""Create the database, run sql/01..07 in order and set the demo passwords.

    python setup_db.py            create (fails safely if the database already has tables)
    python setup_db.py --reset    drop and recreate everything

Uses the PostgreSQL superuser from config.py only for this one-time setup.
"""
import glob
import os
import sys

import psycopg
from werkzeug.security import generate_password_hash

import config

DEMO_PASSWORD = "Demo@123"
HERE = os.path.dirname(os.path.abspath(__file__))


def main():
    reset = "--reset" in sys.argv
    admin_dsn = config.dsn(config.ADMIN_USER, config.ADMIN_PASSWORD, "postgres")
    try:
        root = psycopg.connect(admin_dsn, autocommit=True)
    except psycopg.OperationalError as e:
        sys.exit(f"Cannot connect to PostgreSQL as '{config.ADMIN_USER}': {e}\n"
                 "Check that PostgreSQL is running and set EV_ADMIN_USER / EV_ADMIN_PASSWORD (see README).")

    exists = root.execute("SELECT 1 FROM pg_database WHERE datname = %s", (config.DB_NAME,)).fetchone()
    if exists and reset:
        root.execute(f'DROP DATABASE "{config.DB_NAME}" WITH (FORCE)')
        exists = None
    if not exists:
        root.execute(f'CREATE DATABASE "{config.DB_NAME}" ENCODING \'UTF8\'')
        print(f"Created database {config.DB_NAME}")
    root.execute(f"ALTER DATABASE \"{config.DB_NAME}\" SET timezone TO '{config.TIMEZONE}'")
    root.close()

    db = psycopg.connect(config.dsn(config.ADMIN_USER, config.ADMIN_PASSWORD, config.DB_NAME), autocommit=True)
    if db.execute("SELECT to_regclass('public.app_user')").fetchone()[0]:
        sys.exit("The database already has tables. Run  python setup_db.py --reset  to rebuild it.")
    db.execute(f"SET TIME ZONE '{config.TIMEZONE}'")
    for path in sorted(glob.glob(os.path.join(HERE, "sql", "0*.sql"))):
        print("Running", os.path.basename(path))
        db.execute(open(path, encoding="utf-8").read())
    db.execute("UPDATE app_user SET password_hash = %s WHERE password_hash = 'PLACEHOLDER'",
               (generate_password_hash(DEMO_PASSWORD),))
    if config.APP_PASSWORD != "ev_app_pw":
        db.execute(f"ALTER ROLE {config.APP_USER} PASSWORD %s", (config.APP_PASSWORD,))
    n = db.execute("SELECT (SELECT COUNT(*) FROM app_user) AS u, (SELECT COUNT(*) FROM station) AS s, (SELECT COUNT(*) FROM charging_session) AS c").fetchone()
    print(f"\nDone: {n[0]} users, {n[1]} stations, {n[2]} sessions.")
    print(f"Demo password for every account: {DEMO_PASSWORD}")
    print("  driver   arjun.krishnan@example.com\n  operator op1@evsmartcharge.in\n  admin    admin1@evsmartcharge.in")
    print("\nNow run:  python app.py   then open http://localhost:5000")


if __name__ == "__main__":
    main()
