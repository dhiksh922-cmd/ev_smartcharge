"""Thin PostgreSQL layer (psycopg 3, no ORM).

One connection and one transaction per request: committed when the request ends
normally, rolled back on any error. Every write goes through a stored procedure.
"""
import psycopg
from psycopg.rows import dict_row
from flask import g

import config

RETRYABLE = (psycopg.errors.DeadlockDetected, psycopg.errors.SerializationFailure)


def connect(user=None, password=None):
    c = psycopg.connect(config.dsn(user, password), autocommit=False, row_factory=dict_row,
                        cursor_factory=psycopg.ClientCursor)
    c.execute(f"SET TIME ZONE '{config.TIMEZONE}'")
    c.commit()                                       # a SET inside an open transaction would be undone by a rollback
    return c


def conn():
    if "db" not in g:
        g.db = connect()
    return g.db


def q(sql, args=None):
    """All rows as a list of dicts."""
    return conn().execute(sql, args).fetchall()


def one(sql, args=None):
    rows = conn().execute(sql, args).fetchall()
    return rows[0] if rows else None


def val(sql, args=None):
    r = one(sql, args)
    return next(iter(r.values())) if r else None


def run(sql, args=None):
    return conn().execute(sql, args).rowcount


def call(proc, *args):
    """CALL a stored procedure. Pass None for INOUT parameters; returns the INOUT values as a dict."""
    marks = ", ".join(["%s"] * len(args))
    cur = conn().execute(f"CALL {proc}({marks})", args)
    return cur.fetchone() if cur.description else None      # procedures without INOUT parameters return no row


def retry(fn, tries=3):
    """Re-run fn after a deadlock or serialization failure (PostgreSQL asks the client to retry)."""
    for attempt in range(tries):
        try:
            return fn()
        except RETRYABLE:
            conn().rollback()
            if attempt == tries - 1:
                raise


def rollback():
    if "db" in g:
        g.db.rollback()


def close(exc=None):
    c = g.pop("db", None)
    if c is None:
        return
    try:
        if exc is None:
            c.commit()
        else:
            c.rollback()
    finally:
        c.close()


def friendly_error(e):
    """Turn a psycopg error into a message a driver can act on."""
    msg = getattr(getattr(e, "diag", None), "message_primary", None) or str(e)
    if isinstance(e, psycopg.errors.RaiseException):
        return msg                                   # our own RAISE EXCEPTION text is already readable
    if isinstance(e, psycopg.errors.UniqueViolation):
        return "That value already exists. Please use a different one."
    if isinstance(e, psycopg.errors.ForeignKeyViolation):
        return "This record is still in use elsewhere, so it cannot be changed or removed."
    if isinstance(e, psycopg.errors.CheckViolation):
        return "That value is not allowed: " + msg.split('"')[-2].replace("_", " ") if '"' in msg else "That value is not allowed."
    if isinstance(e, psycopg.errors.InsufficientPrivilege):
        return "Your account is not allowed to do that."
    if isinstance(e, RETRYABLE):
        return "The system was busy. Please try again."
    if isinstance(e, (psycopg.errors.InvalidTextRepresentation, psycopg.errors.InvalidDatetimeFormat,
                      psycopg.errors.NumericValueOutOfRange, psycopg.errors.DatatypeMismatch)):
        return "One of the values is not in the right format."
    return "Something went wrong with the database. Please try again."
