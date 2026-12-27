"""Sidebar menus per role: (group, [(label, endpoint, icon), ...])."""

MENUS = {
    "USER": [
        ("Drive", [
            ("Dashboard", "user_dashboard", "home"),
            ("Find chargers", "stations", "map"),
            ("Best picks", "recommend", "spark"),
            ("Route planner", "route_plan", "route"),
            ("Compare costs", "compare", "scale"),
        ]),
        ("Charge", [
            ("Bookings", "bookings", "calendar"),
            ("Queue", "queue_page", "queue"),
            ("Scan QR", "scan", "qr"),
            ("Active session", "active_session", "bolt"),
        ]),
        ("My account", [
            ("Vehicles", "vehicles", "car"),
            ("Battery", "battery", "battery"),
            ("Wallet & rewards", "wallet", "wallet"),
            ("History", "history", "clock"),
            ("Complaints", "complaints", "flag"),
        ]),
    ],
    "OPERATOR": [
        ("Operate", [
            ("Dashboard", "operator_dashboard", "home"),
            ("Stations & chargers", "op_stations", "map"),
            ("Bookings & queue", "op_bookings", "calendar"),
            ("Maintenance", "op_maintenance", "tool"),
            ("Complaints", "op_complaints", "flag"),
        ]),
    ],
    "ADMIN": [
        ("Administer", [
            ("Dashboard", "admin_dashboard", "home"),
            ("Users", "admin_users", "users"),
            ("Stations", "admin_stations", "map"),
            ("Complaints", "admin_complaints", "flag"),
            ("Reports", "admin_reports", "chart"),
        ]),
        ("Database", [
            ("DB explorer", "admin_db", "db"),
            ("Settings", "admin_settings", "gear"),
        ]),
    ],
}

HOME = {"USER": "user_dashboard", "OPERATOR": "operator_dashboard", "ADMIN": "admin_dashboard"}
