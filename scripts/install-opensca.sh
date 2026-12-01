#!/usr/bin/env bash
# Download one OpenSCA-cli release asset and print the binary path on stdout.
# Checksum sidecars published next to the asset (.sha256, or .md5 on older
# releases) are verified. Logs go to stderr so the caller can capture the path.

set -euo pipefail

REPO="XmirrorSecurity/OpenSCA-cli"
WORK_DIR=""
OS_NAME=""
ARCH_NAME=""
VERSION=""

log() {
  printf '%s\n' "$*" >&2
}

cleanup() {
  if [[ -n "${WORK_DIR}" && -d "${WORK_DIR}" ]]; then
    rm -rf "${WORK_DIR}"
  fi
}
trap cleanup EXIT

http_get() {
  local url="$1"
  local dest="$2"
  local err status
  err="$(mktemp)"
  set +e
  curl --proto '=https' --tlsv1.2 --silent --show-error --location --fail \
    --retry 3 --retry-delay 2 --output "${dest}" "${url}" 2>"${err}"
  status=$?
  set -e
  if [[ "${status}" -eq 0 ]]; then
    rm -f "${err}"
    return 0
  fi
  if [[ "${status}" -eq 22 ]]; then
    rm -f "${err}" "${dest}"
    return 22
  fi
  log "Failed to download ${url}"
  if [[ -s "${err}" ]]; then
    cat "${err}" >&2
  fi
  rm -f "${err}" "${dest}"
  exit 1
}

normalize_version() {
  local raw="$1"
  raw="${raw//[[:space:]]/}"
  if [[ -z "${raw}" ]]; then
    log "OpenSCA version is empty. Set the version input to a tag such as v3.0.12, or to latest."
    exit 1
  fi
  if [[ "${raw}" == "latest" ]]; then
    resolve_latest
    return 0
  fi
  if [[ ! "${raw}" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+([.+-][0-9A-Za-z.+-]*)?$ ]]; then
    log "Unsupported OpenSCA version '${raw}'. Use a release tag such as v3.0.12, or latest."
    exit 1
  fi
  if [[ "${raw}" != v* ]]; then
    raw="v${raw}"
  fi
  VERSION="${raw}"
}

resolve_latest() {
  local body tag err status
  local -a curl_args
  err="$(mktemp)"
  curl_args=(
    --proto '=https' --tlsv1.2 --silent --show-error --location --fail
    --retry 3 --retry-delay 2
    -H "Accept: application/vnd.github+json"
    -H "X-GitHub-Api-Version: 2022-11-28"
  )
  if [[ -n "${GITHUB_TOKEN:-}" ]]; then
    curl_args+=(-H "Authorization: Bearer ${GITHUB_TOKEN}")
  fi
  set +e
  body="$(curl "${curl_args[@]}" "https://api.github.com/repos/${REPO}/releases/latest" 2>"${err}")"
  status=$?
  set -e
  if [[ "${status}" -ne 0 ]]; then
    log "Failed to resolve the latest OpenSCA-cli release."
    if [[ -s "${err}" ]]; then
      cat "${err}" >&2
    fi
    rm -f "${err}"
    exit 1
  fi
  rm -f "${err}"
  tag="$(printf '%s\n' "${body}" | sed -n 's/^[[:space:]]*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')"
  # Keep the first match when the payload contains more than one line.
  tag="${tag%%$'\n'*}"
  if [[ ! "${tag}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+([.+-][0-9A-Za-z.+-]*)?$ ]]; then
    log "The latest OpenSCA-cli release tag '${tag}' is not a recognized version."
    exit 1
  fi
  VERSION="${tag}"
  log "Resolved latest OpenSCA-cli release: ${VERSION}"
}

detect_platform() {
  local os_raw arch_raw
  if [[ -n "${RUNNER_OS:-}" && -n "${RUNNER_ARCH:-}" ]]; then
    os_raw="${RUNNER_OS}"
    arch_raw="${RUNNER_ARCH}"
  else
    os_raw="$(uname -s)"
    arch_raw="$(uname -m)"
  fi

  case "${os_raw}" in
    Linux | linux)
      OS_NAME="linux"
      ;;
    macOS | Darwin | darwin)
      OS_NAME="darwin"
      ;;
    Windows | windows | MINGW* | MSYS* | CYGWIN*)
      OS_NAME="windows"
      ;;
    *)
      log "Unsupported operating system: ${os_raw}"
      exit 1
      ;;
  esac

  case "${arch_raw}" in
    X64 | x86_64 | amd64)
      ARCH_NAME="amd64"
      ;;
    ARM64 | aarch64 | arm64)
      ARCH_NAME="arm64"
      ;;
    X86 | i386 | i686)
      ARCH_NAME="386"
      ;;
    *)
      log "Unsupported architecture: ${arch_raw}"
      exit 1
      ;;
  esac
}

