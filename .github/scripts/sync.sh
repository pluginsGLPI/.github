#!/usr/bin/env bash
# Applies sync/settings.json and sync/branch-protection.json, enables release immutability and security features, creates or updates sync/labels.json labels, propagates sync/files/, propagates sync/files-public/ to public repositories and removes it from private ones, propagates sync/files-transifex/ to repositories with a .tx/config file, and removes sync/delete.txt paths in every repository tagged with the sync topic through a pull request.
# This repository only gets the settings, security features and branch protection.
# Requires a sync app installation token in GH_TOKEN (administration, contents, pull requests and workflows write access); DRY_RUN=true only prints the changes.
set -euo pipefail

root_dir="$(cd "$(dirname "$0")/../.." && pwd)"
files_dir="$root_dir/sync/files"
# Only for public repositories, removed from private ones
public_files_dir="$root_dir/sync/files-public"
# Only for repositories synchronized with Transifex, never removed
transifex_files_dir="$root_dir/sync/files-transifex"
settings_file="$root_dir/sync/settings.json"
protection_file="$root_dir/sync/branch-protection.json"
labels_file="$root_dir/sync/labels.json"
# Maintenance branches protected like the default branch, e.g. 11.0/bugfixes
bugfixes_pattern='^[0-9.]+/bugfixes$'
branch="sync/org-files"
dry_run="${DRY_RUN:-false}"
owner="${GITHUB_REPOSITORY_OWNER:-pluginsGLPI}"
topic="sync-org-files"
self_repo="${GITHUB_REPOSITORY:-$owner/.github}"
ci_file=".github/workflows/continuous-integration.yml"
default_glpi_version="12.0.x"
work_dir="$(mktemp -d)"
trap 'rm -rf "$work_dir"' EXIT

# Enables a repository feature exposing GET and PUT on repos/{repo}/{feature}, skipped when already enabled (e.g. enforced by the organization)
enable_feature() {
    local repo="$1" feature="$2" response
    # vulnerability-alerts answers an empty 204 when enabled and 404 when disabled, others return an enabled flag
    if response="$(gh api "repos/$repo/$feature" 2>/dev/null)" && [[ -z "$response" || "$(jq -r .enabled <<< "$response")" == "true" ]]; then
        return
    fi
    if [[ "$dry_run" == "true" ]]; then
        echo "$repo: $feature would be enabled"
    else
        gh api --method PUT "repos/$repo/$feature" --silent
        echo "$repo: $feature enabled"
    fi
}

mapfile -t synced_files < <(cd "$files_dir" && find . -type f)
mapfile -t public_files < <(cd "$public_files_dir" && find . -type f)
mapfile -t transifex_files < <(cd "$transifex_files_dir" && find . -type f)
repos="$(gh repo list "$owner" --topic "$topic" --no-archived --limit 1000 --json nameWithOwner --jq '.[].nameWithOwner')"
repos="$(printf '%s\n%s\n' "$self_repo" "$repos" | awk 'NF && !seen[$0]++')"
# The app installation bounds the sync: a public tagged repository outside it would fail every write and stop the run
accessible="$(gh api "installation/repositories?per_page=100" --paginate --jq '.repositories[].full_name')"
repos="$(awk 'NR == FNR { accessible[tolower($0)]; next } tolower($0) in accessible { print; next } { print $0 ": skipped, not accessible to the sync app" > "/dev/stderr" }' \
    <(printf '%s\n' "$accessible") <(printf '%s\n' "$repos"))"
