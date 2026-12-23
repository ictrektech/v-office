#!/usr/bin/env bash
# VAI build notification (managed by vai/apps/tools/build-notify)
if [[ "${BASH_SOURCE[0]}" == "$0" && -z "${GITHUB_ACTIONS:-}${VAI_BUILD_ACTIVE:-}" ]]; then
  _vai_notify="$(dirname "${BASH_SOURCE[0]}")/.github/vai_notify.py"
  case " $* " in
    *" --help "*|*" -h "*|*" --list "*|*" --dry-run "*|*" --no-feishu "*) ;;
    *) if [[ -f "$_vai_notify" ]] && command -v python3 >/dev/null; then
         exec python3 -I "$_vai_notify" "$BASH" "$0" "$@"
       fi ;;
  esac
  unset _vai_notify
fi
# End VAI build notification
set -euo pipefail

# Build and push the ictrek V-Office service images.
#
# The Feishu release table uses one service column per image. The same release
# tag is written to each service that is built:
#   swr.cn-southwest-2.myhuaweicloud.com/ictrek/v-office:<tag>
#   swr.cn-southwest-2.myhuaweicloud.com/ictrek/v-office-storage:<tag>
#
# Pure CPU images (static frontend + small Python storage service) — no CUDA
# involved; amd builds on x86_64 hosts, arm builds on aarch64 hosts.
#
# v-office-collabora（Word 文档内核）不在本脚本构建：它要按架构分别构建
# （amd64 用 docker build，arm64 用 buildx 跨架构），构建命令见
# collabora/Dockerfile 头部说明。

# App images always live under the ictrek org with the architecture in the
# tag (amd_YYYYMMDD / arm_YYYYMMDD) — the single-repo convention package.sh
# uses when composing image references from the Feishu table. Shared base
# images are cached per architecture: ictrek (amd) / ictrek-arm (arm).
APP_REGISTRY_PREFIX="swr.cn-southwest-2.myhuaweicloud.com/ictrek"
BASE_REGISTRY_PREFIX=""
WEB_IMAGE=""
STORAGE_IMAGE=""

FEISHU_CONFIG_FILE="${FEISHU_CONFIG_FILE:-${HOME}/.feishu.json}"
FEISHU_SPREADSHEET_TOKEN="Htotsn3oahO1zxt73YMcaB1zn8e"
TARGET="${V_OFFICE_BUILD_TARGET:-}"
TARGET_SHEET_SPEC="${FEISHU_SHEET_TITLE:-}"
PROFILE_TAG=""
TARGET_SHEET_TITLES=()

# OnlyOffice DocumentServer assets version baked into the web image; keep in
# sync with the upstream Dockerfile default.
DS_VERSION="${V_OFFICE_DS_VERSION:-9.3.1}"
# Cache-bust revision for the versioned OnlyOffice asset directory.
HASH="${V_OFFICE_ASSET_HASH:-1}"
# VOS serves the app under /app/com.ictrek.v-office after stripping the
# prefix; root-path deployments build with NEXT_PUBLIC_BASE_PATH="".
NEXT_PUBLIC_BASE_PATH="${NEXT_PUBLIC_BASE_PATH:-/app/com.ictrek.v-office}"
# 现代格式（docx/xlsx/pptx）默认用哪个内核。只有服务端内核（collabora）能让同一份文档的
# 多个会话进同一个文档会话，即真正的多人协同；本地内核跑在浏览器里，每个标签页各一份、
# 保存时互相整份覆盖。需要退回本地内核时显式传 NEXT_PUBLIC_WORD_ENGINE=onlyoffice。
NEXT_PUBLIC_WORD_ENGINE="${NEXT_PUBLIC_WORD_ENGINE:-collabora}"

BUILD_WEB=1
BUILD_STORAGE=1
PUSH_IMAGES=1
UPDATE_FEISHU=1
DRY_RUN=0
SKIP_BUILD=0

log() {
  echo "[INFO] $*"
}

err() {
  echo "[ERROR] $*" >&2
}

