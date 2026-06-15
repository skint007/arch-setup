#!/usr/bin/env bash
#
# Arch Linux setup installer.
#
# Usage:  ./setup.sh
#
# Reads archlinux.packages.yml (next to this script), lets you pick which steps
# to run via a gum TUI, and for package steps lets you pick groups and then
# toggle individual packages before installing.

set -uo pipefail

# --- locate the definition file -------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Override with ARCH_SETUP_YAML to point at an alternate definition file.
YAML="${ARCH_SETUP_YAML:-${SCRIPT_DIR}/archlinux.packages.yml}"

if [[ ! -f "$YAML" ]]; then
  echo "error: cannot find archlinux.packages.yml next to setup.sh" >&2
  exit 1
fi

# --- pretty output helpers ------------------------------------------------------
# These work even before gum is installed.
c_reset=$'\e[0m'; c_blue=$'\e[34m'; c_green=$'\e[32m'; c_yellow=$'\e[33m'; c_red=$'\e[31m'
info()  { printf '%s==>%s %s\n'  "$c_blue"   "$c_reset" "$*"; }
ok()    { printf '%s ✓ %s%s\n'   "$c_green"  "$*" "$c_reset"; }
warn()  { printf '%s ! %s%s\n'   "$c_yellow" "$*" "$c_reset"; }
err()   { printf '%s ✗ %s%s\n'   "$c_red"    "$*" "$c_reset" >&2; }

# --- bootstrap: make sure gum + yq are available --------------------------------
# This installer is driven by gum (TUI) and the mikefarah yq (raw-output YAML
# parser, packaged as `go-yq`). On a fresh Arch box neither is guaranteed.
#
# Two gotchas this handles:
#   * The unrelated python `yq` (jq wrapper) also installs as /usr/bin/yq but
#     quotes its output and uses a different query language, so we must detect
#     the mikefarah one specifically and not just trust the `yq` name.
#   * `go-yq` conflicts with that python `yq`; installing it with --noconfirm
#     would silently want to replace it, so we point at go-yq's own binary path
#     when present instead of fighting over the `yq` name.
YQ=""              # resolved path/name of a usable mikefarah yq
sudo_keepalive=""  # PID of the background sudo-refresh loop (cleaned up on exit)

# Is the given binary a mikefarah (v4-style, raw-output) yq?
_is_mikefarah() { "$1" --version 2>&1 | grep -qiE 'mikefarah|version v?4'; }

detect_yq() {
  local b
  for b in "${YQ_BIN:-}" yq go-yq; do
    [[ -n "$b" ]] || continue
    command -v "$b" >/dev/null 2>&1 || continue
    if _is_mikefarah "$b"; then YQ="$b"; return 0; fi
  done
  return 1
}