mapfile -t deleted_paths < <(grep -v -e '^#' -e '^$' "$root_dir/sync/delete.txt")
mapfile -t maintained_list < <(grep -v -e '^#' -e '^$' "$root_dir/sync/maintained-branches.txt")
while read -r repo; do
    [[ -z "$repo" ]] && continue
    name="${repo#*/}"
    repo_dir="$work_dir/$name"

    repo_json="$(gh api "repos/$repo")"
    # Merge settings are hidden from tokens without contents write, such as the read-only pull request dry run token: settings missing from the response count as applied
    if [[ "$dry_run" == "true" && "$(jq '.allow_merge_commit == null' <<< "$repo_json")" == "true" ]]; then
        if [[ -z "${hidden_settings_reported:-}" ]]; then
            echo "merge settings not visible with a read-only token, skipped"
            hidden_settings_reported="true"
        fi
        repo_json="$(jq --slurpfile wanted "$settings_file" '$wanted[0] + with_entries(select(.value != null))' <<< "$repo_json")"
    fi
    # The API rejects a commit title or message sent without its counterpart
    settings_diff="$(jq -c --slurpfile wanted "$settings_file" '
        . as $current | $wanted[0] as $wanted
        | ($wanted | with_entries(select(.value != $current[.key]))) as $diff
        | reduce (["squash_merge_commit_title", "squash_merge_commit_message"], ["merge_commit_title", "merge_commit_message"]) as $pair
            ($diff; if any($pair[]; in($diff)) then . + ($wanted | with_entries(select(.key | IN($pair[])))) else . end)
    ' <<< "$repo_json")"
    if [[ "$settings_diff" != "{}" ]]; then
        if [[ "$dry_run" == "true" ]]; then
            echo "$repo: settings that would be applied: $settings_diff"
        else
            gh api --method PATCH "repos/$repo" --input - --silent <<< "$settings_diff"
            echo "$repo: settings applied: $settings_diff"
        fi
    fi
    # Security updates require vulnerability alerts, private vulnerability reporting only exists on public repositories
    features=(immutable-releases vulnerability-alerts automated-security-fixes)
    # Secret scanning is only free on public repositories, push protection requires it
    analyses=()
    is_public="false"
    if [[ "$(jq -r .visibility <<< "$repo_json")" == "public" ]]; then
        is_public="true"
        features+=(private-vulnerability-reporting)
        analyses=(secret_scanning secret_scanning_push_protection)
    fi
    for feature in "${features[@]}"; do
        enable_feature "$repo" "$feature"
    done
    for analysis in "${analyses[@]}"; do
        if [[ "$(jq -r --arg analysis "$analysis" '.security_and_analysis[$analysis].status' <<< "$repo_json")" == "enabled" ]]; then
            continue
        fi
        if [[ "$dry_run" == "true" ]]; then
            echo "$repo: $analysis would be enabled"
        else
            jq -n --arg analysis "$analysis" '{security_and_analysis: {($analysis): {status: "enabled"}}}' \
                | gh api --method PATCH "repos/$repo" --input - --silent
            echo "$repo: $analysis enabled"
        fi
    done

    mapfile -t protected_branches < <(
        jq -r .default_branch <<< "$repo_json"
        gh api "repos/$repo/branches?per_page=100" --paginate --jq ".[].name | select(test(\"$bugfixes_pattern\"))"
    )
    # Listed in sync/maintained-branches.txt, Dependabot targets
    maintained_branches=()
    for protected_branch in "${protected_branches[@]}"; do
        # Reads the protection in its PUT shape ({enabled: x} flags unwrapped, extra fields dropped), {} when the branch is not protected
        protection_url="repos/$repo/branches/$protected_branch/protection"
        protection_json="$(gh api "$protection_url" 2>/dev/null)" || protection_json='{}'
        if [[ " ${maintained_list[*]} " == *" $protected_branch "* ]]; then
            maintained_branches+=("$protected_branch")
        fi
        protection_diff="$(jq -r --slurpfile wanted "$protection_file" '
            def shape($w): if ($w | type) == "object" then (. // {}) as $c | reduce ($w | keys[]) as $k ({}; .[$k] = ($c[$k] | shape($w[$k])))
                elif type == "object" and has("enabled") then .enabled
                else . end;
            $wanted[0] as $wanted | shape($wanted) as $current
            | [$wanted | keys[] | select($wanted[.] != $current[.])] | join(", ")
        ' <<< "$protection_json")"
        if [[ -n "$protection_diff" ]]; then
            if [[ "$dry_run" == "true" ]]; then
                echo "$repo: $protected_branch protection would be applied ($protection_diff)"
            else
                gh api --method PUT "$protection_url" --input "$protection_file" --silent
                echo "$repo: $protected_branch protection applied ($protection_diff)"
            fi
        fi
    done
    # Synced files are plugin specific and sync/delete.txt would remove the organization defaults
    if [[ "$repo" == "$self_repo" ]]; then
        continue
    fi

    # Label names are case insensitive, extra labels of the repository are kept; keys are sorted and a null description is empty so unchanged labels compare equal
    current_labels="$(gh api "repos/$repo/labels?per_page=100" --paginate --jq '.[] | {name, color, description: (.description // "")}' | jq -s .)"
    while read -r label; do
        current_label="$(jq -cS --argjson label "$label" 'map(select((.name | ascii_downcase) == ($label.name | ascii_downcase)))[0] // empty' <<< "$current_labels")"
        if [[ -z "$current_label" ]]; then
            method="POST" url="repos/$repo/labels" action="created" body="$label"
        elif [[ "$current_label" != "$label" ]]; then
            method="PATCH" url="repos/$repo/labels/$(jq -r '.name | @uri' <<< "$current_label")" action="updated"
            body="$(jq -c '{new_name: .name, color, description}' <<< "$label")"
        else
            continue
        fi
        if [[ "$dry_run" == "true" ]]; then
            echo "$repo: label would be $action: $label"
        else
            gh api --method "$method" "$url" --input - --silent <<< "$body"
            echo "$repo: label $action: $label"
        fi
    done < <(jq -cS '.[] | {name, color, description: (.description // "")}' "$labels_file")

    git clone --quiet --depth 1 "https://x-access-token:${GH_TOKEN}@github.com/${repo}.git" "$repo_dir"
    default_branch="$(git -C "$repo_dir" rev-parse --abbrev-ref HEAD)"
    git -C "$repo_dir" checkout --quiet -b "$branch"

    # Keep the GLPI version targeted by the repository, plugins migrate at their own pace; strict format since the value is injected into a sed script
    glpi_version="$(grep -oP 'glpi-version:\s*"\K[0-9]+\.[0-9]+\.(x|[0-9]+)(?=")' "$repo_dir/$ci_file" 2>/dev/null | head -n 1 || true)"
    # Skips "${{ matrix.glpi-version }}" expressions
    raw_glpi_version="$(grep -oP 'glpi-version:\s*"\K[^"$][^"]*' "$repo_dir/$ci_file" 2>/dev/null | head -n 1 || true)"
    if [[ -z "$glpi_version" && -n "$raw_glpi_version" ]]; then
        echo "$repo: unsupported glpi-version \"$raw_glpi_version\", falling back to $default_glpi_version"
    fi
    # Keep the plugin specific inputs and secrets of the ci job, written after its last common input
    ci_extra="$(sed '1,/db-image: "\${{ matrix.db-image }}"/d' "$repo_dir/$ci_file" 2>/dev/null || true)"
    # Keep the action references of the repository, its Dependabot updates them on every branch without conflicting with this pull request
    pins_dir="$work_dir/$name-pins"
    for file in "${synced_files[@]}" "${public_files[@]}" "${transifex_files[@]}"; do
        if [[ -s "$repo_dir/$file" ]]; then
            mkdir -p "$pins_dir/$(dirname "$file")"
            cp "$repo_dir/$file" "$pins_dir/$file"
        fi
    done
    cp -r "$files_dir/." "$repo_dir/"
    repo_files=("${synced_files[@]}")
    repo_deleted_paths=("${deleted_paths[@]}")
    if [[ "$is_public" == "true" ]]; then
        cp -r "$public_files_dir/." "$repo_dir/"
        repo_files+=("${public_files[@]}")
    else
        repo_deleted_paths+=("${public_files[@]}")
    fi
    if [[ -f "$repo_dir/.tx/config" ]]; then
        cp -r "$transifex_files_dir/." "$repo_dir/"
        repo_files+=("${transifex_files[@]}")
    fi
    for file in "${repo_files[@]}"; do
        sed -i -e "s/{PLUGIN}/${name}/g" -e "s/{GLPI_VERSION}/${glpi_version:-$default_glpi_version}/g" "$repo_dir/$file"
        if [[ -f "$pins_dir/$file" ]]; then
            # Replaces everything after "action@" with the repository value, version comment included, unless the template version is higher
            awk '
                # Version from the "# vX.Y.Z" comment, else from a "@vN" tag, empty when unknown
                function version(ref, v) {
                    if (match(ref, /# v?[0-9]+(\.[0-9]+)*/)) {
                        v = substr(ref, RSTART + 2, RLENGTH - 2)
                    } else if (match(ref, /^v?[0-9]+(\.[0-9]+)*"/)) {
                        v = substr(ref, RSTART, RLENGTH - 1)
                    }
                    sub(/^v/, "", v)
                    return v
                }
                function at_least(a, b, x, y, n, i) {
                    n = split(a, x, ".")
                    if (split(b, y, ".") > n) { n = split(b, y, ".") }
                    for (i = 1; i <= n; i++) {
                        if (x[i] + 0 != y[i] + 0) { return x[i] + 0 > y[i] + 0 }
                    }
                    return 1
                }
                match($0, /uses: "[^"@]+@/) {
                    prefix = substr($0, 1, RSTART + RLENGTH - 1)
                    action = substr($0, RSTART, RLENGTH)
                    ref = substr($0, RSTART + RLENGTH)
                    if (FNR == NR) { pins[action] = ref; next }
                    if (action in pins) {
                        pinned = version(pins[action])
                        template = version(ref)
                        if (pinned != "" && template != "" && at_least(pinned, template)) { $0 = prefix pins[action] }
                    }
                }
                FNR != NR { print }
            ' "$pins_dir/$file" "$repo_dir/$file" > "$work_dir/pinned"
            cat "$work_dir/pinned" > "$repo_dir/$file"
        fi
    done
    if [[ -n "$ci_extra" ]]; then
        printf '%s\n' "$ci_extra" >> "$repo_dir/$ci_file"
    fi
    # Dependabot fails every run on a missing package.json
    if [[ ! -f "$repo_dir/package.json" ]]; then
        awk 'BEGIN { RS = ""; ORS = "" } !/package-ecosystem: "npm"/ { printf "%s%s", sep, $0; sep = "\n\n" } END { print "\n" }' \
            "$repo_dir/.github/dependabot.yml" > "$work_dir/dependabot.yml"
        mv "$work_dir/dependabot.yml" "$repo_dir/.github/dependabot.yml"
    fi
    # Dependabot only targets the default branch, duplicate every entry for the maintained branches
    if [[ ${#maintained_branches[@]} -gt 0 ]]; then
        awk -v branches="${maintained_branches[*]}" '
            BEGIN { RS = ""; ORS = "" }
            { entries[NR] = $0; printf "%s%s", sep, $0; sep = "\n\n" }
            END {
                count = split(branches, targets, " ")
                for (i = 1; i <= count; i++) {
                    for (j = 1; j <= NR; j++) {
                        entry = entries[j]
                        sub(/^version: [^\n]*\nupdates:\n/, "", entry)
                        sub(/  # [^\n]*/, "& (" targets[i] ")", entry)
                        sub(/- package-ecosystem: "[^"]*"/, "&\n    target-branch: \"" targets[i] "\"", entry)
                        printf "\n\n%s", entry
                    }
                }
                print "\n"
            }' "$repo_dir/.github/dependabot.yml" > "$work_dir/dependabot.yml"
        mv "$work_dir/dependabot.yml" "$repo_dir/.github/dependabot.yml"
    fi
    for path in "${repo_deleted_paths[@]}"; do
        git -C "$repo_dir" rm -r --quiet --ignore-unmatch -- "$path"
    done

    git -C "$repo_dir" add --all
    if git -C "$repo_dir" diff --cached --quiet; then
        echo "$repo: up to date"
        continue
    fi

    if [[ "$dry_run" == "true" ]]; then
        echo "$repo: changes that would be proposed"
        git -C "$repo_dir" --no-pager diff --cached
        continue
    fi

    git -C "$repo_dir" \
        -c user.name="github-actions[bot]" \
        -c user.email="41898282+github-actions[bot]@users.noreply.github.com" \
        commit --quiet --message "Sync organization files"
    git -C "$repo_dir" push --quiet --force origin "$branch"

    if [[ "$(gh pr view "$branch" --repo "$repo" --json state --jq .state 2>/dev/null)" == "OPEN" ]]; then
        echo "$repo: pull request updated"
    else
        gh pr create --repo "$repo" --base "$default_branch" --head "$branch" \
            --title "Sync organization files" \
            --body "Automated update from https://github.com/${GITHUB_REPOSITORY:-pluginsGLPI/.github}/tree/main/sync. Do not edit these files in this repository, change them in the source instead."
    fi
done <<< "$repos"
