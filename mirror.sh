#!/bin/bash

# Parameter parsing
GITHUB_USER="$1"
GITHUB_TOKEN="$2"
GITEA_URL="$3"
GITEA_USER="$4"
GITEA_TOKEN="$5"
WORK_DIR="$6"
SKIP_REPOS="$7"
STATS_FILE="$8"

# Initialize stats
init_stats() {
    cat > "$STATS_FILE" << EOF
{
    "total_repos": 0,
    "processed": 0,
    "skipped": 0,
    "success": 0,
    "failed": 0,
    "start_time": "$(date '+%Y-%m-%d %H:%M:%S')",
    "end_time": "",
    "details": {
        "skipped_repos": [],
        "success_repos": [],
        "failed_repos": []
    }
}
EOF
}

# Update numeric/array stats
update_stats() {
    local key="$1"
    local value="$2"
    local type="$3"  # number or array

    if [ "$type" = "array" ]; then
        jq --arg value "$value" \
            ".details.$key += [\$value]" "$STATS_FILE" > "$STATS_FILE.tmp"
    else
        jq --arg key "$key" --argjson value "$value" \
            ".$key = \$value" "$STATS_FILE" > "$STATS_FILE.tmp"
    fi
    mv "$STATS_FILE.tmp" "$STATS_FILE"
}

# Update end timestamp
finish_stats() {
    jq --arg time "$(date '+%Y-%m-%d %H:%M:%S')" \
        '.end_time = $time' "$STATS_FILE" > "$STATS_FILE.tmp"
    mv "$STATS_FILE.tmp" "$STATS_FILE"
}

# Fetch a single page of GitHub owner repositories.
fetch_repos_page() {
    local page="$1"
    curl -s -H "Authorization: token $GITHUB_TOKEN" \
        "https://api.github.com/user/repos?per_page=100&type=owner&page=$page"
}

# Collect all repositories with pagination.
# Output format: repo_name<TAB>repo_private
collect_all_repos() {
    local page=1
    local all_repos=""

    while true; do
        local page_data
        page_data="$(fetch_repos_page "$page")"

        if ! echo "$page_data" | jq -e 'type == "array"' >/dev/null 2>&1; then
            echo "GitHub API returned an invalid response on page $page." >&2
            echo "$page_data" >&2
            return 1
        fi

        local count
        count="$(echo "$page_data" | jq 'length')"
        if [ "$count" -eq 0 ]; then
            break
        fi

        local page_repos
        page_repos="$(echo "$page_data" | jq -r '.[] | "\(.name)\t\(.private)"')"
        if [ -n "$page_repos" ]; then
            if [ -z "$all_repos" ]; then
                all_repos="$page_repos"
            else
                all_repos="$all_repos"$'\n'"$page_repos"
            fi
        fi

        page=$((page + 1))
    done

    [ -n "$all_repos" ] && printf '%s\n' "$all_repos"
}

# Ensure target repo visibility in Gitea matches GitHub.
ensure_gitea_visibility() {
    local repo="$1"
    local repo_private="$2"
    local current_private

    current_private="$(curl -s -H "Authorization: token $GITEA_TOKEN" \
        "$GITEA_URL/api/v1/repos/$GITEA_USER/$repo" | jq -r '.private // empty')"

    if [ -z "$current_private" ]; then
        echo "Failed to read current visibility for $repo on Gitea."
        return 1
    fi

    if [ "$current_private" != "$repo_private" ]; then
        echo "Updating visibility for $repo to private=$repo_private on Gitea."
        if ! curl -s -o /dev/null -f -X PATCH \
            -H "Authorization: token $GITEA_TOKEN" \
            -H "Content-Type: application/json" \
            -d "{\"private\":$repo_private}" \
            "$GITEA_URL/api/v1/repos/$GITEA_USER/$repo"; then
            echo "Failed to update visibility for $repo on Gitea."
            return 1
        fi
    fi

    return 0
}

# Sync a single repository.
sync_repository() {
    local repo="$1"
    local repo_private="$2"
    local success=true

    # Ensure repo exists in Gitea with the expected visibility.
    if curl -s -o /dev/null -f -H "Authorization: token $GITEA_TOKEN" \
        "$GITEA_URL/api/v1/repos/$GITEA_USER/$repo"; then
        if ! ensure_gitea_visibility "$repo" "$repo_private"; then
            success=false
        fi
    else
        echo "Create repository on Gitea: $repo (private=$repo_private)"
        if ! curl -s -o /dev/null -f -X POST -H "Authorization: token $GITEA_TOKEN" \
            -H "Content-Type: application/json" \
            -d "{\"name\":\"$repo\",\"private\":$repo_private}" \
            "$GITEA_URL/api/v1/user/repos"; then
            echo "Failed to create repository $repo on Gitea."
            success=false
        fi
    fi

    # Clone and push code.
    [ -d "$repo" ] && rm -rf "$repo"
    if ! git clone --mirror "https://${GITHUB_TOKEN:+$GITHUB_TOKEN@}github.com/$GITHUB_USER/$repo.git" "$repo"; then
        success=false
    else
        cd "$repo"

        # Try push --mirror first.
        if ! git push --mirror "https://$GITEA_USER:$GITEA_TOKEN@${GITEA_URL#https://}/$GITEA_USER/$repo.git"; then
            echo "Mirror push failed. Falling back to branch/tag push..."

            # Fetch all branches.
            git fetch --all

            # Push branches one by one.
            git for-each-ref --format='%(refname:short)' refs/heads/ | while read branch; do
                echo "Push branch: $branch"
                if ! git push "https://$GITEA_USER:$GITEA_TOKEN@${GITEA_URL#https://}/$GITEA_USER/$repo.git" "$branch:$branch"; then
                    success=false
                fi
            done

            # Push all tags.
            if ! git push "https://$GITEA_USER:$GITEA_TOKEN@${GITEA_URL#https://}/$GITEA_USER/$repo.git" --tags; then
                success=false
            fi
        fi
        cd ..
    fi

    # Update stats.
    if [ "$success" = true ]; then
        update_stats "success" "$(( $(jq '.success' "$STATS_FILE") + 1 ))" "number"
        update_stats "success_repos" "$repo" "array"
    else
        update_stats "failed" "$(( $(jq '.failed' "$STATS_FILE") + 1 ))" "number"
        update_stats "failed_repos" "$repo" "array"
    fi
}

# Main sync process.
main() {
    mkdir -p "$WORK_DIR"
    cd "$WORK_DIR"

    init_stats

    local repos
    repos="$(collect_all_repos)"
    if [ $? -ne 0 ]; then
        finish_stats
        return 1
    fi

    local total_repos=0
    if [ -n "$repos" ]; then
        total_repos="$(printf '%s\n' "$repos" | wc -l)"
    fi
    update_stats "total_repos" "$total_repos" "number"

    while IFS=$'\t' read -r repo repo_private; do
        [ -z "$repo" ] && continue

        if echo "$SKIP_REPOS" | grep -q "$repo"; then
            echo "Skip repository: $repo"
            update_stats "skipped" "$(( $(jq '.skipped' "$STATS_FILE") + 1 ))" "number"
            update_stats "skipped_repos" "$repo" "array"
            continue
        fi

        echo "Process repository: $repo (private=$repo_private)"
        update_stats "processed" "$(( $(jq '.processed' "$STATS_FILE") + 1 ))" "number"
        sync_repository "$repo" "$repo_private"
    done <<< "$repos"

    finish_stats
}

main "$@"
