# syntax=docker/dockerfile:1.7
#
# Software Factory agent base image.
#
# Base: Ubuntu 24.04 LTS ("noble"), pinned by digest. Ubuntu 24.04 is supported
# with standard security maintenance until 2029, ships a modern toolchain
# (GCC 13, LLVM 18, Python 3.12, OpenJDK 21) and provides official
# cross-compilers (aarch64-linux-gnu, MinGW-w64) from the main archive.
#
# Reproducibility: the base image is pinned by digest, apt packages are resolved
# against a fixed snapshot of the Ubuntu archive (snapshot.ubuntu.com), and every
# downloaded toolchain is pinned by version and verified by checksum. See
# README.md, section "Updating the image and installed toolchains".

ARG UBUNTU_IMAGE=ubuntu:24.04@sha256:168a88cc61bdd95c8f871e3903d4e0a525e340c2b28a70dadd6d1503ecc7c391

FROM ${UBUNTU_IMAGE}

SHELL ["/bin/bash", "-o", "errexit", "-o", "nounset", "-o", "pipefail", "-c"]

# Snapshot of the Ubuntu archive used to resolve apt packages (YYYYMMDDTHHMMSSZ).
ARG UBUNTU_SNAPSHOT=20261214T000000Z

# ---------------------------------------------------------------------------
# Pinned toolchain versions and checksums (linux/amd64).
# ---------------------------------------------------------------------------
ARG GO_VERSION=1.27.5
ARG GO_SHA256=174b28eaedab04ef98bf14ee72d24122d14f66fcde618c76028b61d9f88fff91
ARG NODE_VERSION=26.15.0
ARG NODE_SHA256=8cca2e7a67e8e7d21ba7929638b18c5ad1c77a3229c1105b687dd1522b7c3fc6
ARG YQ_VERSION=4.55.1
ARG YQ_SHA256=6e92be74575f4a03255b0aff9f7fcba37071a26c955387d4f62ca21ed4e190e9
ARG PROTOC_VERSION=37.0
ARG PROTOC_SHA256=afa8f4004b4c8f446c03359258f6819d57bf061e6a92d5d52b42949a28c6ba88
ARG MAVEN_VERSION=3.10.3
ARG MAVEN_SHA512=7d3df2acfb4fd2a6e0e2bd19509e336484cc7c205e6c26bdba4cf5656a6513ee64d97e8de0350eb484b8e905c9b4b0058b9a14086293fed788599b593a3c16ff
ARG GOLANGCI_LINT_VERSION=2.16.0
ARG GOLANGCI_LINT_SHA256=9bb2f6f4a1d527a30f4dbf185efcb6435e86578f3bef62eb0a476467ca15e758
ARG RUSTUP_VERSION=1.29.3
ARG RUSTUP_SHA256=b1c8cb14e30889e7e2999e6b69e62d9e9b9ffc0f4df8180564d306d9680e6c55
ARG RUST_VERSION=1.100.1

# Go tools (installed with `go install`; integrity is verified by the Go checksum database).
ARG GOPLS_VERSION=v0.25.0
ARG GO_X_TOOLS_VERSION=v0.54.0
ARG GOFUMPT_VERSION=v0.12.0
ARG STATICCHECK_VERSION=v0.8.2
ARG DELVE_VERSION=v1.27.2
ARG GOVULNCHECK_VERSION=v1.11.0
ARG MOCKGEN_VERSION=v0.6.0
ARG GOTESTS_VERSION=v1.10.0
ARG OGEN_VERSION=v1.27.0
ARG OAPI_CODEGEN_VERSION=v2.9.0
ARG SQLC_VERSION=v1.31.1
ARG AIR_VERSION=v1.67.6
ARG PROTOC_GEN_GO_VERSION=v1.36.12
ARG PROTOC_GEN_GO_GRPC_VERSION=v1.6.2

# JavaScript tools (npm registry, exact versions).
ARG PNPM_VERSION=12.29.0
ARG YARN_VERSION=1.22.22
ARG TYPESCRIPT_VERSION=7.0.2
ARG ANGULAR_CLI_VERSION=22.3.1
ARG ESLINT_VERSION=10.17.0
ARG PRETTIER_VERSION=3.10.3

