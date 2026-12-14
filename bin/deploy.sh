#!/usr/bin/env bash
#
# Deploy this app to its production folder (DEPLOY_DIR in site_config.hazel).
#
# Deploys the committed HEAD (via git archive), not the working tree, so
# production always matches a commit. site_config.hazel is gitignored and
# is copied in from the working tree. Build-time files (bin/, container/,
# .gitignore)
# are left out. The production folder is synced with rsync --delete, so
# files removed from the repo are removed there too.
#
# A .deployed file in DEPLOY_DIR records the commit, date and user. To
# avoid wiping the wrong folder, the script refuses a non-empty DEPLOY_DIR
# without one (use --init for a first deploy into an existing folder).
#
# Usage: bin/deploy.sh [-n|--dry-run] [-f|--force] [--init]
#   -n, --dry-run   show what would change, change nothing
#   -f, --force     deploy even if the working tree has uncommitted changes
#                   or HEAD is not pushed (HEAD is still what gets deployed)
#   --init          allow a first deploy into a non-empty folder

set -euo pipefail

dry_run=0 force=0 init=0
for arg in "$@"; do
  case "${arg}" in
    -n|--dry-run) dry_run=1 ;;
    -f|--force)   force=1 ;;
    --init)       init=1 ;;
    -h|--help)    sed -n '2,/^$/s/^# \{0,1\}//p' "$0"; exit 0 ;;
    *) echo "ERROR: unknown option '${arg}' (see --help)" >&2; exit 2 ;;
  esac
done

app_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
config="${app_root}/site_config.hazel"
die() { echo "ERROR: $*" >&2; exit 1; }

[[ -r "${config}" ]] || die "${config} not found (copy site_config.template)"
# shellcheck disable=SC1090
source "${config}"

deploy_dir="${DEPLOY_DIR:-}"
[[ -n "${deploy_dir}" ]] || die "DEPLOY_DIR is not set in ${config}"
[[ "${deploy_dir}" == /* ]] || die "DEPLOY_DIR must be an absolute path: ${deploy_dir}"
deploy_dir="${deploy_dir%/}"
# At least 3 levels deep (e.g. not /, /home/me or /usr/local); the .deployed
# check below protects broader shared folders such as an apps root.
slashes="${deploy_dir//[^\/]/}"
(( ${#slashes} >= 3 )) || die "DEPLOY_DIR looks too broad to sync into: ${deploy_dir}"
[[ "$(realpath -m "${deploy_dir}")" != "${app_root}" ]] \
  || die "DEPLOY_DIR is this working copy: ${deploy_dir}"

cd "${app_root}"
git rev-parse --git-dir > /dev/null 2>&1 || die "${app_root} is not a git repository"

# Refuse to deploy something that isn't committed and pushed, unless --force
commit="$(git rev-parse --short HEAD)"
branch="$(git rev-parse --abbrev-ref HEAD)"
problems=()
[[ -z "$(git status --porcelain --untracked-files=no)" ]] \
  || problems+=("uncommitted changes (they will NOT be deployed)")
upstream="$(git rev-parse --abbrev-ref --symbolic-full-name '@{u}' 2>/dev/null || true)"
if [[ -z "${upstream}" ]]; then
  problems+=("branch '${branch}' has no upstream")
elif [[ -n "$(git rev-list "${upstream}..HEAD")" ]]; then
  problems+=("HEAD (${commit}) is not pushed to ${upstream}")
fi
if (( ${#problems[@]} > 0 )); then
  printf 'WARNING: %s\n' "${problems[@]}" >&2
  (( force || dry_run )) || die "commit and push first, or rerun with --force"
fi

# Guard against syncing (with --delete) over a folder that isn't ours
if [[ -d "${deploy_dir}" && -n "$(ls -A "${deploy_dir}")" && ! -f "${deploy_dir}/.deployed" ]]; then
  (( init )) || die "${deploy_dir} is not empty and has no .deployed file; rerun with --init if it really is this app's folder"
fi

# Stage HEAD plus the site config, without build-time files
stage="$(mktemp -d)"
trap 'rm -rf "${stage}"' EXIT
git archive HEAD | tar -x -C "${stage}"
rm -rf "${stage}/bin" "${stage}/container" "${stage}/.gitignore"
cp "${config}" "${stage}/site_config.hazel"
printf 'commit=%s\nbranch=%s\ndate=%s\nuser=%s\nsource=%s\n' \
  "$(git rev-parse HEAD)" "${branch}" "$(date --iso-8601=seconds)" \
  "${USER:-$(id -un)}" "${app_root}" > "${stage}/.deployed"

rsync_opts=(-rlt --delete --itemize-changes
  --chmod=Du=rwx,Dgo=rx,Fu=rw,Fgo=r
  --exclude=.deployed)   # synced last, so it only appears after a full deploy
(( dry_run )) && rsync_opts+=(--dry-run)

echo "Deploying ${commit} (${branch}) to ${deploy_dir}$( (( dry_run )) && echo ' [dry run]')"
(( dry_run )) || mkdir -p "${deploy_dir}"
rsync "${rsync_opts[@]}" "${stage}/" "${deploy_dir}/"

if (( dry_run )); then
  echo "Dry run: nothing changed."
else
  rsync -t --chmod=Fu=rw,Fgo=r "${stage}/.deployed" "${deploy_dir}/.deployed"
  echo "Done. Deployed ${commit} to ${deploy_dir}."
fi
