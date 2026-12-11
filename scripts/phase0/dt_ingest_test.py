"""Phase 0 test: can this Dynatrace tenant ingest our spans, and how old can they be?

Sends a handful of tiny OTLP/HTTP *protobuf* spans (Dynatrace rejects OTLP/JSON) with
start times from "now" back to 90 days ago, then prints the DQL to check which ones landed.

    export DT_ENV_URL=https://<env-id>.live.dynatrace.com      # NOT *.apps.dynatrace.com
    export DT_API_TOKEN=...                                     # never pass on the command line
    python scripts/phase0/dt_ingest_test.py

Optional: PHASE0_AGES="30m,1h,3h,6h,12h,24h" probes other ages (a "now" control is always added).

Token scope: openTelemetryTrace.ingest (classic dt0c01.*) or openpipeline:traces:ingest
(platform dt0s16.*). The auth scheme is chosen from the token prefix. The token is never
printed or logged.

Requires: opentelemetry-sdk, opentelemetry-exporter-otlp-proto-http
"""

from __future__ import annotations

import logging
import os
import sys
import time
import uuid
from datetime import datetime, timezone
from urllib.parse import urlparse

from opentelemetry.exporter.otlp.proto.http.trace_exporter import OTLPSpanExporter
from opentelemetry.sdk.resources import Resource
from opentelemetry.sdk.trace import TracerProvider
from opentelemetry.sdk.trace.export import SimpleSpanProcessor, SpanExportResult

SERVICE_NAME = "copilot-bridge-phase0"
# (label, age in hours). "now" is the control: if it fails, nothing else is meaningful.
# Override with PHASE0_AGES, e.g. PHASE0_AGES="30m,1h,3h,6h,12h,24h" (units: m, h, d).
DEFAULT_AGES = [("now", 0.1), ("2d", 48), ("7d", 24 * 7), ("30d", 24 * 30), ("90d", 24 * 90)]


def parse_ages(spec: str) -> "list[tuple[str, float]]":
    units = {"m": 1 / 60, "h": 1.0, "d": 24.0}
    out: "list[tuple[str, float]]" = [("now", 0.1)]
    for tok in (s.strip() for s in spec.split(",") if s.strip()):
        if tok[-1] not in units or not tok[:-1].replace(".", "", 1).isdigit():
            fail(f"bad PHASE0_AGES entry {tok!r}; use e.g. 30m, 6h, 2d")
        out.append((tok, float(tok[:-1]) * units[tok[-1]]))
    return out



def fail(msg: str) -> "None":
    print(f"ERROR: {msg}", file=sys.stderr)
    sys.exit(2)


AGES = parse_ages(os.environ["PHASE0_AGES"]) if os.environ.get("PHASE0_AGES") else DEFAULT_AGES


def base_url(raw: str) -> str:
    u = urlparse(raw.strip().rstrip("/"))
    if u.scheme not in ("https", "http") or not u.netloc:
        fail("DT_ENV_URL must look like https://<env-id>.live.dynatrace.com")
    if ".apps." in u.netloc:
        fail(
            "DT_ENV_URL uses an *.apps.* host. OTLP ingest needs https://<env-id>.live.dynatrace.com "
            "(the .apps. form returns 404)."
        )
    return f"{u.scheme}://{u.netloc}"  # drop any path; we add /api/v2/otlp ourselves


def auth_header(token: str) -> str:
    # classic access tokens use Api-Token; platform tokens use Bearer
    return f"Api-Token {token}" if token.startswith("dt0c") else f"Bearer {token}"


class RecordingExporter(OTLPSpanExporter):
    """Remembers each export result so we can report per-span success without a network sniffer."""

    results: list[tuple[str, SpanExportResult]] = []

    def export(self, spans):  # type: ignore[override]
        result = super().export(spans)
        for s in spans:
            self.results.append((s.attributes.get("phase0.label", "?"), result))
        return result


def main() -> int:
    env_url = os.environ.get("DT_ENV_URL", "")
    token = os.environ.get("DT_API_TOKEN", "")
    if not env_url or not token:
        fail("set DT_ENV_URL and DT_API_TOKEN in the environment")

    logging.basicConfig(level=logging.ERROR)  # exporter logs final HTTP failures at ERROR; retries are noisy
    endpoint = f"{base_url(env_url)}/api/v2/otlp/v1/traces"
    run_id = uuid.uuid4().hex[:12]

    exporter = RecordingExporter(
        endpoint=endpoint,
        headers={"Authorization": auth_header(token)},
        compression=None,
        timeout=15,
    )
    provider = TracerProvider(
        resource=Resource.create({"service.name": SERVICE_NAME, "phase0.run_id": run_id})
    )
    provider.add_span_processor(SimpleSpanProcessor(exporter))
    tracer = provider.get_tracer("phase0")

    now_ns = time.time_ns()
    for label, age_h in AGES:
        start = now_ns - int(age_h * 3600 * 1e9)
        span = tracer.start_span(
            name="invoke_agent phase0",
            start_time=start,
            attributes={
                "phase0.label": label,
                "phase0.run_id": run_id,
                "gen_ai.operation.name": "invoke_agent",
                "gen_ai.provider.name": "microsoft.copilot_studio",
                "gen_ai.agent.name": "Phase0 Test Agent",
                "gen_ai.conversation.id": f"phase0-{run_id}",
            },
        )
        span.end(end_time=start + 250_000_000)  # 250 ms

    provider.force_flush()
    provider.shutdown()

    print(f"endpoint : {endpoint}")
    print(f"run id   : {run_id}")
    print("HTTP-level result per span (True = the endpoint accepted the request):")
    ok_all = True
    for label, res in RecordingExporter.results:
        ok = res == SpanExportResult.SUCCESS
        ok_all &= ok
        print(f"  {label:>4}  {'accepted' if ok else 'REJECTED'}")
    print(
        "\nA 200 only means 'received and will be processed'. Whether each span was STORED is "
        "undocumented -- check with DQL (wait ~1 minute):\n"
    )
    print("One narrow query per span (a single 100-day query would scan far more data):\n")
    for label, age_h in AGES:
        start_s = (now_ns - int(age_h * 3600 * 1e9)) / 1e9
        lo = datetime.fromtimestamp(start_s - 1800, tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        hi = datetime.fromtimestamp(start_s + 1800, tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        print(
            f"# {label}\n"
            f'fetch spans, from: "{lo}", to: "{hi}"\n'
            f'| filter service.name == "{SERVICE_NAME}" and phase0.run_id == "{run_id}"\n'
            f"| fields start_time, phase0.label"
        )
    print("\nExpected if old spans are accepted: one row from each of the 5 queries.")
    return 0 if ok_all else 1


if __name__ == "__main__":
    sys.exit(main())
