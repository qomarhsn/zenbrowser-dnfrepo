#!/usr/bin/env bash
set -euo pipefail

log() {
    printf '%s\n' "$*" >&2
}

fail() {
    log "ERROR: $*"
    exit 1
}

retry() {
    local name=$1
    shift

    local max_attempts=${MAX_ATTEMPTS:-3}
    local retry_delay=${RETRY_DELAY:-10}
    local attempt=1

    while true; do
        log "[$name] attempt $attempt/$max_attempts"
        if "$@"; then
            return 0
        fi

        if [ "$attempt" -ge "$max_attempts" ]; then
            log "[$name] failed after $attempt attempt(s)"
            return 1
        fi

        sleep "$retry_delay"
        attempt=$((attempt + 1))
    done
}

retry_capture() {
    local name=$1
    shift

    local max_attempts=${MAX_ATTEMPTS:-3}
    local retry_delay=${RETRY_DELAY:-10}
    local attempt=1
    local output=""

    while true; do
        if output=$("$@"); then
            printf '%s' "$output"
            return 0
        fi

        if [ "$attempt" -ge "$max_attempts" ]; then
            return 1
        fi

        log "[$name] attempt $attempt/$max_attempts failed; retrying"
        sleep "$retry_delay"
        attempt=$((attempt + 1))
    done
}

TAG_NAME=${TAG_NAME:-}
RELEASE_TITLE=${RELEASE_TITLE:-}
RELEASE_NOTES_FILE=${RELEASE_NOTES_FILE:-}
RELEASE_TARGET=${RELEASE_TARGET:-${GITHUB_SHA:-main}}
GITHUB_REPOSITORY=${GITHUB_REPOSITORY:-}
ASSETS_DIR=${ASSETS_DIR:-${PAGES_DIR:-public}}

[ -n "$TAG_NAME" ] || fail "TAG_NAME is required"
[ -n "$RELEASE_TITLE" ] || RELEASE_TITLE="Zen Browser $TAG_NAME"
[ -n "$RELEASE_NOTES_FILE" ] || fail "RELEASE_NOTES_FILE is required"
[ -r "$RELEASE_NOTES_FILE" ] || fail "release notes are not readable: $RELEASE_NOTES_FILE"
[ -n "$GITHUB_REPOSITORY" ] || fail "GITHUB_REPOSITORY is required"
[ -n "${GH_TOKEN:-${GITHUB_TOKEN:-}}" ] || fail "GH_TOKEN or GITHUB_TOKEN is required"

case ${MAX_ATTEMPTS:-3} in
    ''|*[!0-9]*|0) fail "MAX_ATTEMPTS must be a positive integer" ;;
esac

# Validate retry delay without evaluating arbitrary shell input.
if [[ ! ${RETRY_DELAY:-10} =~ ^([0-9]+([.][0-9]*)?|[.][0-9]+)$ ]]; then
    fail "RETRY_DELAY must be a non-negative number"
fi

all_releases() {
    gh api "repos/${GITHUB_REPOSITORY}/releases" --paginate \
        | jq -s 'add // []'
}

matching_releases() {
    all_releases | jq --arg tag "$TAG_NAME" 'map(select(.tag_name == $tag))'
}

release_delete_state() {
    local draft_id=$1
    local releases_json=$2
    local id_present
    local id_still_matches

    id_present=$(
        jq -r --arg id "$draft_id" \
            '[.[] | select((.id | tostring) == $id)] | length' \
            <<< "$releases_json"
    )
    if [ "$id_present" -eq 0 ]; then
        printf 'absent\n'
        return 0
    fi

    id_still_matches=$(
        jq -r --arg id "$draft_id" --arg tag "$TAG_NAME" --arg title "$RELEASE_TITLE" '
            [.[] |
              select((.id | tostring) == $id) |
              select(.draft == true and .tag_name == $tag and .name == $title) |
              select(.assets == [])
            ] | length
        ' <<< "$releases_json"
    )
    if [ "$id_still_matches" -gt 0 ]; then
        printf 'matching\n'
    else
        printf 'changed\n'
    fi
}

create_draft() {
    gh release create "$TAG_NAME" \
        -R "$GITHUB_REPOSITORY" \
        --draft \
        --prerelease=false \
        --title "$RELEASE_TITLE" \
        --notes-file "$RELEASE_NOTES_FILE" \
        --target "$RELEASE_TARGET"
}

check_current_delete_state() {
    local draft_id=$1
    local releases_json

    if ! releases_json=$(retry_capture verify-extra-draft-delete all_releases); then
        return 1
    fi
    release_delete_state "$draft_id" "$releases_json"
}