usage() {
  cat <<'EOF'
Usage: ./build_image.sh [options]

Builds the V-Office images and records each service tag in Feishu.

Options:
  --web-only             Build only swr.../v-office
  --storage-only         Build only swr.../v-office-storage
  --no-push              Build locally without docker push
  --no-feishu            Do not update Feishu after push
  --feishu-only          Do not build or push; only write selected service tags to Feishu
  --dry-run              Print the plan without building or writing Feishu
  --target TARGET        Build target tag prefix: amd or arm (default: detect current machine)
  --sheet SHEET          Override Feishu sheet title list; comma-separated values are accepted
  --tag TAG              Override the generated tag (used as-is, no suffix logic)
  --suffix SUFFIX        Append SUFFIX to the generated tag (e.g. v2 -> amd_YYYYMMDDv2);
                         default is to auto-append _2, _3, … when the tag is already taken
  -h, --help             Show this help

Environment:
  FEISHU_CONFIG_FILE          Defaults to ~/.feishu.json on the build host
  V_OFFICE_BUILD_TARGET         Optional default for --target
  FEISHU_SHEET_TITLE          Optional default for --sheet, comma-separated values accepted
  V_OFFICE_DS_VERSION           OnlyOffice DocumentServer version (default 9.3.1)
  V_OFFICE_ASSET_HASH           Versioned asset directory revision (default 1)
  NEXT_PUBLIC_BASE_PATH       Sub-path prefix baked into the web image
  NEXT_PUBLIC_WORD_ENGINE     Default editor kernel: collabora | onlyoffice
  NPM_REGISTRY                Optional npm registry for the web build
  PIP_INDEX_URL               Optional PyPI index for the storage image
  APT_MIRROR                  Optional Debian apt mirror for the storage image
                              (empty string = use deb.debian.org upstream)
  OFFICECLI_MIRROR            GitHub release 加速前缀 for officecli download
                              (default https://gh-proxy.com/; empty = direct)
EOF
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || {
    err "missing command: $1"
    exit 1
  }
}

configure_build_engine() {
  if docker buildx version >/dev/null 2>&1; then
    BUILD_ENGINE="buildx"
  else
    BUILD_ENGINE="docker"
  fi
}

docker_build_image() {
  if [[ "$BUILD_ENGINE" == "buildx" ]]; then
    docker buildx build --load --provenance=false --sbom=false "$@"
  else
    docker build "$@"
  fi
}

normalize_official_image_path() {
  local image="$1"
  local image_without_tag="${image%%:*}"

  if [[ "$image_without_tag" != */* ]]; then
    printf 'library/%s\n' "$image"
  else
    printf '%s\n' "$image"
  fi
}

pull_base_image() {
  local image="$1"
  local normalized_image mirror mirrored_image

  if docker pull "$image"; then
    return 0
  fi

  normalized_image="$(normalize_official_image_path "$image")"
  for mirror in docker.m.daocloud.io docker.1ms.run dockerproxy.com; do
    mirrored_image="${mirror}/${normalized_image}"
    log "Direct pull failed for ${image}; trying Docker registry mirror: ${mirrored_image}"
    if docker pull "$mirrored_image"; then
      docker tag "$mirrored_image" "$image"
      return 0
    fi
  done

  return 1
}

# Resolve one base image for this target: local cache first, then the SWR
# mirror org, then a locally cached upstream-tagged image, and as a last
# resort the upstream registry (with mirror fallback). Upstream pulls are
# tagged and pushed to SWR so later builds — and the other architecture's
# hosts — never pull them from Docker Hub again.
cache_base_image() {
  local upstream="$1"
  local swr_ref="${BASE_REGISTRY_PREFIX}/${2}"

  if docker image inspect "${swr_ref}" >/dev/null 2>&1; then
    log "Base image cached locally: ${swr_ref}"
    return 0
  fi

  if docker pull "${swr_ref}" >/dev/null 2>&1; then
    log "Base image pulled from SWR: ${swr_ref}"
    return 0
  fi
  log "SWR pull failed for ${swr_ref} (see docker error above); falling back to upstream"

  if docker image inspect "${upstream}" >/dev/null 2>&1; then
    log "Base image found locally under upstream tag; mirroring to SWR: ${swr_ref}"
  else
    log "Base image not on SWR yet; pulling upstream: ${upstream}"
    if ! pull_base_image "${upstream}"; then
      err "Failed to pull base image: ${upstream}"
      return 1
    fi
  fi

  docker tag "${upstream}" "${swr_ref}"
  if docker push "${swr_ref}"; then
    log "Base image mirrored to SWR: ${swr_ref}"
  else
    err "Warning: could not push base image to SWR (${swr_ref}); continuing with the local image"
  fi
}

ensure_base_images() {
  local base_spec upstream swr_name missing=0
  for base_spec in "$@"; do
    IFS='|' read -r upstream swr_name <<< "$base_spec"
    cache_base_image "$upstream" "$swr_name" || missing=1
  done
  [[ "$missing" == "0" ]]
}

column_letter() {
  python3 - "$1" <<'PY'
import sys
n = int(sys.argv[1])
s = ""
while n > 0:
    n, r = divmod(n - 1, 26)
    s = chr(ord("A") + r) + s
print(s)
PY
}

read_feishu_field() {
  local field="$1"
  python3 - "$FEISHU_CONFIG_FILE" "$field" <<'PY'
import json, sys
path, field = sys.argv[1], sys.argv[2]
with open(path, 'r', encoding='utf-8') as f:
    data = json.load(f)
val = data.get(field, "")
if not isinstance(val, str):
    val = str(val)
print(val)
PY
}

get_feishu_token() {
  local app_id="$1"
  local app_secret="$2"
  local resp

  resp=$(
    curl --fail -sS -X POST 'https://open.feishu.cn/open-apis/auth/v3/tenant_access_token/internal' \
      -H 'Content-Type: application/json' \
      -d "{\"app_id\":\"${app_id}\",\"app_secret\":\"${app_secret}\"}"
  ) || {
    err "get_feishu_token: curl failed"
    return 1
  }

  python3 - "$resp" <<'PY'
import json, sys
resp = sys.argv[1]
data = json.loads(resp)
if data.get("code") != 0:
    raise SystemExit(f"get_feishu_token failed: {data}")
print(data["tenant_access_token"])
PY
}

feishu_api_json() {
  local method="$1"
  local url="$2"
  local token="$3"
  local body="${4:-}"

  if [[ -n "$body" ]]; then
    curl --fail -sS -X "$method" "$url" \
      -H "Authorization: Bearer ${token}" \
      -H "Content-Type: application/json" \
      --data "$body"
  else
    curl --fail -sS -X "$method" "$url" \
      -H "Authorization: Bearer ${token}"
  fi
}

get_sheet_id_by_title() {
  local token="$1"
  local target_title="$2"
  local resp

  resp=$(
    feishu_api_json "GET" \
      "https://open.feishu.cn/open-apis/sheets/v3/spreadsheets/${FEISHU_SPREADSHEET_TOKEN}/sheets/query" \
      "$token"
  )

  python3 - "$target_title" "$resp" <<'PY'
import json, sys
target = sys.argv[1]
data = json.loads(sys.argv[2])
if data.get("code") != 0:
    raise SystemExit(f"query sheets failed: {data}")
for sheet in data.get("data", {}).get("sheets", []):
    if sheet.get("title") == target:
        print(sheet["sheet_id"])
        raise SystemExit(0)
raise SystemExit(f"sheet title not found: {target}")
PY
}

get_range_values() {
  local token="$1"
  local range="$2"

  feishu_api_json "GET" \
    "https://open.feishu.cn/open-apis/sheets/v2/spreadsheets/${FEISHU_SPREADSHEET_TOKEN}/values/${range}" \
    "$token"
}

write_cell() {
  local token="$1"
  local sheet_id="$2"
  local cell="$3"
  local value="$4"
  local resp

  resp=$(
    feishu_api_json "PUT" \
      "https://open.feishu.cn/open-apis/sheets/v2/spreadsheets/${FEISHU_SPREADSHEET_TOKEN}/values" \
      "$token" \
      "{\"valueRange\":{\"range\":\"${sheet_id}!${cell}:${cell}\",\"values\":[[\"${value}\"]]}}"
  )

  python3 - "$resp" <<'PY'
import json, sys
data = json.loads(sys.argv[1])
if data.get("code") != 0:
    raise SystemExit(f"write_cell failed: {data}")
PY
}

find_or_create_component_column() {
  local token="$1"
  local sheet_id="$2"
  local component_name="$3"
  local repo_uri="$4"
  local resp_file

  resp_file="$(mktemp)"
  get_range_values "$token" "${sheet_id}!A1:ZZ2" > "$resp_file"

  python3 - "$component_name" "$resp_file" <<'PY'
import json, sys
target = sys.argv[1]
with open(sys.argv[2], "r", encoding="utf-8") as f:
    data = json.load(f)
if data.get("code") != 0:
    raise SystemExit(f"read header failed: {data}")
values = data.get("data", {}).get("valueRange", {}).get("values", [])
row = values[0] if values else []
repo_row = values[1] if len(values) > 1 else []

def cell_text(v):
    if v is None:
        return ""
    if isinstance(v, str):
        return v.strip()
    if isinstance(v, dict):
        return str(v.get("text") or v.get("link") or "").strip()
    if isinstance(v, list):
        return "".join(cell_text(x) for x in v).strip()
    return str(v).strip()

max_len = max(len(row), len(repo_row))

# First search the whole inspected header range. This preserves existing
# service columns even if a previous manual/script mistake left them far to the
# right of the compact component block.
for i in range(2, max_len + 1):
    header = cell_text(row[i - 1]) if i <= len(row) else ""
    repo = cell_text(repo_row[i - 1]) if i <= len(repo_row) else ""
    if header == target:
        print(i)
        raise SystemExit(0)

# If the service does not exist yet, append it after the compact component block
# that starts at column B. Do not use distant stray columns when choosing the
# insertion position; otherwise one accidental far-right column would make every
# future component create a large blank gap again.
for i in range(2, max_len + 2):
    header = cell_text(row[i - 1]) if i <= len(row) else ""
    repo = cell_text(repo_row[i - 1]) if i <= len(repo_row) else ""
    if not header and not repo:
        print(i)
        raise SystemExit(0)
print(max_len + 1)
PY
  rm -f "$resp_file"
}

find_date_row() {
  local token="$1"
  local sheet_id="$2"
  local target_date="$3"
  local resp

  resp=$(get_range_values "$token" "${sheet_id}!A4:A2000")

  python3 - "$target_date" "$resp" <<'PY'
import json, sys
target = sys.argv[1]
data = json.loads(sys.argv[2])
if data.get("code") != 0:
    raise SystemExit(f"read date column failed: {data}")
values = data.get("data", {}).get("valueRange", {}).get("values", [])
for idx, row in enumerate(values, start=4):
    if row and str(row[0]).strip() == target:
        print(idx)
        raise SystemExit(0)
print("")
PY
}

prepend_date_row() {
  local token="$1"
  local sheet_id="$2"
  local today="$3"
  local resp

  resp=$(
    feishu_api_json "POST" \
      "https://open.feishu.cn/open-apis/sheets/v2/spreadsheets/${FEISHU_SPREADSHEET_TOKEN}/values_prepend" \
      "$token" \
      "{\"valueRange\":{\"range\":\"${sheet_id}!A4:A4\",\"values\":[[\"${today}\"]]}}"
  )

  python3 - "$resp" <<'PY'
import json, sys
data = json.loads(sys.argv[1])
if data.get("code") != 0:
    raise SystemExit(f"prepend_date_row failed: {data}")
PY
}

update_feishu_cell() {
  local token="$1"
  local sheet_id="$2"
  local sheet_title="$3"
  local component_name="$4"
  local repo_uri="$5"
  local row="$6"
  local tag="$7"
  local component_col_idx component_col

  component_col_idx="$(find_or_create_component_column "$token" "$sheet_id" "$component_name" "$repo_uri")"
  component_col="$(column_letter "$component_col_idx")"

  write_cell "$token" "$sheet_id" "${component_col}1" "$component_name"
  write_cell "$token" "$sheet_id" "${component_col}2" "$repo_uri"
  write_cell "$token" "$sheet_id" "${component_col}${row}" "$tag"

  log "Feishu updated: ${sheet_title}!${component_col}${row} = ${tag} (${component_name})"
}

update_feishu() {
  local tag="$1"
  local app_id app_secret token sheet_id date_row sheet_title

  if [[ ! -f "$FEISHU_CONFIG_FILE" ]]; then
    err "Feishu config not found: $FEISHU_CONFIG_FILE"
    exit 1
  fi

  app_id="$(read_feishu_field "feishu_app_id")"
  app_secret="$(read_feishu_field "feishu_app_secret")"
  if [[ -z "$app_id" || -z "$app_secret" ]]; then
    err "feishu_app_id or feishu_app_secret missing in $FEISHU_CONFIG_FILE"
    exit 1
  fi

  for sheet_title in "${TARGET_SHEET_TITLES[@]}"; do
    token="$(get_feishu_token "$app_id" "$app_secret")"
    sheet_id="$(get_sheet_id_by_title "$token" "$sheet_title")"
    log "Resolved sheet: ${sheet_title} -> ${sheet_id}"

    token="$(get_feishu_token "$app_id" "$app_secret")"
    date_row="$(find_date_row "$token" "$sheet_id" "$DATE")"
    if [[ -z "$date_row" ]]; then
      log "Date ${DATE} not found in ${sheet_title}, creating a new row at top of data area"
      token="$(get_feishu_token "$app_id" "$app_secret")"
      prepend_date_row "$token" "$sheet_id" "$DATE"
      date_row=4
    else
      log "Date ${DATE} already exists in ${sheet_title} at row ${date_row}"
    fi

    token="$(get_feishu_token "$app_id" "$app_secret")"
    [[ "$BUILD_WEB" == "1" ]] && update_feishu_cell "$token" "$sheet_id" "$sheet_title" "v-office" "$WEB_IMAGE" "$date_row" "$tag"
    token="$(get_feishu_token "$app_id" "$app_secret")"
    [[ "$BUILD_STORAGE" == "1" ]] && update_feishu_cell "$token" "$sheet_id" "$sheet_title" "v-office-storage" "$STORAGE_IMAGE" "$date_row" "$tag"
  done

  return 0
}

TAG_OVERRIDE=""
TAG_SUFFIX=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --web-only)
      BUILD_WEB=1
      BUILD_STORAGE=0
      shift
      ;;
    --storage-only)
      BUILD_WEB=0
      BUILD_STORAGE=1
      shift
      ;;
    --no-push)
      PUSH_IMAGES=0
      shift
      ;;
    --no-feishu)
      UPDATE_FEISHU=0
      shift
      ;;
    --feishu-only)
      SKIP_BUILD=1
      PUSH_IMAGES=0
      UPDATE_FEISHU=1
      shift
      ;;
    --dry-run)
      DRY_RUN=1
      PUSH_IMAGES=0
      UPDATE_FEISHU=0
      shift
      ;;
    --tag)
      TAG_OVERRIDE="$2"
      shift 2
      ;;
    --suffix)
      TAG_SUFFIX="$2"
      shift 2
      ;;
    --target)
      TARGET="$2"
      shift 2
      ;;
    --sheet)
      TARGET_SHEET_SPEC="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      err "Unknown option: $1"
      usage
      exit 1
      ;;
  esac
done

require_cmd python3

ARCH="$(uname -m)"
if [[ -z "$TARGET" ]]; then
  case "$ARCH" in
    x86_64)
      TARGET="amd"
      ;;
    aarch64|arm64)
      TARGET="arm"
      ;;
    *)
      err "Unable to infer build target from architecture: ${ARCH}; pass --target amd or --target arm"
      exit 1
      ;;
  esac
fi

case "$TARGET" in
  amd)
    PROFILE_TAG="amd"
    BASE_REGISTRY_PREFIX="swr.cn-southwest-2.myhuaweicloud.com/ictrek"
    TARGET_SHEET_SPEC="${TARGET_SHEET_SPEC:-AMD_with_cuda,AMD_with_mxn100}"
    ;;
  arm)
    PROFILE_TAG="arm"
    BASE_REGISTRY_PREFIX="swr.cn-southwest-2.myhuaweicloud.com/ictrek-arm"
    TARGET_SHEET_SPEC="${TARGET_SHEET_SPEC:-ARM_without_cuda,l4t,ARM_with_cuda,thor_spark,SOPHON_bm1688}"
    ;;
  *)
    err "Unsupported target: ${TARGET}; expected amd or arm"
    exit 1
    ;;
esac

WEB_IMAGE="${APP_REGISTRY_PREFIX}/v-office"
STORAGE_IMAGE="${APP_REGISTRY_PREFIX}/v-office-storage"

IFS=',' read -r -a TARGET_SHEET_TITLES <<< "$TARGET_SHEET_SPEC"
if [[ "${#TARGET_SHEET_TITLES[@]}" -eq 0 ]]; then
  err "No Feishu sheet titles configured"
  exit 1
fi

if [[ "$DRY_RUN" != "1" && "$SKIP_BUILD" != "1" ]]; then
  case "${TARGET}:${ARCH}" in
    amd:x86_64|arm:aarch64|arm:arm64)
      ;;
    *)
      err "Target ${TARGET} does not match native architecture ${ARCH}. Use a matching build host or extend this script with buildx."
      exit 1
      ;;
  esac
fi

DATE="$(date +%Y%m%d)"
BASE_TAG="${PROFILE_TAG}_${DATE}"

# 本次要构建的镜像：判断 tag 是否已被占用时逐个查
IMAGES_TO_BUILD=()
[[ "$BUILD_WEB" == "1" ]] && IMAGES_TO_BUILD+=("$WEB_IMAGE")
[[ "$BUILD_STORAGE" == "1" ]] && IMAGES_TO_BUILD+=("$STORAGE_IMAGE")

# tag 已被占用 = 本地有同名镜像，或远端仓库已存在该 tag。同日第二次构建若沿用
# 同一个 tag，会覆盖掉飞书发布表里已记录的那一版，所以这里自动让位。
tag_taken() {
  local tag="$1" image
  for image in "${IMAGES_TO_BUILD[@]}"; do
    if docker image inspect "${image}:${tag}" >/dev/null 2>&1; then
      return 0
    fi
    if command -v timeout >/dev/null 2>&1; then
      if timeout 20 docker manifest inspect "${image}:${tag}" >/dev/null 2>&1; then
        return 0
      fi
    elif docker manifest inspect "${image}:${tag}" >/dev/null 2>&1; then
      return 0
    fi
  done
  return 1
}

# 第一个没被占用的 tag：amd_20260922 -> amd_20260922_2 -> amd_20260922_3 …
next_free_tag() {
  local base="$1" candidate="$1" n=1
  while tag_taken "$candidate"; do
    n=$((n + 1))
    candidate="${base}_${n}"
  done
  printf '%s\n' "$candidate"
}

if [[ -n "$TAG_OVERRIDE" ]]; then
  # 显式 --tag：原样使用，不做加工
  TAG="$TAG_OVERRIDE"
elif [[ "$SKIP_BUILD" == "1" ]]; then
  # --feishu-only：只登记已有 tag，不推导序号
  TAG="$BASE_TAG"
elif [[ -n "$TAG_SUFFIX" ]]; then
  TAG="${BASE_TAG}${TAG_SUFFIX}"
else
  TAG="$(next_free_tag "$BASE_TAG")"
  if [[ "$TAG" != "$BASE_TAG" ]]; then
    log "Tag ${BASE_TAG} already exists; using ${TAG} for this build"
  fi
fi

log "TARGET=${TARGET}"
log "PROFILE_TAG=${PROFILE_TAG}"
log "TARGET_SHEETS=${TARGET_SHEET_TITLES[*]}"
log "TAG=${TAG}"
log "WEB_IMAGE=${WEB_IMAGE}:${TAG}"
log "STORAGE_IMAGE=${STORAGE_IMAGE}:${TAG}"
log "DS_VERSION=${DS_VERSION} HASH=${HASH}"
log "NEXT_PUBLIC_BASE_PATH=${NEXT_PUBLIC_BASE_PATH}"
log "NEXT_PUBLIC_WORD_ENGINE=${NEXT_PUBLIC_WORD_ENGINE}"

if [[ "$DRY_RUN" == "1" ]]; then
  exit 0
fi

if [[ "$SKIP_BUILD" != "1" ]]; then
  require_cmd docker
  configure_build_engine
  log "BUILD_ENGINE=${BUILD_ENGINE}"
fi
if [[ "$UPDATE_FEISHU" == "1" ]]; then
  require_cmd curl
fi

if [[ "$SKIP_BUILD" != "1" ]]; then
  WEB_BASE_IMAGES=(
    "onlyoffice/documentserver:${DS_VERSION}|onlyoffice-documentserver:${DS_VERSION}"
    "node:22-alpine|node:22-alpine"
    "caddy:2-alpine|caddy:2-alpine"
  )
  STORAGE_BASE_IMAGES=(
    "python:3.12-slim|python:3.12-slim"
    # Pi 本地 AI 后端用（PI_NODE_IMAGE）。漏了它SWR 上又没有，构建会以
    # "failed to resolve source metadata" 失败——清单必须跟着 Dockerfile 的 FROM 走。
    "node:22-slim|node:22-slim"
  )
  if [[ "$BUILD_WEB" == "1" ]]; then
    ensure_base_images "${WEB_BASE_IMAGES[@]}"
  fi
  if [[ "$BUILD_STORAGE" == "1" ]]; then
    ensure_base_images "${STORAGE_BASE_IMAGES[@]}"
  fi
fi

if [[ "$SKIP_BUILD" != "1" && "$BUILD_WEB" == "1" ]]; then
  docker_build_image \
    --build-arg "DS_VERSION=${DS_VERSION}" \
    --build-arg "HASH=${HASH}" \
    --build-arg "DS_IMAGE=${BASE_REGISTRY_PREFIX}/onlyoffice-documentserver:${DS_VERSION}" \
    --build-arg "NODE_IMAGE=${BASE_REGISTRY_PREFIX}/node:22-alpine" \
    --build-arg "CADDY_IMAGE=${BASE_REGISTRY_PREFIX}/caddy:2-alpine" \
    --build-arg "NEXT_PUBLIC_BASE_PATH=${NEXT_PUBLIC_BASE_PATH}" \
    --build-arg "NEXT_PUBLIC_WORD_ENGINE=${NEXT_PUBLIC_WORD_ENGINE}" \
    --build-arg "NPM_REGISTRY=${NPM_REGISTRY:-https://registry.npmmirror.com}" \
    -t "${WEB_IMAGE}:${TAG}" \
    .
fi

# 技能随镜像走（VOS 是 pull 模式，宿主机没有技能仓库可挂）：把技能同步进
# server/skills/ 再打进镜像。
#
# 来源顺序：显式指定的 PATENT_SKILLS_DIR → 隔壁的技能仓库（开发时改技能用那份）
# → **仓库内的固定副本 vendor/patent-skills**。
#
# 为什么必须有最后这一档：以前找不到隔壁目录就**静默跳过**，结果产出一个
# md↔docx 转换全坏、编辑器根本打不开的镜像（用户只看到「生成 docx 失败」）。
# 换台机器 pull 下来构建就会踩到——固定副本让「pull 完就能构建」成立。
if [[ -z "${PATENT_SKILLS_DIR:-}" ]]; then
  if [[ -d "../patent-disclosure-skill/skills" ]]; then
    PATENT_SKILLS_DIR="../patent-disclosure-skill/skills"
  else
    PATENT_SKILLS_DIR="vendor/patent-skills"
  fi
fi
if [[ "$SKIP_BUILD" != "1" && "$BUILD_STORAGE" == "1" ]]; then
  if [[ -d "$PATENT_SKILLS_DIR" ]]; then
    log "Sync patent skills: ${PATENT_SKILLS_DIR} -> server/skills"
    mkdir -p server/skills
    find server/skills -mindepth 1 -maxdepth 1 ! -name README.md -exec rm -rf {} +
    cp -r "$PATENT_SKILLS_DIR"/. server/skills/
    # 仓库自带技能（如 software-copyright）再覆盖一层：隔壁技能仓库里没有它们，
    # 只按 PATENT_SKILLS_DIR 拷会让「本仓库新增的技能」在开发机上静默丢失。
    if [[ -d vendor/patent-skills ]]; then
      # 排除 README.md：server/skills/README.md 讲的是「技能怎么进镜像」，
      # vendor 那份讲的是「固定副本本身」。直接 cp 会把它覆盖掉，于是每次构建
      # 都让工作区变脏，且内容变错（这份说明就丢了）。
      tar -C vendor/patent-skills --exclude=README.md -cf - . | tar -C server/skills -xf -
    fi
  else
    # 走到这里 = 显式指定的目录不存在（仓库内兜底副本由上面的逻辑保证存在）。
    # **必须停下**：继续构建会产出一个 md↔docx 全坏、编辑器打不开的镜像，
    # 而且要等用户点开文档才发现——比构建期失败贵得多。
    log "ERROR: skills not found at ${PATENT_SKILLS_DIR}"
    log "       storage 镜像不能没有技能（md↔docx 转换会全坏）。"
    log "       修法：git pull 带上 vendor/patent-skills，或 PATENT_SKILLS_DIR 指向技能目录。"
    exit 1
  fi

  docker_build_image \
    --build-arg "BASE_IMAGE=${BASE_REGISTRY_PREFIX}/python:3.12-slim" \
    --build-arg "PIP_INDEX_URL=${PIP_INDEX_URL:-https://pypi.tuna.tsinghua.edu.cn/simple}" \
    --build-arg "APT_MIRROR=${APT_MIRROR:-https://mirrors.tuna.tsinghua.edu.cn}" \
    --build-arg "PI_NODE_IMAGE=${BASE_REGISTRY_PREFIX}/node:22-slim" \
    --build-arg "NPM_REGISTRY=${NPM_REGISTRY:-https://registry.npmmirror.com}" \
    --build-arg "PLAYWRIGHT_DOWNLOAD_HOST=${PLAYWRIGHT_DOWNLOAD_HOST:-https://cdn.npmmirror.com/binaries/playwright}" \
    --build-arg "OFFICECLI_MIRROR=${OFFICECLI_MIRROR:-https://gh-proxy.com/}" \
    --build-arg "PI_VERSION=${PI_VERSION:-1.1.0}" \
    -f server/Dockerfile \
    -t "${STORAGE_IMAGE}:${TAG}" \
    ./server
fi

if [[ "$PUSH_IMAGES" == "1" ]]; then
  [[ "$BUILD_WEB" == "1" ]] && docker push "${WEB_IMAGE}:${TAG}"
  [[ "$BUILD_STORAGE" == "1" ]] && docker push "${STORAGE_IMAGE}:${TAG}"
fi

if [[ "$UPDATE_FEISHU" == "1" ]]; then
  update_feishu "$TAG"
fi

log "Done."
