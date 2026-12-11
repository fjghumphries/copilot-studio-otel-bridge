# Attribution

This project is derived from
[Arize-ai/msft-copilot-integration](https://github.com/Arize-ai/msft-copilot-integration),
written by Rich Young. The full upstream commit history is preserved in this repository.
The extraction, reconstruction and span-building pipeline is his work.

## What this project changes

Export
- Adds Dynatrace as an export target, using OTLP over HTTP and the OpenTelemetry `gen_ai.*`
  semantic conventions, alongside the existing OpenInference output for Arize AX.
- Adds a generic OTLP/HTTP target, and chooses the attribute convention per target.
- Marks the root `invoke_agent` span as a `server` span so Dynatrace builds services and shows
  the traces in Distributed Tracing.
- Attributes spans to individual Copilot Studio agents, with one Dynatrace service per agent.

Extraction and reliability
- Windows Application Insights queries by ingestion time, so late events are not missed and a
  short poll interval is safe.
- Clamps the query window to what Dynatrace will accept (it silently drops older spans).
- Fixes silent span loss on large cycles (exporter queue sizing and periodic flush) and a
  quadratic deduplication step.

Operations
- Adds deployment assets for Azure (Bicep templates and a Terraform module), a hand-over guide
  for platform teams, and instructions for running on a laptop.

See [`docs/ADAPTATION_PLAN.md`](docs/ADAPTATION_PLAN.md) for the full plan.

## License status

The upstream repository does not currently publish a license file, and neither does this one.
The upstream author (Rich Young, Arize) has agreed to this reuse and suggested contributing the
changes back. A license will be added here once one is agreed with upstream, so that the two
repositories stay consistent. Until then, no license is granted beyond what upstream permits.
