#!/usr/bin/env bash
# Zweig Core Module - core.sh
# Provides essential commands for worktree lifecycle: create, from, remove, switch, list
# Requires: bash 4.3+ (namerefs, via the zg_helpers_load_* loaders and
# zg_helpers_report_mark)


# --- Jump to the main worktree (default branch) ---
zg_core_main() {
    zg_core_switch "$ZWEIG_DEFAULT_BRANCH"
}

# --- Navigate back to project root ---
# Resolves the control repo root, not just the current worktree's own top level,
# so this works correctly even when called from inside a linked worktree.
zg_core_root() {
    local root_dir
    root_dir="$(zg__control_root)" || root_dir="$(git rev-parse --show-toplevel)"
    zg_helpers_request_cd "$root_dir" "project root"
}

# --- List all worktrees ---
# Names only by default; -d/--detail adds an aligned PATH and HEAD table.
zg_core_list() {
    local detail=0
    if (($# == 1)) && [[ "$1" == -d || "$1" == --detail ]]; then
        detail=1
    elif (($# > 0)); then
        echo "❌ Usage: zg list [-d|--detail]" >&2
        return 1
    fi

    # Filled as arrays (and an index) by the loader, through namerefs.
    local names dirs heads current rc=0
    zg_helpers_load_report_worktrees names dirs heads current || rc=$?
    [[ $rc -ne 1 ]] || return 1
    zg_helpers_colors

    local i mark colour
    if ((detail == 0)); then
        for ((i = 0; i < ${#dirs[@]}; i++)); do
            zg_helpers_report_mark mark colour "$((i == current))"
            printf '%s%s%s%s\n' "$mark" "$colour" "${names[i]}" "$ZG_C_RESET"
        done
        return 0
    fi

    # Columns start as wide as their headers ("NAME", "PATH") and grow to fit.
    local name_w=4 path_w=4
    for ((i = 0; i < ${#dirs[@]}; i++)); do
        if ((${#names[i]} > name_w)); then name_w=${#names[i]}; fi
        if ((${#dirs[i]} > path_w)); then path_w=${#dirs[i]}; fi
    done
    printf '  %-*s  %-*s  %s\n' "$name_w" NAME "$path_w" PATH HEAD
    for ((i = 0; i < ${#dirs[@]}; i++)); do
        zg_helpers_report_mark mark colour "$((i == current))"
        printf '%s%s%-*s%s  %s%-*s%s  %s%s%s\n' \
            "$mark" "$colour" "$name_w" "${names[i]}" "$ZG_C_RESET" \
            "$ZG_C_PATH" "$path_w" "${dirs[i]}" "$ZG_C_RESET" \
            "$ZG_C_HASH" "${heads[i]}" "$ZG_C_RESET"
    done
}

# --- Create new branch and worktree from default branch (robust base selection) ---
zg_core_create() {
  local wtree="${1:-}"

  # Validate input
  zg_helpers_require_arg "$wtree" "branch/worktree name" || return 1
  git check-ref-format --branch "$wtree" >/dev/null 2>&1 || { echo "❌ Invalid branch name: $wtree"; return 1; }

  zg_helpers_is_protected "$wtree" && { echo "❌ Name is protected: $wtree" >&2; return 1; }
  zg_helpers_worktree_exists "$wtree" && { echo "❌ Worktree '$wtree' already exists." >&2; return 1; }
  zg_helpers_ensure_branch_free "$wtree" || return 1

  # Try to refresh remotes (no-op if no origin)
  zg_helpers_fetch_origin || return 1

  local root_dir
  root_dir="$(zg__control_root)" || root_dir="$(git rev-parse --show-toplevel)"

  # Decide base: prefer origin/<default>, then local <default>, else current HEAD
  local base=""
  if git show-ref --verify --quiet "refs/remotes/origin/$ZWEIG_DEFAULT_BRANCH"; then
    base="origin/$ZWEIG_DEFAULT_BRANCH"
  elif git show-ref --verify --quiet "refs/heads/$ZWEIG_DEFAULT_BRANCH"; then
    base="$ZWEIG_DEFAULT_BRANCH"
  else
    base=""  # use current HEAD implicitly
  fi

  # Create worktree and new branch from decided base. --no-track: starting from
  # origin/<default> would otherwise make the new branch track it; the first
  # push (`git push -u`, or push.autoSetupRemote) tracks origin/<wtree> instead.
  if [[ -n "$base" ]]; then
    if zg_helpers_add_worktree --no-track "$ZWEIG_WORKTREE_DIR/$wtree" -b "$wtree" "$base"; then
      zg_helpers_seed_worktree "$ZWEIG_WORKTREE_DIR/$wtree" "$root_dir"
      echo "🌱 Created new branch + worktree: $wtree (from $base)"
      return 0
    fi
  else
    if zg_helpers_add_worktree "$ZWEIG_WORKTREE_DIR/$wtree" -b "$wtree"; then
      zg_helpers_seed_worktree "$ZWEIG_WORKTREE_DIR/$wtree" "$root_dir"
      echo "🌱 Created new branch + worktree: $wtree (from HEAD)"
      return 0
    fi
  fi

  # Friendly guidance if Git rejected (e.g., branch already exists). The
  # directory didn't exist before, so if it does now, git failed after adding it.
  if zg_helpers_worktree_exists "$wtree"; then
    echo "⚠️ Worktree '$wtree' was created, but git reported an error (a failing post-checkout hook?). Local files such as .env were not copied into it." >&2
  elif git show-ref --verify --quiet "refs/heads/$wtree"; then
    echo "⚠️ Local branch '$wtree' already exists. Use: zg create from $wtree"
  elif git show-ref --verify --quiet "refs/remotes/origin/$wtree"; then
    echo "⚠️ Remote branch 'origin/$wtree' already exists. Use: zg create from $wtree"
  else
    if [[ -n "$base" ]]; then
      echo "❌ Failed to create worktree '$wtree' from $base."
    else
      echo "❌ Failed to create worktree '$wtree' from HEAD."
    fi
  fi
  return 1
}

# --- Create worktree from existing branch ---
zg_core_create_from() {
    local branch="${1:-}"
    zg_helpers_require_arg "$branch" "branch name" || return 1

    if zg_helpers_is_protected "$branch"; then
        echo "❌ Error: Branch '$branch' is protected." >&2
        return 1
    fi

    if zg_helpers_worktree_exists "$branch"; then
        echo "❌ Error: Worktree directory for '$branch' already exists." >&2
        return 1
    fi
    zg_helpers_ensure_branch_free "$branch" || return 1

    # Refresh remote refs consistently
    zg_helpers_fetch_origin || return 1

    local root_dir
    root_dir="$(zg__control_root)" || root_dir="$(git rev-parse --show-toplevel)"

    if git show-ref --verify --quiet "refs/heads/$branch"; then
        echo "🌿 Creating worktree from local branch: $branch"
        zg_helpers_add_worktree "$ZWEIG_WORKTREE_DIR/$branch" "$branch" || {
            ! zg_helpers_warn_if_added "$ZWEIG_WORKTREE_DIR/$branch" "$branch" || return 1
            echo "❌ Error: Failed to add worktree for local branch '$branch'." >&2
            return 1
        }
        zg_helpers_seed_worktree "$ZWEIG_WORKTREE_DIR/$branch" "$root_dir"
        echo "✅ Created worktree for branch: $branch"
        return 0
    fi

    if git show-ref --verify --quiet "refs/remotes/origin/$branch"; then
        echo "🌿 Creating local tracking branch from origin/$branch and adding worktree..."
        # Create a local branch tracking origin/<branch> (idempotent if it already exists)
        git branch --track "$branch" "origin/$branch" 2>/dev/null || git branch "$branch" "origin/$branch" || {
            echo "❌ Error: Could not create local branch '$branch' from origin/$branch." >&2
            return 1
        }
        zg_helpers_add_worktree "$ZWEIG_WORKTREE_DIR/$branch" "$branch" || {
            ! zg_helpers_warn_if_added "$ZWEIG_WORKTREE_DIR/$branch" "$branch" || return 1
            echo "❌ Error: Failed to add worktree for '$branch'." >&2
            return 1
        }
        zg_helpers_seed_worktree "$ZWEIG_WORKTREE_DIR/$branch" "$root_dir"
        echo "✅ Created worktree for branch: $branch"
        return 0
    fi

    echo "❌ Error: Branch '$branch' not found locally or on origin."
    return 1
}


# --- Switch to worktree ---
zg_core_switch() {
    local target="${1:-}"
    zg_helpers_require_arg "$target" "worktree or branch name" || return 1

    local dir
    if ! dir="$(zg_helpers_resolve_worktree "$target")"; then
        zg_helpers_report_worktree_not_found "$target"
        return 1
    fi

    zg_helpers_request_cd "$dir" "worktree: $target"
}

# Resolve worktree directory from name or branch (prints path)
zg_core_path() {
    local target="${1:-}"
    zg_helpers_require_arg "$target" "worktree or branch name" || return 1

    if ! zg_helpers_resolve_worktree "$target"; then
        zg_helpers_report_worktree_not_found "$target"
        return 1
    fi
}

# --- Remove worktree (keep branch) ---
zg_core_remove() {
    local wtree="${1:-}"
    local force="false"

    # Accept --force before or after the worktree name
    if [[ "$wtree" == "--force" ]]; then
        force="true"
        wtree="${2:-}"
        [[ "$wtree" != "--force" ]] || wtree=""
    elif [[ "${2:-}" == "--force" ]]; then
        force="true"
    fi
    zg_helpers_require_arg "$wtree" "worktree name" || return 1

    local dir
    if ! dir="$(zg_helpers_resolve_worktree "$wtree")"; then
        zg_helpers_report_worktree_not_found "$wtree"
        return 1
    fi

    # Avoid operating inside the target worktree
    if zg_helpers_inside_dir "$dir"; then
        echo "❌ You are inside the '$wtree' worktree. Switch away before removing." >&2
        return 1
    fi

    if [[ "$force" == "false" ]]; then
        local branch
        # An unreadable worktree is refused rather than guessed at; git can't
        # remove one whose .git link is broken either, even with --force.
        branch="$(zg_helpers_worktree_branch "$dir")" || return 1
        zg_helpers_guard_protected "$wtree" "$dir" "$branch" || return 1
        zg_helpers_guard_nested "$wtree" "$dir" || return 1
    fi

    # Warn if dirty when not forced
    if [[ "$force" == "false" ]]; then
        if ! git -C "$dir" diff --quiet --ignore-submodules --; then
            echo "⚠️ Worktree '$wtree' has uncommitted changes. Use --force to override."
        fi
        local gitpath
        gitpath="$(git -C "$dir" rev-parse --git-path .)"
        if [[ -e "$gitpath/MERGE_HEAD" || -e "$gitpath/CHERRY_PICK_HEAD" || -e "$gitpath/REBASE_HEAD" ]]; then
            echo "⚠️ A merge/rebase/cherry-pick is in progress. Use --force to override."
        fi

        # Safe prompt under set -e
        if ! read -p "Remove worktree '$wtree'? (y/N): " -n 1 -r; then
            echo
            echo "Operation cancelled."
            return 1
        fi
        echo
        if [[ ! "$REPLY" =~ ^[Yy]$ ]]; then
            echo "Operation cancelled."
            return 1
        fi
    fi

    # Remove (pass --force to git if requested)
    if [[ "$force" == "true" ]]; then
        if git worktree remove --force "$dir"; then
            echo "🗑️ Removed worktree (forced): $wtree"
            return 0
        else
            echo "❌ Failed to remove worktree (forced): $wtree" >&2
            return 1
        fi
    else
        if git worktree remove "$dir"; then
            echo "🗑️ Removed worktree: $wtree"
            return 0
        else
            echo "❌ Failed to remove worktree: $wtree" >&2
            return 1
        fi
    fi
}



# --- Decide whether remove merged may remove a worktree ---
# Usage: zg_core__merged_candidate <branch> <dir> <base>
# The one place for the eligibility rules: the list shown before the prompt and
# the sweep both call it. Returns 0 if the worktree can be removed, 1 if it is to
# be skipped, 2 if finalize would refuse it or hit another worktree (counts as a
# failure).
# Prints why not, except for a branch that just isn't merged.
zg_core__merged_candidate() {
    local branch="$1" dir="$2" base="$3" sm_status git_dir nested current target target_real="" dir_real

    # A detached worktree has no branch to test for being merged.
    if [[ -z "$branch" ]]; then
        echo "⏭️  Skipping detached worktree: $(basename "$dir") ($dir)"
        return 1
    fi
    if zg_helpers_dir_is_protected "$branch" "$dir"; then
        echo "🛡️  Skipping protected: $branch"
        return 1
    fi
    # Full ref: a tag or local branch named origin/main would win over the short one.
    git merge-base --is-ancestor "refs/heads/$branch" "refs/remotes/$base" || return 1

    # Without its .git file, git run in there would answer for whatever repo is
    # around it (the main checkout, for zg's own worktree dir).
    if [[ ! -e "$dir/.git" ]]; then
        echo "❌ Not finalizing $branch: its worktree has no .git file ($dir). Try: git worktree repair" >&2
        return 2
    fi

    # <branch> was read before the prompt, and finalize acts on whatever is
    # checked out now. (A worktree git can't read is left to the busy check.)
    if current="$(git -C "$dir" branch --show-current 2>/dev/null)" && [[ "$current" != "$branch" ]]; then
        echo "⏭️  Skipping $branch: its worktree has switched to ${current:-a detached HEAD} ($dir). Run zg remove merged again."
        return 1
    fi

    # finalize resolves by name, and a directory named after the branch wins
    # (ADR 0001). If that is a different worktree, finalizing would force-remove
    # the wrong one, so leave this branch for the user. Physical paths, so
    # symlinked prefixes (macOS /var) still match. A cd failure (the directory
    # vanished meanwhile) just means no match. Checked before the skips below:
    # they suggest zg commands that take the name, so would hit the wrong one too.
    target="$(zg_helpers_resolve_worktree "$branch")" || target=""
    if [[ -n "$target" ]]; then target_real="$(cd "$target" 2>/dev/null && pwd -P)" || target_real=""; fi
    dir_real="$(cd "$dir" 2>/dev/null && pwd -P)" || dir_real="$dir"
    if [[ "$target_real" != "$dir_real" ]]; then
        echo "❌ Not finalizing $branch: its name resolves to ${target:-nothing}, not $dir." >&2
        return 2
    fi

    # finalize --force skips the dirty and in-progress guards, and the sweep
    # reaches worktrees other tools made (a fresh branch with no commits counts
    # as merged), so never hand it one holding work.
    if zg_helpers_worktree_busy "$dir"; then
        echo "⏭️  Skipping $branch: uncommitted work or a merge/rebase in progress, or git can't read it ($dir). Finalize it by hand: zg finalize $branch"
        return 1
    fi
    # Removing a directory also deletes any worktree nested in it. The busy check
    # can't see one in an ignored directory, whatever work it holds.
    if ! nested="$(zg_helpers_nested_worktree "$dir")"; then
        echo "⏭️  Skipping $branch: git can't list the worktrees inside it ($dir)."
        return 1
    fi
    if [[ -n "$nested" ]]; then
        echo "⏭️  Skipping $branch: another worktree is inside it ($nested). Remove or move that one first."
        return 1
    fi
    # git refuses to remove a worktree with an initialized submodule; forcing
    # deletes the submodule's git dir with any unpushed commits or stashes, and
    # the busy check above can't see those (#38). If git can't list the
    # submodules, skip too rather than risk that. A submodule that was
    # deinitialized, or is gone from this branch, still has its git dir in modules/.
    if ! sm_status="$(git -C "$dir" submodule status 2>/dev/null)"; then
        echo "⏭️  Skipping $branch: git can't read its submodules ($dir). Check them, then: zg remove $branch --force"
        return 1
    fi
    git_dir="$(git -C "$dir" rev-parse --absolute-git-dir 2>/dev/null)" || git_dir=""
    if [[ -n "$git_dir" && -d "$git_dir/modules" ]] || printf '%s' "$sm_status" | grep -qv '^-'; then
        echo "⏭️  Skipping $branch: it has an initialized submodule (or the git dir of a former one), which removing would discard with any unpushed commits or stashes ($dir). If that's fine: zg remove $branch --force"
        return 1
    fi
    # finalize refuses the worktree the user is in, and git a locked one, even
    # with --force.
    if zg_helpers_inside_dir "$dir"; then
        echo "❌ Not finalizing $branch: you are inside its worktree ($dir). Switch away first." >&2
        return 2
    fi
    if [[ -n "$git_dir" && -e "$git_dir/locked" ]]; then
        echo "❌ Not finalizing $branch: its worktree is locked. To allow it: git worktree unlock \"$dir\"" >&2
        return 2
    fi
}

# --- Remove worktrees whose branches are merged into the default branch ---
zg_core_remove_merged() {
    local force="false" arg

    # As in prune trees: an ignored argument (say --dry-run) would mislead.
    for arg in "$@"; do
        if [[ "$arg" == "--force" && "$force" == "false" ]]; then
            force="true"
        else
            echo "❌ Error: Unknown argument: $arg (usage: zg remove merged [--force])" >&2
            return 1
        fi
    done

    # Fresh remote info
    zg_helpers_fetch_origin || return 1
    local base="origin/$ZWEIG_DEFAULT_BRANCH"
    # Without it no branch can be tested, which must not read as "none merged".
    if ! git rev-parse --verify --quiet "refs/remotes/$base^{commit}" >/dev/null; then
        echo "❌ Error: $base not found; can't tell which branches are merged." >&2
        return 1
    fi

    local branches dirs i branch dir verdict rc=0
    # A worktree with a missing directory is only warned about (rc 2): there is
    # nothing on disk to remove, and `zg prune metadata` cleans it up.
    zg_helpers_load_worktrees branches dirs || rc=$?
    [[ $rc -ne 1 ]] || return 1

    echo "🧹 Checking for worktrees merged into $base ..."

    # One confirmation when not forced, and only if something can be removed: list
    # the candidates first so a no-op run never prompts (or fails when declined).
    # Quiet: the sweep below re-checks everything and gives the reasons.
    local listed=()
    if [[ "$force" == "false" ]]; then
        for ((i = 0; i < ${#dirs[@]}; i++)); do
            if zg_core__merged_candidate "${branches[i]}" "${dirs[i]}" "$base" >/dev/null 2>&1; then
                listed[i]="${branches[i]}"
            fi
        done
        if [[ ${#listed[@]} -eq 0 ]]; then
            echo "No removable worktrees merged into $base; nothing to remove."
        else
            echo "Worktrees merged into $base:"
            printf '  %s\n' "${listed[@]}"
            if ! read -p "Remove ALL merged worktrees? (y/N): " -n 1 -r; then
                echo; echo "Operation cancelled."; return 1
            fi
            echo
            [[ "$REPLY" =~ ^[Yy]$ ]] || { echo "Operation cancelled."; return 1; }
        fi
    fi

    local removed=0 skipped=0 failed=0

    for ((i = 0; i < ${#dirs[@]}; i++)); do
        branch="${branches[i]}" dir="${dirs[i]}" verdict=0
        zg_core__merged_candidate "$branch" "$dir" "$base" || verdict=$?
        case $verdict in
            0) ;;
            1) skipped=$((skipped + 1)); continue ;;
            *) failed=$((failed + 1)); continue ;;
        esac
        # Things may have changed since the list was shown: never remove a
        # worktree the user wasn't asked about.
        if [[ "$force" == "false" && -z "${listed[i]:-}" ]]; then
            echo "⏭️  Skipping $branch: it only became removable after the check above. Run zg remove merged again."
            skipped=$((skipped + 1)); continue
        fi
        echo "🔥 $branch is merged into $base. Finalizing..."
        if zg_core__finalize "$base" "$branch" --force; then
            removed=$((removed + 1))
        else
            # Relies on git's and finalize's messages having been printed above.
            echo "❌ Could not fully finalize $branch (see above)" >&2
            failed=$((failed + 1))
        fi
    done

    if [[ $failed -eq 0 ]]; then
        echo "✅ remove-merged complete — removed: $removed, skipped: $skipped, failed: $failed"
    else
        echo "⚠️ remove-merged finished with failures — removed: $removed, skipped: $skipped, failed: $failed" >&2
    fi
    [[ $rc -ne 2 ]] || echo "⚠️ Worktrees with a missing directory were not checked (see warnings above)." >&2
    [[ $failed -eq 0 ]] || return 1
}


# --- Rebuild worktree (remove then re-add the same branch at the same path) ---
zg_core_rebuild() {
    local wtree="${1:-}"
    local force="false"

    # --force on its own is the flag with the name missing, not a name.
    [[ "$wtree" != "--force" || -n "${2:-}" ]] || wtree=""
    zg_helpers_require_arg "$wtree" "worktree name" || return 1
    [[ ${2:-} == "--force" ]] && force="true"

    local dir branch
    if ! dir="$(zg_helpers_resolve_worktree "$wtree")"; then
        zg_helpers_report_worktree_not_found "$wtree"
        return 1
    fi
    branch="$(zg_helpers_worktree_branch "$dir")" || return 1
    if [[ -z "$branch" ]]; then
        echo "❌ Worktree '$wtree' has a detached HEAD; nothing to rebuild from." >&2
        return 1
    fi

    # git won't check a branch out twice, so the re-add would fail after the
    # directory is gone. Two worktrees only share a branch through git's own
    # --force. One whose directory is missing still holds its branch for git.
    # shellcheck disable=SC2034  # line_head is not needed here
    local listing line line_branch line_head line_path
    if ! listing="$(zg_helpers_list_worktrees --all)"; then
        echo "❌ Error: Could not list worktrees." >&2
        return 1
    fi
    while IFS= read -r line; do
        zg_helpers_split_worktree_line "$line" line_branch line_head line_path
        [[ "$line_branch" == "$branch" ]] || continue
        [[ "$line_path" != "$dir" && ! "$line_path" -ef "$dir" ]] || continue
        echo "❌ Branch '$branch' is also checked out at $line_path; git would refuse to re-add '$wtree'." >&2
        if [[ -d "$line_path" ]]; then
            echo "   Remove that worktree or switch it to another branch first." >&2
        else
            echo "   Its directory is missing. Try: zg prune metadata" >&2
        fi
        return 1
    done <<<"$listing"

    # The marker goes with the directory; put it back after the re-add.
    local protected="false"
    [[ ! -f "$dir/.protected" ]] || protected="true"

    # Delegate validations (inside check, protection, prompt) to remove. remove
    # returns 1 when its prompt is declined, so rebuild stops before re-adding.
    if [[ "$force" == "true" ]]; then
        zg_core_remove "$wtree" --force || return $?
    else
        zg_core_remove "$wtree" || return $?
    fi
    local root_dir
    root_dir="$(zg__control_root)" || root_dir="$(git rev-parse --show-toplevel)"
    git worktree add "$dir" "$branch" || {
        if zg_helpers_warn_if_added "$dir" "$branch"; then
            [[ "$protected" == "false" ]] || touch "$dir/.protected"
            return 1
        fi
        echo "❌ Error: Failed to re-add worktree for '$branch' at $dir." >&2
        echo "   The old worktree was already removed; the branch is kept. Recover with:" >&2
        echo "   git worktree add \"$dir\" \"$branch\"" >&2
        return 1
    }
    [[ "$protected" == "false" ]] || touch "$dir/.protected"
    zg_helpers_seed_worktree "$dir" "$root_dir"

    echo "🔧 Rebuilt worktree: $wtree"
}


# --- Finalize branch after merge ---
zg_core_finalize() {
  zg_core__finalize "" "$@"
}

# Internal (not a command): finalize, also for callers that fetched already.
# Usage: zg_core__finalize <merged-base|""> <branch> [--force]
# A merged-base (origin/<default>, just fetched) skips the fetch, so a bulk sweep
# fetches origin once, and lets a branch fully contained in it be deleted even if
# the local default branch is behind.
zg_core__finalize() {
  local merged_base="$1"; shift
  local target="${1:-}"
  local force="false"

  # --force on its own is the flag with the name missing, not a name.
  [[ "$target" != "--force" || -n "${2:-}" ]] || target=""
  zg_helpers_require_arg "$target" "branch name" || return 1
  [[ ${2:-} == "--force" ]] && force="true"

  # Find the worktree first: the guards below need its real branch. It may be
  # gone already; finalize then only deletes the branch named <target>, unless
  # that is the default branch.
  local dir="" branch="$target"
  if dir="$(zg_helpers_resolve_worktree "$target")"; then
    # Avoid operating inside the target worktree
    if zg_helpers_inside_dir "$dir"; then
      echo "❌ You are inside the '$target' worktree. Switch away before finalizing." >&2
      return 1
    fi
    # A directory-name match may hold a differently named branch (e.g. migrated
    # feature__foo): act on the branch actually checked out there. A detached
    # worktree has none, so no branch is deleted.
    branch="$(zg_helpers_worktree_branch "$dir")" || return 1
  fi

  # A branch is deleted only if it exists locally and is not the default branch
  # (never deleted, not even with --force).
  local delete_branch="false"
  if [[ -n "$branch" && "$branch" != "$ZWEIG_DEFAULT_BRANCH" ]] \
    && git show-ref --verify --quiet "refs/heads/$branch"; then
    delete_branch="true"
  fi

  # Without a worktree, finalize can only delete a branch: nothing to do for the
  # default branch, and an unknown name fails.
  if [[ -z "$dir" && "$delete_branch" == "false" ]]; then
    if [[ "$branch" == "$ZWEIG_DEFAULT_BRANCH" ]]; then
      echo "ℹ️ Nothing to finalize: the default branch '$branch' is never deleted."
      return 0
    fi
    echo "❌ No worktree or local branch named '$target'" >&2
    return 1
  fi

  # Protected worktrees, and the default branch wherever it is checked out,
  # require --force
  if [[ "$force" == "false" ]]; then
    zg_helpers_guard_protected "$target" "$dir" "$branch" || return 1
    [[ -z "$dir" ]] || zg_helpers_guard_nested "$target" "$dir" || return 1
  fi

  # Safe confirmation, describing what will actually happen. A worktree holding
  # the default branch never gets here: the guard above requires --force.
  if [[ "$force" == "false" ]]; then
    local action
    if [[ -z "$dir" ]]; then
      action="delete local branch '$branch' (no worktree)"
    elif [[ -z "$branch" ]]; then
      action="remove worktree $dir (detached; no branch to delete)"
    elif [[ "$delete_branch" == "true" ]]; then
      action="remove worktree $dir and delete local branch '$branch'"
    else
      action="remove worktree $dir (no local branch '$branch' to delete)"
    fi
    if ! read -p "Finalize '$target': $action? (y/N): " -n 1 -r; then
      echo; echo "Operation cancelled."; return 1
    fi
    echo
    [[ "$REPLY" =~ ^[Yy]$ ]] || { echo "Operation cancelled."; return 1; }
  fi

  # Fresh remote info, only when a branch will be deleted. Done before the
  # worktree is removed so a failed fetch changes nothing.
  if [[ "$delete_branch" == "true" && -z "$merged_base" ]]; then
    zg_helpers_fetch_origin || return 1
  fi

  # Remove worktree (respect --force)
  if [[ -n "$dir" ]]; then
    if [[ "$force" == "true" ]]; then
      git worktree remove --force "$dir" || { echo "❌ Failed to force-remove worktree: $target" >&2; return 1; }
    else
      git worktree remove "$dir" || { echo "❌ Failed to remove worktree: $target" >&2; return 1; }
    fi
  fi

  if [[ "$delete_branch" == "true" ]]; then
    # git may refuse for more than one reason (not fully merged, checked out in
    # another worktree, ...) and prints its own error first. Any worktree was
    # removed above, so report a partial finalize and fail rather than claim
    # success.
    # -d compares with the upstream or the current HEAD, so it refuses a branch
    # merged on origin when the local default branch is behind. Use -D only if
    # the branch has no commit that merged_base lacks, checked at the last moment.
    local delete_flag="-d"
    if [[ -n "$merged_base" ]] && git merge-base --is-ancestor "refs/heads/$branch" "refs/remotes/$merged_base"; then
      delete_flag="-D"
    fi
    if ! git branch "$delete_flag" "$branch"; then
      if [[ -n "$dir" ]]; then
        echo "⚠️ Removed worktree '$target' but kept branch '$branch': git refused to delete it (see above). If it is only unmerged: git branch -D $branch" >&2
      else
        echo "⚠️ Kept branch '$branch': git refused to delete it (see above). If it is only unmerged: git branch -D $branch" >&2
      fi
      return 1
    fi
  elif [[ -z "$branch" ]]; then
    echo "✅ Removed detached worktree '$target'."
    return 0
  elif [[ "$branch" == "$ZWEIG_DEFAULT_BRANCH" ]]; then
    echo "✅ Removed worktree '$target'; kept the default branch '$branch'."
    return 0
  else
    echo "✅ Removed worktree '$target'; no local branch '$branch' to delete."
    return 0
  fi

  echo "✅ Finalized and cleaned up: $target"
}
