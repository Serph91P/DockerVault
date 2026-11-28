# DockerVault - Optimized Multi-Stage Dockerfile
# Following best practices for smaller, more secure container images

# =============================================================================
# Stage 1: Frontend Dependencies
# =============================================================================
FROM node:24.11-alpine AS frontend-deps

WORKDIR /app

# Copy only package files for dependency caching
COPY frontend/package.json frontend/package-lock.json* ./

# Install the package-manager version declared by the project, then dependencies
RUN npm install --global npm@11.6.2 && \
    npm ci --prefer-offline --no-audit

# =============================================================================
# Stage 2: Build Frontend
# =============================================================================
FROM frontend-deps AS frontend-source

# Build argument to control environment
ARG BUILD_ENV=production

WORKDIR /app

# Copy source code
COPY frontend/ .

# Set NODE_ENV based on build argument
ENV NODE_ENV=${BUILD_ENV}

FROM frontend-source AS frontend-builder
RUN npm run build

FROM frontend-source AS native-frontend-builder
RUN VITE_NATIVE_BACKEND=true npm run build

# Native application stages; the final stage selects the standard image.
FROM rust@sha256:e6f2cff35d0f309acf8433b4f05878ed77092602c5065cc81801177da0bb3a9c AS native-builder
RUN cargo install --locked cargo-auditable --version 0.7.7
WORKDIR /src
COPY Cargo.toml Cargo.lock rust-toolchain.toml ./
COPY crates ./crates
RUN cargo fetch --locked && cargo auditable build --release --locked --offline --bins \
    -p dockervault-service -p dockervault-tools

FROM scratch AS rollback-preflight
COPY --from=native-builder /src/target/release/dockervault-rollback-preflight /

# Match the accepted runtime's pinned rclone without adding an extractor to the image.
FROM debian@sha256:62bd423aeee912639ca8ee681c2b762cb3e25137e0a92b20be455898a9f034ad AS native-rclone
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates curl unzip
RUN set -eu; \
    case "$(dpkg --print-architecture)" in \
      amd64) arch=amd64; checksum=b5c9b2fb6ada8a400c5fc5d48cd112dc1adea21a3b73b03857059374dd8a78d0 ;; \
      arm64) arch=arm64; checksum=66ce9c7fbdf6ba38991fa2ac193ed051bd6d04aeec693900c848154bf549484f ;; \
      *) exit 1 ;; \
    esac; \
    archive="rclone-v1.72.1-linux-${arch}"; \
    curl --fail --silent --show-error --location \
      "https://downloads.rclone.org/v1.72.1/${archive}.zip" --output /tmp/rclone.zip; \
    printf '%s  %s\n' "$checksum" /tmp/rclone.zip | sha256sum --check -; \
    unzip -p /tmp/rclone.zip "${archive}/rclone" > /tmp/rclone; \
    install -m 0755 /tmp/rclone /usr/local/bin/rclone

FROM debian@sha256:62bd423aeee912639ca8ee681c2b762cb3e25137e0a92b20be455898a9f034ad AS native-candidate
ARG COMMIT_SHA=unknown
LABEL org.opencontainers.image.revision="${COMMIT_SHA}"
RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates curl nginx openssh-client rsync s6 sshpass libssl3t64 sudo \
    && rm -rf /var/lib/apt/lists/* /etc/nginx/sites-enabled/default \
    && groupadd -g 1000 dockervault \
    && useradd -u 1000 -g 1000 -m dockervault
COPY --from=native-builder /src/target/release/dockervault-service /src/target/release/dockervault-recover /usr/local/bin/
COPY --from=native-builder /src/target/release/dockervault-process-guard /src/target/release/dockervault-archive-worker /usr/local/libexec/
RUN printf '%s\n' \
      'Cmnd_Alias DV_OPERATOR_ARCHIVE = /usr/local/libexec/dockervault-archive-worker --operator-mount' \
      'Defaults!DV_OPERATOR_ARCHIVE !use_pty' \
      'dockervault ALL=(root) NOPASSWD:NOSETENV: DV_OPERATOR_ARCHIVE' \
      > /etc/sudoers.d/dockervault-archive-worker \
    && chmod 0440 /etc/sudoers.d/dockervault-archive-worker \
    && visudo -c
COPY --from=native-builder /src/target/release/dockervault-nginx-realip /usr/local/libexec/
COPY --from=native-rclone /usr/local/bin/rclone /usr/local/bin/rclone
COPY --from=native-frontend-builder /app/dist /usr/share/nginx/html
COPY frontend/nginx.conf /etc/nginx/conf.d/default.conf
COPY docker/native-recovery-download.conf /etc/nginx/dockervault-recovery.conf
RUN sed -i '/^    location \/ {/i\    include /etc/nginx/dockervault-recovery.conf;' /etc/nginx/conf.d/default.conf
RUN set -eu; \
    arch=$(dpkg --print-architecture); \
    case "$arch" in amd64|arm64) ;; *) exit 1 ;; esac; \
    case "$COMMIT_SHA" in unknown) ;; *[!a-f0-9]*) exit 1 ;; *) test "${#COMMIT_SHA}" -eq 40 ;; esac; \
    digest=$(sha256sum /usr/local/bin/dockervault-recover); \
    install -d -m 0755 /usr/share/nginx/html/recovery-tools; \
    printf '{"os":"linux","arch":"%s","revision":"%s","file":"dockervault-recover","sha256":"%s"}\n' \
      "$arch" "$COMMIT_SHA" "${digest%% *}" > /usr/share/nginx/html/recovery-tools/manifest.json
COPY docker/native-entrypoint.sh /usr/local/sbin/dockervault-init
COPY docker/native-services/ /etc/dockervault/services/
RUN chmod 0755 /usr/local/sbin/dockervault-init /etc/dockervault/services/*/run
WORKDIR /app
ENV DATABASE_URL=sqlite:////app/data/backup.db BACKUP_BASE_PATH=/backups TZ=UTC
EXPOSE 80
HEALTHCHECK --interval=30s --timeout=10s --start-period=15s --retries=3 \
    CMD curl -sf http://127.0.0.1/health || exit 1
