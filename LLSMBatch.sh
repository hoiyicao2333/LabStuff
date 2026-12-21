#!/bin/bash -l
#SBATCH --job-name=lls_batch
#SBATCH --output=/home/jhu/jhed!!! /slurm_logs/batch_LLS_%j.out
#SBATCH --partition=h100
#SBATCH --exclude=gh111
#SBATCH --gres=gpu:1
#SBATCH -A slajoie1_macllsm1
#SBATCH --signal=B:TERM@60
#SBATCH --time=20:00:00

set -euo pipefail

module load gcc/9.3.0
module load anaconda3/2024.02-1
source "$(conda info --base)/etc/profile.d/conda.sh"
conda activate napari-lattice

fail() {
  echo "========== JOB FAILED $(date) ==========" >&2
  printf '  - %s\n' "$@" >&2
  echo "Usage: sbatch lls.sh -in INPUTS.txt -o OUTPUTS.txt -roi ROIS.txt" >&2
  exit 1
}

export PYTHONNOUSERSITE=1
export PATH=$HOME/bin:$PATH
export USER="$(id -un)"; export LOGNAME="$USER"

MOUNT_POINT="/tmp/<jhed>_${SLURM_JOB_ID}/rclone/mount_point"
export RCLONE_CACHE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/rclone_cache.XXXXXX")"

#clean up on unexpected exits
cleanup() {
    trap - EXIT TERM INT                      # prevent running twice
    fusermount3 -u "$MOUNT_POINT" 2>/dev/null || fusermount -uz "$MOUNT_POINT" 2>/dev/null || true
    [ -n "${RCLONE_PID:-}" ] && kill "$RCLONE_PID" 2>/dev/null || true
    rm -rf "$RCLONE_CACHE_DIR"
}
trap cleanup EXIT
trap 'exit 143' TERM INT   

mkdir -p "$MOUNT_POINT"
ls -ld "$MOUNT_POINT"
ls -A "$MOUNT_POINT"

rclone mount iic:Lajoie_Lab "$MOUNT_POINT" \
  --read-only --vfs-cache-mode full --vfs-cache-max-size 50G \
  -vv 2>&1 --log-file "/home/jhu/<output_path_for_log>" &
echo "rclone exit code: ${PIPESTATUS[0]}"
echo "do rclone_log_%j.out for rclone mounting log"

sleep 30
mountpoint -q "$MOUNT_POINT" || { echo "Mount failed"; exit 1; }
echo "rclone mounted"

export LANG=C.UTF-8
export LC_ALL=C.UTF-8
unset OCL_ICD_VENDORS
export OCL_ICD_FILENAMES=/lib64/libnvidia-opencl.so.1
export LD_LIBRARY_PATH="/.singularity.d/libs:$CONDA_PREFIX/lib:/lib64:$LD_LIBRARY_PATH"

python - <<'PY'
import os
import pyopencl as cl
print("OCL_ICD_FILENAMES:", os.environ.get("OCL_ICD_FILENAMES"))

for platform in cl.get_platforms():
    print("Platform:", platform.name)
    for device in platform.get_devices():
        print("Device:", device.name)
PY
echo "mounting success"

# ---- parse arguments ----
IN_FILE=""; OUT_FILE=""; ROI_FILE=""
while [ $# -gt 0 ]; do
  case "$1" in
    -in|-i) IN_FILE="${2:-}";  shift 2 ;;
    -o)     OUT_FILE="${2:-}"; shift 2 ;;
    -roi)   ROI_FILE="${2:-}"; shift 2 ;;
    *) fail "Unknown argument: $1" ;;
  esac
done

ERRORS=()
for f in "$IN_FILE" "$OUT_FILE" "$ROI_FILE"; do
  if [ -z "$f" ] || [ ! -f "$f" ]; then ERRORS+=("List file missing or not given: '$f'"); fi
done
[ "${#ERRORS[@]}" -eq 0 ] || fail "${ERRORS[@]}"

