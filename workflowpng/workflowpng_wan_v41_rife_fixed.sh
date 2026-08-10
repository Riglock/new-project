#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'\n\t'
umask 077

readonly INSTALLER_VERSION="wan-v13-rife-compat-20260810"
readonly WORKFLOW_ID="workflowpng-wan-v40"
readonly BASE_URL="https://gist.githubusercontent.com/Riglock/628bfdee8b723a3986cf29e08a7e8f7f/raw/57d5d6be321d9942e48179487ac97cac375915d5/wan5"
readonly BASE_SHA256="d49376f7164a6c4d720b50733e27834b39e5ad43b9423d794322e05af539265d"
readonly RIFE47_SHA256="6a8a825ab2750558bdd20dcced386fd82b7222c7ba58c11d3b611d9c44f1be63"
readonly RIFE49_SHA256="e55fd00f3cc184e3c65961f4bb827a9da022e78eed36b055242c0ac30000d533"
readonly SIDESEX_SHA256="5f8c93c88d810a2cb98be1725f5dc5afdd1b2420806d71cc3887053ef649355e"

log() {
  printf '[WorkflowPNG %s] %s\n' "$INSTALLER_VERSION" "$*"
}

fail() {
  printf '[WorkflowPNG %s] ERROR: %s\n' "$INSTALLER_VERSION" "$*" >&2
  exit 1
}

for required_command in curl sha256sum tar; do
  command -v "$required_command" >/dev/null 2>&1 \
    || fail "Falta el comando requerido: $required_command"
done

PYTHON_BIN=""
for candidate in /venv/main/bin/python python3 python; do
  if command -v "$candidate" >/dev/null 2>&1; then
    PYTHON_BIN="$(command -v "$candidate")"
    break
  fi
done
[ -n "$PYTHON_BIN" ] || fail "No se encontro Python."

if command -v flock >/dev/null 2>&1; then
  exec 9>/tmp/workflowpng-wan-v41.lock
  flock -n 9 || fail "Ya hay otro aprovisionamiento WorkflowPNG en curso."
fi

