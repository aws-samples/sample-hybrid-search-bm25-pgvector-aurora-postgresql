#!/usr/bin/env bash
# Fetch four gzip assets or validate an existing copy against the repository manifest.
set -euo pipefail
umask 077
cd "$(dirname "$0")/data"
if [[ $# != 1 ]]; then
    echo 'Usage: bash download.sh <https://... or file:///...> | --verify' >&2
    exit 2
fi
source_dir=${1%/}
case "$source_dir" in
    --verify|https://?*|file:///?*) ;;
    *) echo "Expected an HTTPS release directory, a local file URL, or --verify" >&2; exit 2 ;;
esac
if command -v sha256sum >/dev/null; then
    digest=(sha256sum)
else
    digest=(shasum -a 256)
fi
check_file() {
    local path=$1 expected_bytes=$2 expected_sha=$3 actual
    [[ -f "$path" && ! -L "$path" ]] || return 1
    [[ $(wc -c < "$path") -eq $expected_bytes ]] || return 1
    actual=$("${digest[@]}" "$path") || return 1
    [[ ${actual%% *} == "$expected_sha" ]]
}
rows=$(jq -er '
    .files | select((map(.name) | sort) ==
      ["identifier_queries.copy","stage_embedding.bin","stage_judgment.copy","stage_product.copy"])
    | select(all(.[]; (.bytes | type == "number" and . > 0 and . == floor)
                      and (.sha256 | test("^[a-f0-9]{64}$"))))
    | .[] | [.name, .bytes, .sha256] | @tsv' MANIFEST.json) || {
    echo 'Invalid data manifest. Expected four filenames, byte counts and SHA-256 hashes.' >&2
    exit 1
}
while IFS=$'\t' read -r file bytes sha; do
    if [[ ! -e "$file" && ! -L "$file" && $source_dir != --verify ]]; then
        tmp=$(mktemp "$file.part.XXXXXXXX")
        echo "Downloading $file.gz"
        curl -fsSL --globoff --proto '=https,file' --proto-redir '=https' "$source_dir/$file.gz" |
            gzip -dc > "$tmp"
        if ! check_file "$tmp" "$bytes" "$sha"; then
            echo "Verification failed for $tmp" >&2
            exit 1
        fi
        mv -n "$tmp" "$file"
        [[ ! -e "$tmp" ]] || exit 1
    elif ! check_file "$file" "$bytes" "$sha"; then
        echo "Missing, unsafe or mismatched file: $file. No existing file was replaced." >&2
        exit 1
    fi
    echo "$file verified"
done <<< "$rows"