# ---- read lists (strip \r, skip blanks and #comments, trim whitespace) ----
read_list() {
  tr -d '\r' < "$1" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' | grep -v -E '^(#|$)' || true
}
mapfile -t INPUTS < <(read_list "$IN_FILE")
mapfile -t OUTS   < <(read_list "$OUT_FILE")
mapfile -t ROIS   < <(read_list "$ROI_FILE")
INPUTS=("${INPUTS[@]/#/$MOUNT_POINT/}")

[ "${#INPUTS[@]}" -ge 1 ] || fail "Input list is empty"
if [ "${#INPUTS[@]}" -ne "${#OUTS[@]}" ] || [ "${#INPUTS[@]}" -ne "${#ROIS[@]}" ]; then
  fail "Line counts differ: inputs=${#INPUTS[@]}, outputs=${#OUTS[@]}, rois=${#ROIS[@]}"
fi

# ---- create output dirs (parent must exist; no mkdir -p) ----
for OUT in "${OUTS[@]}"; do
  if [ ! -d "$OUT" ]; then
    parent="$(dirname "$OUT")"
    [ -d "$parent" ] || fail "Parent dir does not exist for output: '$OUT'"
    mkdir "$OUT" || fail "mkdir failed for: '$OUT'"
  fi
done

# ---- validate every pair before processing anything ----
declare -A SEEN=()
for k in "${!INPUTS[@]}"; do
  n=$((k + 1))
  [ -e "${INPUTS[$k]}" ] || ERRORS+=("Entry $n: input not found: ${INPUTS[$k]}")
  [ -f "${ROIS[$k]}" ]   || ERRORS+=("Entry $n: ROI not found: ${ROIS[$k]}")
  key="${INPUTS[$k]}|${OUTS[$k]}"
  [ -z "${SEEN["$key"]:-}" ] || ERRORS+=("Entry $n: duplicate input+output: $key")
  SEEN["$key"]=1
done
[ "${#ERRORS[@]}" -eq 0 ] || fail "${ERRORS[@]}"

# ---- loop: one lls-pipeline call per pair ----
TOTAL="${#INPUTS[@]}"
FAILED=()
echo "Job $SLURM_JOB_ID on $(hostname), started $(date): $TOTAL pair(s)"

for k in "${!INPUTS[@]}"; do
  n=$((k + 1))
  INPUT="${INPUTS[$k]}"; ROI_LIST="${ROIS[$k]}"; OUTDIR="${OUTS[$k]}"
  NAME="$(basename "$INPUT")"; NAME="${NAME%.*}"
  mkdir -p "$OUTDIR"

  # scratch folder for this pair only (empty before the run)
  TMPDIR_PAIR="$OUTDIR/_tmp_${SLURM_JOB_ID}_${n}"
  rm -rf -- "$TMPDIR_PAIR"
  mkdir -p "$TMPDIR_PAIR"

  echo "---- [$n/$TOTAL] $(date) ----"
  echo "Input: $INPUT | ROI: $ROI_LIST | Output: $OUTDIR"

  # 1. run the pipeline into the scratch folder
  if ! lls-pipeline process \
        --roi-list "$ROI_LIST" \
	--physical-pixel-sizes 0.2 0.14499219 0.14499219 \
        --save-dir "$TMPDIR_PAIR" \
        --save-name "OUTPUT" \
        --save-type omezarr \
        "$INPUT" < /dev/null; then
    echo "FAILED [$n/$TOTAL]: pipeline error: $INPUT" >&2
    FAILED+=("$n: $INPUT")
    continue          # keep the scratch folder for debugging
  fi

  # 2. find what the pipeline wrote
  mapfile -t ZARR < <(find "$TMPDIR_PAIR" -maxdepth 1 -name "OUTPUT*.ome.zarr" | sort)
  mapfile -t JSON < <(find "$TMPDIR_PAIR" -maxdepth 1 -name "OUTPUT*.lattice.json" | sort)

  if [ "${#ZARR[@]}" -ne 1 ] || [ "${#JSON[@]}" -ne 1 ]; then
    echo "FAILED [$n/$TOTAL]: expected 1 zarr and 1 json, found ${#ZARR[@]} and ${#JSON[@]}: $INPUT" >&2
    FAILED+=("$n: $INPUT (unexpected outputs)")
    continue
  fi

  # 3. refuse to overwrite an existing result
  SUFFIX="_CROPPED_DESKEWED_BATCH"
  TARGET_ZARR="$OUTDIR/${NAME}${SUFFIX}.ome.zarr"
  TARGET_JSON="$OUTDIR/${NAME}${SUFFIX}.lattice.json"
  if [ -e "$TARGET_ZARR" ] || [ -e "$TARGET_JSON" ]; then
    echo "FAILED [$n/$TOTAL]: target exists: $TARGET_ZARR" >&2
    FAILED+=("$n: $INPUT (target exists)")
    continue
  fi

  # 4. rename into place and clean up
  mv -- "${ZARR[0]}" "$TARGET_ZARR"
  mv -- "${JSON[0]}" "$TARGET_JSON"
  rmdir -- "$TMPDIR_PAIR" 2>/dev/null || echo "Note: leftover files in $TMPDIR_PAIR" >&2
done

fusermount3 -u "$MOUNT_POINT"

echo "Finished $(date): $((TOTAL - ${#FAILED[@]}))/$TOTAL succeeded"
if [ "${#FAILED[@]}" -gt 0 ]; then
  printf 'Failed pairs:\n  %s\n' "${FAILED[@]}" >&2
  exit 1
fi
