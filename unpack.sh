#!/usr/bin/env bash
#
# unpack.sh - Scan a directory tree for archives, extract anything not yet
# extracted, and prune archive files older than 9 months that have already
# been extracted.
#
# Safe to run repeatedly (idempotent). Uses marker files to track state:
#   .extracted  -> created after successful extraction
#   .pruned     -> created after archives are deleted (9+ months old)
#
# Dependencies: unrar (or unar), unzip, 7z (p7zip-full)

set -uo pipefail

# =======================================================================
# CONFIG
# =======================================================================
SCAN_DIR="/mnt/downloads"
LOG_FILE="/var/log/unpack.log"
DRY_RUN=false
PRUNE_AGE_DAYS=270
# =======================================================================

# Colors for terminal output (stripped from log file)
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

log() {
    local level="$1"
    shift
    local msg="$*"
    local timestamp
    timestamp="$(date '+%Y-%m-%d %H:%M:%S')"
    echo "[$timestamp] [$level] $msg" >> "$LOG_FILE"
    case "$level" in
        INFO)  echo -e "${BLUE}[$timestamp] [INFO]${NC} $msg" ;;
        OK)    echo -e "${GREEN}[$timestamp] [OK]${NC} $msg" ;;
        WARN)  echo -e "${YELLOW}[$timestamp] [WARN]${NC} $msg" ;;
        ERROR) echo -e "${RED}[$timestamp] [ERROR]${NC} $msg" ;;
        *)     echo "[$timestamp] [$level] $msg" ;;
    esac
}

init_log() {
    if ! touch "$LOG_FILE" 2>/dev/null; then
        LOG_FILE="$HOME/unpack.log"
        touch "$LOG_FILE"
    fi
}

check_deps() {
    local missing=()
    for cmd in unrar unzip 7z find stat; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            missing+=("$cmd")
        fi
    done
    if [[ ${#missing[@]} -gt 0 ]]; then
        log ERROR "Missing required tools: ${missing[*]}"
        log ERROR "Install with: sudo apt install unrar unzip p7zip-full"
        exit 1
    fi
}

is_primary_archive() {
    local f="$1"
    local base
    base="$(basename "$f")"
    local lower="${base,,}"

    case "$lower" in
        *.part0*1.rar|*.part1.rar) return 0 ;;
        *.part*.rar)                return 1 ;;
        *.rar)
            local dir
            dir="$(dirname "$f")"
            if compgen -G "$dir"/*.part*.rar >/dev/null 2>&1; then
                return 1
            fi
            return 0
            ;;
        *.r[0-9][0-9])              return 1 ;;
        *.zip)                      return 0 ;;
        *.7z)                       return 0 ;;
        *.7z.001)                   return 0 ;;
        *.7z.0*)                    return 1 ;;
        *) return 1 ;;
    esac
}

extract_archive() {
    local archive="$1"
    local dir
    dir="$(dirname "$archive")"
    local base
    base="$(basename "$archive")"
    local lower="${base,,}"

    log INFO "Extracting: $archive"

    if $DRY_RUN; then
        log INFO "[DRY-RUN] Would extract $archive to $dir"
        return 0
    fi

    local rc=0
    case "$lower" in
        *.rar)
            unrar x -o- -y "$archive" "$dir/" >> "$LOG_FILE" 2>&1 || rc=$?
            ;;
        *.zip)
            unzip -n -q "$archive" -d "$dir/" >> "$LOG_FILE" 2>&1 || rc=$?
            ;;
        *.7z|*.7z.001)
            7z x -y -o"$dir/" "$archive" >> "$LOG_FILE" 2>&1 || rc=$?
            ;;
        *)
            log WARN "Unknown archive type, skipping: $archive"
            return 1
            ;;
    esac

    if [[ $rc -eq 0 ]]; then
        touch "$dir/.extracted"
        log OK "Extracted: $archive"
        return 0
    else
        log ERROR "Extraction failed (rc=$rc): $archive"
        return 1
    fi
}

collect_archive_parts() {
    local dir="$1"
    find "$dir" -maxdepth 1 -type f \( \
        -iname '*.rar' -o \
        -iname '*.r[0-9][0-9]' -o \
        -iname '*.zip' -o \
        -iname '*.7z' -o \
        -iname '*.7z.[0-9][0-9][0-9]' \
        \) 2>/dev/null
}

prune_old_archives() {
    local primary="$1"
    local dir
    dir="$(dirname "$primary")"

    [[ -f "$dir/.pruned" ]] && return 0
    [[ -f "$dir/.extracted" ]] || return 0

    local age_days
    age_days=$(( ( $(date +%s) - $(stat -c %Y "$primary") ) / 86400 ))

    if (( age_days < PRUNE_AGE_DAYS )); then
        return 0
    fi

    log INFO "Archive is ${age_days} days old and already extracted: $primary"

    local parts
    mapfile -t parts < <(collect_archive_parts "$dir")

    if [[ ${#parts[@]} -eq 0 ]]; then
        return 0
    fi

    if $DRY_RUN; then
        log INFO "[DRY-RUN] Would delete ${#parts[@]} archive file(s) in: $dir"
        for p in "${parts[@]}"; do
            log INFO "[DRY-RUN]   rm $p"
        done
        return 0
    fi

    local deleted=0
    for p in "${parts[@]}"; do
        if rm -f "$p"; then
            ((deleted++)) || true
            log OK "Deleted: $p"
        else
            log ERROR "Failed to delete: $p"
        fi
    done

    touch "$dir/.pruned"
    log OK "Pruned $deleted archive file(s) in: $dir"
}

process_directory() {
    local scan="$1"
    local primary_count=0
    local extracted_count=0
    local skipped_count=0
    local pruned_count=0

    while IFS= read -r -d '' archive; do
        if ! is_primary_archive "$archive"; then
            continue
        fi
        ((primary_count++)) || true

        local dir
        dir="$(dirname "$archive")"

        if [[ -f "$dir/.extracted" ]]; then
            ((skipped_count++)) || true
        else
            if extract_archive "$archive"; then
                ((extracted_count++)) || true
            fi
        fi

        if prune_old_archives "$archive"; then
            [[ -f "$dir/.pruned" ]] && ((pruned_count++)) || true
        fi

    done < <(find "$scan" -type f \( \
                -iname '*.rar' -o \
                -iname '*.zip' -o \
                -iname '*.7z' -o \
                -iname '*.7z.001' \
             \) -print0 2>/dev/null)

    log INFO "Summary: ${primary_count} primary archive(s), ${extracted_count} newly extracted, ${skipped_count} already extracted, ${pruned_count} folder(s) pruned"
}

main() {
    init_log
    check_deps

    if [[ ! -d "$SCAN_DIR" ]]; then
        log ERROR "Scan directory does not exist: $SCAN_DIR"
        exit 1
    fi

    if $DRY_RUN; then
        log WARN "DRY-RUN mode: no files will be extracted or deleted"
    fi

    log INFO "Starting scan of: $SCAN_DIR"
    process_directory "$SCAN_DIR"
    log INFO "Scan complete"
}

# Prevent overlapping runs
LOCKFILE="/tmp/unpack.lock"
exec 9>"$LOCKFILE"
if ! flock -n 9; then
    echo "Another instance of unpack.sh is already running - exiting." >&2
    exit 0
fi

main "$@"
