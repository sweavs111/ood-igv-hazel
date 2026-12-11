#!/bin/bash
#SBATCH --job-name=pre_load_genomes
#SBATCH --partition=xfer
#SBATCH --qos=xfer
#SBATCH --cpus-per-task=4
#SBATCH --mem=16G
#SBATCH --time=08:00:00
#SBATCH --output=pre_load_genomes.%j.out

# Download the genomes listed in GENOME_MANIFEST (see site_config.hazel) into
# SPONSORED_GENOMES_DIR, compress and index them for IGV, write an IGV .json
# genome for each, and add them to SPONSORED_GENOMES_LIST so they show up in
# the app's Genome dropdown and IGV's Genomes > Load Genome from Server.
#
# Runs on the xfer partition, the only one with internet access:
#   sbatch bin/pre_load_genomes.sh            (from any directory)
#
# Genomes that already have a .json are skipped, so rerunning after a
# failure picks up where it stopped. FORCE=1 rebuilds all of them:
#   sbatch --export=ALL,FORCE=1 bin/pre_load_genomes.sh

set -euo pipefail

# Under sbatch, $0 is Slurm's copy of this script, so get the submitted
# path from Slurm (it's relative to the submit directory).
if [[ "$0" == */slurm_script ]]; then
  script_path=$(scontrol show job "$SLURM_JOB_ID" | grep -oP '(?<=Command=)\S+')
  script_path=$(cd "$SLURM_SUBMIT_DIR" && realpath "$script_path")
else
  script_path=$(realpath "${BASH_SOURCE[0]}")
