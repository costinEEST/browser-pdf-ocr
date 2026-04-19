#!/usr/bin/env bash
# ──────────────────────────────────────────────────────────────
# setup-glm-ocr.sh
# Cross-platform setup for GLM-OCR optimized model via Ollama
# Works on macOS, Linux, and Windows (Git Bash / WSL)
# ──────────────────────────────────────────────────────────────
set -euo pipefail

CONTAINER_NAME="ollama-server"
MODEL_BASE="glm-ocr"
MODEL_OPTIMIZED="glm-ocr-optimized"

# ── Colors (disable if not a terminal) ──
if [ -t 1 ]; then
  GREEN='\033[0;32m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; CYAN='\033[0;36m'; NC='\033[0m'
else
  GREEN=''; YELLOW=''; RED=''; CYAN=''; NC=''
fi

info()  { echo -e "${CYAN}ℹ${NC}  $*"; }
ok()    { echo -e "${GREEN}✓${NC}  $*"; }
warn()  { echo -e "${YELLOW}⚠${NC}  $*"; }
fail()  { echo -e "${RED}✗${NC}  $*" >&2; exit 1; }

# ── Step 0: Detect container runtime (Docker → Podman fallback) ──
detect_runtime() {
  if command -v docker &>/dev/null && docker info &>/dev/null 2>&1; then
    RUNTIME="docker"
    ok "Using Docker"
  elif command -v podman &>/dev/null; then
    RUNTIME="podman"
    ok "Docker not available — using Podman"
    ensure_podman_machine
  else
    fail "Neither Docker nor Podman found. Please install one of them first."
  fi
}

# ── Step 0b: Ensure Podman machine is running (macOS / Windows only) ──
# Podman on macOS/Windows runs containers inside a Linux VM.
# GLM-OCR needs ~4.2 GiB, so the VM must have at least 8 GB RAM.
MIN_VM_MEMORY_MB=8192

ensure_podman_machine() {
  local os
  os="$(uname -s)"

  # On native Linux, Podman runs rootless without a VM — nothing to do
  case "$os" in
    Linux) return ;;
  esac

  # Check if a machine exists at all
  local machine_exists=false
  if podman machine list --format '{{.Name}}' 2>/dev/null | grep -q .; then
    machine_exists=true
  fi

  if [ "$machine_exists" = false ]; then
    info "No Podman machine found — initializing with ${MIN_VM_MEMORY_MB} MB RAM…"
    podman machine init --memory "$MIN_VM_MEMORY_MB"
    ok "Podman machine initialized (${MIN_VM_MEMORY_MB} MB RAM)"
    info "Starting Podman machine…"
    podman machine start
    ok "Podman machine is now running"
    return
  fi

  # Machine exists — check if memory is sufficient
  # podman machine inspect returns memory in bytes
  local current_mem_bytes current_mem_mb
  current_mem_bytes=$(podman machine inspect --format '{{.Resources.Memory}}' 2>/dev/null | head -1)

  if [ -n "$current_mem_bytes" ] && [ "$current_mem_bytes" -gt 0 ] 2>/dev/null; then
    current_mem_mb=$((current_mem_bytes / 1048576))
  else
    current_mem_mb=0
  fi

  if [ "$current_mem_mb" -gt 0 ] && [ "$current_mem_mb" -lt "$MIN_VM_MEMORY_MB" ]; then
    warn "Podman VM has ${current_mem_mb} MB RAM — GLM-OCR needs at least ${MIN_VM_MEMORY_MB} MB"
    info "Stopping machine to resize…"
    podman machine stop 2>/dev/null || true
    info "Setting VM memory to ${MIN_VM_MEMORY_MB} MB…"
    podman machine set --memory "$MIN_VM_MEMORY_MB"
    ok "VM memory updated to ${MIN_VM_MEMORY_MB} MB"
    info "Starting Podman machine…"
    podman machine start
    ok "Podman machine restarted with ${MIN_VM_MEMORY_MB} MB RAM"
    return
  fi

  # Memory is fine — just make sure it's running
  if podman info &>/dev/null 2>&1; then
    if [ "$current_mem_mb" -gt 0 ]; then
      ok "Podman machine is running (${current_mem_mb} MB RAM)"
    else
      ok "Podman machine is running"
    fi
    return
  fi

  info "Starting Podman machine…"
  podman machine start
  ok "Podman machine is now running"

  # Verify connection
  if ! podman info &>/dev/null 2>&1; then
    fail "Podman machine started but cannot connect. Try 'podman machine stop && podman machine start' manually."
  fi
}

# ── Step 1: Detect physical CPU cores ──
detect_cores() {
  local os
  os="$(uname -s)"

  case "$os" in
    Darwin)
      CORES=$(sysctl -n hw.physicalcpu)
      ok "macOS detected — ${CORES} physical cores (hw.physicalcpu)"
      ;;

    Linux)
      if [ -f /proc/cpuinfo ]; then
        # cores_per_socket × sockets
        local cores_per_socket sockets
        cores_per_socket=$(lscpu 2>/dev/null | awk -F: '/Core\(s\) per socket/ {gsub(/^ +/,"",$2); print $2}')
        sockets=$(lscpu 2>/dev/null | awk -F: '/Socket\(s\)/           {gsub(/^ +/,"",$2); print $2}')

        if [ -n "$cores_per_socket" ] && [ -n "$sockets" ]; then
          CORES=$((cores_per_socket * sockets))
        else
          # Fallback: count unique physical core ids
          CORES=$(grep -c '^processor' /proc/cpuinfo)
          warn "Could not parse lscpu — falling back to /proc/cpuinfo (${CORES} logical processors)"
        fi
      else
        CORES=$(nproc 2>/dev/null || echo 4)
        warn "No /proc/cpuinfo — using nproc (${CORES})"
      fi
      ok "Linux detected — ${CORES} physical cores"
      ;;

    MINGW*|MSYS*|CYGWIN*)
      # Git Bash / MSYS2 / Cygwin on Windows
      CORES=$(powershell.exe -NoProfile -Command \
        '(Get-CimInstance Win32_Processor | Measure-Object -Property NumberOfCores -Sum).Sum' \
        2>/dev/null | tr -d '\r')

      if [ -z "$CORES" ] || [ "$CORES" -le 0 ] 2>/dev/null; then
        # Fallback: WMIC (older Windows)
        CORES=$(wmic.exe cpu get NumberOfCores /value 2>/dev/null \
          | grep -oP '\d+' | head -1)
      fi

      if [ -z "$CORES" ] || [ "$CORES" -le 0 ] 2>/dev/null; then
        CORES=${NUMBER_OF_PROCESSORS:-4}
        warn "Could not detect physical cores — using NUMBER_OF_PROCESSORS=${CORES}"
      fi
      ok "Windows detected — ${CORES} physical cores"
      ;;

    *)
      CORES=4
      warn "Unknown OS '${os}' — defaulting to ${CORES} threads"
      ;;
  esac
}

