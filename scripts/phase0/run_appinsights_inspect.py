"""Run scripts/phase0/appinsights_inspect.kql against an Application Insights resource.

Uses the same call the bridge uses (LogsQueryClient.query_resource + DefaultAzureCredential), so a
success here also proves the signed-in identity has the read access the bridge will need.

    az login
    export APPINSIGHTS_RESOURCE_ID=/subscriptions/<sub>/resourceGroups/<rg>/providers/microsoft.insights/components/<name>
    python scripts/phase0/run_appinsights_inspect.py [query numbers, e.g. 4 5 6]

Read-only. The queries project names and counts only, never message text or user IDs.
Requires: azure-monitor-query, azure-identity
"""

from __future__ import annotations

import os
import re
import sys
from datetime import timedelta
from pathlib import Path

from azure.core.exceptions import HttpResponseError
from azure.identity import DefaultAzureCredential
from azure.monitor.query import LogsQueryClient, LogsQueryStatus

KQL_FILE = Path(__file__).with_name("appinsights_inspect.kql")
DIVIDER = re.compile(r"^// -{10,}\s*$", re.MULTILINE)
MAX_ROWS = 40


def load_queries() -> list[tuple[str, str]]:
    """Split the .kql file into (title, query) pairs. Chunk 0 is the file header and is skipped."""
    out = []
    for chunk in DIVIDER.split(KQL_FILE.read_text())[1:]:
        lines = [ln for ln in chunk.strip().splitlines() if ln.strip()]
        title = next((ln[2:].strip() for ln in lines if ln.startswith("//")), "(untitled)")
        body = "\n".join(ln for ln in lines if not ln.lstrip().startswith("//"))
        if body.strip():
            out.append((title, body))
    return out


def show(columns: list[str], rows: list) -> None:
    if not rows:
        print("   (no rows)")
        return
    shown = [[("" if v is None else str(v)) for v in r] for r in rows[:MAX_ROWS]]
    widths = [max(len(c), *(len(r[i]) for r in shown)) for i, c in enumerate(columns)]
    print("   " + "  ".join(c.ljust(w) for c, w in zip(columns, widths)))
    for r in shown:
        print("   " + "  ".join(v.ljust(w) for v, w in zip(r, widths)))
    if len(rows) > MAX_ROWS:
        print(f"   ... {len(rows) - MAX_ROWS} more rows")


def main() -> int:
    rid = os.environ.get("APPINSIGHTS_RESOURCE_ID", "").strip()
    if not rid.lower().startswith("/subscriptions/"):
        print("ERROR: set APPINSIGHTS_RESOURCE_ID to the full resource ID", file=sys.stderr)
        return 2

    queries = load_queries()
    wanted = {int(a) for a in sys.argv[1:] if a.isdigit()}
    client = LogsQueryClient(DefaultAzureCredential())

    failures = 0
    for n, (title, body) in enumerate(queries, start=1):
        if wanted and n not in wanted:
            continue
        print(f"\n[{n}] {title}")
        try:
            res = client.query_resource(rid, body, timespan=timedelta(days=30))
        except HttpResponseError as exc:
            failures += 1
            print(f"   ERROR {exc.status_code}: {str(exc.message).splitlines()[0][:200]}")
            continue
        if res.status == LogsQueryStatus.PARTIAL:
            print("   (partial result)")
        table = res.tables[0] if res.tables else None
        show(list(table.columns) if table else [], list(table.rows) if table else [])
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