WORKSPACE_DIR="${WORKSPACE:-/workspace}"
case "$WORKSPACE_DIR" in
  /*) ;;
  *) fail "WORKSPACE debe ser una ruta absoluta." ;;
esac
[ "$WORKSPACE_DIR" != "/" ] || fail "WORKSPACE no puede ser la raiz del sistema."
mkdir -p "$WORKSPACE_DIR"

READY_MARKER="$WORKSPACE_DIR/.workflowpng_wan_v40_ready.json"
PENDING_MARKER="$WORKSPACE_DIR/.workflowpng_wan_v40_ready.json.part"
printf '%s\n' \
  '{"workflow_id":"workflowpng-wan-v40","installer_version":"wan-v13-rife-compat-20260810","ready":false,"models_verified":false,"comfyui_ready":false,"rife_smoke_test":false}' \
  > "$PENDING_MARKER"
mv -f -- "$PENDING_MARKER" "$READY_MARKER"

TMP_ROOT="$(mktemp -d /tmp/workflowpng-wan-v41.XXXXXX)"
trap 'rm -rf -- "$TMP_ROOT"' EXIT
BASE_SCRIPT="$TMP_ROOT/base.sh"
PATCHED_SCRIPT="$TMP_ROOT/base-pinned.sh"

log "Descargando el instalador base inmutable..."
curl --proto '=https' --tlsv1.2 --fail --location --silent --show-error \
  --retry 5 --connect-timeout 20 --max-time 180 \
  "$BASE_URL" -o "$BASE_SCRIPT"

actual_base_sha="$(sha256sum "$BASE_SCRIPT" | awk '{print $1}')"
[ "$actual_base_sha" = "$BASE_SHA256" ] \
  || fail "El instalador base no coincide con su SHA-256 fijado."

log "Fijando revisiones compatibles de los custom nodes..."
"$PYTHON_BIN" - "$BASE_SCRIPT" "$PATCHED_SCRIPT" <<'PY'
from __future__ import annotations

import re
import sys
from pathlib import Path

source_path = Path(sys.argv[1])
target_path = Path(sys.argv[2])
text = source_path.read_text(encoding="utf-8")

old_install_node = '''install_node() {
  repo=$1; dest=$2; branch="${3:-main}"
  [ -d "$dest" ] && echo "  [OK] $dest (ya existe)" && return 0
  echo "  Descargando $repo ..."
  tmp="/tmp/nd_$(echo "$repo" | tr '/' '_')"
  tb="$tmp.tar.gz"
  rm -rf "$tmp" "$tb"
  curl -k -sL --max-time 120 \\
    "https://github.com/$repo/archive/refs/heads/$branch.tar.gz" \\
    -o "$tb" 2>/dev/null \\
    && mkdir -p "$tmp" \\
    && tar -xzf "$tb" -C "$tmp" --strip-components=1 2>/dev/null \\
    && mv "$tmp" "$dest" \\
    && rm -f "$tb" \\
    && { [ -f "$dest/requirements.txt" ] && pip install -q -r "$dest/requirements.txt" 2>/dev/null || true; } \\
    && echo "  [OK] $dest" \\
    || { echo "  [FALLO] $repo"; rm -rf "$tmp" "$tb"; }
}'''

new_install_node = '''install_node() {
  local repo="$1" dest="$2" revision="${3:-main}"
  local expected="$repo@$revision" marker="$dest/.workflowpng_source_revision"
  local requirements_stamp="$dest/.workflowpng_requirements_sha256"
  local requirements_sha="" backup="" backup_root="" safe_name="" tmp="" tb=""

  case "$dest" in
    custom_nodes/*) ;;
    *) echo "  [FALLO] Destino de custom node no permitido: $dest"; return 1 ;;
  esac

  if [ -d "$dest" ] && [ -f "$marker" ] && [ "$(cat "$marker")" = "$expected" ]; then
    if [ -f "$dest/requirements.txt" ]; then
      requirements_sha="$(sha256sum "$dest/requirements.txt" | awk '{print $1}')"
      if [ ! -f "$requirements_stamp" ] || [ "$(cat "$requirements_stamp")" != "$requirements_sha" ]; then
        python -m pip install -q -r "$dest/requirements.txt" || return 1
        printf '%s\\n' "$requirements_sha" > "$requirements_stamp"
      fi
    fi
    echo "  [OK] $dest ($revision ya fijado)"
    return 0
  fi

  if [ -d "$dest" ]; then
    backup_root="$PWD/.workflowpng_backups/custom_nodes"
    safe_name="${dest#custom_nodes/}"
    mkdir -p "$backup_root" || return 1
    backup="$backup_root/${safe_name}.backup_$(date -u +%Y%m%dT%H%M%SZ)_$$"
    echo "  [INFO] Conservando version anterior en $backup"
    mv -- "$dest" "$backup" || return 1
  fi

  echo "  Descargando $repo@$revision ..."
  tmp="$(mktemp -d /tmp/workflowpng-node.XXXXXX)" || return 1
  tb="${tmp}.tar.gz"

  if ! curl --proto '=https' --tlsv1.2 --fail --location --silent --show-error \\
      --retry 5 --connect-timeout 20 --max-time 240 \\
      "https://github.com/$repo/archive/$revision.tar.gz" -o "$tb"; then
    rm -rf -- "$tmp" "$tb"
    [ -n "$backup" ] && mv -- "$backup" "$dest"
    return 1
  fi

  if ! tar -xzf "$tb" -C "$tmp" --strip-components=1; then
    rm -rf -- "$tmp" "$tb"
    [ -n "$backup" ] && mv -- "$backup" "$dest"
    return 1
  fi

  if ! mv -- "$tmp" "$dest"; then
    rm -rf -- "$tmp" "$tb"
    [ -n "$backup" ] && mv -- "$backup" "$dest"
    return 1
  fi
  rm -f -- "$tb"

  if [ -f "$dest/requirements.txt" ]; then
    if ! python -m pip install -q -r "$dest/requirements.txt"; then
      echo "  [FALLO] Requirements de $repo"
      rm -rf -- "$dest"
      [ -n "$backup" ] && mv -- "$backup" "$dest"
      return 1
    fi
    requirements_sha="$(sha256sum "$dest/requirements.txt" | awk '{print $1}')"
    printf '%s\\n' "$requirements_sha" > "$requirements_stamp"
  fi
  printf '%s\\n' "$expected" > "$marker"

  echo "  [OK] $dest ($revision)"
}'''

replacements = [
    (old_install_node, new_install_node),
    (
        "git+https://github.com/facebookresearch/sam2",
        "git+https://github.com/facebookresearch/sam2@2b90b9f5ceec907a1c18123530e92e794ad901a4",
    ),
    (
        'install_node "Kosinkadink/ComfyUI-VideoHelperSuite"   "custom_nodes/ComfyUI-VideoHelperSuite"',
        'install_node "Kosinkadink/ComfyUI-VideoHelperSuite" "custom_nodes/ComfyUI-VideoHelperSuite" "4ee72c065db22c9d96c2427954dc69e7b908444b" || exit 1',
    ),
    (
        'install_node "Fannovel16/ComfyUI-Frame-Interpolation" "custom_nodes/ComfyUI-Frame-Interpolation"',
        'install_node "Fannovel16/ComfyUI-Frame-Interpolation" "custom_nodes/ComfyUI-Frame-Interpolation" "26545cc2dd95bc3d27f056016300673bdeee78f5" || exit 1',
    ),
    (
        'install_node "Artificial-Sweetener/comfyui-WhiteRabbit" "custom_nodes/comfyui-WhiteRabbit" "master"',
        'install_node "Artificial-Sweetener/WhiteRabbit" "custom_nodes/comfyui-WhiteRabbit" "4815da41473c99400da6ca4127f0e324dbfd865a" || exit 1',
    ),
    (
        'install_node "rgthree/rgthree-comfy"                  "custom_nodes/rgthree-comfy"',
        'install_node "rgthree/rgthree-comfy" "custom_nodes/rgthree-comfy" "6b76ee6f2c5a007710b5a16f97c94330d6ecc871" || exit 1',
    ),
    (
        'install_node "cubiq/ComfyUI_essentials"               "custom_nodes/ComfyUI_essentials"',
        'install_node "cubiq/ComfyUI_essentials" "custom_nodes/ComfyUI_essentials" "9d9f4bedfc9f0321c19faf71855e228c93bd0dc9" || exit 1',
    ),
    (
        'install_node "kijai/ComfyUI-KJNodes"                  "custom_nodes/ComfyUI-KJNodes"',
        'install_node "kijai/ComfyUI-KJNodes" "custom_nodes/ComfyUI-KJNodes" "60cd6bc1870db94c6eeb05fbe455147a8e91c4e9" || exit 1',
    ),
    (
        'install_node "kijai/ComfyUI-WanVideoWrapper"          "custom_nodes/ComfyUI-WanVideoWrapper"',
        'install_node "kijai/ComfyUI-WanVideoWrapper" "custom_nodes/ComfyUI-WanVideoWrapper" "088128b224242e110d3906c6750e9a3a348a659b" || exit 1',
    ),
    (
        'install_node "ShmuelRonen/ComfyUI-FreeMemory"         "custom_nodes/ComfyUI-FreeMemory"',
        'install_node "ShmuelRonen/ComfyUI-FreeMemory" "custom_nodes/ComfyUI-FreeMemory" "44fc13f97feec9fdb50ccf342ad64eeb52a95512" || exit 1',
    ),
    (
        'install_node "ltdrdata/ComfyUI-Manager"               "custom_nodes/ComfyUI-Manager"',
        'install_node "ltdrdata/ComfyUI-Manager" "custom_nodes/ComfyUI-Manager" "97421c49658aaa8cf6e64736a8cb21697db3f866" || exit 1',
    ),
    (
        'install_node "yolain/ComfyUI-Easy-Use"                "custom_nodes/ComfyUI-Easy-Use" "master"',
        'install_node "yolain/ComfyUI-Easy-Use" "custom_nodes/ComfyUI-Easy-Use" "595e0738a9e3f8d0d9c4d875461b2d2c9e7559c7" || exit 1',
    ),
    (
        'install_node "pythongosssss/ComfyUI-Custom-Scripts"   "custom_nodes/ComfyUI-Custom-Scripts"',
        'install_node "pythongosssss/ComfyUI-Custom-Scripts" "custom_nodes/ComfyUI-Custom-Scripts" "609f3afaa74b2f88ef9ce8d939626065e3247469" || exit 1',
    ),
    (
        'install_node "ltdrdata/ComfyUI-Impact-Pack"           "custom_nodes/ComfyUI-Impact-Pack"    "Main"',
        'install_node "ltdrdata/ComfyUI-Impact-Pack" "custom_nodes/ComfyUI-Impact-Pack" "429d0159ad429e64d2b3916e6e7be9c22d025c3c" || exit 1',
    ),
    (
        'install_node "ltdrdata/ComfyUI-Impact-Subpack"        "custom_nodes/ComfyUI-Impact-Subpack"',
        'install_node "ltdrdata/ComfyUI-Impact-Subpack" "custom_nodes/ComfyUI-Impact-Subpack" "50c7b71a6a224734cc9b21963c6d1926816a97f1" || exit 1',
    ),
    (
        'install_node "orssorbit/ComfyUI-wanBlockswap"          "custom_nodes/ComfyUI-wanBlockswap"',
        'install_node "orssorbit/ComfyUI-wanBlockswap" "custom_nodes/ComfyUI-wanBlockswap" "5fa2ec0fa55879fe43a33e762fff91fc2c553a67" || exit 1',
    ),
    (
        "BARRIER_TIMEOUT=1800\nBARRIER_INTERVAL=15",
        "BARRIER_TIMEOUT=1\nBARRIER_INTERVAL=1",
    ),
    (
        '''  echo "  [AVISO] Timeout (${BARRIER_TIMEOUT}s). Archivos incompletos:"
  for m in "${MISSING[@]}"; do
    echo "    - $m"
  done
  echo "  ComfyUI arrancara igualmente pero algunos modelos pueden faltar."''',
        '''  echo "  [ERROR] Modelos criticos ausentes o incompletos:"
  for m in "${MISSING[@]}"; do
    echo "    - $m"
  done
  exit 1''',
    ),
]

for old, new in replacements:
    count = text.count(old)
    if count != 1:
        raise SystemExit(f"Expected exactly one replacement, found {count}: {old[:90]!r}")
    text = text.replace(old, new, 1)

if text.count("--check-certificate=false") != 2:
    raise SystemExit("Expected exactly two disabled TLS certificate checks.")
text = text.replace("--check-certificate=false", "--check-certificate=true")
if text.count("curl -k -L -C -") != 2:
    raise SystemExit("Expected exactly two insecure model curl commands.")
text = text.replace(
    "curl -k -L -C -",
    "curl --proto '=https' --tlsv1.2 --fail -L -C -",
)

restart_start = '''# =============================================================================
# 11. REINICIO COMFYUI
# =============================================================================
'''
restart_end = '''# =============================================================================
# RESUMEN
# =============================================================================
'''
if text.count(restart_start) != 1 or text.count(restart_end) != 1:
    raise SystemExit("Could not locate the original ComfyUI restart block.")
start_index = text.index(restart_start)
end_index = text.index(restart_end, start_index)
text = (
    text[:start_index]
    + '''# =============================================================================
# 11. REINICIO COMFYUI (aplazado por WorkflowPNG v41)
# =============================================================================
echo ""
echo "[REINICIO] Aplazado hasta instalar y verificar la compatibilidad RIFE."
LOG=/tmp/comfyui_v40.log

'''
    + text[end_index:]
)

node_calls = [
    line.strip()
    for line in text.splitlines()
    if line.lstrip().startswith("install_node ")
]
if len(node_calls) != 14:
    raise SystemExit(f"Expected 14 pinned install_node calls, found {len(node_calls)}")
if any(not re.search(r'\"[0-9a-f]{40}\" \|\| exit 1$', line) for line in node_calls):
    raise SystemExit("At least one install_node call is not pinned to a commit.")
if "facebookresearch/sam2@2b90b9f5ceec907a1c18123530e92e794ad901a4" not in text:
    raise SystemExit("SAM2 was not pinned.")

target_path.write_text(text, encoding="utf-8", newline="\n")
PY

bash -n "$PATCHED_SCRIPT" || fail "El instalador parcheado no supera bash -n."

log "Ejecutando el aprovisionamiento base fijado..."
bash "$PATCHED_SCRIPT" || fail "El aprovisionamiento base ha fallado."

"$PYTHON_BIN" -c "import sageattention; import sam2" \
  || fail "SageAttention o SAM2 no quedaron importables en el entorno de ComfyUI."

command -v ffmpeg >/dev/null 2>&1 || fail "FFmpeg no quedo instalado."
ffmpeg -hide_banner -loglevel error -y \
  -f lavfi -i "color=c=black:s=64x64:d=0.1" -frames:v 1 \
  -c:v libx264 -pix_fmt yuv444p "$TMP_ROOT/ffmpeg-smoke.mp4" \
  || fail "FFmpeg no puede codificar H.264/MP4."
ffmpeg -hide_banner -loglevel error -y \
  -f lavfi -i "color=c=black:s=64x64:d=0.1" -frames:v 1 \
  -c:v libvpx -pix_fmt yuv420p "$TMP_ROOT/ffmpeg-smoke.webm" \
  || fail "FFmpeg no puede codificar VP8/WebM."
[ -s "$TMP_ROOT/ffmpeg-smoke.mp4" ] && [ -s "$TMP_ROOT/ffmpeg-smoke.webm" ] \
  || fail "FFmpeg no produjo los contenedores de salida esperados."

COMFYUI_DIR=""
for candidate in \
    "${WORKSPACE:-/workspace}/ComfyUI" \
    /workspace/ComfyUI \
    /opt/workspace-internal/ComfyUI \
    /ComfyUI \
    /opt/ComfyUI; do
  if [ -d "$candidate" ] && [ -f "$candidate/main.py" ]; then
    COMFYUI_DIR="$candidate"
    break
  fi
done
[ -n "$COMFYUI_DIR" ] || fail "ComfyUI no se encontro despues de instalar."

cd "$COMFYUI_DIR"

# Versiones antiguas del wrapper guardaban backups dentro de custom_nodes y
# ComfyUI intentaba cargarlos como extensiones. Se conservan fuera del escaneo.
BACKUP_ROOT="$COMFYUI_DIR/.workflowpng_backups/custom_nodes"
mkdir -p "$BACKUP_ROOT"
shopt -s nullglob
for legacy_backup in custom_nodes/*.workflowpng_backup_*; do
  legacy_name="$(basename "$legacy_backup")"
  mv -- "$legacy_backup" "$BACKUP_ROOT/${legacy_name}_migrated_$$"
done
shopt -u nullglob

ensure_model() {
  local destination="$1" source_url="$2" expected_sha="$3" label="$4"
  local actual="" staging="${destination}.workflowpng.part"

  if [ -f "$destination" ]; then
    actual="$(sha256sum "$destination" | awk '{print $1}')"
    if [ "$actual" = "$expected_sha" ]; then
      log "$label verificado."
      return 0
    fi
    log "$label existe pero no coincide; se reparara atomicamente."
  fi

  rm -f -- "$staging"
  curl --proto '=https' --tlsv1.2 --fail --location --silent --show-error \
    --retry 5 --connect-timeout 20 --max-time 1800 \
    "$source_url" -o "$staging"
  actual="$(sha256sum "$staging" | awk '{print $1}')"
  [ "$actual" = "$expected_sha" ] \
    || { rm -f -- "$staging"; fail "SHA-256 incorrecto para $label."; }
  mv -f -- "$staging" "$destination"
  log "$label reparado y verificado."
}

mkdir -p models/RIFE
ensure_model \
  "models/RIFE/rife47.pth" \
  "https://github.com/Fannovel16/ComfyUI-Frame-Interpolation/releases/download/models/rife47.pth" \
  "$RIFE47_SHA256" \
  "RIFE 4.7"
ensure_model \
  "models/RIFE/rife49.pth" \
  "https://github.com/Fannovel16/ComfyUI-Frame-Interpolation/releases/download/models/rife49.pth" \
  "$RIFE49_SHA256" \
  "RIFE 4.9"

# workflow_api_lora2.json usa este LoRA, pero el comando maestro original no
# lo aprovisionaba. Se fija tanto la revision del repositorio como el hash del
# artefacto para que cualquier alquiler pueda ejecutar los cinco workflows.
mkdir -p models/loras/wan
ensure_model \
  "models/loras/wan/P001-SideSex-Wan-i2v-v10-000010_converted.safetensors" \
  "https://huggingface.co/DAKARA555/side/resolve/5a6d5d7053b53351635af13ae1e31641edd9b9b7/P001-SideSex-Wan-i2v-v10-000010_converted.safetensors" \
  "$SIDESEX_SHA256" \
  "SideSex Wan I2V LoRA"

# El nodo final `RIFE VFI` de ComfyUI-Frame-Interpolation usa su propio
# contenedor de checkpoints. Se enlazan los mismos bytes ya verificados para
# que no descargue otra copia mutable al ejecutar el workflow real.
PLUGIN_RIFE_DIR="custom_nodes/ComfyUI-Frame-Interpolation/ckpts/rife"
mkdir -p "$PLUGIN_RIFE_DIR"
publish_plugin_model() {
  local source_path="$1" destination_path="$2" expected_sha="$3" label="$4"
  rm -f -- "$destination_path"
  ln "$source_path" "$destination_path" 2>/dev/null \
    || cp --reflink=auto "$source_path" "$destination_path"
  [ "$(sha256sum "$destination_path" | awk '{print $1}')" = "$expected_sha" ] \
    || fail "El checkpoint de $label para ComfyUI-Frame-Interpolation no coincide."
}
publish_plugin_model \
  "models/RIFE/rife47.pth" "$PLUGIN_RIFE_DIR/rife47.pth" "$RIFE47_SHA256" "RIFE 4.7"
publish_plugin_model \
  "models/RIFE/rife49.pth" "$PLUGIN_RIFE_DIR/rife49.pth" "$RIFE49_SHA256" "RIFE 4.9"

SHIM_DIR="custom_nodes/00_workflowpng_rife_compat"
mkdir -p "$SHIM_DIR"
SHIM_TMP="$SHIM_DIR/.init.py.part"
cat > "$SHIM_TMP" <<'PY'
from __future__ import annotations

import hashlib
import json
from pathlib import Path

import folder_paths

EXPECTED_MODELS = {
    "rife47.pth": "6a8a825ab2750558bdd20dcced386fd82b7222c7ba58c11d3b611d9c44f1be63",
    "rife49.pth": "e55fd00f3cc184e3c65961f4bb827a9da022e78eed36b055242c0ac30000d533",
}


def _sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as source:
        while chunk := source.read(1024 * 1024):
            digest.update(chunk)
    return digest.hexdigest()


def _register_and_validate() -> dict[str, object]:
    rife_dir = (Path(folder_paths.models_dir) / "RIFE").resolve()
    rife_dir.mkdir(parents=True, exist_ok=True)
    folder_paths.add_model_folder_path(
        "frame_interpolation", str(rife_dir), is_default=True
    )
    registered = [Path(path).resolve() for path in folder_paths.get_folder_paths("frame_interpolation")]
    if not registered or registered[0] != rife_dir:
        raise RuntimeError("WorkflowPNG could not register models/RIFE as the default frame_interpolation path.")
    for filename, expected in EXPECTED_MODELS.items():
        model_path = rife_dir / filename
        if not model_path.is_file() or _sha256(model_path) != expected:
            raise RuntimeError(f"WorkflowPNG RIFE model validation failed: {filename}")
    return {
        "ready": True,
        "frame_interpolation": str(rife_dir),
        "models": sorted(EXPECTED_MODELS),
    }


HEALTH = _register_and_validate()


class WorkflowPNGRIFEPathHealth:
    @classmethod
    def INPUT_TYPES(cls):
        return {"required": {}}

    RETURN_TYPES = ("STRING",)
    RETURN_NAMES = ("health",)
    FUNCTION = "report"
    CATEGORY = "WorkflowPNG/Diagnostics"

    def report(self):
        return (json.dumps(HEALTH, sort_keys=True),)


NODE_CLASS_MAPPINGS = {
    "WorkflowPNG_RIFE_PathHealth": WorkflowPNGRIFEPathHealth,
}
NODE_DISPLAY_NAME_MAPPINGS = {
    "WorkflowPNG_RIFE_PathHealth": "WorkflowPNG RIFE Path Health",
}
PY
mv -f -- "$SHIM_TMP" "$SHIM_DIR/__init__.py"

log "Validando el shim y el resolver de WhiteRabbit fuera del servidor..."
"$PYTHON_BIN" - "$COMFYUI_DIR" <<'PY'
from __future__ import annotations

import importlib.util
import sys
from pathlib import Path

comfy_dir = Path(sys.argv[1]).resolve()
sys.path.insert(0, str(comfy_dir))
sys.path.insert(0, str(comfy_dir / "custom_nodes" / "comfyui-WhiteRabbit"))

shim_path = comfy_dir / "custom_nodes" / "00_workflowpng_rife_compat" / "__init__.py"
spec = importlib.util.spec_from_file_location("workflowpng_rife_compat_check", shim_path)
if spec is None or spec.loader is None:
    raise SystemExit("Could not load the WorkflowPNG RIFE compatibility shim.")
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)

from whiterabbit.runtime.rife_models import RifeModelResolver

resolved, _ = RifeModelResolver().resolve("rife47.pth")
expected = (comfy_dir / "models" / "RIFE" / "rife47.pth").resolve()
if resolved.resolve() != expected:
    raise SystemExit(f"WhiteRabbit resolved an unexpected RIFE model path: {resolved}")
PY

restart_comfyui() {
  local supervisor_status="" log_file="/tmp/comfyui_workflowpng_v41.log"

  if command -v supervisorctl >/dev/null 2>&1; then
    supervisor_status="$(supervisorctl status comfyui 2>&1 || true)"
    if printf '%s' "$supervisor_status" | grep -Eq '^comfyui[[:space:]]+RUNNING'; then
      if supervisorctl restart comfyui >/dev/null 2>&1 \
        && supervisorctl status comfyui 2>/dev/null \
          | grep -Eq '^comfyui[[:space:]]+RUNNING'; then
        return 0
      fi
    fi
  fi

  if pgrep -f "python.*main.py" >/dev/null 2>&1; then
    pkill -f "python.*main.py" || true
    for _ in $(seq 1 30); do
      pgrep -f "python.*main.py" >/dev/null 2>&1 || break
      sleep 1
    done
  fi
  nohup "$PYTHON_BIN" main.py --listen 0.0.0.0 --port 8188 \
    --disable-auto-launch --enable-cors-header --disable-dynamic-vram \
    9>&- > "$log_file" 2>&1 &
}

log "Reiniciando solo ComfyUI para activar la compatibilidad..."
restart_comfyui || fail "No se pudo reiniciar ComfyUI."

log "Esperando a ComfyUI y ejecutando un smoke test RIFE real..."
"$PYTHON_BIN" - "$COMFYUI_DIR" "$WORKSPACE_DIR" <<'PY'
from __future__ import annotations

import json
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

base_url = "http://127.0.0.1:8188"


def get_json(path: str, timeout: float = 10.0):
    with urllib.request.urlopen(base_url + path, timeout=timeout) as response:
        return json.load(response)


deadline = time.monotonic() + 240
last_error: Exception | None = None
while time.monotonic() < deadline:
    try:
        stats = get_json("/system_stats")
        object_info = get_json("/object_info", timeout=30)
        required = {
            "AssembleLoopFrames",
            "BetaSamplingScheduler",
            "CLIPLoader",
            "CLIPTextEncode",
            "CLIPVisionLoader",
            "ColorMatch",
            "EmptyImage",
            "FreeMemoryImage",
            "GetImageSizeAndCount",
            "ImageFromBatch+",
            "ImageResizeKJv2",
            "ImageScale",
            "ImageUpscaleWithModel",
            "ImpactAssembleSEGS",
            "ImpactDecomposeSEGS",
            "ImpactEdit_SEG_ELT",
            "ImpactFrom_SEG_ELT",
            "ImpactSimpleDetectorSEGS_for_AD",
            "KSamplerSelect",
            "LoadImage",
            "LoraLoaderModelOnly",
            "ModelSamplingSD3",
            "PrepareLoopFrames",
            "PreviewImage",
            "RIFE VFI",
            "RIFE_VFI_Advanced",
            "RandomNoise",
            "SAMLoader",
            "SEGSPaste",
            "SamplerCustomAdvanced",
            "ScheduledCFGGuidance",
            "SetDefaultImageForSEGS",
            "SplitSigmas",
            "TrimBatchEnds",
            "UNETLoader",
            "UltralyticsDetectorProvider",
            "UpscaleModelLoader",
            "VAEDecode",
            "VAEEncode",
            "VAELoader",
            "VHS_SelectImages",
            "VHS_VideoCombine",
            "WanImageToVideo",
            "WanVideoApplyNAG",
            "WanVideoClipVisionEncode",
            "WanVideoDecode",
            "WanVideoImageToVideoEncode",
            "WanVideoLoraSelect",
            "WanVideoModelLoader",
            "WanVideoSampler",
            "WanVideoSetLoRAs",
            "WanVideoTeaCache",
            "WanVideoTextEncodeCached",
            "WanVideoTorchCompileSettings",
            "WanVideoVAELoader",
            "WorkflowPNG_RIFE_PathHealth",
        }
        missing = sorted(required.difference(object_info))
        if missing:
            raise RuntimeError(f"Missing required ComfyUI nodes: {missing}")
        break
    except Exception as error:
        last_error = error
        time.sleep(3)
else:
    raise SystemExit(f"ComfyUI did not become ready: {last_error}")

prompt = {
    "1": {
        "class_type": "EmptyImage",
        "inputs": {"width": 64, "height": 64, "batch_size": 2, "color": 0},
    },
    "2": {
        "class_type": "RIFE_VFI_Advanced",
        "inputs": {
            "ckpt_name": "rife47.pth",
            "multiplier": 2,
            "t_mode": "linear",
            "t_gamma": 0.5,
            "t_min": 0.1,
            "t_max": 0.9,
            "scale_factor": 1,
            "ensemble": True,
            "clear_cache_after_n_frames": 10,
            "custom_t_list_csv": "",
            "frames": ["1", 0],
        },
    },
    "3": {
        "class_type": "RIFE VFI",
        "inputs": {
            "ckpt_name": "rife47.pth",
            "clear_cache_after_n_frames": 10,
            "multiplier": 2,
            "fast_mode": True,
            "ensemble": False,
            "scale_factor": 1,
            "dtype": "bfloat16",
            "torch_compile": True,
            "batch_size": 4,
            "frames": ["2", 0],
        },
    },
    "4": {
        "class_type": "PreviewImage",
        "inputs": {"images": ["3", 0]},
    },
}
payload = json.dumps({"prompt": prompt}).encode("utf-8")
request = urllib.request.Request(
    base_url + "/prompt",
    data=payload,
    headers={"Content-Type": "application/json"},
    method="POST",
)
with urllib.request.urlopen(request, timeout=30) as response:
    queued = json.load(response)
prompt_id = queued.get("prompt_id")
if not prompt_id:
    raise SystemExit(f"RIFE smoke test was not accepted: {queued}")

deadline = time.monotonic() + 300
while time.monotonic() < deadline:
    history = get_json(f"/history/{prompt_id}", timeout=30)
    entry = history.get(prompt_id)
    if entry:
        status = entry.get("status", {})
        messages = status.get("messages", [])
        errors = [message for message in messages if message and message[0] == "execution_error"]
        if errors:
            detail = errors[-1][1]
            raise SystemExit(
                "RIFE smoke test failed at "
                f"{detail.get('node_id')} ({detail.get('node_type')}): "
                f"{detail.get('exception_type')}: {detail.get('exception_message')}"
            )
        if status.get("completed") or status.get("status_str") == "success":
            break
    time.sleep(2)
else:
    raise SystemExit("RIFE smoke test timed out.")

marker = {
    "workflow_id": "workflowpng-wan-v40",
    "installer_version": "wan-v13-rife-compat-20260810",
    "ready": True,
    "models_verified": True,
    "comfyui_ready": True,
    "rife_smoke_test": True,
}
workspace = Path(sys.argv[2]).resolve()
workspace.mkdir(parents=True, exist_ok=True)
temporary = workspace / ".workflowpng_wan_v40_ready.json.part"
destination = workspace / ".workflowpng_wan_v40_ready.json"
temporary.write_text(json.dumps(marker, indent=2, sort_keys=True) + "\n", encoding="utf-8")
temporary.replace(destination)
PY

log "LISTO: RIFE/WhiteRabbit verificado con una ejecucion real."