delete_extra_empty_draft() {
    local draft_id=$1
    local max_attempts=${MAX_ATTEMPTS:-3}
    local retry_delay=${RETRY_DELAY:-10}
    local current_state
    local attempt

    log "Removing extra empty automated draft release id $draft_id"

    for attempt in $(seq 1 "$max_attempts"); do
        log "[delete-extra-empty-draft] attempt $attempt/$max_attempts"

        # Re-read global state before *every* DELETE, including retries.
        if ! current_state=$(check_current_delete_state "$draft_id"); then
            return 1
        fi

        if [ "$current_state" = absent ]; then
            return 0
        fi
        if [ "$current_state" = changed ]; then
            log "Extra empty draft id $draft_id changed; refusing deletion"
            return 1
        fi

        if gh api -X DELETE "repos/${GITHUB_REPOSITORY}/releases/${draft_id}"; then
            return 0
        fi

        # A lost response does not prove DELETE failed. Re-list *all*
        # releases after error. Accept success only when this id is absent;
        # reject changed/protected ids and never issue another DELETE then.
        if ! current_state=$(check_current_delete_state "$draft_id"); then
            return 1
        fi

        if [ "$current_state" = absent ]; then
            log "Confirmed extra empty draft id $draft_id was removed despite an error response"
            return 0
        fi
        if [ "$current_state" = changed ]; then
            log "Extra empty draft id $draft_id changed; refusing deletion"
            return 1
        fi

        if [ "$attempt" -ge "$max_attempts" ]; then
            log "Extra empty draft id $draft_id remains; refusing further deletion attempts"
            return 1
        fi

        sleep "$retry_delay"
    done

    return 1
}

remove_extra_empty_drafts_keeping() {
    local matching_json=$1
    local keep=${2:-}
    local extra_empty_draft_ids

    # Only remove an extra matching draft when it is empty, matching-title,
    # matching-tag, not the retained id, and otherwise unrelated drafts are
    # outside matching_releases. Never remove a matching non-empty draft.
    extra_empty_draft_ids=$(
        jq -r --arg title "$RELEASE_TITLE" --arg keep "$keep" '
            [.[] |
              select(.draft == true and .name == $title) |
              select(.assets == []) |
              select((.id | tostring) != $keep) |
              .id
            ] | .[] | select(. != null)
        ' <<< "$matching_json"
    )

    while IFS= read -r draft_id; do
        [ -n "$draft_id" ] || continue
        delete_extra_empty_draft "$draft_id" || fail "could not remove extra empty draft release id $draft_id"
    done <<< "$extra_empty_draft_ids"
}

prepare_release_for_tag() {
    local matching_json=$1
    local published_id
    local matching_title_empty_draft_id
    local matching_title_draft_id
    local any_draft_id
    local keep=""

    published_id=$(jq -r '[.[] | select(.draft == false) | .id] | first // empty' <<< "$matching_json")
    matching_title_empty_draft_id=$(
        jq -r --arg title "$RELEASE_TITLE" '
            [.[] | select(.draft == true and .name == $title) |
              select(.assets == []) | .id
            ] | first // empty
        ' <<< "$matching_json"
    )
    matching_title_draft_id=$(
        jq -r --arg title "$RELEASE_TITLE" \
            '[.[] | select(.draft == true and .name == $title) | .id] | first // empty' \
            <<< "$matching_json"
    )
    any_draft_id=$(jq -r '[.[] | select(.draft == true) | .id] | first // empty' <<< "$matching_json")

    if [ -n "$published_id" ]; then
        keep=$published_id
    elif [ -n "$matching_title_empty_draft_id" ]; then
        keep=$matching_title_empty_draft_id
    elif [ -n "$matching_title_draft_id" ]; then
        keep=$matching_title_draft_id
    elif [ -n "$any_draft_id" ]; then
        keep=$any_draft_id
    fi

    remove_extra_empty_drafts_keeping "$matching_json" "$keep"
}

refresh_and_prepare_release() {
    local matching_json
    matching_json=$(retry_capture fetch-matching-releases matching_releases) \
        || fail "could not list GitHub Releases for tag $TAG_NAME"
    prepare_release_for_tag "$matching_json"
}

matching_json=$(retry_capture fetch-matching-releases matching_releases) \
    || fail "could not list GitHub Releases for tag $TAG_NAME"

published_id=$(jq -r '[.[] | select(.draft == false) | .id] | first // empty' <<< "$matching_json")
matching_title_empty_draft_id=$(
    jq -r --arg title "$RELEASE_TITLE" '
        [.[] | select(.draft == true and .name == $title) |
          select(.assets == []) | .id
        ] | first // empty
    ' <<< "$matching_json"
)
matching_title_draft_id=$(
    jq -r --arg title "$RELEASE_TITLE" \
        '[.[] | select(.draft == true and .name == $title) | .id] | first // empty' \
        <<< "$matching_json"
)
preferred_draft_id=${matching_title_empty_draft_id:-$matching_title_draft_id}
any_draft_id=$(jq -r '[.[] | select(.draft == true) | .id] | first // empty' <<< "$matching_json")

# Disambiguate matching-title empty drafts before GitHub CLI resolves releases by tag.
prepare_release_for_tag "$matching_json"

if [ -n "$published_id" ]; then
    log "A published release already exists for tag $TAG_NAME"
elif [ -n "$preferred_draft_id" ]; then
    log "Reusing automated draft release for tag $TAG_NAME"
elif [ -n "$any_draft_id" ]; then
    log "Reusing matching draft release for tag $TAG_NAME"
