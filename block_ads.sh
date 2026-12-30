#!/bin/bash
set -euo pipefail
: "${API_TOKEN:?Cloudflare token required}"
: "${ACCOUNT_ID:?Cloudflare account required}"
: "${LAB_USER_EMAIL:?Lab WARP identity required}"

# Replace these variables with your actual Cloudflare API token and account ID
API_TOKEN="$API_TOKEN"
ACCOUNT_ID="$ACCOUNT_ID"
PREFIX="TPP variant 8 AdBlock"
MAX_LIST_SIZE=1000
MAX_LISTS=100
MAX_RETRIES=3
MAX_TEST_DOMAINS=10000

# Define error function
function error() {
    echo "Error: $1"
    rm -f adguard_domains.txt.* adguard_ips.txt.* payload.json ip_payload.json downloaded_raw.txt
    exit 1
}

# Define silent error function
function silent_error() {
    echo "Silent error: $1"
    rm -f adguard_domains.txt.* adguard_ips.txt.* payload.json ip_payload.json downloaded_raw.txt
    exit 0
}

# Download and parse AdGuard DNS filter for DOMAINS safely
echo "Downloading AdGuard list for domains..."
curl -sSfL --retry "$MAX_RETRIES" --retry-all-errors "https://adguardteam.github.io/AdGuardSDNSFilter/Filters/filter.txt" | \
    tr -d '\r' | \
    grep -vE '^[[:space:]]*[!#@]' | \
    sed 's/\$.*//g' | \
    sed -E 's/^\|+//g' | \
    sed -E 's/\|+$//g' | \
    sed 's/\^$//g' | \
    sed 's/\^//g' | \
    grep -vE '[/:]' | \
    grep -v '\*' | \
    grep '\.' | \
    sed 's/^[[:space:]]*//;s/[[:space:]]*$//' | \
    grep -v '^$' | \
    grep -vE '^[.-]' | \
    grep -vE '[.-]$' | \
    grep -vE '\.\.' | \
    grep -E '^[[:alnum:]][[:alnum:].-]*\.[[:alpha:]][[:alnum:]-]*$' | \
    grep -vE '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | \
    sort -u > adguard_domains.txt || error "Failed to download the domains list"

echo "Clean domains remaining: $(wc -l < adguard_domains.txt)"

# Ensure the file is not empty
[[ -s adguard_domains.txt ]] || error "The domains list is empty after processing"


# Use a deliberately bounded practical subset while retaining the test domain
# from the source filter. The report calculates the complete 160,000-domain case.
if ! grep -qxF doubleclick.net adguard_domains.txt; then
    error "Expected test domain doubleclick.net not found in the downloaded filter"
fi
{ printf '%s\n' doubleclick.net; grep -vxF doubleclick.net adguard_domains.txt; } > adguard_domains.txt.ordered
sed -n "1,${MAX_TEST_DOMAINS}p" adguard_domains.txt.ordered > adguard_domains.txt
rm -f adguard_domains.txt.ordered
total_lines=$(wc -l < adguard_domains.txt)
total_lists=$(( (total_lines + MAX_LIST_SIZE - 1) / MAX_LIST_SIZE ))
echo "Practical subset: ${total_lines} domains, ${total_lists} lists"

# Get current lists from Cloudflare (Forcing per_page=1000 to bypass pagination limits)
current_lists=$(curl -sSfL --retry "$MAX_RETRIES" --retry-all-errors -X GET "https://api.cloudflare.com/client/v4/accounts/${ACCOUNT_ID}/gateway/lists?per_page=1000" \
    -H "Authorization: Bearer ${API_TOKEN}" \
    -H "Content-Type: application/json") || error "Failed to get current lists from Cloudflare"
    
