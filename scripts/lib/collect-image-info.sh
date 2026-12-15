#!/usr/bin/env bash
# Collects the versions of the installed toolchains as a JSON object.
# Executed once during the image build; the result is stored in
# /opt/factory/tool-versions.json and exposed through `entrypoint.sh info`.
set -euo pipefail

first_line() {
  # Runs a command and prints the first non-empty line of its combined output.
  "$@" 2>&1 | sed -n '/./{p;q}' || true
}

declare -A versions=(
  [ubuntu]="$(. /etc/os-release && echo "${VERSION}")"
  [bash]="$(first_line bash --version)"
  [git]="$(first_line git --version)"
  [git-lfs]="$(first_line git lfs version)"
  [gcc]="$(first_line gcc --version)"
  [clang]="$(first_line clang --version)"
  [cmake]="$(first_line cmake --version)"
  [ninja]="$(first_line ninja --version)"
  [gdb]="$(first_line gdb --version)"
  [aarch64-linux-gnu-gcc]="$(first_line aarch64-linux-gnu-gcc --version)"
  [x86_64-w64-mingw32-gcc]="$(first_line x86_64-w64-mingw32-gcc --version)"
  [jq]="$(first_line jq --version)"
  [yq]="$(first_line yq --version)"
  [ripgrep]="$(first_line rg --version)"
  [fd]="$(first_line fdfind --version)"
  [shellcheck]="$(shellcheck --version | sed -n 's/^version: //p')"
  [shfmt]="$(first_line shfmt --version)"
  [protoc]="$(first_line protoc --version)"
  [go]="$(first_line /usr/local/go/bin/go version)"
  [gopls]="$(first_line /opt/go-tools/bin/gopls version)"
  [golangci-lint]="$(first_line /opt/go-tools/bin/golangci-lint --version)"
  [staticcheck]="$(first_line /opt/go-tools/bin/staticcheck -version)"
  [dlv]="$(/opt/go-tools/bin/dlv version 2>&1 | sed -n 's/^Version: //p')"
  [sqlc]="$(first_line /opt/go-tools/bin/sqlc version)"
  [node]="$(first_line node --version)"
  [npm]="$(first_line npm --version)"
  [pnpm]="$(first_line pnpm --version)"
  [yarn]="$(first_line yarn --version)"
  [typescript]="$(first_line tsc --version)"
  [angular-cli]="$(npm ls -g --depth=0 --json 2>/dev/null | jq -r '.dependencies["@angular/cli"].version // empty')"
  [eslint]="$(first_line eslint --version)"
  [prettier]="$(first_line prettier --version)"
  [python]="$(first_line python3 --version)"
  [pipx]="$(first_line pipx --version)"
  [uv]="$(first_line uv --version)"
  [pytest]="$(first_line pytest --version)"
  [ruff]="$(first_line ruff --version)"
  [mypy]="$(first_line mypy --version)"
  [black]="$(first_line black --version)"
  [rustc]="$(RUSTUP_HOME=/opt/rust/rustup first_line /opt/rust/cargo/bin/rustc --version)"
  [cargo]="$(RUSTUP_HOME=/opt/rust/rustup first_line /opt/rust/cargo/bin/cargo --version)"
  [java]="$(first_line java -version)"
  [maven]="$(first_line /opt/maven/bin/mvn --version)"
  [claude-code]="$(first_line claude --version)"
)

args=()
for key in "${!versions[@]}"; do
  args+=(--arg "${key}" "${versions[${key}]}")
done
jq -n -S '$ARGS.named' "${args[@]}"