# Python tools (PyPI, exact versions, each in its own pipx virtual environment).
ARG UV_VERSION=0.13.15
ARG PYTEST_VERSION=9.2.0
ARG RUFF_VERSION=0.17.7
ARG MYPY_VERSION=2.4.1
ARG BLACK_VERSION=26.12.0

# Claude Code CLI (official npm package, "stable" release channel at pin time).
ARG CLAUDE_CODE_VERSION=2.1.345

ENV DEBIAN_FRONTEND=noninteractive \
    LANG=C.UTF-8 \
    LC_ALL=C.UTF-8 \
    TZ=Etc/UTC

# ---------------------------------------------------------------------------
# System packages.
# ---------------------------------------------------------------------------
# snapshot.ubuntu.com is only reachable through HTTPS, so ca-certificates is
# bootstrapped from the (GPG-signed) regular archive first.
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates \
 && rm -rf /var/lib/apt/lists/* \
 && printf 'APT::Snapshot "%s";\n' "${UBUNTU_SNAPSHOT}" > /etc/apt/apt.conf.d/50factory-snapshot \
 && apt-get update \
 && apt-cache policy bash | grep -q "snapshot.ubuntu.com/ubuntu/${UBUNTU_SNAPSHOT}" \
 && apt-get install -y --no-install-recommends \
      bash dash coreutils findutils grep sed gawk mawk util-linux procps psmisc \
      make cmake ninja-build build-essential gcc g++ gdb pkg-config autoconf automake libtool \
      clang llvm lld lldb clang-format clang-tidy \
      gcc-aarch64-linux-gnu g++-aarch64-linux-gnu libc6-dev-arm64-cross \
      mingw-w64 \
      git git-lfs openssh-client ca-certificates curl wget gnupg openssl \
      jq ripgrep fd-find tree less file patch diffutils \
      zip unzip tar gzip bzip2 xz-utils zstd lz4 p7zip-full \
      rsync parallel \
      dnsutils iputils-ping iproute2 netcat-openbsd traceroute socat \
      shellcheck shfmt \
      bubblewrap tini \
      libc6-dev libssl-dev libsqlite3-dev sqlite3 zlib1g-dev libbz2-dev liblzma-dev \
      libzstd-dev libffi-dev libreadline-dev libncurses-dev libcurl4-openssl-dev \
      libxml2-dev libyaml-dev uuid-dev libpq-dev \
      python3 python3-dev python3-pip python3-venv pipx python3-jsonschema \
      openjdk-21-jdk-headless \
 && ln -s /usr/bin/fdfind /usr/local/bin/fd \
 && git lfs install --system --skip-repo \
 && rm -f /etc/apt/apt.conf.d/50factory-snapshot \
 && apt-get clean \
 && rm -rf /var/lib/apt/lists/*

# ---------------------------------------------------------------------------
# Single-binary tools: yq, protoc.
# ---------------------------------------------------------------------------
RUN cd /tmp \
 && curl -fsSL -o yq "https://github.com/mikefarah/yq/releases/download/v${YQ_VERSION}/yq_linux_amd64" \
 && echo "${YQ_SHA256}  yq" | sha256sum -c - \
 && install -m 0755 yq /usr/local/bin/yq && rm yq \
 && curl -fsSL -o protoc.zip "https://github.com/protocolbuffers/protobuf/releases/download/v${PROTOC_VERSION}/protoc-${PROTOC_VERSION}-linux-x86_64.zip" \
 && echo "${PROTOC_SHA256}  protoc.zip" | sha256sum -c - \
 && unzip -q protoc.zip -d /opt/protoc && rm protoc.zip \
 && chmod -R a+rX /opt/protoc \
 && ln -s /opt/protoc/bin/protoc /usr/local/bin/protoc

# ---------------------------------------------------------------------------
# Go toolchain and Go tools.
# ---------------------------------------------------------------------------
ENV GOROOT=/usr/local/go \
    GOTOOLS_BIN=/opt/go-tools/bin
RUN cd /tmp \
 && curl -fsSL -o go.tgz "https://go.dev/dl/go${GO_VERSION}.linux-amd64.tar.gz" \
 && echo "${GO_SHA256}  go.tgz" | sha256sum -c - \
 && tar -C /usr/local -xzf go.tgz && rm go.tgz \
 && curl -fsSL -o golangci.tgz "https://github.com/golangci/golangci-lint/releases/download/v${GOLANGCI_LINT_VERSION}/golangci-lint-${GOLANGCI_LINT_VERSION}-linux-amd64.tar.gz" \
 && echo "${GOLANGCI_LINT_SHA256}  golangci.tgz" | sha256sum -c - \
 && mkdir -p "${GOTOOLS_BIN}" \
 && tar -xzf golangci.tgz --strip-components=1 -C "${GOTOOLS_BIN}" "golangci-lint-${GOLANGCI_LINT_VERSION}-linux-amd64/golangci-lint" \
 && rm golangci.tgz \
 && export GOPATH=/tmp/gopath GOCACHE=/tmp/gocache GOBIN="${GOTOOLS_BIN}" GOFLAGS=-trimpath GOTOOLCHAIN=local PATH="/usr/local/go/bin:${PATH}" \
 && go install "golang.org/x/tools/gopls@${GOPLS_VERSION}" \
 && go install "golang.org/x/tools/cmd/goimports@${GO_X_TOOLS_VERSION}" \
 && go install "mvdan.cc/gofumpt@${GOFUMPT_VERSION}" \
 && go install "honnef.co/go/tools/cmd/staticcheck@${STATICCHECK_VERSION}" \
 && go install "github.com/go-delve/delve/cmd/dlv@${DELVE_VERSION}" \
 && go install "golang.org/x/vuln/cmd/govulncheck@${GOVULNCHECK_VERSION}" \
 && go install "go.uber.org/mock/mockgen@${MOCKGEN_VERSION}" \
 && go install "github.com/cweill/gotests/gotests@${GOTESTS_VERSION}" \
 && go install "github.com/ogen-go/ogen/cmd/ogen@${OGEN_VERSION}" \
 && go install "github.com/oapi-codegen/oapi-codegen/v2/cmd/oapi-codegen@${OAPI_CODEGEN_VERSION}" \
 && go install "github.com/sqlc-dev/sqlc/cmd/sqlc@${SQLC_VERSION}" \
 && go install "github.com/air-verse/air@${AIR_VERSION}" \
 && go install "google.golang.org/protobuf/cmd/protoc-gen-go@${PROTOC_GEN_GO_VERSION}" \
 && go install "google.golang.org/grpc/cmd/protoc-gen-go-grpc@${PROTOC_GEN_GO_GRPC_VERSION}" \
 && rm -rf /tmp/gopath /tmp/gocache \
 && chmod -R a+rX,go-w /usr/local/go /opt/go-tools

# ---------------------------------------------------------------------------
# Node.js LTS and global JavaScript tools.
# ---------------------------------------------------------------------------
RUN cd /tmp \
 && curl -fsSL -o node.txz "https://nodejs.org/dist/v${NODE_VERSION}/node-v${NODE_VERSION}-linux-x64.tar.xz" \
 && echo "${NODE_SHA256}  node.txz" | sha256sum -c - \
 && tar -C /usr/local --strip-components=1 --no-same-owner -xJf node.txz \
      --exclude='*/CHANGELOG.md' --exclude='*/README.md' --exclude='*/LICENSE' \
 && rm node.txz \
 && npm config --global set fund false \
 && npm config --global set update-notifier false \
 && npm install --global --no-audit --no-fund \
      "pnpm@${PNPM_VERSION}" \
      "yarn@${YARN_VERSION}" \
      "typescript@${TYPESCRIPT_VERSION}" \
      "@angular/cli@${ANGULAR_CLI_VERSION}" \
      "eslint@${ESLINT_VERSION}" \
      "prettier@${PRETTIER_VERSION}" \
      "@anthropic-ai/claude-code@${CLAUDE_CODE_VERSION}" \
 && npm cache clean --force \
 && rm -rf /root/.npm /root/.cache

