#!/usr/bin/env bash
#
# Deploy this app to its production folder (DEPLOY_DIR in site_config.hazel),
# or with --dev to your OnDemand dev sandbox (DEV_DEPLOY_DIR).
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
# A dev deploy (--dev) is for testing before a release: it copies the
# working tree instead of HEAD (tracked files with their uncommitted edits,
# plus untracked files that aren't gitignored), and skips the committed and
# pushed checks. Everything else (left-out files, rsync --delete, .deployed
# guard) is the same.
#
# Usage: bin/deploy.sh [--dev] [-n|--dry-run] [-f|--force] [--init]
#   --dev           deploy the working tree to DEV_DEPLOY_DIR
#   -n, --dry-run   show what would change, change nothing
#   -f, --force     deploy even if the working tree has uncommitted changes
#                   or HEAD is not pushed (HEAD is still what gets deployed)
#   --init          allow a first deploy into a non-empty folder

set -euo pipefail

dry_run=0 force=0 init=0 dev=0
for arg in "$@"; do
  case "${arg}" in
    --dev)        dev=1 ;;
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

if (( dev )); then
  dir_var=DEV_DEPLOY_DIR target=dev
else
  dir_var=DEPLOY_DIR target=production
fi
deploy_dir="${!dir_var:-}"
[[ -n "${deploy_dir}" ]] || die "${dir_var} is not set in ${config}"
[[ "${deploy_dir}" == /* ]] || die "${dir_var} must be an absolute path: ${deploy_dir}"
deploy_dir="${deploy_dir%/}"
# At least 3 levels deep (e.g. not /, /home/me or /usr/local); the .deployed
# check below protects broader shared folders such as an apps root.
slashes="${deploy_dir//[^\/]/}"
(( ${#slashes} >= 3 )) || die "${dir_var} looks too broad to sync into: ${deploy_dir}"
[[ "$(realpath -m "${deploy_dir}")" != "${app_root}" ]] \
  || die "${dir_var} is this working copy: ${deploy_dir}"
if (( dev )) && [[ -n "${DEPLOY_DIR:-}" ]]; then
  [[ "$(realpath -m "${deploy_dir}")" != "$(realpath -m "${DEPLOY_DIR}")" ]] \
    || die "DEV_DEPLOY_DIR is the same folder as DEPLOY_DIR: ${deploy_dir}"
fi

cd "${app_root}"
git rev-parse --git-dir > /dev/null 2>&1 || die "${app_root} is not a git repository"

commit="$(git rev-parse --short HEAD)"
branch="$(git rev-parse --abbrev-ref HEAD)"
dirty=no
[[ -z "$(git status --porcelain)" ]] || dirty=yes

# Refuse to deploy to production something that isn't committed and pushed,
# unless --force (a dev deploy skips this: testing edits is its point)
problems=()
if (( ! dev )); then
[[ -z "$(git status --porcelain --untracked-files=no)" ]] \
  || problems+=("uncommitted changes (they will NOT be deployed)")
upstream="$(git rev-parse --abbrev-ref --symbolic-full-name '@{u}' 2>/dev/null || true)"
if [[ -z "${upstream}" ]]; then
  problems+=("branch '${branch}' has no upstream")
elif [[ -n "$(git rev-list "${upstream}..HEAD")" ]]; then
  problems+=("HEAD (${commit}) is not pushed to ${upstream}")
fi
fi
if (( ${#problems[@]} > 0 )); then
  printf 'WARNING: %s\n' "${problems[@]}" >&2
  (( force || dry_run )) || die "commit and push first, or rerun with --force"
fi

# Guard against syncing (with --delete) over a folder that isn't ours
if [[ -d "${deploy_dir}" && -n "$(ls -A "${deploy_dir}")" && ! -f "${deploy_dir}/.deployed" ]]; then
  (( init )) || die "${deploy_dir} is not empty and has no .deployed file; rerun with --init if it really is this app's folder"
fi

# Stage HEAD (or for --dev the working tree) plus the site config, without
# build-time files
stage="$(mktemp -d)"
trap 'rm -rf "${stage}"' EXIT
if (( dev )); then
  # Tracked and untracked-but-not-ignored files, as they are on disk
  # (files deleted but not yet committed are skipped)
  git ls-files -z --cached --others --exclude-standard \
    | while IFS= read -r -d '' f; do [[ -e "${f}" ]] && printf '%s\0' "${f}"; done \
    | tar --null -T - -c | tar -x -C "${stage}"
  # Give tracked files the mode git records (755 or 644), as git archive
  # does, rather than whatever this filesystem kept: OnDemand needs
  # template/script.sh.erb executable
  git ls-files -s -z | while IFS= read -r -d '' entry; do
    mode="${entry%% *}" f="${entry#*$'\t'}"
    [[ -f "${stage}/${f}" ]] || continue
    case "${mode}" in
      100755) chmod 755 "${stage}/${f}" ;;
      100644) chmod 644 "${stage}/${f}" ;;
    esac
  done
else
  git archive HEAD | tar -x -C "${stage}"
fi
rm -rf "${stage}/bin" "${stage}/container" "${stage}/.gitignore"
cp "${config}" "${stage}/site_config.hazel"
printf 'target=%s\ncontent=%s\ncommit=%s\nbranch=%s\ndate=%s\nuser=%s\nsource=%s\n' \
  "${target}" \
  "$( (( dev )) && echo "working tree (uncommitted changes: ${dirty})" || echo HEAD)" \
  "$(git rev-parse HEAD)" "${branch}" \
  "$(date --iso-8601=seconds)" "${USER:-$(id -un)}" "${app_root}" > "${stage}/.deployed"

# -p with this --chmod keeps execute bits (script.sh.erb must stay
# executable) but makes everything readable and only user-writable
rsync_opts=(-rltp --delete --itemize-changes
  --chmod=Du=rwx,Dgo=rx,Fu+rw,Fgo+r,Fgo-w
  --exclude=.deployed)   # synced last, so it only appears after a full deploy
(( dry_run )) && rsync_opts+=(--dry-run)

what="${commit} (${branch})"
(( dev )) && what="working tree at ${commit} (${branch}$( [[ ${dirty} == yes ]] && echo ', with uncommitted changes'))"
echo "Deploying ${what} to ${target} folder ${deploy_dir}$( (( dry_run )) && echo ' [dry run]')"
(( dry_run )) || mkdir -p "${deploy_dir}"
rsync "${rsync_opts[@]}" "${stage}/" "${deploy_dir}/"

if (( dry_run )); then
  echo "Dry run: nothing changed."
else
  rsync -t --chmod=Fu=rw,Fgo=r "${stage}/.deployed" "${deploy_dir}/.deployed"
  echo "Done. Deployed ${what} to ${deploy_dir}."
fi
