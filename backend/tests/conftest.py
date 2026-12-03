"""Shared test fixtures for backend tests."""

import asyncio
import os
from unittest.mock import MagicMock

# MUST be set before any backend import — backend.config reads env at import time.
os.environ.setdefault("TESTING", "1")
# Same neutral test secrets as tests/conftest.py. This file imports
# backend.main below, which freezes settings and JWT verification. If a
# backend test is collected first, seeding here is the only chance to install
# them before that freeze. setdefault keeps an explicit environment intact.
os.environ.setdefault("API_SECRET_KEY", "test-secret-key-for-jwt")
os.environ.setdefault("JWT_SECRET_KEY", "test-secret-key-for-jwt")
os.environ.setdefault("ADMIN_API_SECRET_KEY", "test-admin-secret-key-for-jwt")

import httpx
import pytest
import starlette.background as starlette_background
import starlette.concurrency as starlette_concurrency

import backend.models.database as _db_module

from backend.main import app

_REAL_ASGI_TRANSPORT = httpx.ASGITransport
_REAL_ASYNC_CLIENT = httpx.AsyncClient


async def _run_threadpool_inline(func, *args, **kwargs):
    return func(*args, **kwargs)


async def _skip_background_tasks(self):
    return None


@pytest.fixture(autouse=True)
def _stable_asgi_test_execution(monkeypatch):
    """Avoid local ASGI threadpool stalls in response-level tests."""
    monkeypatch.setattr(
        starlette_background,
        "run_in_threadpool",
        _run_threadpool_inline,
    )
    monkeypatch.setattr(
        starlette_concurrency,
        "run_in_threadpool",
        _run_threadpool_inline,
    )
    monkeypatch.setattr(
        starlette_background.BackgroundTasks,
        "__call__",
        _skip_background_tasks,
    )
    import fastapi.concurrency as fastapi_concurrency
    from backend.routers import managed_agent_runs

    monkeypatch.setattr(
        fastapi_concurrency,
        "run_in_threadpool",
        _run_threadpool_inline,
    )
    monkeypatch.setattr(
        managed_agent_runs,
        "run_in_threadpool",
        _run_threadpool_inline,
    )


class SyncASGITestClient:
    """Small sync wrapper around httpx.AsyncClient for ASGI app tests.

    Starlette's TestClient currently deadlocks in this environment during
    lifespan startup, so backend tests issue isolated ASGI requests through
    httpx instead.
    """

    def __init__(self, asgi_app):
        self._app = asgi_app

    __test__ = False

    async def _request(self, method, url, **kwargs):
        transport = _REAL_ASGI_TRANSPORT(
            app=self._app,
            raise_app_exceptions=False,
        )
        async with _REAL_ASYNC_CLIENT(
            transport=transport,
            base_url="http://testserver",
        ) as client:
            return await client.request(method, url, **kwargs)

    def request(self, method, url, **kwargs):
        return asyncio.run(self._request(method, url, **kwargs))

    def get(self, url, **kwargs):
        return self.request("GET", url, **kwargs)

    def post(self, url, **kwargs):
        return self.request("POST", url, **kwargs)

    def put(self, url, **kwargs):
        return self.request("PUT", url, **kwargs)

    def patch(self, url, **kwargs):
        return self.request("PATCH", url, **kwargs)

    def delete(self, url, **kwargs):
        return self.request("DELETE", url, **kwargs)

    def close(self):
        return None


@pytest.fixture(autouse=True)
def _stub_supabase_singletons(monkeypatch):
    """Install a MagicMock as the module-level Supabase singleton.

    Routers import ``get_service_supabase`` (and its tenant-scoped
    sibling) at module load time, so any attempt to patch the function
    object in a single fixture would be ineffective — the router already
    holds its own reference. Seed the module-level cache directly so
    any caller of ``get_service_supabase()`` returns the mock without
    touching ``supabase.create_client``. The deprecated ``get_supabase``
    alias is still defined in ``backend.models.database`` as a safety
    net but has no active call sites as of 2026-04-09.

    Own the assignment on pytest's shared ``monkeypatch`` fixture. A
    direct write plus ``finally`` runs before ``monkeypatch.undo()``, so a
    test that also patches ``_service_client`` (prospecting's
    ``_wire_fake_db``) leaves its observed MagicMock installed. Stacking
    this fixture's patch first makes undo restore that later patch and
    then the exact pre-fixture object.
    """
    mock = MagicMock()
    monkeypatch.setattr(_db_module, "_service_client", mock)
    monkeypatch.setattr(_db_module, "_public_client", mock)
    yield mock


@pytest.fixture()
def client():
    """Unauthenticated test client."""
    test_client = SyncASGITestClient(app)
    try:
        yield test_client
    finally:
        test_client.close()


@pytest.fixture()
def mock_supabase(_stub_supabase_singletons):
    """Return the shared MagicMock seeded into the Supabase singletons."""
    return _stub_supabase_singletons


def _make_tenant_row(tenant_id="00000000-0000-0000-0000-000000000001", **overrides):
    """Factory for tenant DB rows."""
    row = {
        "id": tenant_id,
        "business_name": "Test Business",
        "owner_email": "owner@test.com",
        "plan": "growth",
        "plan_status": "active",
        "password_hash": "$2b$12$LJ3m4ys5sE8gR8c8G8v0eOSAkRsF5F5F5F5F5F5F5F5F5F5F5F5F5",
        "business_type": "general",
        "owner_name": "Test Owner",
    }
    row.update(overrides)
    return row


def _make_auth_token(tenant_id="00000000-0000-0000-0000-000000000001"):
    """Create a valid JWT for testing authenticated endpoints."""
    from jose import jwt
    from backend.config import settings
    from datetime import datetime, timedelta, timezone

    payload = {
        "tenant_id": tenant_id,
        "email": "owner@test.com",
        "plan": "growth",
        "business_name": "Test Business",
        "exp": datetime.now(timezone.utc) + timedelta(hours=24),
    }
    return jwt.encode(payload, settings.api_secret_key, algorithm="HS256")


@pytest.fixture()
def auth_headers():
    """Authorization headers with valid JWT."""
    token = _make_auth_token()
    return {"Authorization": f"Bearer {token}"}


@pytest.fixture()
def auth_headers_for():
    """Factory: Authorization headers for a specific tenant."""
    def _make(tenant_id):
        token = _make_auth_token(tenant_id)
        return {"Authorization": f"Bearer {token}"}
    return _make