# ---------------------------------------------------------------------------
# Python developer tools in isolated pipx environments (PEP 668 compliant).
# ---------------------------------------------------------------------------
ENV PIPX_HOME=/opt/pipx \
    PIPX_BIN_DIR=/usr/local/bin \
    PIPX_MAN_DIR=/usr/local/share/man
RUN pipx install "uv==${UV_VERSION}" \
 && pipx install "pytest==${PYTEST_VERSION}" \
 && pipx install "ruff==${RUFF_VERSION}" \
 && pipx install "mypy==${MYPY_VERSION}" \
 && pipx install "black==${BLACK_VERSION}" \
 && rm -rf /root/.cache /root/.local \
 && chmod -R a+rX,go-w /opt/pipx

# ---------------------------------------------------------------------------
# Rust stable toolchain (system-wide, read-only for the agent user).
# ---------------------------------------------------------------------------
ENV RUSTUP_HOME=/opt/rust/rustup
RUN cd /tmp \
 && curl -fsSL -o rustup-init "https://static.rust-lang.org/rustup/archive/${RUSTUP_VERSION}/x86_64-unknown-linux-gnu/rustup-init" \
 && echo "${RUSTUP_SHA256}  rustup-init" | sha256sum -c - \
 && chmod +x rustup-init \
 && CARGO_HOME=/opt/rust/cargo ./rustup-init -y --no-modify-path --profile minimal \
      --default-toolchain "${RUST_VERSION}" --component rustfmt,clippy \
 && rm rustup-init \
 && rm -rf /opt/rust/cargo/registry /opt/rust/cargo/git /opt/rust/rustup/downloads /opt/rust/rustup/tmp \
 && chmod -R a+rX,go-w /opt/rust

