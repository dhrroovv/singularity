from collections.abc import Iterator

import pytest
from fastapi.testclient import TestClient

from app.main import app


# One client for all tests: the engine's connections belong to one event loop.
@pytest.fixture(scope="module")
def client() -> Iterator[TestClient]:
    with TestClient(app) as test_client:
        yield test_client


def test_health(client: TestClient) -> None:
    response = client.get("/health")

    assert response.status_code == 200
    assert response.json() == {"status": "ok"}


def test_create_then_list_note(client: TestClient) -> None:
    created = client.post("/notes", json={"text": "from the test"})

    assert created.status_code == 201
    assert created.json() in client.get("/notes").json()


def test_empty_note_is_rejected(client: TestClient) -> None:
    assert client.post("/notes", json={"text": ""}).status_code == 422
