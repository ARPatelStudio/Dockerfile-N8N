# syntax=docker/dockerfile:1

# Pinned to lightweight n8n 1.x for 512 MB RAM tiers (override via --build-arg N8N_VERSION=x.y.z)
ARG N8N_VERSION=1.81.4
FROM docker.io/n8nio/n8n:${N8N_VERSION}

# OCI Standard Metadata
LABEL org.opencontainers.image.title="Universal n8n 1.x Production Container (512MB RAM Optimized + Keep-Alive)" \
      org.opencontainers.image.description="Platform-agnostic n8n 1.x image with low-RAM tuning, auto heap sizing, and optional self-ping for Render, Railway, Fly.io, Koyeb, Cloud Run, and Local Docker"

# Core Network, Reverse Proxy, Memory-Safe & Self-Ping Defaults (all overridable via platform env vars)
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
    N8N_METRICS=false \
    # Low-RAM & Storage Protection (512MB Free Tier Safe)
    N8N_RUNNERS_ENABLED=false \
    N8N_DEFAULT_BINARY_DATA_MODE=filesystem \
    N8N_CONCURRENCY_PRODUCTION_LIMIT=2 \
    DB_SQLITE_POOL_SIZE=2 \
    EXECUTIONS_DATA_PRUNE=true \
    EXECUTIONS_DATA_MAX_AGE=168 \
    EXECUTIONS_DATA_PRUNE_MAX_COUNT=5000 \
    EXECUTIONS_DATA_SAVE_ON_SUCCESS=none \
    EXECUTIONS_DATA_SAVE_MANUAL_EXECUTIONS=false \
    # Optional Self-Ping Keep-Alive (600s = 10 min; set ENABLE_SELF_PING=false in platform env to disable)
    ENABLE_SELF_PING=true \
    SELF_PING_INTERVAL=600

# Universal Boot Wrapper (auto-adapts to Cloud PORT, HTTPS URLs, Container RAM, Self-Ping, and PID 1 signals)
COPY --chown=node:node --chmod=755 <<'EOF' /usr/local/bin/universal-entrypoint.sh
#!/bin/sh
set -eu

# 1. Dynamic Port Binding (Render, Railway, Cloud Run, Koyeb, Fly.io, Local)
export N8N_PORT="${PORT:-${N8N_PORT:-5678}}"

# 2. Auto-detect Public URL (syncs both N8N_WEBHOOK_URL and n8n 1.x native WEBHOOK_URL)
if [ -z "${N8N_WEBHOOK_URL:-}" ]; then
  if [ -n "${WEBHOOK_URL:-}" ]; then
    export N8N_WEBHOOK_URL="${WEBHOOK_URL%/}/"
  elif [ -n "${RENDER_EXTERNAL_URL:-}" ]; then
    export N8N_WEBHOOK_URL="${RENDER_EXTERNAL_URL%/}/"
  elif [ -n "${RAILWAY_PUBLIC_DOMAIN:-}" ]; then
    export N8N_WEBHOOK_URL="https://${RAILWAY_PUBLIC_DOMAIN%/}/"
  elif [ -n "${KOYEB_PUBLIC_DOMAIN:-}" ]; then
    export N8N_WEBHOOK_URL="https://${KOYEB_PUBLIC_DOMAIN%/}/"
  elif [ -n "${FLY_APP_NAME:-}" ]; then
    export N8N_WEBHOOK_URL="https://${FLY_APP_NAME}.fly.dev/"
  fi
fi

if [ -z "${WEBHOOK_URL:-}" ] && [ -n "${N8N_WEBHOOK_URL:-}" ]; then
  export WEBHOOK_URL="${N8N_WEBHOOK_URL}"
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

# 5. Auto-tune Node.js V8 Heap from Container cgroup RAM Limit (60% cap = ~307MB on 512MB tiers)
if [ -z "${NODE_OPTIONS:-}" ]; then
  MEM_LIMIT_BYTES=""
  if [ -r /sys/fs/cgroup/memory.max ]; then
    VAL="$(cat /sys/fs/cgroup/memory.max 2>/dev/null || true)"
    case "$VAL" in
      ""|max|*[!0-9]*) ;;
      *)
        if [ "${#VAL}" -le 12 ]; then
          MEM_LIMIT_BYTES="$VAL"
        fi
        ;;
    esac
  elif [ -r /sys/fs/cgroup/memory/memory.limit_in_bytes ]; then
    VAL="$(cat /sys/fs/cgroup/memory/memory.limit_in_bytes 2>/dev/null || true)"
    case "$VAL" in
      ""|max|*[!0-9]*) ;;
      *)
        if [ "${#VAL}" -le 12 ]; then
          MEM_LIMIT_BYTES="$VAL"
        fi
        ;;
    esac
  fi

  if [ -n "$MEM_LIMIT_BYTES" ]; then
    MEM_MB=$((MEM_LIMIT_BYTES / 1024 / 1024))
    if [ "$MEM_MB" -gt 0 ] && [ "$MEM_MB" -le 8192 ]; then
      HEAP_MB=$((MEM_MB * 60 / 100))
      if [ "$HEAP_MB" -lt 256 ]; then HEAP_MB=256; fi
      if [ "$HEAP_MB" -gt 4096 ]; then HEAP_MB=4096; fi
      export NODE_OPTIONS="--max-old-space-size=${HEAP_MB}"
    fi
  elif [ -n "${RENDER:-}" ]; then
    export NODE_OPTIONS="--max-old-space-size=307"
  fi
fi

# 6. Optional Lightweight Self-Ping Loop (keeps active HTTPS instances warm; cannot wake already-slept instances)
if [ "${ENABLE_SELF_PING:-false}" = "true" ]; then
  case "${N8N_WEBHOOK_URL:-}" in
    https://*)
      INTERVAL="${SELF_PING_INTERVAL:-600}"
      case "$INTERVAL" in
        ""|*[!0-9]*) INTERVAL=600 ;;
      esac
      if [ "$INTERVAL" -lt 60 ]; then INTERVAL=60; fi
      PING_URL="${N8N_WEBHOOK_URL%/}/healthz"

      (
        set +e
        while true; do
          sleep "$INTERVAL"
          if command -v wget >/dev/null 2>&1; then
            wget -qO /dev/null -T 10 "$PING_URL" 2>/dev/null || true
          else
            NODE_OPTIONS="--max-old-space-size=64" node -e "fetch(process.argv[1], { signal: AbortSignal.timeout(10000) }).catch(() => {})" "$PING_URL" >/dev/null 2>&1 || true
          fi
        done
      ) &
      ;;
  esac
fi

# 7. Select Official Entrypoint + Graceful PID 1 Reaping via tini (only when PID is 1)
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

# Ultra-Low-RAM Healthcheck (prefers BusyBox wget; falls back to 64MB-capped Node fetch)
HEALTHCHECK --interval=60s --timeout=10s --start-period=120s --retries=3 \
  CMD sh -c 'P="${PORT:-${N8N_PORT:-5678}}"; if command -v wget >/dev/null 2>&1; then wget -qO- "http://127.0.0.1:${P}/healthz" >/dev/null; else NODE_OPTIONS="--max-old-space-size=64" node -e "fetch(\"http://127.0.0.1:${P}/healthz\").then(r => process.exit(r.ok ? 0 : 1)).catch(() => process.exit(1))"; fi'

ENTRYPOINT ["/usr/local/bin/universal-entrypoint.sh"]
CMD ["start"]
