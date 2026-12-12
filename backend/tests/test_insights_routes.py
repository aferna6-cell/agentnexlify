"""Route registration for the AURA-inspired additions (2026-08-06).

Proves main.py actually mounts the new routers — a missed include_router
is a silent 404 in prod.
"""

import sys
from pathlib import Path

REPO_ROOT = Path(__file__).parent.parent.parent
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))


def _app_signatures():
    from backend.main import app
    from backend.route_introspection import route_signatures

    return route_signatures(app)


def test_insights_routes_registered():
    signatures = _app_signatures()
    assert ("GET", "/api/v1/insights/{tenant_id}/daily-focus") in signatures
    assert ("GET", "/api/v1/insights/{tenant_id}/response-score") in signatures


def test_appointment_brief_routes_registered():
    signatures = _app_signatures()
    assert (
        "POST",
        "/api/v1/appointments/{tenant_id}/{appointment_id}/brief",
    ) in signatures
    assert (
        "POST",
        "/api/v1/appointments/{tenant_id}/{appointment_id}/follow-up-draft",
    ) in signatures


def test_billing_ai_usage_route_registered():
    signatures = _app_signatures()
    assert ("GET", "/api/v1/billing/ai-usage") in signatures
