# Attribution

This project is derived from
[Arize-ai/msft-copilot-integration](https://github.com/Arize-ai/msft-copilot-integration),
written by Rich Young. The full upstream commit history is preserved in this repository.
The extraction, reconstruction and span-building pipeline is his work.

## What this project changes

- Adds Dynatrace as an export target, using OTLP over HTTP and the OpenTelemetry `gen_ai.*`
  semantic conventions, alongside the existing OpenInference output.
- Attributes spans to individual Copilot Studio agents.
- Adds deployment assets for Azure.

See [`docs/ADAPTATION_PLAN.md`](docs/ADAPTATION_PLAN.md) for the full plan.

## License status

The upstream repository does not currently publish a license file. This repository therefore
does not either. It is private while the reuse terms are agreed with the upstream author.
Do not redistribute it until a license is added.