fi
APP_ROOT=$(dirname "$(dirname "$script_path")")   # bin/.. = app root
SITE_CONFIG="${SITE_CONFIG:-$APP_ROOT/site_config.hazel}"
source "$SITE_CONFIG"
[[ "$GENOME_MANIFEST" == /* ]] || GENOME_MANIFEST="$APP_ROOT/$GENOME_MANIFEST"
FORCE="${FORCE:-0}"
THREADS="${SLURM_CPUS_PER_TASK:-2}"

# Every Hazel user's IGV session reads these files
umask 022

# ---------------------------------------------------------------- checks

[[ -r "$GENOME_MANIFEST" ]] || { echo "ERROR: no manifest at $GENOME_MANIFEST" >&2; exit 1; }
[[ -r "$HTSLIB_IMAGE" ]] || { echo "ERROR: no htslib image at $HTSLIB_IMAGE" >&2; exit 1; }
[[ -d "$SPONSORED_GENOMES_DIR" && -w "$SPONSORED_GENOMES_DIR" ]] \
  || { echo "ERROR: can't write to $SPONSORED_GENOMES_DIR" >&2; exit 1; }

set +u   # module scripts use unset variables
module load apptainer
set -u

# bgzip, tabix and samtools from the BRC samtools image
htslib() {
  apptainer exec -B /usr/local/usrapps,/share,/gpfs_common "$HTSLIB_IMAGE" "$@"
}

echo "Job:      ${SLURM_JOB_ID:-none} on $(hostname), $(date)"
echo "Config:   $SITE_CONFIG"
echo "Manifest: $GENOME_MANIFEST"
echo "Output:   $SPONSORED_GENOMES_DIR"
echo "htslib:   $(htslib bgzip --version | head -1)"

# ---------------------------------------------------------------- helpers

# download URL DEST: resumable, and only a complete file gets the name DEST
download() {
  local url=$1 dest=$2
  if [[ -s "$dest" ]]; then
    echo "  have $(basename "$dest")"
    return 0
  fi
  echo "  downloading $url"
  curl -fsSL --retry 5 --retry-delay 10 -C - -o "${dest}.part" "$url"
  mv "${dest}.part" "$dest"
}

# verify URL FILE [MD5]: check FILE against MD5 when given (the manifest's
# override, for files whose md5sum.txt entry UCSC has let go stale),
# otherwise against the md5sum.txt in the URL's folder when UCSC lists it
# there, otherwise just test the gzip stream.
verify() {
  local url=$1 file=$2 expected=${3:-} name source actual
  name=$(basename "$url")
  if [[ -n "$expected" ]]; then
    source="manifest"
  else
    source="md5sum.txt"
    expected=$(curl -fsL "$(dirname "$url")/md5sum.txt" 2>/dev/null \
                 | awk -v f="$name" '$2 == f { print $1 }' || true)
  fi
  if [[ -n "$expected" ]]; then
    actual=$(md5sum "$file" | cut -d' ' -f1)
    if [[ "$actual" != "$expected" ]]; then
      echo "ERROR: md5 mismatch for $name (expected $expected from $source, got $actual)." \
           "Delete $file and rerun." >&2
      return 1
    fi
    echo "  md5 ok: $name ($source)"
  else
    gzip -t "$file" || { echo "ERROR: $file is not a valid gzip file. Delete it and rerun." >&2; return 1; }
    echo "  gzip ok: $name (no md5 listed)"
  fi
}

json_escape() {
  local s=${1//\\/\\\\}
  printf '%s' "${s//\"/\\\"}"
}

# add_to_list NAME JSON ID: put the genome in SPONSORED_GENOMES_LIST,
# replacing any earlier line for the same id
add_to_list() {
  local name=$1 json=$2 id=$3 tmp
  tmp=$(mktemp "${SPONSORED_GENOMES_LIST}.XXXXXX")
  if [[ -f "$SPONSORED_GENOMES_LIST" ]]; then
    awk -F'\t' -v id="$id" '/^#/ || $3 != id' "$SPONSORED_GENOMES_LIST" > "$tmp"
  fi
  printf '%s\t%s\t%s\n' "$name" "$json" "$id" >> "$tmp"
  chmod 644 "$tmp"
  mv "$tmp" "$SPONSORED_GENOMES_LIST"
}

# ---------------------------------------------------------------- per genome

process_genome() {
  local id=$1 name=$2 fasta_url=$3 annot_url=$4 annot_md5=$5
  local out="$SPONSORED_GENOMES_DIR/$id"
  local dl="$out/.download"
  local json="$out/$id.json"
  local fasta="$out/$id.fa.gz"
  local annot="" track_json=""

  echo
  echo "== $id: $name"
  if [[ -s "$json" && "$FORCE" != 1 ]]; then
    echo "  already done ($json); FORCE=1 to rebuild"
    return 0
  fi
  mkdir -p "$dl"

  # FASTA: UCSC serves plain gzip; IGV needs bgzip plus .fai and .gzi
  download "$fasta_url" "$dl/$(basename "$fasta_url")"
  verify "$fasta_url" "$dl/$(basename "$fasta_url")"
  echo "  bgzip + faidx $id.fa.gz"
  gzip -dc "$dl/$(basename "$fasta_url")" | htslib bgzip -@ "$THREADS" -c /dev/stdin > "${fasta}.tmp"
  mv "${fasta}.tmp" "$fasta"
  rm -f "${fasta}.fai" "${fasta}.gzi"
  htslib samtools faidx "$fasta"

  # Annotation (optional): sorted, bgzipped and tabix-indexed GTF
  if [[ -n "$annot_url" ]]; then
    local annot_dl="$dl/$(basename "$annot_url")"
    annot="$out/$(basename "$annot_url")"
    download "$annot_url" "$annot_dl"
    verify "$annot_url" "$annot_dl" "$annot_md5"
    echo "  sort + bgzip + tabix $(basename "$annot")"
    gzip -dc "$annot_dl" \
      | grep -v '^#' \
      | LC_ALL=C sort -t $'\t' -k1,1 -k4,4n -S 4G -T "$dl" --parallel="$THREADS" \
      | htslib bgzip -@ "$THREADS" -c /dev/stdin > "${annot}.tmp"
    mv "${annot}.tmp" "$annot"
    rm -f "${annot}.tbi"
    htslib tabix -p gff "$annot"

    # Track label from the file name: hg38.ncbiRefSeq.gtf.gz -> ncbiRefSeq
    local label
    label=$(basename "$annot" .gz)
    label=${label#"$id".}
    label=${label%.gtf}
    label=${label%.gff3}
    label=${label%.gff}
    local fmt=gtf
    [[ "$annot" == *.gff3.gz || "$annot" == *.gff.gz ]] && fmt=gff3
    track_json=$(cat <<EOF
,
  "tracks": [
    {
      "name": "$(json_escape "$label")",
      "format": "$fmt",
      "url": "$(json_escape "$annot")",
      "indexURL": "$(json_escape "$annot").tbi",
      "indexed": true
    }
  ]
EOF
)
  fi

  # IGV genome, written last: its presence marks the genome as done
  cat > "${json}.tmp" <<EOF
{
  "id": "$(json_escape "$id")",
  "name": "$(json_escape "$name")",
  "fastaURL": "$(json_escape "$fasta")",
  "indexURL": "$(json_escape "$fasta").fai",
  "compressedIndexURL": "$(json_escape "$fasta").gzi"${track_json}
}
EOF
  mv "${json}.tmp" "$json"

  add_to_list "$name" "$json" "$id"
  rm -rf "$dl"
  echo "  done: $json"
}

# ---------------------------------------------------------------- main

# Read the manifest on fd 3, so nothing in the loop can swallow its lines
while IFS=$'\t' read -r -u 3 id name fasta_url annot_url annot_md5 || [[ -n "${id:-}" ]]; do
  [[ -z "$id" || "$id" == \#* ]] && continue
  if [[ -z "$name" || -z "$fasta_url" ]]; then
    echo "ERROR: manifest line for '$id' needs tab-separated id, name, fasta_url" >&2
    exit 1
  fi
  # read merges adjacent tabs, so an md5 with no annotation_url lands here
  if [[ -n "${annot_url:-}" && "$annot_url" != *://* ]]; then
    echo "ERROR: manifest line for '$id': annotation_url '$annot_url' is not a URL" \
         "(annotation_md5 needs an annotation_url)" >&2
    exit 1
  fi
  if [[ -n "${annot_md5:-}" && ! "$annot_md5" =~ ^[0-9a-f]{32}$ ]]; then
    echo "ERROR: manifest line for '$id': annotation_md5 '$annot_md5' is not an md5" >&2
    exit 1
  fi
  process_genome "$id" "$name" "$fasta_url" "${annot_url:-}" "${annot_md5:-}"
done 3< "$GENOME_MANIFEST"

echo
echo "DONE $(date)"
