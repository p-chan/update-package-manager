#!/usr/bin/env bats

# `[[ ]] || false` is used, because a failed `[[ ]]` in the middle of a test is
# ignored in bash 3.2, which macOS has.

setup() {
  main="$BATS_TEST_DIRNAME/../src/main.sh"

  cd "$BATS_TEST_TMPDIR"
  mkdir -p registry/@yarnpkg api/repos/owner/repo/issues

  export GITHUB_OUTPUT="$BATS_TEST_TMPDIR/output"
  export UPDATE_PACKAGE_MANAGER_REGISTRY_URL="file://$BATS_TEST_TMPDIR/registry"
  # curl ignores the query strings of file URLs.
  export GITHUB_API_URL="file://$BATS_TEST_TMPDIR/api"
  # 2026-12-16T00:00:00Z
  export UPDATE_PACKAGE_MANAGER_NOW=1797379200

  unset INPUT_PATH INPUT_UPDATE_TYPES INPUT_COOLDOWN INPUT_PULL_REQUEST_BRANCH INPUT_TOKEN GITHUB_REPOSITORY RUNNER_OS

  # The SHA-512 of the string "pnpm" stands for the one of the tarballs.
  integrity="sha512-$(printf pnpm | openssl dgst -sha512 -binary | base64 | tr -d '\n')"
  integrity_hex=$(printf pnpm | sha512sum | cut -d ' ' -f 1)

  add_package pnpm '{"latest": "12.1.0", "latest-11": "11.3.1", "next-13": "13.0.0"}' \
    10.9.0=2026-01-10 11.1.0=2026-10-01 11.2.0=2026-11-01 11.3.0=2026-12-01 11.3.1=2026-12-15 11.4.0=2026-12-15 \
    12.0.0=2026-10-20 12.1.0=2026-12-02 12.2.0=2026-12-03 13.0.0-alpha.0=2026-12-01 13.0.0=2026-12-02
  echo '[]' >api/advisories
}

# Writes a registry document: add_package <name> <dist-tags> <version>=<date>...
add_package() {
  local package=$1 tags=$2
  shift 2
  jq -n --argjson tags "$tags" --arg integrity "$integrity" '
    [$ARGS.positional[] | split("=") | {version: .[0], date: .[1]}] as $list
    | {
        "dist-tags": $tags,
        time: ($list | map({key: .version, value: "\(.date)T01:02:03.456Z"}) | from_entries),
        versions: ($list | map({key: .version, value: {version, dist: {integrity: $integrity}}}) | from_entries)
      }
  ' --args "$@" >"registry/$package"
}

edit_package() {
  jq "$2" "registry/$1" >edited.json
  mv edited.json "registry/$1"
}

