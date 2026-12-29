#!/usr/bin/env bash
set -euo pipefail

file=${INPUT_PATH:-package.json}
cooldown=${INPUT_COOLDOWN:-0}
update_types=${INPUT_UPDATE_TYPES-major, minor, patch}
pr_branch=${INPUT_PULL_REQUEST_BRANCH:-}
token=${INPUT_TOKEN:-}

registry_url=${UPDATE_PACKAGE_MANAGER_REGISTRY_URL:-https://registry.npmjs.org}
now=${UPDATE_PACKAGE_MANAGER_NOW:-$(date +%s)}
api_url=${GITHUB_API_URL:-https://api.github.com}

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

# Escapes a message for a workflow command.
# Replacements are kept in variables, because bash 3.2 keeps quotes in them.
escape() {
  local percent=% percent_encoded=%25 cr_encoded=%0D lf_encoded=%0A
  local s=${1//$percent/$percent_encoded}
  s=${s//$'\r'/$cr_encoded}
  printf '%s' "${s//$'\n'/$lf_encoded}"
}

error() {
  echo "::error::$(escape "$1")"
  exit 1
}

warning() {
  echo "::warning::$(escape "$1")"
}

notice() {
  echo "::notice::$(escape "$1")"
}

output() {
  local name=$1 value=$2 delimiter
  if [[ $value == *$'\n'* ]]; then
    delimiter="EOF_$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
    printf '%s<<%s\n%s\n%s\n' "$name" "$delimiter" "$value" "$delimiter" >>"${GITHUB_OUTPUT:-/dev/null}"
  else
    printf '%s=%s\n' "$name" "$value" >>"${GITHUB_OUTPUT:-/dev/null}"
  fi
}

# Downloads a file, with an optional curl config file.
download() {
  rm -f "$2"
  # With a config file, which holds the token, --disable ignores the default
  # curl config, which could log the token.
  curl ${3:+--disable --config "$3"} --fail --silent --show-error --location --compressed --retry 3 --output "$2" "$1" &&
    [[ -s $2 ]]
}

# Downloads JSON of the given type, with an optional curl config file. The
# contents are checked too, because some curl versions exit with 0 on errors
# when retrying.
fetch() {
  download "$1" "$2" "${4:-}" &&
    jq -e -s --arg type "$3" 'length == 1 and (.[0] | type == $type)' "$2" >/dev/null 2>&1
}

if [[ -n ${RUNNER_OS:-} && $RUNNER_OS != Linux ]]; then
  error "update-package-manager supports only Linux runners, but this runner is $RUNNER_OS."
fi

# Accepts a list separated by commas, spaces or newlines.
update_types_json=$(jq -R -s -c '[splits("[,[:space:]]+")] | map(select(. != "")) | unique' <<<"$update_types")
if ! jq -e 'length > 0 and all(.[]; . == "major" or . == "minor" or . == "patch")' <<<"$update_types_json" >/dev/null; then
  error "Invalid update-types \`$update_types\`. Use one or more of \`major\`, \`minor\` and \`patch\`, separated by commas."
fi

if [[ ! $cooldown =~ ^[0-9]{1,4}$ ]]; then
  error "Invalid cooldown \`$cooldown\`. Use a number of days from 0 to 9999."
fi
cooldown=$((10#$cooldown))

if [[ ! -f $file ]]; then
  error "File not found: $file"
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

if ! value=$(jq -r -s '
  if length == 1 and (.[0] | type == "object") then .[0].packageManager else error("not an object") end
  | if . == null then "" elif type == "string" then . else tojson end
' "$file" 2>/dev/null); then
  error "$file is not a valid JSON object."
fi
if [[ -z $value ]]; then
  error "The \`packageManager\` field is not found in $file. Add it with a full version, in the form of \`<name>@<version>\`."
fi
if [[ ! $value =~ ^(npm|pnpm|yarn|bun)@ ]]; then
  error "Unsupported packageManager \`$value\` in $file. Use \`npm\`, \`pnpm\`, \`yarn\` or \`bun\`, followed by \`@\` and a full version."
fi
name=${BASH_REMATCH[1]}
version=${value#*@}

# Yarn 1.x and later versions are published as different packages.
packages=("$name")
if [[ $name == yarn ]]; then
  packages+=("@yarnpkg/cli-dist")
fi

documents=()
for package in "${packages[@]}"; do
  document="$tmp/registry-${#documents[@]}.json"
  if ! fetch "$registry_url/$package" "$document" object; then
    error "Failed to fetch the releases of $name from $registry_url/$package."
  fi
  documents+=("$document")
done

if ! jq -s --arg name "$name" --from-file "$script_dir/releases.jq" "${documents[@]}" >"$tmp/registry.json" 2>/dev/null; then
  error "Failed to read the releases of $name. The data may be in an unexpected format."
fi

if [[ ! $version =~ ^((0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*))(\+[0-9A-Za-z]+\.[0-9A-Fa-f]+)?$ ]]; then
  suggestion=$(
    jq -r --arg version "$version" '
      (first($version | capture("^[^0-9]*(?<major>[0-9]+)") | .major | tonumber) // null) as $requested
      | .tags.latest as $latest
      | if $requested == null or $requested >= ($latest | split(".")[0] | tonumber) then $latest
        else
          .tags["latest-\($requested)"]
          // ([.releases[] | select(.v[0] == $requested and (.deprecated | not))] | max_by(.v) | .version?)
          // $latest
        end
    ' "$tmp/registry.json"
  )
  error "Invalid version \`$value\` in $file. Write a full version such as \`$name@$suggestion\` (major.minor.patch, optionally followed by a hash)."
fi
current=${BASH_REMATCH[1]}
hash=${BASH_REMATCH[5]:-}

# Corepack, which defines the hash, does not support Bun.
if [[ $name == bun && -n $hash ]]; then
  error "A hash is not supported for bun. Remove \`$hash\` from the \`packageManager\` field in $file."
fi

printf 'header = "Accept: application/vnd.github+json"\n' >"$tmp/curlrc"
if [[ -n $token ]]; then
  printf 'header = "Authorization: Bearer %s"\n' "$token" >>"$tmp/curlrc"
fi

# Only the vulnerabilities that affect the current version are returned.
affects="$name@$current"
if [[ $name == yarn && ${current%%.*} -ge 2 ]]; then
  affects="@yarnpkg/cli-dist@$current,@yarnpkg/cli@$current"
fi
affects=$(jq -rn --arg v "$affects" '$v | @uri')
if ! fetch "$api_url/advisories?ecosystem=npm&affects=$affects&per_page=100" "$tmp/advisories.json" array "$tmp/curlrc"; then
  warning "Failed to fetch the vulnerabilities of $name $current from $api_url/advisories. Security fixes are not detected."
  echo '[]' >"$tmp/advisories.json"
fi

resolve() {
  jq -n \
    --arg name "$name" \
    --arg current "$current" \
    --argjson dismissed "$1" \
    --argjson updateTypes "$update_types_json" \
    --argjson cooldown "$cooldown" \
    --argjson now "$now" \
    --arg path "$file" \
    --slurpfile registry "$tmp/registry.json" \
    --slurpfile advisories "$tmp/advisories.json" \
    -L "$script_dir" --from-file "$script_dir/resolve.jq"
}

# Prints the number of a pull request for the version that was closed without
# merging, on the pull-request-branch branch. Pull requests that
# create-pull-request closed by deleting their branch are not counted, and an
# open pull request for the version takes precedence.
find_dismissed() {
  local version=$1 head pulls number
  head=$(jq -rn --arg v "${GITHUB_REPOSITORY%%/*}:$pr_branch" '$v | @uri')
  fetch "$api_url/repos/$GITHUB_REPOSITORY/pulls?state=all&head=$head&sort=created&direction=desc&per_page=100" \
    "$tmp/pulls.json" array "$tmp/curlrc" || return 1
  pulls=$(
    jq -c --arg path "$file" --arg name "$name" --arg version "$version" '
      [.[]
        | select(any(.body // "" | scan("<!-- update-package-manager: (\\{[^\\n]*?\\}) -->")[0];
            (try fromjson catch null) as $m
            | $m.path? == $path and $m.name? == $name and $m.version? == $version))]
    ' "$tmp/pulls.json"
  ) || return 1
  if jq -e 'any(.[]; .state == "open")' <<<"$pulls" >/dev/null; then
    return 0
  fi
  for number in $(jq -r '.[] | select(.merged_at == null) | .number' <<<"$pulls"); do
    # Events are listed oldest first, so all pages are read, up to 1,000 events.
    echo '[]' >"$tmp/events.json"
    for page in 1 2 3 4 5 6 7 8 9 10; do
      fetch "$api_url/repos/$GITHUB_REPOSITORY/issues/$number/events?per_page=100&page=$page" \
        "$tmp/page.json" array "$tmp/curlrc" || return 1
      jq -s '.[0] + .[1]' "$tmp/events.json" "$tmp/page.json" >"$tmp/merged.json"
      mv "$tmp/merged.json" "$tmp/events.json"
      [[ $(jq length "$tmp/page.json") -eq 100 ]] || break
    done
    # When create-pull-request deletes the branch, GitHub closes the pull
    # request, and the two events by the same actor are a second or so apart.
    # A person who closes it and then clicks "Delete branch" takes longer, and
    # otherwise the branch is deleted on a later run.
    if jq -e -L "$script_dir" 'include "dates";
      (map(select(.event == "closed")) | last) as $closed
      | $closed != null and (any(.[];
          ((.created_at | seconds) - ($closed.created_at | seconds)) as $delay
          | .event == "head_ref_deleted" and .actor.login == $closed.actor.login
            and ($delay | fabs) <= 5) | not)
    ' "$tmp/events.json" >/dev/null; then
      echo "$number"
      return 0
    fi
  done
}

failed="Failed to read the release data of $name. The data may be in an unexpected format."
result=$(resolve '[]') || error "$failed"

if [[ -n $pr_branch && $(jq -r .updated <<<"$result") == true ]]; then
  candidate=$(jq -r .new <<<"$result")
  if [[ -z ${GITHUB_REPOSITORY:-} ]]; then
    warning "GITHUB_REPOSITORY is not set, so closed pull requests are not checked."
  elif ! dismissed_pr=$(find_dismissed "$candidate"); then
    warning "Failed to read the pull requests on $pr_branch, so closed pull requests are not checked."
  elif [[ -n $dismissed_pr ]]; then
    result=$(resolve "$(jq -cn --arg v "$candidate" '[$v]')") || error "$failed"
    notice "Skipped the update of $name to $candidate, because pull request #$dismissed_pr for it was closed without merging. To get it, restore its branch and reopen it."
  fi
fi

field() {
  jq -r "$1" <<<"$result"
}

updated=$(field .updated)
new=$(field .new)

# Prints the SHA-512 hash that Corepack checks for the new version: the one of
# the tarball, or the one of yarn.js for Yarn 2 and later.
new_hash() {
  local expected actual
  expected=$(
    field '.integrity | split(" ") | map(select(startswith("sha512-"))) | first // "" | ltrimstr("sha512-")' |
      base64 -d | od -An -v -tx1 | tr -d ' \n'
  ) || return 1
  [[ $expected =~ ^[0-9a-f]{128}$ ]] || return 1
  if [[ $name == yarn && ${new%%.*} -ge 2 ]]; then
    download "$(field .tarball)" "$tmp/yarn.tgz" || return 1
    actual=$(sha512sum "$tmp/yarn.tgz") || return 1
    [[ ${actual%% *} == "$expected" ]] || return 1
    tar -xzOf "$tmp/yarn.tgz" package/bin/yarn.js >"$tmp/yarn.js" || return 1
    [[ -s $tmp/yarn.js ]] || return 1
    expected=$(sha512sum "$tmp/yarn.js") || return 1
  fi
  printf '%s' "${expected%% *}"
}

if [[ $(field .known) != true ]]; then
  warning "$name $current is not found in the npm registry."
fi

if [[ $updated == true ]]; then
  new_value="$name@$new"
  if [[ -n $hash ]]; then
    sha512=$(new_hash) || error "Failed to get the hash of $name $new."
    new_value+="+sha512.$sha512"
  fi

  # Replace only the value, keeping the format of the file, including trailing
  # newlines.
  raw=$(
    cat -- "$file"
    printf x
  )
  raw=${raw%x}
  if [[ $raw =~ \"packageManager\"[[:space:]]*:[[:space:]]*\""$value"\" ]]; then
    match=${BASH_REMATCH[0]}
    # The replacements are unquoted, because bash 3.2 keeps quotes in them.
    new_match=${match/"$value"/$new_value}
    raw=${raw/"$match"/$new_match}
  fi
  printf '%s' "$raw" >"$tmp/package.json"
  # The same text may be in a nested object, or the value may have escapes.
  if ! jq -e -n --arg value "$new_value" --slurpfile old "$file" --slurpfile new "$tmp/package.json" \
    '$new[0] == ($old[0] | .packageManager = $value)' >/dev/null; then
    error "Failed to replace the \`packageManager\` field in $file. Write the same value only once, without escapes."
  fi
  cat "$tmp/package.json" >"$file"
  notice "Updated $name from $current to $new in $file."
elif [[ $(field '.skipped == null and .dismissed == null and .pending == []') == true ]]; then
  notice "$name $current in $file is up to date."
fi

if [[ $(field '.skipped != null') == true ]]; then
  notice "Skipped the $(field .skipped.type) update of $name from $current to $(field .skipped.version) in $file, because update-types is \`$update_types\`."
fi

pending=$(field '.pending | join(", ")')
if [[ -n $pending ]]; then
  notice "Waiting for the $cooldown-day cooldown: $pending."
fi

output updated "$updated"
output package-manager "$name"
output current-version "$current"
output new-version "$new"
output update-type "$(field .updateType)"
output security "$(field .security)"
output cves "$(field '.cves | tojson')"
output title "$(field .title)"
output body "$(field .body)"