bootstrap() {
  local need=()
  command -v gum >/dev/null 2>&1 || need+=(gum)

  if ! detect_yq; then
    need+=(go-yq)
  fi

  if (( ${#need[@]} )); then
    info "Installing prerequisites: ${need[*]}"
    if ! sudo pacman -S --needed --noconfirm "${need[@]}"; then
      err "Failed to install prerequisites (${need[*]})."
      err "If you already have the python 'yq' installed, install go-yq manually"
      err "(it provides the binary as 'go-yq') then re-run."
      exit 1
    fi
    detect_yq || { err "Could not find a working mikefarah yq after install."; exit 1; }
  fi

  info "Using yq: $YQ ($("$YQ" --version 2>&1))"
}

# Thin wrapper so the rest of the script is agnostic about the binary name.
yqr() { "$YQ" "$@" "$YAML"; }

# --- generic command runner -----------------------------------------------------
# Runs a shell snippet, streaming output, and reports success/failure without
# aborting the whole installer.
run_snippet() {
  local label="$1" snippet="$2"
  if bash -c "$snippet"; then
    ok "$label"
  else
    err "$label (exit $?)"
  fi
}

# Run an indexed list of commands from a yq path, e.g. ".steps[3].run"
run_command_list() {
  local path="$1" label="$2"
  local n; n="$(yqr "${path} | length" 2>/dev/null)"
  [[ "$n" =~ ^[0-9]+$ ]] || return 0
  local j cmd
  for (( j=0; j<n; j++ )); do
    cmd="$(yqr "${path}[$j]")"
    [[ -z "$cmd" || "$cmd" == "null" ]] && continue
    run_snippet "$label" "$cmd"
  done
}

# =============================================================================
# Package step
# =============================================================================

# List the group keys for a manager (e.g. default kde dolphin ...), preserving
# file order.
group_keys() { yqr ".packages.${1} | keys | .[]"; }

# Run the package picker + installer for one manager (repo|aur).
install_packages() {
  local mgr="$1"
  local mgr_name install_cmd
  mgr_name="$(yqr ".managers.${mgr}.name")"
  install_cmd="$(yqr ".managers.${mgr}.cmd")"

  if [[ -z "$install_cmd" || "$install_cmd" == "null" ]]; then
    err "No install command defined for manager '$mgr'."
    return 1
  fi

  # --- collect selectable groups (respecting conditions) ----------------------
  local -a all_groups=() avail=() display=()
  mapfile -t all_groups < <(group_keys "$mgr")

  local g desc cond
  for g in "${all_groups[@]}"; do
    cond="$(yqr ".packages.${mgr}.${g}.condition // \"\"")"
    if [[ -n "$cond" && "$cond" != "null" ]]; then
      if ! bash -c "$cond" >/dev/null 2>&1; then
        warn "Skipping group '$g' (condition not met)"
        continue
      fi
    fi
    avail+=("$g")
    desc="$(yqr ".packages.${mgr}.${g}.description // \"\"")"
    if [[ -n "$desc" && "$desc" != "null" ]]; then
      display+=("$g	— $desc")     # tab-separated: name <TAB> — description
    else
      display+=("$g")
    fi
  done

  if (( ${#avail[@]} == 0 )); then
    warn "No package groups available for $mgr_name."
    return 0
  fi

  # --- pick groups ------------------------------------------------------------
  info "Select package groups from ${mgr_name}"
  local -a chosen_display chosen_groups=()
  mapfile -t chosen_display < <(
    printf '%s\n' "${display[@]}" |
      gum choose --no-limit --height 20 \
        --header "Groups — ${mgr_name} (space to toggle, enter to confirm)"
  )
  (( ${#chosen_display[@]} == 0 )) && { warn "No groups selected for $mgr_name."; return 0; }

  local d
  for d in "${chosen_display[@]}"; do
    chosen_groups+=("${d%%$'\t'*}")          # strip the "<TAB>— desc" suffix
  done

  # --- resolve same-manager 'requires' dependencies ---------------------------
  # Same-manager requirements are auto-added; cross-manager ones (e.g. an AUR
  # group needing a repo group) are only flagged once, since that group belongs
  # to a different step.
  local changed=1 req rmgr rgrp
  local -A noted=()
  while (( changed )); do
    changed=0
    for g in "${chosen_groups[@]}"; do
      while IFS= read -r req; do
        [[ -z "$req" ]] && continue
        rmgr="${req%%-*}"; rgrp="${req#*-}"
        if [[ "$rmgr" == "$mgr" ]]; then
          if ! printf '%s\n' "${chosen_groups[@]}" | grep -qx "$rgrp"; then
            info "Adding required group '$rgrp' (needed by '$g')"
            chosen_groups+=("$rgrp"); changed=1
          fi
        elif [[ -z "${noted[$req]:-}" ]]; then
          warn "Group '$g' also depends on '$req' — make sure that step is run too."
          noted["$req"]=1
        fi
      done < <(yqr ".packages.${mgr}.${g}.requires[]?")
    done
  done

  # --- per-group: pick packages, then install ---------------------------------
  for g in "${chosen_groups[@]}"; do
    local -a names=() descs=() chosen_pkgs=()
    mapfile -t names < <(yqr ".packages.${mgr}.${g}.packages[].name")
    mapfile -t descs < <(yqr ".packages.${mgr}.${g}.packages[].desc // \"\"")
    (( ${#names[@]} == 0 )) && continue

    # Show a description preview so choices are informed.
    info "Group '${g}' — ${#names[@]} packages"
    local k
    for (( k=0; k<${#names[@]}; k++ )); do
      printf '   %-34s %s\n' "${names[$k]}" "${descs[$k]}"
    done

    # Checklist with every package pre-selected (toggle off the unwanted ones).
    # Package names contain no commas, so joining for --selected is safe.
    local preselect; preselect="$(IFS=,; echo "${names[*]}")"
    mapfile -t chosen_pkgs < <(
      printf '%s\n' "${names[@]}" |
        gum choose --no-limit --height 20 --selected "$preselect" \
          --header "Packages in '${g}' (space to toggle, enter to confirm)"
    )

    if (( ${#chosen_pkgs[@]} == 0 )); then
      warn "No packages selected from '$g'; skipping."
      continue
    fi

    info "Installing ${#chosen_pkgs[@]} package(s) from '$g'..."
    if bash -c "$install_cmd ${chosen_pkgs[*]}"; then
      ok "Installed group '$g'"
    else
      err "Some packages in '$g' failed to install."
    fi

    # Per-package post hooks (only for packages we actually selected).
    local pkg
    for pkg in "${chosen_pkgs[@]}"; do
      run_command_list ".packages.${mgr}.${g}.packages[] | select(.name == \"$pkg\") | .post" \
                       "post-install: $pkg"
    done

    # Group-level post hook.
    run_command_list ".packages.${mgr}.${g}.post" "post-install: group $g"
  done
}

# =============================================================================
# Main
# =============================================================================
main() {
  bootstrap

  gum style --border rounded --margin "1" --padding "1 3" --border-foreground 212 \
    "Arch Linux Setup" "Pick the steps you want to run."

  # Keep sudo warm for the duration.
  info "Caching sudo credentials..."
  sudo -v || { err "sudo is required."; exit 1; }
  ( while true; do sudo -n true; sleep 50; done ) 2>/dev/null &
  sudo_keepalive=$!                       # script-global: read by the EXIT trap
  trap 'kill "${sudo_keepalive:-}" 2>/dev/null' EXIT

  # --- build the step menu ----------------------------------------------------
  local n; n="$(yqr '.steps | length')"
  local -a ids=() menu=()
  local i id name desc
  for (( i=0; i<n; i++ )); do
    id="$(yqr ".steps[$i].id")"
    name="$(yqr ".steps[$i].name")"
    desc="$(yqr ".steps[$i].description // \"\"")"
    ids+=("$id")
    if [[ -n "$desc" && "$desc" != "null" ]]; then
      menu+=("$id	$name — $desc")
    else
      menu+=("$id	$name")
    fi
  done

  # All steps pre-selected; step ids have no commas.
  local preselect; preselect="$(IFS=,; echo "${ids[*]}")"
  local -a chosen=()
  mapfile -t chosen < <(
    printf '%s\n' "${menu[@]}" |
      gum choose --no-limit --height 20 --selected "$preselect" \
        --header "Steps to run (space to toggle, enter to confirm)"
  )
  (( ${#chosen[@]} == 0 )) && { warn "Nothing selected. Bye."; exit 0; }

  # Set of chosen ids for quick lookup.
  local -A want=()
  local c
  for c in "${chosen[@]}"; do want["${c%%$'\t'*}"]=1; done

  # --- run selected steps in file order ---------------------------------------
  for (( i=0; i<n; i++ )); do
    id="${ids[$i]}"
    [[ -n "${want[$id]:-}" ]] || continue
    name="$(yqr ".steps[$i].name")"

    gum style --foreground 212 --bold "▶ ${name}"

    local install_to
    install_to="$(yqr ".steps[$i].install // \"\"")"
    if [[ -n "$install_to" && "$install_to" != "null" ]]; then
      install_packages "$install_to"
    else
      run_command_list ".steps[$i].run" "$name"
    fi
  done

  gum style --border rounded --padding "1 3" --border-foreground 46 "Done."
}

main "$@"