# Writes an advisory for each argument: <id>:<package>:<range>[;<range>]
# The version after "<" is the patched version.
add_advisories() {
  jq -n '
    [$ARGS.positional[] | split(":") as [$id, $package, $ranges]
      | {
          ghsa_id: "GHSA-\($id)", cve_id: "CVE-\($id)", severity: "high", withdrawn_at: null,
          summary: "Example | \($id)", html_url: "https://github.com/advisories/GHSA-\($id)",
          vulnerabilities: ($ranges | split(";") | map({package: {ecosystem: "npm", name: $package}, vulnerable_version_range: ., first_patched_version: ((capture("< (?<v>.+)$") | .v) // null)}))
        }]
  ' --args "$@" >api/advisories
}

write_package() {
  printf '{\n  "name": "example",\n  "packageManager": "%s"\n}\n' "$1" >package.json
}

package_manager() {
  jq -r .packageManager "${1:-package.json}"
}

# Prints the value of an output, including multiline values.
output_of() {
  awk -v name="$1" '
    delimiter != "" { if ($0 == delimiter) exit; print; next }
    index($0, name "=") == 1 { print substr($0, length(name) + 2); exit }
    index($0, name "<<") == 1 { delimiter = substr($0, length(name) + 3) }
  ' "$GITHUB_OUTPUT"
}

@test "updates to the latest tag by default" {
  write_package pnpm@11.1.0

  run "$main"

  [ "$status" -eq 0 ]
  # Neither 12.2.0 nor 13.0.0 is promoted to the latest tag.
  [ "$(package_manager)" = pnpm@12.1.0 ]
  [ "$(output_of updated)" = true ]
  [ "$(output_of package-manager)" = pnpm ]
  [ "$(output_of current-version)" = 11.1.0 ]
  [ "$(output_of new-version)" = 12.1.0 ]
  [ "$(output_of update-type)" = major ]
  [ "$(output_of security)" = false ]
  [ "$(output_of cves)" = "[]" ]
  [ "$(output_of title)" = "chore(deps): bump pnpm from 11.1.0 to 12.1.0" ]

  body=$(output_of body)
  [[ $body == *"| [12.1.0](https://github.com/pnpm/pnpm/releases/tag/v12.1.0) | 2026-12-02 |"* ]] || false
  [[ $body != *"Fixed vulnerabilities"* ]] || false
  [[ $body == *'<!-- update-package-manager: {"path":"package.json","name":"pnpm","version":"12.1.0"} -->' ]] || false
}

@test "stays on the current major version without major in update-types" {
  write_package pnpm@11.1.0
  export INPUT_UPDATE_TYPES=$'patch,\n minor'

  run "$main"

  [ "$status" -eq 0 ]
  # 11.4.0 is not promoted to the latest-11 tag.
  [ "$(package_manager)" = pnpm@11.3.1 ]
  [ "$(output_of update-type)" = minor ]
  [[ $output == *"::notice::Skipped the major update of pnpm from 11.1.0 to 12.1.0"* ]] || false
}

@test "skips updates whose type is not in update-types" {
  write_package pnpm@12.0.0
  export INPUT_UPDATE_TYPES=major

  run "$main"

  [ "$status" -eq 0 ]
  [ "$(package_manager)" = pnpm@12.0.0 ]
  [ "$(output_of updated)" = false ]
  [ "$(output_of new-version)" = 12.0.0 ]
  [ "$(output_of title)" = "" ]
  [ "$(output_of body)" = "" ]
  [[ $output == *"Skipped the minor update of pnpm from 12.0.0 to 12.1.0"* ]] || false
  [[ $output != *"is up to date"* ]] || false
}

@test "waits for the cooldown" {
  write_package pnpm@11.1.0
  export INPUT_COOLDOWN=3 INPUT_UPDATE_TYPES="minor, patch"

  run "$main"

  [ "$status" -eq 0 ]
  [ "$(package_manager)" = pnpm@11.3.0 ]
  [[ $output == *"Waiting for the 3-day cooldown: 11.3.1."* ]] || false
}

@test "uses a release that fixes a vulnerability without waiting for the cooldown" {
  write_package pnpm@11.1.0
  export INPUT_COOLDOWN=3 INPUT_UPDATE_TYPES="minor, patch"
  add_advisories "1:pnpm:< 10.9.0;>= 11.0.0, < 11.3.1"

  run "$main"

  [ "$status" -eq 0 ]
  [ "$(package_manager)" = pnpm@11.3.1 ]
  [ "$(output_of security)" = true ]
  [ "$(output_of cves | jq -c '.[0]')" = '{"ids":["CVE-1","GHSA-1"],"severity":"high","description":"Example | 1","url":"https://github.com/advisories/GHSA-1"}' ]
  [ "$(output_of title)" = "chore(deps): [security] bump pnpm from 11.1.0 to 11.3.1" ]

  body=$(output_of body)
  [[ $body == *"It is applied without waiting for the 3-day cooldown."* ]] || false
  [[ $body == *'| [CVE-1, GHSA-1](https://github.com/advisories/GHSA-1) | high | Example \| 1 |'* ]] || false
}

@test "waits for the cooldown when an older release fixes the vulnerability" {
  write_package pnpm@11.1.0
  export INPUT_COOLDOWN=3 INPUT_UPDATE_TYPES="minor, patch"
  add_advisories "1:pnpm:>= 11.0.0, < 11.2.0"

  run "$main"

  [ "$status" -eq 0 ]
  [ "$(package_manager)" = pnpm@11.3.0 ]
  [ "$(output_of security)" = true ]
  [[ $(output_of body) != *"without waiting"* ]] || false
}

@test "waits for the cooldown when the advisory has no patched version" {
  write_package pnpm@11.3.0
  export INPUT_COOLDOWN=3 INPUT_UPDATE_TYPES="minor, patch"
  add_advisories "1:pnpm:= 11.3.0"

  run "$main"

  [ "$status" -eq 0 ]
  [ "$(package_manager)" = pnpm@11.3.0 ]
  [[ $output == *"Waiting for the 3-day cooldown: 11.3.1."* ]] || false
  [[ $output != *"is up to date"* ]] || false
}

@test "waits for the cooldown until the patched version in the advisory" {
  write_package pnpm@11.2.0
  export INPUT_COOLDOWN=30 INPUT_UPDATE_TYPES="minor, patch"
  add_advisories "1:pnpm:<= 11.2.0"

  # 11.3.0 is not in the affected range, but it is not the fix.
  for patched in 11.3.1 11.4.0; do
    jq --arg v "$patched" '.[0].vulnerabilities[0].first_patched_version = $v' api/advisories >edited.json
    mv edited.json api/advisories
    write_package pnpm@11.2.0
    run "$main"
    [ "$status" -eq 0 ]
    if [ "$patched" = 11.3.1 ]; then expected=pnpm@11.3.1; else expected=pnpm@11.2.0; fi
    [ "$(package_manager)" = "$expected" ]
  done
}

@test "ignores empty ranges and other ecosystems" {
  write_package pnpm@12.0.0
  add_advisories "1:pnpm:< 12.1.0;< 99.0.0" "2:pnpm:< 12.1.0"
  jq '.[0].vulnerabilities[1].package.ecosystem = "pip" | .[1].vulnerabilities[0].vulnerable_version_range = ""' api/advisories >edited.json
  mv edited.json api/advisories

  run "$main"

  [ "$status" -eq 0 ]
  [ "$(output_of cves | jq -c '[.[].ids[0]]')" = '["CVE-1"]' ]
}

@test "does not report vulnerabilities that the new version still has or that are irrelevant" {
  write_package pnpm@12.0.0
  add_advisories "1:pnpm:>= 11.0.0, <= 12.1.0" "2:other:< 99.0.0" "3:pnpm:< 12.0.0" "4:pnpm:~12.0.0" "5:pnpm:< 12.1.0"
  jq '.[4].withdrawn_at = "2026-12-01T00:00:00Z"' api/advisories >edited.json
  mv edited.json api/advisories

  run "$main"

  [ "$status" -eq 0 ]
  [ "$(package_manager)" = pnpm@12.1.0 ]
  [ "$(output_of cves)" = "[]" ]
  [ "$(output_of security)" = false ]
}

@test "compares pre-releases in the ranges of vulnerabilities" {
  write_package pnpm@12.0.0
  # 12.0.0 comes after 12.0.0-rc.1, and 12.1.0 comes after 12.1.0-rc.1.
  add_advisories "1:pnpm:>= 12.0.0-rc.1, < 12.1.0-rc.1" "2:pnpm:< 12.0.0-rc.1"

  run "$main"

  [ "$status" -eq 0 ]
  [ "$(output_of cves | jq -c '[.[].ids[0]]')" = '["CVE-1"]' ]
}

@test "updates with a warning when the vulnerabilities cannot be read" {
  write_package pnpm@12.0.0
  rm api/advisories

  run "$main"

  [ "$status" -eq 0 ]
  [[ $output == *"::warning::Failed to fetch the vulnerabilities of pnpm 12.0.0"* ]] || false
  [ "$(package_manager)" = pnpm@12.1.0 ]
}

@test "skips deprecated releases" {
  write_package pnpm@12.0.0
  edit_package pnpm '.versions["12.1.0"].deprecated = "broken"'

  run "$main"

  [ "$status" -eq 0 ]
  [ "$(package_manager)" = pnpm@12.0.0 ]
  [[ $output == *"pnpm 12.0.0 in package.json is up to date."* ]] || false
}

@test "updates within a major version newer than the latest tag" {
  write_package pnpm@12.0.0
  edit_package pnpm '."dist-tags" = {latest: "11.3.1"}'

  run "$main"

  [ "$status" -eq 0 ]
  [ "$(package_manager)" = pnpm@12.2.0 ]
}

@test "never downgrades" {
  write_package pnpm@12.2.0

  run "$main"

  [ "$status" -eq 0 ]
  [ "$(package_manager)" = pnpm@12.2.0 ]
  [ "$(output_of updated)" = false ]
}

@test "warns when the current version is not in the registry" {
  write_package pnpm@12.99.0

  run "$main"

  [ "$status" -eq 0 ]
  [[ $output == *"::warning::pnpm 12.99.0 is not found in the npm registry."* ]] || false
}

@test "updates npm and bun" {
  add_package npm '{"latest": "12.0.1"}' 12.0.0=2026-10-01 12.0.1=2026-11-01
  add_package bun '{"latest": "1.5.0"}' 1.4.0=2026-10-01 1.5.0=2026-11-01

  write_package npm@12.0.0
  run "$main"
  [ "$status" -eq 0 ]
  [ "$(package_manager)" = npm@12.0.1 ]
  [[ $(output_of body) == *"https://github.com/npm/cli/releases/tag/v12.0.1"* ]] || false

  : >output
  write_package bun@1.4.0
  run "$main"
  [ "$status" -eq 0 ]
  [ "$(package_manager)" = bun@1.5.0 ]
  [[ $(output_of body) == *"https://github.com/oven-sh/bun/releases/tag/bun-v1.5.0"* ]] || false
}

add_yarn() {
  # The yarn package also has 2.x, which is not used.
  add_package yarn '{"latest": "1.22.22", "berry": "2.4.3"}' 1.22.0=2020-01-01 1.22.22=2024-03-09 2.4.3=2021-08-01
  add_package @yarnpkg/cli-dist '{"latest": "4.1.0"}' 4.0.0=2026-10-01 4.1.0=2026-11-01
}

@test "updates Yarn from 1.x to the latest version" {
  add_yarn
  add_advisories "1:yarn:< 1.22.13"
  write_package yarn@1.22.0

  run "$main"

  [ "$status" -eq 0 ]
  [ "$(package_manager)" = yarn@4.1.0 ]
  [ "$(output_of security)" = true ]
  [[ $(output_of body) == *"https://github.com/yarnpkg/berry/releases/tag/%40yarnpkg%2Fcli%2F4.1.0"* ]] || false
}

@test "does not apply vulnerabilities of Yarn 2 and later to 1.x" {
  add_yarn
  add_advisories "1:@yarnpkg/cli:< 4.0.0"
  write_package yarn@1.22.0

  run "$main"

  [ "$status" -eq 0 ]
  [ "$(package_manager)" = yarn@4.1.0 ]
  [ "$(output_of security)" = false ]
}

@test "does not update Yarn 1.x beyond its latest tag" {
  add_yarn
  edit_package yarn '."dist-tags".latest = "1.22.0"'
  write_package yarn@1.22.0
  export INPUT_UPDATE_TYPES="minor, patch"

  run "$main"

  [ "$status" -eq 0 ]
  [ "$(package_manager)" = yarn@1.22.0 ]
}

@test "updates Yarn within 1.x" {
  add_yarn
  write_package yarn@1.22.0+sha1.abc123
  export INPUT_UPDATE_TYPES="minor, patch"

  run "$main"

  [ "$status" -eq 0 ]
  [ "$(package_manager)" = "yarn@1.22.22+sha512.$integrity_hex" ]
  [[ $(output_of body) == *"https://github.com/yarnpkg/yarn/releases/tag/v1.22.22"* ]] || false
}

@test "uses the hash of yarn.js for Yarn 2 and later" {
  add_yarn
  mkdir -p package/bin
  echo 'console.log("yarn")' >package/bin/yarn.js
  tar -czf yarn.tgz package
  integrity="sha512-$(openssl dgst -sha512 -binary yarn.tgz | base64 | tr -d '\n')"
  edit_package @yarnpkg/cli-dist ".versions[\"4.1.0\"].dist = {integrity: \"$integrity\", tarball: \"file://$PWD/yarn.tgz\"}"
  write_package yarn@4.0.0+sha224.abc123

  run "$main"

  [ "$status" -eq 0 ]
  [ "$(package_manager)" = "yarn@4.1.0+sha512.$(sha512sum package/bin/yarn.js | cut -d ' ' -f 1)" ]
}

@test "fails when the Yarn tarball does not match its integrity" {
  add_yarn
  echo broken >yarn.tgz
  edit_package @yarnpkg/cli-dist ".versions[\"4.1.0\"].dist.tarball = \"file://$PWD/yarn.tgz\""
  write_package yarn@4.0.0+sha224.abc123

  run "$main"

  [ "$status" -eq 1 ]
  [[ $output == *"::error::Failed to get the hash of yarn 4.1.0."* ]] || false
  [ "$(package_manager)" = yarn@4.0.0+sha224.abc123 ]
}

@test "updates the hash when there is one" {
  write_package pnpm@12.0.0+sha512.abc123

  run "$main"

  [ "$status" -eq 0 ]
  [ "$(package_manager)" = "pnpm@12.1.0+sha512.$integrity_hex" ]
  [ "$(output_of current-version)" = 12.0.0 ]
  [ "$(output_of new-version)" = 12.1.0 ]
}

@test "fails without a SHA-512 integrity when there is a hash" {
  write_package pnpm@12.0.0+sha512.abc123
  edit_package pnpm 'del(.versions[].dist.integrity)'

  run "$main"

  [ "$status" -eq 1 ]
  [[ $output == *"::error::Failed to get the hash of pnpm 12.1.0."* ]] || false
}

@test "keeps the format of the file" {
  mkdir app
  printf '{\r\n\t"packageManager" :  "pnpm@12.0.0",\r\n\t"a": [1,  2], "b": "\\u3042&"}\r\n\r\n' >app/package.json
  export INPUT_PATH=app/package.json

  run "$main"

  [ "$status" -eq 0 ]
  [ "$(od -c app/package.json)" = "$(printf '{\r\n\t"packageManager" :  "pnpm@12.1.0",\r\n\t"a": [1,  2], "b": "\\u3042&"}\r\n\r\n' | od -c)" ]
}

@test "does not change a nested field" {
  echo '{"a": {"packageManager": "pnpm@12.0.0"}, "packageManager": "pnpm@12.0.0"}' >package.json
  cp package.json before.json

  run "$main"

  [ "$status" -eq 1 ]
  [[ $output == *'::error::Failed to replace the `packageManager` field'* ]] || false
  cmp package.json before.json
}

@test "fails on invalid packageManager values" {
  for value in pnpm@12 pnpm@^12.0.0 pnpm@latest pnpm@12.01.0 pnpm@13.0.0-alpha.0; do
    write_package "$value"
    run "$main"
    [ "$status" -eq 1 ]
    [[ $output == *"::error::Invalid version \`$value\`"* ]] || false
    [ "$(package_manager)" = "$value" ]
  done

  write_package pnpm@11
  run "$main"
  [[ $output == *'such as `pnpm@11.3.1`'* ]] || false

  write_package pnpm@13
  run "$main"
  [[ $output == *'such as `pnpm@12.1.0`'* ]] || false

  write_package vlt@1.0.0
  run "$main"
  [ "$status" -eq 1 ]
  [[ $output == *'::error::Unsupported packageManager `vlt@1.0.0`'* ]] || false

  add_package bun '{"latest": "1.5.0"}' 1.4.0=2026-10-01 1.5.0=2026-11-01
  write_package bun@1.4.0+sha512.abc123
  run "$main"
  [ "$status" -eq 1 ]
  [[ $output == *"::error::A hash is not supported for bun."* ]] || false
}

@test "fails on a missing file, invalid JSON and a missing field" {
  run "$main"
  [ "$status" -eq 1 ]
  [[ $output == *"::error::File not found: package.json"* ]] || false

  echo '{' >package.json
  run "$main"
  [ "$status" -eq 1 ]
  [[ $output == *"::error::package.json is not a valid JSON object."* ]] || false

  echo '{}' >package.json
  run "$main"
  [ "$status" -eq 1 ]
  [[ $output == *'::error::The `packageManager` field is not found in package.json.'* ]] || false
}

@test "fails when the registry is unavailable or unexpected" {
  write_package npm@12.0.0
  run "$main"
  [ "$status" -eq 1 ]
  [[ $output == *"::error::Failed to fetch the releases of npm"* ]] || false

  echo '{"dist-tags": {}, "versions": {}}' >registry/npm
  run "$main"
  [ "$status" -eq 1 ]
  [[ $output == *"::error::Failed to read the releases of npm."* ]] || false
}

@test "fails on invalid inputs" {
  write_package pnpm@12.0.0

  for value in "" "major, current"; do
    INPUT_UPDATE_TYPES=$value run "$main"
    [ "$status" -eq 1 ]
    [[ $output == *"::error::Invalid update-types \`$value\`."* ]] || false
  done
  for value in -1 99999999999999999999; do
    INPUT_COOLDOWN=$value run "$main"
    [ "$status" -eq 1 ]
    [[ $output == *"::error::Invalid cooldown \`$value\`"* ]] || false
  done
}

@test "fails on a runner other than Linux" {
  write_package pnpm@12.0.0
  export RUNNER_OS=Windows

  run "$main"

  [ "$status" -eq 1 ]
  [[ $output == *"::error::update-package-manager supports only Linux runners, but this runner is Windows."* ]] || false
}

# Writes a pull request for the version with the given state and events.
add_pull() {
  local number=$1 state=$2 version=$3 merged=$4 events=$5 name=${6:-pnpm}
  local pulls=api/repos/owner/repo/pulls
  export GITHUB_REPOSITORY=owner/repo INPUT_PULL_REQUEST_BRANCH=update-package-manager
  [[ -f $pulls ]] || echo '[]' >"$pulls"
  jq --argjson number "$number" --arg state "$state" --arg version "$version" --arg merged "$merged" --arg name "$name" '
    . + [{number: $number, state: $state, merged_at: (if $merged == "" then null else $merged end),
          body: "Update.\n\n<!-- update-package-manager: \({path: "package.json", name: $name, version: $version} | tojson) -->"}]
  ' "$pulls" >edited.json
  mv edited.json "$pulls"
  mkdir -p "api/repos/owner/repo/issues/$number"
  echo "$events" >"api/repos/owner/repo/issues/$number/events"
}

closed_by_user='{"event": "closed", "actor": {"login": "user"}, "created_at": "2026-12-10T00:00:00Z"}'

@test "skips a version whose pull request was closed without merging" {
  write_package pnpm@11.1.0
  add_pull 3 closed 12.1.0 "" "[$closed_by_user,
    {\"event\": \"head_ref_deleted\", \"actor\": {\"login\": \"user\"}, \"created_at\": \"2026-12-10T00:00:08Z\"}]"

  run "$main"

  [ "$status" -eq 0 ]
  [ "$(package_manager)" = pnpm@11.1.0 ]
  [[ $output == *"::notice::Skipped the update of pnpm to 12.1.0, because pull request #3 for it was closed without merging."* ]] || false
  [[ $output != *"is up to date"* ]] || false
  [ "$(output_of updated)" = false ]
}

@test "updates when the closed pull request was for another version or package manager" {
  write_package pnpm@11.1.0
  add_pull 3 closed 12.0.0 "" "[$closed_by_user]"
  add_pull 4 closed 12.1.0 "" "[$closed_by_user]" npm

  run "$main"

  [ "$status" -eq 0 ]
  [ "$(package_manager)" = pnpm@12.1.0 ]
}

@test "updates when the pull request was closed by deleting its branch" {
  write_package pnpm@11.1.0
  add_pull 3 closed 12.1.0 "" '[
    {"event": "closed", "actor": {"login": "github-actions[bot]"}, "created_at": "2026-12-10T23:59:59Z"},
    {"event": "head_ref_deleted", "actor": {"login": "github-actions[bot]"}, "created_at": "2026-12-11T00:00:00Z"}]'

  run "$main"

  [ "$status" -eq 0 ]
  [ "$(package_manager)" = pnpm@12.1.0 ]
}

@test "updates when the pull request was merged or another one is open" {
  write_package pnpm@11.1.0
  add_pull 3 closed 12.1.0 "2026-12-10T00:00:00Z" "[$closed_by_user]"
  run "$main"
  [ "$(package_manager)" = pnpm@12.1.0 ]

  write_package pnpm@11.1.0
  add_pull 4 closed 12.1.0 "" "[$closed_by_user]"
  add_pull 5 open 12.1.0 "" '[]'
  run "$main"
  [ "$status" -eq 0 ]
  [ "$(package_manager)" = pnpm@12.1.0 ]
}

@test "updates with a warning when the pull requests cannot be read" {
  write_package pnpm@11.1.0
  export INPUT_PULL_REQUEST_BRANCH=update-package-manager

  run "$main"
  [ "$status" -eq 0 ]
  [[ $output == *"::warning::GITHUB_REPOSITORY is not set"* ]] || false

  write_package pnpm@11.1.0
  export GITHUB_REPOSITORY=owner/repo
  run "$main"
  [ "$status" -eq 0 ]
  [[ $output == *"::warning::Failed to read the pull requests on update-package-manager"* ]] || false
  [ "$(package_manager)" = pnpm@12.1.0 ]
}
