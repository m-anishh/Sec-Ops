#!/usr/bin/env bash
#
# build-deploy.sh
# ----------------------------------------------------------------------------
# Unified build, test, security-scan, package, and deploy automation script.
# Designed to run identically on a developer laptop and inside the GitHub
# Actions pipeline (.github/workflows/ci-cd-pipeline.yml).
#
# USAGE:
#   ./build-deploy.sh --mode <build|test|scan|package|deploy|rollback|all> \
#                      [--target <local|staging|production>]
#
# EXAMPLES:
#   ./build-deploy.sh --mode all                     # full local pipeline
#   ./build-deploy.sh --mode scan                    # security checks only
#   ./build-deploy.sh --mode deploy --target staging # deploy to staging
#   ./build-deploy.sh --mode rollback --target production
#
# ----------------------------------------------------------------------------

set -Eeuo pipefail
IFS=$'\n\t'

# ==============================================================================
# GLOBAL CONFIGURATION
# ==============================================================================
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
LOG_DIR="${PROJECT_ROOT}/.build-logs"
TIMESTAMP="$(date +%Y%m%d-%H%M%S)"
LOG_FILE="${LOG_DIR}/build-${TIMESTAMP}.log"
ROLLBACK_STATE_FILE="${LOG_DIR}/last-good-deploy.txt"

MODE=""
TARGET="local"
EXIT_CODE=0

mkdir -p "${LOG_DIR}"

# ==============================================================================
# LOGGING HELPERS
# All output goes to both stdout and a timestamped log file for auditability.
# ==============================================================================
log()   { echo -e "[$(date '+%Y-%m-%d %H:%M:%S')] [INFO]  $*" | tee -a "${LOG_FILE}"; }
warn()  { echo -e "[$(date '+%Y-%m-%d %H:%M:%S')] [WARN]  $*" | tee -a "${LOG_FILE}" >&2; }
error() { echo -e "[$(date '+%Y-%m-%d %H:%M:%S')] [ERROR] $*" | tee -a "${LOG_FILE}" >&2; }
die()   { error "$*"; exit 1; }

# ==============================================================================
# ERROR HANDLING / TRAPS
# ==============================================================================
on_error() {
  local exit_code=$?
  local line_no=$1
  error "Script failed at line ${line_no} with exit code ${exit_code}."
  error "See full log: ${LOG_FILE}"

  if [[ "${MODE}" == "deploy" ]]; then
    warn "Deployment failed — initiating automatic rollback for target '${TARGET}'."
    rollback || error "Automatic rollback also failed. Manual intervention required."
  fi
  exit "${exit_code}"
}
trap 'on_error ${LINENO}' ERR

# ==============================================================================
# ARGUMENT PARSING
# ==============================================================================
usage() {
  cat <<EOF
Usage: $0 --mode <build|test|scan|package|deploy|rollback|all> [--target <local|staging|production>]

Modes:
  build     Install dependencies and compile/build the project
  test      Run unit and integration tests
  scan      Run security scans (dependency, SAST, secrets, container)
  package   Build the container image
  deploy    Deploy the packaged artifact to the given target
  rollback  Roll back the given target to the last known-good deployment
  all       Run build -> test -> scan -> package (no deploy)

Targets:
  local       Run locally with docker compose (default)
  staging     Deploy to the staging environment
  production  Deploy to the production environment
EOF
  exit 1
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --mode)   MODE="$2"; shift 2 ;;
    --target) TARGET="$2"; shift 2 ;;
    -h|--help) usage ;;
    *) die "Unknown argument: $1" ;;
  esac
done

[[ -z "${MODE}" ]] && usage