else
    created=false
    max_attempts=${MAX_ATTEMPTS:-3}
    retry_delay=${RETRY_DELAY:-10}

    for attempt in $(seq 1 "$max_attempts"); do
        log "[create-release] attempt $attempt/$max_attempts"
        if create_draft; then
            refresh_and_prepare_release
            created=true
            break
        fi

        # A failed response does not prove that no write occurred. Check the
        # server before issuing another create request. retry_capture retries
        # temporarily failed checks; jq distinguishes an empty successful query.
        if recovered_matching=$(retry_capture check-release-after-error matching_releases); then
            if jq -e 'length > 0' <<< "$recovered_matching" >/dev/null; then
                log "Recovered a matching release created despite an error response"
                refresh_and_prepare_release
                created=true
                break
            fi
        else
            fail "could not verify server state after create error; refusing to retry create"
        fi

        if [ "$attempt" -lt "$max_attempts" ]; then
            sleep "$retry_delay"
        fi
    done

    [ "$created" = true ] || fail "could not create or recover draft release for tag $TAG_NAME"
fi

shopt -s nullglob
rpm_files=("$ASSETS_DIR"/*.rpm)
x86_64_files=("$ASSETS_DIR"/*.x86_64.rpm)
aarch64_files=("$ASSETS_DIR"/*.aarch64.rpm)
shopt -u nullglob

[ "${#rpm_files[@]}" -gt 0 ] || fail "no RPM files found in $ASSETS_DIR"
[ "${#x86_64_files[@]}" -eq 1 ] || fail "expected one x86_64 RPM, found ${#x86_64_files[@]}"
[ "${#aarch64_files[@]}" -eq 1 ] || fail "expected one aarch64 RPM, found ${#aarch64_files[@]}"

release_assets() {
    gh release view "$TAG_NAME" -R "$GITHUB_REPOSITORY" --json assets
}

release_is_published() {
    local state
    state=$(gh release view "$TAG_NAME" -R "$GITHUB_REPOSITORY" --json isDraft,isPrerelease) || return 1
    [ "$(jq -r '.isDraft' <<< "$state")" = false ] && \
        [ "$(jq -r '.isPrerelease' <<< "$state")" = false ]
}

release_contains_all_rpms() {
    local assets_json=$1
    local uploaded_asset_names
    local rpm
    local asset_name

    uploaded_asset_names=$(jq -r '.assets[].name' <<< "$assets_json")

    for rpm in "${rpm_files[@]}"; do
        asset_name=${rpm##*/}
        if ! grep -Fxq -- "$asset_name" <<< "$uploaded_asset_names"; then
            return 1
        fi
    done
}

if ! retry upload-rpms gh release upload "$TAG_NAME" "${rpm_files[@]}" --clobber -R "$GITHUB_REPOSITORY"; then

    # A failed upload response does not prove that no server-side write
    # occurred. Inspect actual assets before retrying or failing.
    if ! assets_json=$(retry_capture verify-assets-after-upload-error release_assets); then
        fail "could not verify release assets after upload error"
    fi
    if ! release_contains_all_rpms "$assets_json"; then
        fail "could not upload RPM assets for tag $TAG_NAME; required assets are not all present"
    fi
fi

assets_json=$(retry_capture verify-release-assets release_assets) \
    || fail "could not read uploaded assets for tag $TAG_NAME"
if ! release_contains_all_rpms "$assets_json"; then
    fail "uploaded release is missing one or more required RPM assets"
fi

if ! retry publish-release gh release edit "$TAG_NAME" -R "$GITHUB_REPOSITORY" --draft=false --prerelease=false; then
    if ! retry release-is-published release_is_published; then
        fail "could not publish release for tag $TAG_NAME"
    fi
    log "Recovered release publication despite an error response"
fi

matching_json=$(retry_capture fetch-matching-releases matching_releases) \
    || fail "could not verify matching releases for tag $TAG_NAME"

# Final verification: published, all local RPMs present, no unrelated changes.
final_release=$(retry_capture verify-published-release release_assets) \
    || fail "could not read final release assets"
if ! release_contains_all_rpms "$final_release"; then
    fail "published release is missing one or more required RPM assets"
fi
if ! retry release-is-published release_is_published; then
    fail "release for tag $TAG_NAME is still a draft or prerelease"
fi

# Remove only extra empty matching drafts; preserve unrelated drafts and
# matching drafts containing assets. The successfully published release is no
# longer a draft and cannot match this filter.
extra_empty_draft_ids=$(
    jq -r --arg title "$RELEASE_TITLE" '
        [.[] |
          select(.draft == true and .name == $title) |
          select(.assets == []) |
          .id
        ] | .[] | select(. != null)
    ' <<< "$matching_json"
)

while IFS= read -r draft_id; do
    [ -n "$draft_id" ] || continue
    delete_extra_empty_draft "$draft_id" || fail "could not remove extra empty draft release id $draft_id"
done <<< "$extra_empty_draft_ids"

log "Published release $TAG_NAME with ${#rpm_files[@]} RPM asset(s)"