# ---------------------------------------------------------------------------
# Java: OpenJDK 21 (apt) and Apache Maven.
# ---------------------------------------------------------------------------
ENV JAVA_HOME=/usr/lib/jvm/java-21-openjdk-amd64 \
    MAVEN_HOME=/opt/maven
RUN cd /tmp \
 && curl -fsSL -o maven.tgz "https://archive.apache.org/dist/maven/maven-3/${MAVEN_VERSION}/binaries/apache-maven-${MAVEN_VERSION}-bin.tar.gz" \
 && echo "${MAVEN_SHA512}  maven.tgz" | sha512sum -c - \
 && mkdir -p /opt/maven && tar -C /opt/maven --strip-components=1 --no-same-owner -xzf maven.tgz && rm maven.tgz \
 && ln -s /opt/maven/bin/mvn /usr/local/bin/mvn \
 && chmod -R a+rX,go-w /opt/maven

# ---------------------------------------------------------------------------
# Unprivileged agent user (UID/GID 1000). The ubuntu:24.04 base image ships a
# default "ubuntu" user with UID 1000, which is removed first.
# ---------------------------------------------------------------------------
RUN if id ubuntu >/dev/null 2>&1; then userdel --remove ubuntu; fi \
 && groupadd --gid 1000 agent \
 && useradd --uid 1000 --gid 1000 --create-home --home-dir /home/agent --shell /bin/bash agent \
 && passwd --lock agent \
 && if command -v sudo >/dev/null 2>&1; then echo "sudo must not be installed" >&2; exit 1; fi \
 && install -d -o agent -g agent -m 0700 /home/agent/.claude \
 && install -d -o agent -g agent -m 0755 /workspace /workspace/repositories /workspace/.factory /artifacts \
 && install -d -o root -g root -m 0755 /run/factory /run/factory/config /run/factory/secrets \
 && install -d -o root -g root -m 0755 /etc/claude-code