# ==============================================================================
# PROJECT TYPE DETECTION
# Sets PROJECT_TYPE and exposes helper variables used by later stages.
# ==============================================================================
detect_project_type() {
  log "Detecting project type in ${PROJECT_ROOT}..."

  if [[ -f "${PROJECT_ROOT}/package.json" ]]; then
    PROJECT_TYPE="node"
  elif [[ -f "${PROJECT_ROOT}/requirements.txt" || -f "${PROJECT_ROOT}/pyproject.toml" ]]; then
    PROJECT_TYPE="python"
  elif [[ -f "${PROJECT_ROOT}/go.mod" ]]; then
    PROJECT_TYPE="go"
  elif [[ -f "${PROJECT_ROOT}/pom.xml" ]]; then
    PROJECT_TYPE="java-maven"
  elif [[ -f "${PROJECT_ROOT}/build.gradle" || -f "${PROJECT_ROOT}/build.gradle.kts" ]]; then
    PROJECT_TYPE="java-gradle"
  else
    PROJECT_TYPE="unknown"
    warn "Could not auto-detect project type. Some steps will be skipped."
  fi

  log "Project type detected: ${PROJECT_TYPE}"
}

# ==============================================================================
# TOOL AVAILABILITY CHECK
# Warns (rather than fails) if optional scanning tools are missing, so the
# script remains usable on a fresh dev machine while still being strict in CI.
# ==============================================================================
require_tool() {
  local tool="$1"
  if ! command -v "${tool}" &>/dev/null; then
    if [[ "${CI:-false}" == "true" ]]; then
      die "Required tool '${tool}' is not installed (running in CI — failing hard)."
    else
      warn "Tool '${tool}' is not installed locally — skipping related step. Install it for full coverage."
      return 1
    fi
  fi
  return 0
}

# ==============================================================================
# STAGE: BUILD
# Installs dependencies and compiles the project based on detected type.
# ==============================================================================
stage_build() {
  log "=== BUILD STAGE ==="
  detect_project_type
  cd "${PROJECT_ROOT}"

  case "${PROJECT_TYPE}" in
    node)
      log "Installing Node dependencies (npm ci)..."
      npm ci
      if npm run | grep -q "build"; then
        log "Running build script..."
        npm run build
      else
        warn "No 'build' script found in package.json — skipping compile step."
      fi
      ;;
    python)
      log "Setting up Python virtual environment..."
      python3 -m venv .venv
      # shellcheck disable=SC1091
      source .venv/bin/activate
      pip install --upgrade pip
      [[ -f requirements.txt ]] && pip install -r requirements.txt
      [[ -f pyproject.toml ]] && pip install .
      ;;
    go)
      log "Building Go binary..."
      go mod download
      go build -o bin/app ./...
      ;;
    java-maven)
      log "Building with Maven..."
      ./mvnw -B -DskipTests package
      ;;
    java-gradle)
      log "Building with Gradle..."
      ./gradlew build -x test
      ;;
    *)
      warn "Unknown project type — no build step executed."
      ;;
  esac

  log "Build stage completed successfully."
}

# ==============================================================================
# STAGE: TEST
# Runs unit and integration tests appropriate to the detected stack.
# ==============================================================================
stage_test() {
  log "=== TEST STAGE ==="
  [[ -z "${PROJECT_TYPE:-}" ]] && detect_project_type
  cd "${PROJECT_ROOT}"

  case "${PROJECT_TYPE}" in
    node)
      log "Running npm test..."
      npm test -- --ci
      ;;
    python)
      # shellcheck disable=SC1091
      [[ -f .venv/bin/activate ]] && source .venv/bin/activate
      if require_tool pytest; then
        log "Running pytest..."
        pytest --maxfail=1 --disable-warnings -q
      fi
      ;;
    go)
      log "Running go test..."
      go test ./... -v
      ;;
    java-maven)
      ./mvnw -B test
      ;;
    java-gradle)
      ./gradlew test
      ;;
    *)
      warn "Unknown project type — no tests executed."
      ;;
  esac

  log "Test stage completed successfully."
}