# ── Step 2: Ensure Ollama container is running ──
ensure_container() {
  if $RUNTIME ps --format '{{.Names}}' 2>/dev/null | grep -q "^${CONTAINER_NAME}$"; then
    ok "Container '${CONTAINER_NAME}' is already running"
    return
  fi

  # Check if container exists but is stopped
  if $RUNTIME ps -a --format '{{.Names}}' 2>/dev/null | grep -q "^${CONTAINER_NAME}$"; then
    info "Starting existing container '${CONTAINER_NAME}'…"
    $RUNTIME start "$CONTAINER_NAME"
    ok "Container started"
    return
  fi

  # Create new container
  info "Creating Ollama container '${CONTAINER_NAME}'…"
  $RUNTIME run -d \
    --name "$CONTAINER_NAME" \
    -v ollama_storage:/root/.ollama \
    -p 11434:11434 \
    -e OLLAMA_ORIGINS="*" \
    ollama/ollama
  ok "Container created and running on port 11434"

  # Give it a moment to start
  info "Waiting for Ollama to initialize…"
  sleep 3
}

# ── Step 3: Pull the base model ──
pull_model() {
  info "Pulling ${MODEL_BASE} (2–4 GB, may take a few minutes)…"
  $RUNTIME exec -it "$CONTAINER_NAME" ollama pull "$MODEL_BASE"
  ok "Model '${MODEL_BASE}' downloaded"
}

# ── Step 4: Create the optimized model ──
create_optimized_model() {
  info "Creating optimized model with num_thread=${CORES}…"

  $RUNTIME exec -i "$CONTAINER_NAME" bash -c "cat > /tmp/GLM-Config << 'MODELFILE'
FROM ${MODEL_BASE}
# Hardware & Context Settings
PARAMETER num_ctx 16384
PARAMETER num_thread ${CORES}

# Generation Parameters (tuned for OCR — do not change)
PARAMETER num_predict 8192
PARAMETER temperature 0
PARAMETER top_p 0.00001
PARAMETER top_k 1
PARAMETER repeat_penalty 1.1
MODELFILE
ollama create ${MODEL_OPTIMIZED} -f /tmp/GLM-Config"

  ok "Model '${MODEL_OPTIMIZED}' created (num_thread=${CORES})"
}

# ── Step 5: Verify & suggest HTTP server ──
suggest_http_server() {
  local os
  os="$(uname -s)"

  if command -v python3 &>/dev/null; then
    echo -e "  ${CYAN}python3 -m http.server 8080${NC}"
  elif command -v python &>/dev/null && python --version 2>&1 | grep -q "Python 3"; then
    echo -e "  ${CYAN}python -m http.server 8080${NC}"
  elif command -v npx &>/dev/null; then
    echo -e "  ${CYAN}npx http-server -p 8080 -c-1${NC}"
  elif command -v php &>/dev/null; then
    echo -e "  ${CYAN}php -S localhost:8080${NC}"
  elif [[ "$os" == MINGW* || "$os" == MSYS* || "$os" == CYGWIN* ]]; then
    warn "No python3, npx, or php found."
    info "Option A — install Node.js, then run:  npx http-server -p 8080 -c-1"
    info "Option B — from PowerShell, run:"
    echo -e "  ${CYAN}powershell.exe -Command \"dotnet serve -p 8080 -o\"${NC}"
    echo -e "      (requires: ${CYAN}dotnet tool install -g dotnet-serve${NC})"
  else
    warn "No HTTP server runtime found (python3, node/npx, or php)."
    info "Install one of: Python 3, Node.js, or PHP — then re-run this script."
  fi
}

verify() {
  echo ""
  info "Available models:"
  $RUNTIME exec -it "$CONTAINER_NAME" ollama list
  echo ""
  ok "Setup complete! Ollama is running at http://localhost:11434"
  info "Serve index.html with a local HTTP server (file:// won't work):"
  echo ""
  suggest_http_server
  echo ""
  echo -e "  Then open  ${CYAN}http://localhost:8080${NC}"
  echo ""
}

# ── Main ──
echo ""
echo "═══════════════════════════════════════════"
echo "  GLM-OCR Optimized Model Setup"
echo "═══════════════════════════════════════════"
echo ""

detect_runtime
detect_cores
ensure_container
pull_model
create_optimized_model
verify