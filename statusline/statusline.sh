#!/bin/bash
#
# Claude Code status line: shows the current model, context window usage and
# claude.ai plan rate-limit usage. Reads the status line JSON on STDIN and
# prints a single line to STDOUT.

readonly RESET=$'\033[0m'
readonly DIM=$'\033[2m'
readonly BOLD=$'\033[1m'
readonly RED=$'\033[31m'
readonly GREEN=$'\033[32m'
readonly YELLOW=$'\033[33m'
readonly BLUE=$'\033[34m'
readonly MAGENTA=$'\033[35m'
readonly CYAN=$'\033[36m'
readonly SEP="  ${DIM}│${RESET}  "
readonly NONE="${DIM}--${RESET}"
readonly BAR_WIDTH=10

# Separates the fields jq prints. Unlike a tab, `read` keeps empty fields
# between two of these instead of merging them.
readonly FIELD_SEP=$'\x1f'

# Extracts every value in one jq call. Missing values become empty fields;
# percentages and timestamps are rounded to integers.
readonly JQ_FILTER='
  def r: if . == null then "" else round end;
  [ (.model.display_name // .model.id // "?"),
    (.context_window.used_percentage | r),
    (.context_window.context_window_size // ""),
    (.context_window.current_usage
      | if . == null then ""
        else .input_tokens + .cache_creation_input_tokens
          + .cache_read_input_tokens
        end),
    (.rate_limits.five_hour.used_percentage | r),
    (.rate_limits.five_hour.resets_at | r),
    (.rate_limits.seven_day.used_percentage | r),
    (.rate_limits.seven_day.resets_at | r)
  ] | map(tostring) | join("\u001f")'

#######################################
# Print an error message to STDERR.
# Arguments:
#   Message to print.
# Outputs:
#   Writes the message to STDERR.
#######################################
err() {
  echo "statusline: $*" >&2
}

#######################################
# Print the color for a usage percentage: green below 50, yellow below 80,
# red from 80.
# Globals:
#   GREEN, YELLOW, RED
# Arguments:
#   Percentage, an integer.
# Outputs:
#   Writes an ANSI color code to STDOUT.
#######################################
usage_color() {
  if (( $1 >= 80 )); then
    printf '%s' "${RED}"
  elif (( $1 >= 50 )); then
    printf '%s' "${YELLOW}"
  else
    printf '%s' "${GREEN}"
  fi
}

#######################################
# Print a bar of BAR_WIDTH cells for a percentage. Any usage above 0 fills
# at least one cell.
# Globals:
#   BAR_WIDTH, DIM, RESET
# Arguments:
#   Percentage, an integer.
# Outputs:
#   Writes the colored bar to STDOUT.
#######################################
usage_bar() {
  local filled i bar
  filled=$(( ($1 * BAR_WIDTH + 50) / 100 ))
  if (( $1 > 0 && filled == 0 )); then
    filled=1
  elif (( filled > BAR_WIDTH )); then
    filled="${BAR_WIDTH}"
  fi

  bar="$(usage_color "$1")"
  for (( i = 0; i < filled; i++ )); do
    bar+='▓'
  done
  bar+="${RESET}${DIM}"
  for (( i = filled; i < BAR_WIDTH; i++ )); do
    bar+='░'
  done
  printf '%s' "${bar}${RESET}"
}

#######################################
# Print the time left until a timestamp, e.g. 4d12h, 4h43m or 12m.
# Arguments:
#   Unix timestamp in seconds.
# Outputs:
#   Writes the time left to STDOUT, or nothing if it has passed.
#######################################
time_until() {
  local now secs days hours mins
  now="$(date +%s)"
  secs=$(( $1 - now ))
  if (( secs <= 0 )); then
    return 0
  fi

  days=$(( secs / 86400 ))
  hours=$(( secs % 86400 / 3600 ))
  mins=$(( secs % 3600 / 60 ))
  if (( days > 0 )); then
    echo "${days}d${hours}h"
  elif (( hours > 0 )); then
    echo "${hours}h${mins}m"
  else
    echo "${mins}m"
  fi
}

#######################################
# Print the context window usage, e.g. "4% (43k/1M)".
# Globals:
#   DIM, RESET, NONE
# Arguments:
#   Used percentage; empty early in a session.
#   Context window size in tokens; may be empty.
#   Tokens used; may be empty.
# Outputs:
#   Writes the context usage to STDOUT.
#######################################
format_context() {
  local pct="$1"
  local size="$2"
  local used="$3"
  local size_label out

  if [[ -z "${pct}" ]]; then
    printf '%s' "${NONE}"
    return 0
  fi

  out="$(usage_color "${pct}")${pct}%${RESET}"
  if [[ -n "${used}" && -n "${size}" ]]; then
    if (( size >= 1000000 )); then
      size_label="$(( size / 1000000 ))M"
    else
      size_label="$(( size / 1000 ))k"
    fi
    out+=" ${DIM}($(( used / 1000 ))k/${size_label})${RESET}"
  fi
  printf '%s' "${out}"
}

#######################################
# Print one rate-limit window, e.g. "5h ▓░░░░░░░░░ 1% resets 4h43m".
# Globals:
#   MAGENTA, DIM, RESET
# Arguments:
#   Window label, e.g. 5h.
#   Used percentage; empty if the window was not sent.
#   Reset time as a Unix timestamp; may be empty.
# Outputs:
#   Writes the window to STDOUT, or nothing if the percentage is empty.
#######################################
format_limit() {
  local label="$1"
  local pct="$2"
  local resets_at="$3"
  local out remaining

  if [[ -z "${pct}" ]]; then
    return 0
  fi

  out="${MAGENTA}${label}${RESET} $(usage_bar "${pct}")"
  out+=" $(usage_color "${pct}")${pct}%${RESET}"
  if [[ -n "${resets_at}" ]]; then
    remaining="$(time_until "${resets_at}")"
    if [[ -n "${remaining}" ]]; then
      out+=" ${DIM}resets ${remaining}${RESET}"
    fi
  fi
  printf '%s' "${out}"
}

#######################################
# Read the status line JSON and print the status line.
# Globals:
#   JQ_FILTER, FIELD_SEP, and the color constants.
# Arguments:
#   None
# Outputs:
#   Writes the status line to STDOUT and any error to STDERR.
# Returns:
#   1 if the JSON could not be parsed.
#######################################
main() {
  local fields model ctx_pct ctx_size ctx_used
  local five_hour_pct five_hour_reset seven_day_pct seven_day_reset
  local five_hour seven_day limits

  if ! fields="$(jq -r "${JQ_FILTER}")"; then
    err "could not parse the status line JSON"
    return 1
  fi
  IFS="${FIELD_SEP}" read -r model ctx_pct ctx_size ctx_used \
    five_hour_pct five_hour_reset seven_day_pct seven_day_reset \
    <<< "${fields}"

  # Rate limits are only sent for claude.ai plans, after the first response.
  five_hour="$(format_limit 5h "${five_hour_pct}" "${five_hour_reset}")"
  seven_day="$(format_limit 7d "${seven_day_pct}" "${seven_day_reset}")"
  if [[ -n "${five_hour}" && -n "${seven_day}" ]]; then
    limits="${five_hour} ${DIM}·${RESET} ${seven_day}"
  else
    limits="${five_hour}${seven_day}"
  fi

  printf '%s' "${BLUE}model:${RESET} ${BOLD}${CYAN}${model}${RESET}"
  printf '%s' "${SEP}${BLUE}context:${RESET} "
  format_context "${ctx_pct}" "${ctx_size}" "${ctx_used}"
  printf '%s' "${SEP}${BLUE}limits:${RESET} ${limits:-${NONE}}"
}

main "$@"
