# syntax=docker/dockerfile:1
#
# Vollständiger Stack für Job Match & Apply. Gestartet wird er über docker-compose.yml:
#   target "api" – Express-API (Node 22, tsx) + Python 3.12 für den Bewerbungs-Assistenten + OCR-Tools
#   target "web" – nginx liefert die gebaute Angular-Oberfläche aus und leitet /api an die API weiter
#
# Die API lauscht weiterhin nur auf 127.0.0.1 im Container. Der web-Container teilt sich deren
# Netzwerk-Namensraum (network_mode: service:api) und ist der einzige Eingang.

FROM node:22-bookworm-slim AS node

FROM python:3.12-slim-bookworm AS base
COPY --from=node /usr/local/bin/node /usr/local/bin/node
COPY --from=node /usr/local/lib/node_modules /usr/local/lib/node_modules
RUN ln -s ../lib/node_modules/npm/bin/npm-cli.js /usr/local/bin/npm \
 && ln -s ../lib/node_modules/npm/bin/npx-cli.js /usr/local/bin/npx \
 && apt-get update \
 && apt-get install -y --no-install-recommends \
      ca-certificates poppler-utils tesseract-ocr tesseract-ocr-deu tesseract-ocr-eng \
 && rm -rf /var/lib/apt/lists/* \
 && pip install --no-cache-dir PyYAML
WORKDIR /app

# Abhängigkeiten getrennt vom Quellcode, damit Codeänderungen den npm-Cache nicht verwerfen.
FROM base AS deps
COPY package.json package-lock.json ./
COPY server/package.json server/package-lock.json server/
COPY web/package.json web/package-lock.json web/
RUN npm ci --no-audit --no-fund \
 && npm --prefix server ci --no-audit --no-fund \
 && npm --prefix web ci --no-audit --no-fund

FROM deps AS web-build
COPY web web
RUN npm --prefix web run build

FROM nginx:1.27-alpine AS web
COPY docker/nginx.conf /etc/nginx/conf.d/default.conf
COPY --from=web-build /app/web/dist/web/browser /usr/share/nginx/html

FROM deps AS api
# Agent Center: Claude CLI in der vom Projekt freigegebenen Version (siehe testedVersionPatterns in
# server/src/agents/provider-adapters.ts) und Bubblewrap als Sandbox. Die API startet Agenten unter
# Linux nur innerhalb von bwrap; ohne bwrap bleibt der Provider gesperrt.
ARG CLAUDE_CODE_VERSION=2.1.234
RUN apt-get update \
 && apt-get install -y --no-install-recommends bubblewrap \
 && rm -rf /var/lib/apt/lists/* \
 && npm install -g --no-audit --no-fund "@anthropic-ai/claude-code@${CLAUDE_CODE_VERSION}" \
 && claude --version
# Jobsuche: job-search-mcp in einer eigenen Linux-Venv (.venv-linux; die macOS-Venv .venv wird nicht
# ins Image kopiert) plus die Systembibliotheken für den Camoufox-Browser. Vor dem übrigen Quellcode,
# damit Codeänderungen diese Schicht nicht neu bauen.
COPY integrations/job-search-mcp integrations/job-search-mcp
RUN python -m venv integrations/job-search-mcp/.venv-linux \
 && integrations/job-search-mcp/.venv-linux/bin/pip install --no-cache-dir --disable-pip-version-check ./integrations/job-search-mcp \
 && integrations/job-search-mcp/.venv-linux/bin/python -m playwright install-deps firefox \
 && rm -rf /var/lib/apt/lists/*
COPY . .
RUN test -f integrations/bewerbungs-schreib-assistent/SKILL.md \
 || (echo "Submodules fehlen: vorher 'git submodule update --init --recursive' ausführen." >&2 && exit 1)
# bwrap braucht ein eigenes User-Namespace; das gibt es nur für einen normalen Nutzer, nicht für root
# ohne CAP_SYS_ADMIN. Die API läuft deshalb als "app" (UID 1000).
RUN useradd --create-home --uid 1000 app \
 && mkdir -p /app/.local-data /app/.application-work \
 && chown -R app:app /app/.local-data /app/.application-work
# JOB_SEARCH_TIMEOUT_MS: StepStone (Camoufox) braucht im Container gut 2 Minuten; 30 s Standardlimit reicht nicht.
ENV PORT=3000 \
    ALLOW_EXTERNAL_PORTALS=0 \
    HOME=/home/app \
    JOB_SEARCH_MCP_LAUNCH_FILE=/app/docker/job-search-mcp-launch.linux.json \
    JOB_SEARCH_TIMEOUT_MS=180000
USER app
# Camoufox-Browser in den Cache des Nutzers "app" laden (gehört zur Jobsuche, nicht zu den Agenten).
# Feste Version: Neuere Builds heißen intern "camoucat" und werden von camoufox 0.5.4 nicht mehr gefunden
# ("Camoufox is not installed"); damit schlug z. B. die StepStone-Suche im Container fehl.
ARG CAMOUFOX_BROWSER=official/159.0-beta.43
RUN /app/integrations/job-search-mcp/.venv-linux/bin/python -m camoufox fetch "${CAMOUFOX_BROWSER}"
WORKDIR /app/server
# node selbst ist PID-1-Kind von tini (compose: init: true) und bekommt SIGTERM direkt.
CMD ["node", "--import", "tsx", "src/index.ts"]