# Get current policies from Cloudflare (Forcing per_page=1000)
current_policies=$(curl -sSfL --retry "$MAX_RETRIES" --retry-all-errors -X GET "https://api.cloudflare.com/client/v4/accounts/${ACCOUNT_ID}/gateway/rules?per_page=1000" \
    -H "Authorization: Bearer ${API_TOKEN}" \
    -H "Content-Type: application/json") || error "Failed to get current policies from Cloudflare"

# Count number of lists that have $PREFIX in name
current_lists_count=$(echo "${current_lists}" | jq -r --arg PREFIX "${PREFIX}" 'if (.result | length > 0) then .result | map(select(.name | startswith($PREFIX + " - "))) | length else 0 end') || error "Failed to count current lists"

# Count number of lists without $PREFIX in name
current_lists_count_without_prefix=$(echo "${current_lists}" | jq -r --arg PREFIX "${PREFIX}" 'if (.result | length > 0) then .result | map(select(.name | startswith($PREFIX + " - ") | not)) | length else 0 end') || error "Failed to count current lists without prefix"

# Ensure total_lists name is less than or equal to $MAX_LISTS - current_lists_count_without_prefix
[[ ${total_lists} -le $((MAX_LISTS - current_lists_count_without_prefix)) ]] || error "The number of lists required (${total_lists}) is greater than the maximum allowed (${MAX_LISTS - current_lists_count_without_prefix})"

# Split lists into chunks of $MAX_LIST_SIZE
split -l ${MAX_LIST_SIZE} adguard_domains.txt adguard_domains.txt. || error "Failed to split the domains list"

# Create array of chunked lists
chunked_lists=()
for file in adguard_domains.txt.*; do
    chunked_lists+=("${file}")
done

# Create array of used list IDs
used_list_ids=()

# Create array of excess list IDs
excess_list_ids=()

# Create list counter
list_counter=1