# ==============================================================================
# STAGE: SECURITY SCAN
# Runs secret detection, dependency vulnerability scanning, and SAST.
# Mirrors the checks performed in the GitHub Actions pipeline so issues are
# caught locally before a push.
# ==============================================================================
stage_scan() {
  log "=== SECURITY SCAN STAGE ==="
  [[ -z "${PROJECT_TYPE:-}" ]] && detect_project_type
  cd "${PROJECT_ROOT}"
  local scan_failed=0

  # --- Secret detection ---
  if require_tool gitleaks; then
    log "Running gitleaks secret scan..."
    gitleaks detect --source "${PROJECT_ROOT}" --no-banner || scan_failed=1
  fi

  # --- Dependency vulnerability scanning ---
  if require_tool trivy; then
    log "Running Trivy filesystem scan..."
    trivy fs --severity CRITICAL,HIGH --exit-code 1 "${PROJECT_ROOT}" || scan_failed=1
  fi

  # --- Stack-specific dependency audits ---
  case "${PROJECT_TYPE}" in
    node)
      log "Running npm audit..."
      npm audit --audit-level=high || scan_failed=1
      ;;
    python)
      if require_tool pip-audit; then
        log "Running pip-audit..."
        pip-audit || scan_failed=1
      fi
      if require_tool bandit; then
        log "Running bandit SAST scan..."
        bandit -r . -ll || scan_failed=1
      fi
      ;;
    go)
      if require_tool govulncheck; then
        log "Running govulncheck..."
        govulncheck ./... || scan_failed=1
      fi
      ;;
  esac

  # --- General-purpose SAST via Semgrep (if available) ---
  if require_tool semgrep; then
    log "Running Semgrep SAST scan..."
    semgrep --config auto --error || scan_failed=1
  fi

  if [[ "${scan_failed}" -ne 0 ]]; then
    die "One or more security scans reported critical/high findings. See ${LOG_FILE} for details."
  fi

  log "Security scan stage completed successfully — no critical/high findings."
}

# ==============================================================================
# STAGE: PACKAGE
# Builds the container image and (if Trivy available) scans the built image.
# ==============================================================================
stage_package() {
  log "=== PACKAGE STAGE ==="
  cd "${PROJECT_ROOT}"

  local image_tag="${IMAGE_TAG:-local-${TIMESTAMP}}"
  local image_name="app:${image_tag}"

  require_tool docker || die "Docker is required for the package stage."

  log "Building Docker image: ${image_name}"
  docker build -t "${image_name}" -f docker/Dockerfile .

  if require_tool trivy; then
    log "Scanning built image with Trivy..."
    trivy image --severity CRITICAL,HIGH --exit-code 1 "${image_name}" \
      || die "Container image scan failed — fix vulnerable base image/layers before deploying."
  fi

  echo "${image_name}" > "${LOG_DIR}/last-built-image.txt"
  log "Package stage completed successfully. Image: ${image_name}"
}

# ==============================================================================
# STAGE: DEPLOY
# Supports multiple targets: local (docker compose), staging, production
# (SSH-based deploy shown as the example; swap in kubectl/Helm/Terraform/AWS
# CLI commands as needed for your infrastructure).
# ==============================================================================
stage_deploy() {
  log "=== DEPLOY STAGE (target: ${TARGET}) ==="

  case "${TARGET}" in
    local)
      require_tool "docker" || die "Docker required for local deploy."
      log "Starting local stack via docker compose..."
      docker compose -f "${PROJECT_ROOT}/docker/docker-compose.yml" up -d --build
      ;;

    staging|production)
      : "${DEPLOY_HOST:?DEPLOY_HOST environment variable must be set}"
      : "${DEPLOY_SSH_KEY:?DEPLOY_SSH_KEY environment variable must be set}"
      : "${IMAGE_TAG:?IMAGE_TAG environment variable must be set}"

      local image_ref="ghcr.io/${GITHUB_REPOSITORY:-owner/repo}:${IMAGE_TAG}"

      log "Deploying ${image_ref} to ${TARGET} (${DEPLOY_HOST})..."

      # Write the SSH key to a temp file with strict permissions
      local ssh_key_file
      ssh_key_file="$(mktemp)"
      trap 'rm -f "${ssh_key_file}"' RETURN
      echo "${DEPLOY_SSH_KEY}" > "${ssh_key_file}"
      chmod 600 "${ssh_key_file}"

      # Record current running image for rollback purposes BEFORE replacing it
      ssh -i "${ssh_key_file}" -o StrictHostKeyChecking=accept-new \
        "deploy@${DEPLOY_HOST}" \
        "docker inspect --format='{{.Config.Image}}' app_container 2>/dev/null || echo none" \
        > "${ROLLBACK_STATE_FILE}.${TARGET}" || true

      # Pull and run the new image (zero-downtime swap shown simplified)
      ssh -i "${ssh_key_file}" -o StrictHostKeyChecking=accept-new \
        "deploy@${DEPLOY_HOST}" bash -s <<REMOTE_SCRIPT