VOLUME ["/app/data", "/backups"]
# Match docker/python-rollback.Dockerfile: hold the mount's inode before either init runs.
ENTRYPOINT ["/usr/bin/flock", "--exclusive", "--nonblock", "--conflict-exit-code", "73", "--no-fork", "/app/data", "/usr/local/sbin/dockervault-init"]

# =============================================================================
# Stage 3: Python Dependencies Builder
# =============================================================================
FROM python:3.14-slim AS python-deps

WORKDIR /app

# Install build dependencies for Python packages
RUN apt-get update && apt-get install -y --no-install-recommends \
    build-essential \
    libffi-dev \
    && rm -rf /var/lib/apt/lists/*

# Copy requirements first for caching
COPY backend/requirements.txt .

# Install Python dependencies to a virtual environment
RUN python -m venv /opt/venv
ENV PATH="/opt/venv/bin:$PATH"
RUN pip install --no-cache-dir --upgrade pip==25.3 && \
    pip install --no-cache-dir -r requirements.txt

# =============================================================================
# Stage 4: Explicit Python reference image (transition only)
# =============================================================================
FROM python:3.14-slim AS production

# Build arguments
ARG VERSION=dev
ARG COMMIT_SHA=unknown
ARG BRANCH=unknown
ARG BUILD_ENV=production

# Labels (OCI standard)
LABEL org.opencontainers.image.title="DockerVault" \
      org.opencontainers.image.description="Docker Volume Backup Manager with Web UI" \
      org.opencontainers.image.version="${VERSION}" \
      org.opencontainers.image.revision="${COMMIT_SHA}" \
      org.opencontainers.image.source="https://github.com/Serph91P/DockerVault" \
      org.opencontainers.image.licenses="MIT"

WORKDIR /app

# Install only runtime dependencies (no build tools)
RUN apt-get update && apt-get install -y --no-install-recommends \
    nginx \
    supervisor \
    curl \
    rsync \
    openssh-client \
    sshpass \
    tini \
    openssl \
    sudo \
    && rm -rf /var/lib/apt/lists/* \
    && apt-get clean \
    && rm -f /etc/nginx/sites-enabled/default

# Install age for encryption (not available in standard repos)
SHELL ["/bin/bash", "-o", "pipefail", "-c"]
RUN ARCH=$(dpkg --print-architecture) && \
    if [ "$ARCH" = "amd64" ]; then AGE_ARCH="amd64"; \
    elif [ "$ARCH" = "arm64" ]; then AGE_ARCH="arm64"; \
    else echo "Unsupported architecture: $ARCH" && exit 1; fi && \
    curl -fsSL "https://github.com/FiloSottile/age/releases/download/v1.2.1/age-v1.2.1-linux-${AGE_ARCH}.tar.gz" | \
    tar -xz -C /usr/local/bin --strip-components=1 age/age age/age-keygen && \
    chmod +x /usr/local/bin/age /usr/local/bin/age-keygen

# Install rclone from a pinned release using checksums published by rclone.org
ARG RCLONE_VERSION=1.72.1
RUN ARCH=$(dpkg --print-architecture) && \
    if [ "$ARCH" = "amd64" ]; then \
        RCLONE_ARCH="amd64"; \
        RCLONE_SHA256="b5c9b2fb6ada8a400c5fc5d48cd112dc1adea21a3b73b03857059374dd8a78d0"; \
    elif [ "$ARCH" = "arm64" ]; then \
        RCLONE_ARCH="arm64"; \
        RCLONE_SHA256="66ce9c7fbdf6ba38991fa2ac193ed051bd6d04aeec693900c848154bf549484f"; \
    else \
        echo "Unsupported architecture: $ARCH" && exit 1; \
    fi && \
    RCLONE_ARCHIVE="rclone-v${RCLONE_VERSION}-linux-${RCLONE_ARCH}.zip" && \
    curl -fsSLo "/tmp/${RCLONE_ARCHIVE}" \
        "https://downloads.rclone.org/v${RCLONE_VERSION}/${RCLONE_ARCHIVE}" && \
    echo "${RCLONE_SHA256}  /tmp/${RCLONE_ARCHIVE}" | sha256sum --check - && \
    python -m zipfile -e "/tmp/${RCLONE_ARCHIVE}" /tmp/rclone && \
    install -m 0755 "/tmp/rclone/rclone-v${RCLONE_VERSION}-linux-${RCLONE_ARCH}/rclone" \
        /usr/local/bin/rclone && \
    rm -rf "/tmp/${RCLONE_ARCHIVE}" /tmp/rclone

# Copy Python virtual environment from builder
COPY --from=python-deps /opt/venv /opt/venv
ENV PATH="/opt/venv/bin:$PATH" \
    PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1

# Create non-root user before copying files
RUN groupadd --gid 1000 dockervault && \
    useradd --uid 1000 --gid dockervault --shell /bin/bash --create-home dockervault

# Allow dockervault to run ONLY the tar-worker script as root (no password).
# This is required because Docker volume files are owned by container-internal
# UIDs (e.g. mongodb:999) that the dockervault user cannot read.
# The trailing * allows sudo to pass any argument (the JSON config) to the script.
RUN echo 'dockervault ALL=(root) NOPASSWD: /opt/venv/bin/python3 /app/app/tar_worker.py *' \
    > /etc/sudoers.d/dockervault-tar && \
    chmod 0440 /etc/sudoers.d/dockervault-tar && \
    visudo -c

# Create necessary directories with proper ownership
RUN mkdir -p /app/data /backups /var/log/supervisor /run/nginx && \
    chown -R dockervault:dockervault /app /backups /var/log/supervisor

# Copy backend application
COPY --chown=dockervault:dockervault backend/app ./app

# Exercise the same runtime-only dependency/SQLite check on each image architecture.
COPY backend/tests/runtime_smoke.py ./runtime_smoke.py
RUN python runtime_smoke.py && rm runtime_smoke.py

# Copy frontend build from builder stage
COPY --from=frontend-builder /app/dist /usr/share/nginx/html
COPY backend/app/recovery.py /usr/share/nginx/html/recover_backup.py

# Copy configuration files
COPY frontend/nginx.conf /etc/nginx/conf.d/default.conf
COPY docker/supervisord.conf /etc/supervisor/conf.d/dockervault.conf

# Create empty realip config (populated by entrypoint from TRUSTED_PROXIES)
RUN echo '# No TRUSTED_PROXIES configured' > /etc/nginx/conf.d/realip.conf

# Fix nginx permissions for non-root operation
RUN chown -R dockervault:dockervault /var/log/nginx /var/lib/nginx /run/nginx && \
    chmod 755 /var/log/nginx /var/lib/nginx /run/nginx

# Copy entrypoint script
COPY docker/entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh

# Environment variables
ENV DATABASE_URL=sqlite+aiosqlite:///./data/backup.db \
    DOCKER_SOCKET=/var/run/docker.sock \
    BACKUP_BASE_PATH=/backups \
    TZ=UTC \
    VERSION=${VERSION} \
    COMMIT_SHA=${COMMIT_SHA} \
    APP_ENV=${BUILD_ENV}

# Expose port
EXPOSE 80

# Health check
HEALTHCHECK --interval=30s --timeout=10s --start-period=15s --retries=3 \
    CMD curl -sf http://localhost/health || exit 1

# Declare volumes
VOLUME ["/app/data", "/backups"]

# Entrypoint handles docker group setup and starts supervisord
ENTRYPOINT ["/entrypoint.sh"]

# Plain builds use Rust; the transition listener still names the Python target.
FROM native-candidate AS native-production
ARG BUILD_ENV=production
ENV APP_ENV=${BUILD_ENV}
