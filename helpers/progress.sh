#!/bin/bash
# Sourced by run.sh, local.sh and helpers/verify.sh: numbered stage banners with the elapsed time, and
# a quiet terminal with the full output in a log file.
#
#   start_logging NAME       from then on, all output goes to $LOG_DIR/NAME-<time>.log;
#                            the terminal only shows the stage banners, progress bars and
#                            warnings (and the end of the log if the script fails).
#                            VERBOSE=1 keeps everything on the terminal, without a log.
#
#   stage N TOTAL "what"     prints e.g.  [14:02:11 +3m05s] 2/5 › 4/7 cold calls
#
# The elapsed time counts from the start of the outermost script, and a script started
# from a stage shows that stage as its prefix, so nested scripts read as one path.
# Start child scripts with:  SEBS_STAGE_PREFIX="$STAGE_CONTEXT" bash child.sh

: "${SEBS_RUN_START:=$(date +%s)}"
export SEBS_RUN_START
STAGE_CONTEXT="${SEBS_STAGE_PREFIX:-}"
LOGGING_OWNER=0

# The terminal, when the output goes to a log: run.py draws its progress bars there.
# Exported, so that the scripts and programs started from here reuse it.
start_logging() {
    if [[ -n "${SEBS_PROGRESS_FD:-}" || "${VERBOSE:-0}" == "1" ]]; then
        return 0          # a parent script is already logging, or verbose mode
    fi
    local dir="${LOG_DIR:-$SCRIPT_DIR/logs}"
    mkdir -p "$dir"
    SEBS_LOG_FILE="$dir/$1-$(date +%Y%m%d-%H%M%S).log"
    exec 3>&1
    exec >> "$SEBS_LOG_FILE" 2>&1
    export SEBS_PROGRESS_FD=3 SEBS_LOG_FILE
    LOGGING_OWNER=1
    printf 'Full output: %s\n' "$SEBS_LOG_FILE" >&3
    trap 'finish_logging $?' EXIT
}

# Call with the exit status when the script ends (start_logging sets this as the EXIT trap;
# a script with its own EXIT trap calls it at the end of that trap).
finish_logging() {
    local status="$1" elapsed
    ((LOGGING_OWNER)) || return 0
    elapsed=$(( $(date +%s) - SEBS_RUN_START ))
    if ((status == 0)); then
        printf '\nDone in %dm%02ds. Full output: %s\n' $((elapsed / 60)) $((elapsed % 60)) "$SEBS_LOG_FILE" >&3
    else
        printf '\n\033[31mFAILED (exit %d) after %dm%02ds. Last lines of %s:\033[0m\n' \
            "$status" $((elapsed / 60)) $((elapsed % 60)) "$SEBS_LOG_FILE" >&3
        tail -n 25 "$SEBS_LOG_FILE" >&3
    fi
}

stage() {
    local n="$1" total="$2" what="$3" elapsed
    elapsed=$(( $(date +%s) - SEBS_RUN_START ))
    STAGE_CONTEXT="${SEBS_STAGE_PREFIX:-}$n/$total › "
    local line
    printf -v line '[%s +%dm%02ds] %s%s/%s %s' "$(date +%H:%M:%S)" $((elapsed / 60)) $((elapsed % 60)) \
        "${SEBS_STAGE_PREFIX:-}" "$n" "$total" "$what"
    printf '\n%s\n' "$line"
    if [[ -n "${SEBS_PROGRESS_FD:-}" && -t "$SEBS_PROGRESS_FD" ]]; then
        printf '\033[1;36m%s\033[0m\n' "$line" >&"$SEBS_PROGRESS_FD"
    elif [[ -t 1 ]]; then
        printf '\033[1A\r\033[K\033[1;36m%s\033[0m\n' "$line"   # recolour the line just printed
    fi
}