set -e
docker pull ${image_ref}
docker stop app_container || true
docker rm app_container || true
docker run -d --name app_container --restart unless-stopped -p 3000:3000 ${image_ref}
REMOTE_SCRIPT

      log "Deployment to ${TARGET} completed. Previous image recorded for rollback in ${ROLLBACK_STATE_FILE}.${TARGET}"
      ;;

    *)
      die "Unknown deploy target: ${TARGET}"
      ;;
  esac

  log "Deploy stage completed successfully."
}

# ==============================================================================
# STAGE: ROLLBACK
# Restores the previously running container image recorded during the last
# successful deploy.
# ==============================================================================
rollback() {
  log "=== ROLLBACK STAGE (target: ${TARGET}) ==="

  case "${TARGET}" in
    local)
      log "Rolling back local stack to previous compose state..."
      docker compose -f "${PROJECT_ROOT}/docker/docker-compose.yml" down
      docker compose -f "${PROJECT_ROOT}/docker/docker-compose.yml" up -d
      ;;

    staging|production)
      local state_file="${ROLLBACK_STATE_FILE}.${TARGET}"
      [[ -f "${state_file}" ]] || die "No rollback state recorded for ${TARGET}."

      local previous_image
      previous_image="$(cat "${state_file}")"
      [[ "${previous_image}" == "none" || -z "${previous_image}" ]] && \
        die "No previous image recorded — cannot roll back automatically."

      : "${DEPLOY_HOST:?DEPLOY_HOST environment variable must be set}"
      : "${DEPLOY_SSH_KEY:?DEPLOY_SSH_KEY environment variable must be set}"

      local ssh_key_file
      ssh_key_file="$(mktemp)"
      trap 'rm -f "${ssh_key_file}"' RETURN
      echo "${DEPLOY_SSH_KEY}" > "${ssh_key_file}"
      chmod 600 "${ssh_key_file}"

      log "Rolling back ${TARGET} to previous image: ${previous_image}"
      ssh -i "${ssh_key_file}" -o StrictHostKeyChecking=accept-new \
        "deploy@${DEPLOY_HOST}" bash -s <<REMOTE_SCRIPT
set -e
docker stop app_container || true
docker rm app_container || true
docker run -d --name app_container --restart unless-stopped -p 3000:3000 ${previous_image}
REMOTE_SCRIPT

      log "Rollback for ${TARGET} completed successfully."
      ;;

    *)
      die "Unknown rollback target: ${TARGET}"
      ;;
  esac
}

# ==============================================================================
# MAIN DISPATCH
# ==============================================================================
log "Starting build-deploy.sh — mode=${MODE}, target=${TARGET}"
log "Log file: ${LOG_FILE}"

case "${MODE}" in
  build)    stage_build ;;
  test)     stage_test ;;
  scan)     stage_scan ;;
  package)  stage_package ;;
  deploy)   stage_deploy ;;
  rollback) rollback ;;
  all)
    stage_build
    stage_test
    stage_scan
    stage_package
    ;;
  *) usage ;;
esac

log "Done. Exit code: ${EXIT_CODE}"
exit "${EXIT_CODE}"
