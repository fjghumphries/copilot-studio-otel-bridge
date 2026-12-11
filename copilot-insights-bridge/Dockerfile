FROM python:3.12-slim

LABEL org.opencontainers.image.source="https://github.com/fjghumphries/copilot-studio-otel-bridge" \
      org.opencontainers.image.description="Copilot Studio (App Insights) to Dynatrace / Arize AX OTLP bridge"

ENV PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1

WORKDIR /app

# Dependencies first, so source changes don't invalidate this layer.
COPY pyproject.toml .
RUN pip install --no-cache-dir .

COPY src/ src/

# Health endpoints (/health, /ready) for container probes.
EXPOSE 8080

# Always-on loop. For scheduled jobs override with: python -m src.main --once
CMD ["python", "-m", "src.main"]