# Runtime environment shared by all execution modes.
ENV PATH=/opt/factory/bin:/usr/local/go/bin:/opt/go-tools/bin:/opt/rust/cargo/bin:/opt/maven/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/home/agent/go/bin:/home/agent/.cargo/bin:/home/agent/.local/bin \
    HOME=/home/agent \
    USER=agent \
    GOPATH=/home/agent/go \
    GOTOOLCHAIN=auto \
    CARGO_HOME=/home/agent/.cargo \
    NPM_CONFIG_PREFIX=/home/agent/.local \
    NPM_CONFIG_UPDATE_NOTIFIER=false \
    NG_CLI_ANALYTICS=false \
    PIP_DISABLE_PIP_VERSION_CHECK=1 \
    CLAUDE_CONFIG_DIR=/home/agent/.claude \
    DISABLE_AUTOUPDATER=1 \
    DISABLE_UPDATES=1 \
    DISABLE_TELEMETRY=1 \
    DISABLE_ERROR_REPORTING=1 \
    CLAUDE_CODE_DISABLE_FEEDBACK_SURVEY=1

# Record installed tool versions (machine-readable, used by `entrypoint.sh info`).
COPY scripts/lib/collect-image-info.sh /tmp/collect-image-info.sh
RUN CLAUDE_CONFIG_DIR=/tmp/claude-build HOME=/tmp/build-home bash /tmp/collect-image-info.sh > /tmp/tool-versions.json \
 && rm -rf /tmp/collect-image-info.sh /tmp/claude-build /tmp/build-home \
 && if [ -n "$(find /home/agent ! -user agent -print -quit)" ]; then echo "root-owned files in /home/agent" >&2; exit 1; fi

# ---------------------------------------------------------------------------
# Software Factory infrastructure (root-owned, immutable for the agent).
# ---------------------------------------------------------------------------
COPY --chown=root:root --chmod=0755 scripts/ /opt/factory/bin/
COPY --chown=root:root --chmod=0644 schemas/ /opt/factory/schemas/
COPY --chown=root:root --chmod=0644 defaults/ /opt/factory/defaults/
# Seccomp profile for `docker run --security-opt seccomp=...` (see README, "Execution modes").
# Docker applies it client-side, so operators copy it out with `docker cp`.
COPY --chown=root:root --chmod=0644 security/seccomp-agent-sandbox.json /opt/factory/security/seccomp-agent-sandbox.json
COPY --chown=root:root --chmod=0644 config/claude-code/managed-settings.json /etc/claude-code/managed-settings.json
RUN mv /opt/factory/bin/lib /opt/factory/lib \
 && mv /tmp/tool-versions.json /opt/factory/tool-versions.json \
 && find /opt/factory -type d -exec chmod 0755 {} + \
 && find /opt/factory/lib -type f -exec chmod 0644 {} + \
 && chmod 0755 /opt/factory/lib/git-credential-factory \
 && chown -R root:root /opt/factory /etc/claude-code \
 && chmod 0644 /opt/factory/tool-versions.json

ARG IMAGE_VERSION=0.0.0-dev
ARG IMAGE_REVISION=unknown
ARG IMAGE_CREATED=1970-01-01T00:00:00Z
ARG IMAGE_SOURCE=https://github.com/example/factory-base-image

RUN jq -n --arg version "${IMAGE_VERSION}" --arg revision "${IMAGE_REVISION}" \
          --arg created "${IMAGE_CREATED}" --arg source "${IMAGE_SOURCE}" \
          --slurpfile tools /opt/factory/tool-versions.json \
          '{schemaVersion: 1, image: {version: $version, revision: $revision, created: $created, source: $source, user: {name: "agent", uid: 1000, gid: 1000}}, tools: $tools[0]}' \
          > /opt/factory/image-info.json \
 && chmod 0644 /opt/factory/image-info.json

LABEL org.opencontainers.image.title="Software Factory agent base image" \
      org.opencontainers.image.description="General-purpose Linux development image with Claude Code and Software Factory workspace tooling" \
      org.opencontainers.image.version="${IMAGE_VERSION}" \
      org.opencontainers.image.revision="${IMAGE_REVISION}" \
      org.opencontainers.image.created="${IMAGE_CREATED}" \
      org.opencontainers.image.source="${IMAGE_SOURCE}" \
      org.opencontainers.image.base.name="docker.io/library/ubuntu:24.04"

USER 1000:1000
WORKDIR /workspace

ENTRYPOINT ["/usr/bin/tini", "--", "/opt/factory/bin/entrypoint.sh"]
CMD ["help"]