file_digest() {
  local algo="$1"
  local file="$2"
  case "${algo}" in
    sha256)
      if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "${file}" | awk '{print $1}'
      elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "${file}" | awk '{print $1}'
      else
        log "Cannot verify SHA-256: neither sha256sum nor shasum is installed."
        exit 1
      fi
      ;;
    md5)
      if command -v md5sum >/dev/null 2>&1; then
        md5sum "${file}" | awk '{print $1}'
      elif command -v md5 >/dev/null 2>&1; then
        md5 -q "${file}"
      else
        log "Cannot verify MD5: neither md5sum nor md5 is installed."
        exit 1
      fi
      ;;
    *)
      log "Unsupported checksum algorithm: ${algo}"
      exit 1
      ;;
  esac
}

published_digest() {
  local algo="$1"
  local file="$2"
  local raw expected length
  raw="$(tr -d '\r' <"${file}" | awk 'NF { print $1; exit }')"
  expected="$(printf '%s' "${raw}" | tr '[:upper:]' '[:lower:]')"
  case "${algo}" in
    sha256) length=64 ;;
    md5) length=32 ;;
    *)
      log "Unsupported checksum algorithm: ${algo}"
      exit 1
      ;;
  esac
  if [[ ! "${expected}" =~ ^[0-9a-f]+$ || "${#expected}" -ne "${length}" ]]; then
    log "Checksum file for ${algo} is not a ${length}-character hex digest."
    exit 1
  fi
  printf '%s\n' "${expected}"
}

verify_checksum() {
  local archive="$1"
  local url="$2"
  local sum_file algo expected actual
  sum_file="${WORK_DIR}/checksum"
  algo=""
  if http_get "${url}.sha256" "${sum_file}"; then
    algo="sha256"
  elif http_get "${url}.md5" "${sum_file}"; then
    algo="md5"
  else
    log "No checksum file published for ${url}. Continuing without verification."
    return 0
  fi
  expected="$(published_digest "${algo}" "${sum_file}")" || exit 1
  actual="$(file_digest "${algo}" "${archive}" | tr '[:upper:]' '[:lower:]')" || exit 1
  if [[ "${actual}" != "${expected}" ]]; then
    log "Checksum mismatch for ${archive}."
    log "expected ${algo}: ${expected}"
    log "actual ${algo}:   ${actual}"
    exit 1
  fi
  log "Verified ${algo} checksum."
}

extract_archive() {
  local archive="$1"
  local dest="$2"
  case "${archive}" in
    *.zip)
      if command -v unzip >/dev/null 2>&1; then
        unzip -qo "${archive}" -d "${dest}"
      elif command -v python3 >/dev/null 2>&1; then
        python3 -c 'import sys, zipfile; zipfile.ZipFile(sys.argv[1]).extractall(sys.argv[2])' "${archive}" "${dest}"
      else
        log "Extracting a Windows archive requires unzip or python3."
        exit 1
      fi
      ;;
    *.tar.gz)
      tar -xzf "${archive}" -C "${dest}"
      ;;
    *)
      log "Unknown archive type: ${archive}"
      exit 1
      ;;
  esac
}

locate_binary() {
  local dest="$1"
  local name="$2"
  local candidate found
  if [[ -f "${dest}/${name}" ]]; then
    printf '%s\n' "${dest}/${name}"
    return 0
  fi
  found=""
  while IFS= read -r candidate; do
    found="${candidate}"
    break
  done < <(find "${dest}" -type f -name "${name}")
  if [[ -z "${found}" ]]; then
    log "Archive did not contain ${name}."
    exit 1
  fi
  printf '%s\n' "${found}"
}

install_cli() {
  local ext asset url archive dest bin_name bin
  if [[ "${OS_NAME}" == "windows" ]]; then
    ext="zip"
    bin_name="opensca-cli.exe"
  else
    ext="tar.gz"
    bin_name="opensca-cli"
  fi
  asset="opensca-cli-${VERSION}-${OS_NAME}-${ARCH_NAME}.${ext}"
  url="https://github.com/${REPO}/releases/download/${VERSION}/${asset}"
  archive="${WORK_DIR}/${asset}"

  log "Downloading OpenSCA-cli ${VERSION} for ${OS_NAME}/${ARCH_NAME}"
  log "Asset: ${url}"
  if ! http_get "${url}" "${archive}"; then
    log "OpenSCA-cli ${VERSION} has no asset named ${asset}."
    exit 1
  fi
  verify_checksum "${archive}" "${url}"

  if [[ -n "${RUNNER_TEMP:-}" ]]; then
    dest="${RUNNER_TEMP}/opensca-cli"
  else
    dest="$(mktemp -d)"
  fi
  if [[ -z "${dest}" || "${dest}" == "/" ]]; then
    log "Refusing to install into '${dest}'."
    exit 1
  fi
  rm -rf "${dest}"
  mkdir -p "${dest}"
  extract_archive "${archive}" "${dest}"
  bin="$(locate_binary "${dest}" "${bin_name}")" || exit 1
  if [[ "${OS_NAME}" != "windows" ]]; then
    chmod +x "${bin}"
  fi
  printf '%s\n' "${bin}"
}

main() {
  WORK_DIR="$(mktemp -d)"
  normalize_version "${OPENSCA_VERSION:-}"
  detect_platform
  install_cli
}

main "$@"
