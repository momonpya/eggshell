#!/bin/sh

set -eu

repository="momonpya/eggshell"
release_base="${EGGSHELL_RELEASE_URL:-https://github.com/${repository}/releases/latest/download}"
host="${EGGSHELL_HOST:-}"
project=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --host)
      shift
      [ "$#" -gt 0 ] || { echo "eggshell: --host requires an argument" >&2; exit 1; }
      host="$1"
      ;;
    --project)
      shift
      [ "$#" -gt 0 ] || { echo "eggshell: --project requires a directory" >&2; exit 1; }
      project="$1"
      ;;
    --codex) host="codex" ;;
    *) echo "eggshell: unknown installer option: $1" >&2; exit 1 ;;
  esac
  shift
done

if [ -n "${host}" ]; then
  case "${host}" in
    codex|claude|gemini|cursor|opencode|pi|agy|antigravity) ;;
    *) echo "eggshell: unsupported host '${host}' (expected codex, claude, gemini, cursor, opencode, pi, or agy)" >&2; exit 1 ;;
  esac
  if [ "${host}" != "codex" ] && [ -z "${project}" ]; then
    echo "eggshell: --host ${host} requires --project PATH so global configs under \$HOME are never modified accidentally" >&2
    exit 1
  fi
fi

if [ -n "${EGGSHELL_PREFIX:-}" ]; then
  eggshell_prefix="${EGGSHELL_PREFIX}"
else
  : "${HOME:?EGGSHELL_PREFIX or HOME is required}"
  eggshell_prefix="${HOME}/.local"
fi
case "${eggshell_prefix}" in
  /*) ;;
  *) echo "eggshell: EGGSHELL_PREFIX must be an absolute path" >&2; exit 1 ;;
esac
install_dir="${eggshell_prefix}/libexec"
target="${install_dir}/eggshell"
owner_file="${install_dir}/eggshell.owner"
# Stable installation identity, retained across repository transfers.
owner_identity="o8vm/eggshell"
staged=""

case "$(uname -s)" in
  Darwin) platform="macos" ;;
  Linux) platform="linux" ;;
  *) echo "eggshell: unsupported operating system: $(uname -s)" >&2; exit 1 ;;
esac

case "$(uname -m)" in
  arm64|aarch64) architecture="aarch64" ;;
  x86_64|amd64) architecture="x86_64" ;;
  *) echo "eggshell: unsupported architecture: $(uname -m)" >&2; exit 1 ;;
esac

asset="eggshell-${platform}-${architecture}.tar.gz"
temporary="$(mktemp -d "${TMPDIR:-/tmp}/eggshell.XXXXXX")"
archive="${temporary}/${asset}"
checksum="${archive}.sha256"

cleanup() {
  rm -f "${temporary}/eggshell" "${archive}" "${checksum}"
  if [ -n "${staged}" ]; then rm -f "${staged}"; fi
  rmdir "${temporary}" 2>/dev/null || true
}
trap cleanup EXIT HUP INT TERM

curl --proto '=https' --tlsv1.2 --fail --silent --show-error --location \
  "${release_base}/${asset}" --output "${archive}"
curl --proto '=https' --tlsv1.2 --fail --silent --show-error --location \
  "${release_base}/${asset}.sha256" --output "${checksum}"

expected="$(tr -d '[:space:]' < "${checksum}")"
if command -v shasum >/dev/null 2>&1; then
  actual="$(shasum -a 256 "${archive}" | awk '{print $1}')"
elif command -v sha256sum >/dev/null 2>&1; then
  actual="$(sha256sum "${archive}" | awk '{print $1}')"
else
  echo "eggshell: shasum or sha256sum is required" >&2
  exit 1
fi

if [ "${actual}" != "${expected}" ]; then
  echo "eggshell: release checksum mismatch" >&2
  exit 1
fi

tar -xzf "${archive}" -C "${temporary}" eggshell
mkdir -p "${install_dir}"
if [ -e "${target}" ] || [ -e "${owner_file}" ]; then
  if [ ! -f "${target}" ] || [ ! -f "${owner_file}" ] || \
      [ "$(cat "${owner_file}")" != "${owner_identity}" ]; then
    echo "eggshell: refusing to replace unowned ${target}" >&2
    exit 1
  fi
fi
staged="${target}.next.$$"
install -m 755 "${temporary}/eggshell" "${staged}"
mv -f "${staged}" "${target}"
staged=""
printf '%s\n' "${owner_identity}" > "${owner_file}"
chmod 600 "${owner_file}"

if [ "${host}" = "codex" ]; then
  EGGSHELL_PREFIX="${eggshell_prefix}" "${target}" install codex
elif [ -n "${host}" ]; then
  EGGSHELL_PREFIX="${eggshell_prefix}" "${target}" install runtime
  EGGSHELL_PREFIX="${eggshell_prefix}" "${target}" install "${host}" --project "${project}"
else
  EGGSHELL_PREFIX="${eggshell_prefix}" "${target}" install runtime
  echo "Next: run 'egg init' and 'egg install <codex|claude|opencode|pi|agy|gemini|cursor>' in your project."
fi

case ":${PATH}:" in
  *:"${eggshell_prefix}/bin":*) ;;
  *) echo "Add ${eggshell_prefix}/bin to PATH to use egg." ;;
esac