# Update existing lists
if [[ ${current_lists_count} -gt 0 ]]; then
    # For each list ID
    for list_id in $(echo "${current_lists}" | jq -r --arg PREFIX "${PREFIX}" '.result | map(select(.name | startswith($PREFIX + " - "))) | .[].id'); do
        # If there are no more chunked lists, mark the list ID for deletion
        [[ ${#chunked_lists[@]} -eq 0 ]] && {
            echo "Marking list ${list_id} for deletion..."
            excess_list_ids+=("${list_id}")
            continue
        }

        echo "Updating list ${list_id}..."

        # Get the existing list name
        list_name=$(echo "${current_lists}" | jq -r --arg id "${list_id}" '.result[] | select(.id == $id) | .name')

        # Build payload safely stripping trailing CR and whitespace
        jq -R -s --arg name "${list_name}" '
            split("\n") | 
            map(sub("\r$"; "") | sub("^[[:space:]]+"; "") | sub("[[:space:]]+$"; "")) |
            map(select(length > 0) | { "value": . }) as $items |
            { "name": $name, "type": "DOMAIN", "items": $items }
        ' < "${chunked_lists[0]}" > payload.json

        # Overwrite list using PUT
        list=$(curl -sSfL --retry "$MAX_RETRIES" --retry-all-errors -X PUT "https://api.cloudflare.com/client/v4/accounts/${ACCOUNT_ID}/gateway/lists/${list_id}" \
        -H "Authorization: Bearer ${API_TOKEN}" \
        -H "Content-Type: application/json" \
        --data @payload.json) || error "Failed to update list ${list_id}"

        # Store the list ID
        used_list_ids+=("${list_id}")

        # Delete the first chunked file and temp json files
        rm -f "${chunked_lists[0]}" payload.json
        chunked_lists=("${chunked_lists[@]:1}")

        # Increment list counter
        list_counter=$((list_counter + 1))
    done
fi

# Create extra lists if required
for file in "${chunked_lists[@]}"; do
    echo "Creating domain list..."

    # Format list counter
    formatted_counter=$(printf "%03d" "$list_counter")

    # Build payload safely stripping trailing CR and whitespace
    jq -R -s --arg PREFIX "${PREFIX} - ${formatted_counter}" '
        split("\n") | 
        map(sub("\r$"; "") | sub("^[[:space:]]+"; "") | sub("[[:space:]]+$"; "")) |
        map(select(length > 0) | { "value": . }) as $items |
        { "name": $PREFIX, "type": "DOMAIN", "items": $items }
    ' < "${file}" > payload.json

    # Create list using curl without -f to capture the exact error message from Cloudflare
    response=$(curl -sSL --retry "$MAX_RETRIES" --retry-all-errors -X POST "https://api.cloudflare.com/client/v4/accounts/${ACCOUNT_ID}/gateway/lists" \
        -H "Authorization: Bearer ${API_TOKEN}" \
        -H "Content-Type: application/json" \
        --data @payload.json)

    # Check if successful
    if ! echo "$response" | jq -e '.success' > /dev/null; then
        echo "Cloudflare Error Response: $response"
        error "Failed to create list"
    fi

    # Store the list ID
    used_list_ids+=("$(echo "$response" | jq -r '.result.id')")

    # Delete the file and payload
    rm -f "${file}" payload.json

    # Increment list counter
    list_counter=$((list_counter + 1))
done

# DNS-only policy: use domain lists exclusively.

# Ensure policy called exactly $PREFIX exists, else create it
policy_id=$(echo "${current_policies}" | jq -r --arg PREFIX "${PREFIX}" '.result | map(select(.name == $PREFIX)) | .[0].id') || error "Failed to get policy ID"

# Use the supported Gateway expression fields and scope the policy to the lab identity.
traffic=""
for list_id in "${used_list_ids[@]}"; do
    [[ "$list_id" =~ ^[0-9a-fA-F-]{36}$ ]] || error "Invalid list identifier"
    [[ -z "$traffic" ]] || traffic+=" or "
    traffic+="any(dns.domains[*] in \$${list_id})"
done
[[ -n "$traffic" ]] || error "No domain lists available"
identity=$(jq -nr --arg email "$LAB_USER_EMAIL" '"identity.email == " + ($email | tojson)')
json_data=$(jq -n --arg name "$PREFIX" --arg traffic "$traffic" --arg identity "$identity" '{
    name:$name, description:"Variant 8 lab DNS blocklist", enabled:true,
    action:"block", filters:["dns"], traffic:$traffic, identity:$identity
}')
if [[ -z "${policy_id}" || "${policy_id}" == "null" ]]; then
    echo "Creating scoped DNS policy..."
    response=$(curl -sSfL --retry "$MAX_RETRIES" -X POST "https://api.cloudflare.com/client/v4/accounts/${ACCOUNT_ID}/gateway/rules" \
        -H "Authorization: Bearer ${API_TOKEN}" -H "Content-Type: application/json" --data "$json_data") || error "Failed to create policy"
else
    echo "Updating scoped DNS policy..."
    response=$(curl -sSfL --retry "$MAX_RETRIES" -X PUT "https://api.cloudflare.com/client/v4/accounts/${ACCOUNT_ID}/gateway/rules/${policy_id}" \
        -H "Authorization: Bearer ${API_TOKEN}" -H "Content-Type: application/json" --data "$json_data") || error "Failed to update policy"
fi
jq -e '.success == true' >/dev/null <<< "$response" || error "Gateway rejected the policy"

# Delete excess lists in $excess_list_ids
for list_id in "${excess_list_ids[@]}"; do
    echo "Deleting list ${list_id}..."
    curl -sSfL --retry "$MAX_RETRIES" --retry-all-errors -X DELETE "https://api.cloudflare.com/client/v4/accounts/${ACCOUNT_ID}/gateway/lists/${list_id}" \
        -H "Authorization: Bearer ${API_TOKEN}" \
        -H "Content-Type: application/json" > /dev/null || error "Failed to delete list ${list_id}"
done

echo "Gateway synchronization completed."
