# syntax=docker/dockerfile:1

# Version pinning support (default: latest; override via --build-arg N8N_VERSION=x.y.z)
ARG N8N_VERSION=latest
FROM docker.io/n8nio/n8n:${N8N_VERSION}

# OCI Standard Metadata
LABEL org.opencontainers.image.title="Universal n8n Production Container" \
      org.opencontainers.image.description="Platform-agnostic n8n image for Render, Railway, Fly.io, Koyeb, Cloud Run, and Local Docker"

# Core Network & Reverse Proxy Defaults (all overridable at runtime via platform env vars)
ENV N8N_LISTEN_ADDRESS=0.0.0.0 \
    N8N_HOST=0.0.0.0 \
    N8N_PORT=5678 \
    N8N_PROXY_HOPS=1 \
    GENERIC_TIMEZONE=UTC \
    TZ=UTC \
    # Modern Security & Hygiene
    N8N_ENFORCE_SETTINGS_FILE_PERMISSIONS=true \
    N8N_DIAGNOSTICS_ENABLED=false \
    N8N_VERSION_NOTIFICATIONS_ENABLED=false \
    # Storage & Memory Protection (auto-cleans old execution logs)
    EXECUTIONS_DATA_PRUNE=true \
    EXECUTIONS_DATA_MAX_AGE=168 \
    EXECUTIONS_DATA_PRUNE_MAX_COUNT=5000

# Universal Boot Wrapper (auto-adapts to Cloud Platform PORT, HTTPS URLs, and PID 1 signals)
COPY --chown=node:node --chmod=755 <<'EOF' /usr/local/bin/universal-entrypoint.sh
#!/bin/sh
set -eu

# 1. Dynamic Port Binding (Render, Railway, Cloud Run, Koyeb, Fly.io, Local)
export N8N_PORT="${PORT:-${N8N_PORT:-5678}}"

# 2. Auto-detect Public URL using modern N8N_WEBHOOK_URL (avoids deprecated WEBHOOK_URL)
if [ -z "${N8N_WEBHOOK_URL:-}" ]; then
  if [ -n "${RENDER_EXTERNAL_URL:-}" ]; then
    export N8N_WEBHOOK_URL="${RENDER_EXTERNAL_URL%/}/"
  elif [ -n "${RAILWAY_PUBLIC_DOMAIN:-}" ]; then
    export N8N_WEBHOOK_URL="https://${RAILWAY_PUBLIC_DOMAIN%/}/"
  elif [ -n "${KOYEB_PUBLIC_DOMAIN:-}" ]; then
    export N8N_WEBHOOK_URL="https://${KOYEB_PUBLIC_DOMAIN%/}/"
  elif [ -n "${FLY_APP_NAME:-}" ]; then
    export N8N_WEBHOOK_URL="https://${FLY_APP_NAME}.fly.dev/"
  fi
fi

# 3. Sync Editor Base URL with Webhook URL if not explicitly set
if [ -z "${N8N_EDITOR_BASE_URL:-}" ] && [ -n "${N8N_WEBHOOK_URL:-}" ]; then
  export N8N_EDITOR_BASE_URL="${N8N_WEBHOOK_URL}"
fi

# 4. Smart Cookie Security (true on HTTPS cloud hosts, false on plain local HTTP)
if [ -z "${N8N_SECURE_COOKIE:-}" ]; then
  case "${N8N_WEBHOOK_URL:-}" in
    https://*) export N8N_SECURE_COOKIE="true" ;;
    *) export N8N_SECURE_COOKIE="false" ;;
  esac
fi

# 5. Select Official Entrypoint + Graceful PID 1 Reaping via tini (only when PID is 1)
if [ -x "/docker-entrypoint.sh" ]; then
  TARGET="/docker-entrypoint.sh"
else
  TARGET="n8n"
fi

if [ "$$" -eq 1 ] && command -v tini >/dev/null 2>&1; then
  exec tini -- "$TARGET" "$@"
else
  exec "$TARGET" "$@"
fi
EOF

# Run strictly as non-root user
USER node

EXPOSE 5678

# Built-in Zero-Dependency Healthcheck (works with dynamic PORT)
HEALTHCHECK --interval=30s --timeout=10s --start-period=60s --retries=3 \
  CMD node -e "fetch('http://127.0.0.1:' + (process.env.PORT || process.env.N8N_PORT || 5678) + '/healthz').then(r => process.exit(r.ok ? 0 : 1)).catch(() => process.exit(1))"

ENTRYPOINT ["/usr/local/bin/universal-entrypoint.sh"]
CMD ["start"]
