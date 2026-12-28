from __future__ import annotations

import pytest
from test_timelapse_groups import seed

from latent.storage import StateStore


@pytest.fixture
def store(tmp_path):
    seed(tmp_path)
    with StateStore(tmp_path) as opened:
        # Two photos without a date, one of another year, and one in the trash.
        for identifier in (5, 6):
            opened.connection.execute("UPDATE assets SET capture_at=NULL WHERE id=?", (identifier,))
        opened.connection.execute(
            "UPDATE assets SET capture_at='2024-12-31 23:59:59' WHERE id=30"
        )
        opened.connection.execute(
            "INSERT INTO hidden_assets "
            "SELECT provider, remote_path, 'trash' FROM assets WHERE id=10"
        )
        # The same moment sorts by name.
        opened.connection.execute(
            "UPDATE assets SET capture_at=(SELECT capture_at FROM assets WHERE id=20) WHERE id=21"
        )
        yield opened


def expected(store, accept):
    rows = store.connection.execute("SELECT id, capture_at, name FROM assets").fetchall()
    kept = [row for row in rows if row["id"] != 10 and accept(row)]
    kept.sort(key=lambda row: (row["capture_at"] or "", row["name"], row["id"]))
    return [row["id"] for row in kept]


@pytest.mark.parametrize(
    ("arguments", "accept"),
    [
        ({}, lambda row: True),
        ({"capture_date": "2025"}, lambda row: (row["capture_at"] or "").startswith("2025")),
        ({"capture_date": "2024-12"}, lambda row: row["id"] == 30),
        ({"capture_date": "2025-06-01"}, lambda row: (row["capture_at"] or "").startswith("2025")),
        ({"search_query": "dsc0003"}, lambda row: "DSC0003" in row["name"]),
        ({"allowed_asset_ids": [30, 3, 10, 6]}, lambda row: row["id"] in {30, 3, 6}),
    ],
)
def test_pages_follow_the_library_order_and_count(store, arguments, accept):
    ids = expected(store, accept)
    pages = []
    for offset in range(0, 45, 7):
        page = store.library_assets(limit=7, offset=offset, **arguments)
        assert all(asset["contact_path"] for asset in page)
        pages.extend(asset["id"] for asset in page)
    assert pages == ids
    assert store.library_asset_ids(**arguments) == ids
    assert store.library_asset_count(**arguments) == len(ids)


def test_day_counts_skip_hidden_and_undated_photos(store):
    days = {row["capture_date"]: row["asset_count"] for row in store.library_dates()}
    assert days == {"2025-06-01": 38, "2024-12-31": 1}


def test_a_page_does_not_sort_the_whole_library(store):
    statements = []
    store.connection.set_trace_callback(statements.append)
    store.library_assets(limit=7)
    store.connection.set_trace_callback(None)
    plan = store.connection.execute(f"EXPLAIN QUERY PLAN {statements[0]}").fetchall()
    assert not any("TEMP B-TREE" in row["detail"] for row in plan)
