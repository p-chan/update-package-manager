# Resolves the version to update to and builds the outputs.
#
# Arguments:
#   $name        - the package manager: "npm", "pnpm", "yarn" or "bun"
#   $current     - the current version, e.g. "11.9.0"
#   $updateTypes - the update types to apply, e.g. ["major", "minor", "patch"]
#   $cooldown    - days a release must age before it is used
#   $now         - the current time in seconds since the epoch
#   $dismissed   - versions not to update to, because their pull requests were closed
#   $path        - the path of the updated file, used in the pull request body
#   $registry    - the output of releases.jq
#   $advisories  - https://docs.github.com/en/rest/security-advisories/global-advisories

include "dates";

def ver: split(".") | map(tonumber);
def vstr: map(tostring) | join(".");
# The part of the version that changes from $c, for a release with .v.
def updateType($c):
  if .v[0] != $c[0] then "major" elif .v[1] != $c[1] then "minor" else "patch" end;

# Advisories use ranges such as ">= 11.0.0, < 11.11.0" and "<= 1.21.1".
def comparator: "^(?<op><=|>=|<|>|=)\\s*(?<version>[0-9]+\\.[0-9]+\\.[0-9]+)(?<pre>-[0-9A-Za-z.-]+)?$";
def comparators: split(",") | map(gsub("^\\s+|\\s+$"; ""));
# Whether the stable version $v matches. A pre-release comes right before the
# stable version with the same numbers.
def matches($v):
  capture(comparator)
  | (.version | ver) as $b
  | if .pre != null then
      if .op == "<" or .op == "<=" then $v < $b elif .op == "=" then false else $v >= $b end
    elif .op == "<" then $v < $b
    elif .op == "<=" then $v <= $b
    elif .op == ">" then $v > $b
    elif .op == ">=" then $v >= $b
    else $v == $b
    end;
def understood: comparators | length > 0 and all(.[]; test(comparator));
# Yarn 1.x and later versions are published as different packages.
def packages($v):
  if $name != "yarn" then [$name]
  elif $v[0] < 2 then ["yarn"]
  else ["@yarnpkg/cli-dist", "@yarnpkg/cli"]
  end;
def affects($v): packages($v) as $names
  | any(.ranges[]; (.package as $p | any($names[]; . == $p)) and (.range | comparators | all(.[]; matches($v))));
# Whether $v is the first release, after $previous, with a published fix.
def fixes($previous; $v):
  (affects($v) | not) and any(.ranges[].patched | values; $previous < . and . <= $v);

def releaseUrl:
  if $name == "npm" then "https://github.com/npm/cli/releases/tag/v\(.version)"
  elif $name == "pnpm" then "https://github.com/pnpm/pnpm/releases/tag/v\(.version)"
  elif $name == "bun" then "https://github.com/oven-sh/bun/releases/tag/bun-v\(.version)"
  elif .v[0] < 2 then "https://github.com/yarnpkg/yarn/releases/tag/v\(.version)"
  else "https://github.com/yarnpkg/berry/releases/tag/%40yarnpkg%2Fcli%2F\(.version)"
  end;

def cell: tostring | gsub("[\r\n]+"; " ") | gsub("\\|"; "\\|");

($current | ver) as $cur
| ($now / 86400 | floor) as $today
| (packages([1]) + packages([2]) | unique) as $packages
| $registry[0].tags as $tags
| $registry[0].releases as $stable
| ($tags.latest | ver) as $latest
# Known vulnerabilities of the current version. Advisories with a range that is
# not understood are ignored, because whether they are fixed is unknown.
| [$advisories[0][]
    | select(type == "object" and .withdrawn_at == null)
    | {
        ids: [(.cve_id, .ghsa_id) | strings],
        severity: (.severity // "unknown" | tostring),
        description: (.summary // "" | tostring),
        url: ((.html_url | strings) // null),
        ranges: [.vulnerabilities | arrays | .[] | objects
          | select(.package.ecosystem? == "npm")
          | select(.package.name? as $p | any($packages[]; . == $p))
          | {
              package: .package.name,
              range: (.vulnerable_version_range | tostring),
              patched: (.first_patched_version
                | if type == "string" and test("^[0-9]+\\.[0-9]+\\.[0-9]+(-|$)") then split("-")[0] | ver else null end)
            }]
      }
    | select(.ranges | length > 0 and all(.[]; .range | understood))
    | select(affects($cur))] as $vulns
| (first($stable[] | select(.v == $cur) | .date) // null) as $currentDate
# Releases that were not promoted to the `latest` tag, or to a tag such as
# `latest-11` when there is one, may still be in testing. A major version newer
# than `latest` is used only when the current version is already on it.
| [$stable[]
    | select(.v > $cur and (.deprecated | not))
    | select(
        if .v[0] > $latest[0] then .v[0] == $cur[0]
        elif .v[0] == $latest[0] then .v <= $latest
        else
          .v as $v
          | $tags["latest-\($v[0])"]
          | if type == "string" and test("^[0-9]+\\.[0-9]+\\.[0-9]+$") then $v <= ver else true end
        end)]
| sort_by(.v) as $candidates
# A security release is the first one, in the order of versions, that has the
# fix published in the advisory of a vulnerability of the current version. Other
# releases wait for the cooldown as usual, even when they are not in the affected
# range, because they may not be a fix.
| [range($candidates | length) as $i
    | (if $i == 0 then $cur else $candidates[$i - 1].v end) as $previous
    | $candidates[$i]
    | .v as $v
    | . + {
        type: updateType($cur),
        security: any($vulns[]; fixes($previous; $v)),
        later: (.v[0] == $cur[0] or $currentDate == null or .date > $currentDate)
      }
    | . + {
        ready: (.security or $today - (.date | days) >= $cooldown),
        allowed: (.type as $t | any($updateTypes[]; . == $t))
      }] as $newer
| ([$newer[] | select(.allowed and .ready)] | last) as $candidate
# A dismissed version is not updated to, and older releases are not used
# instead, like Dependabot does for a closed pull request.
| ($candidate != null and any($dismissed[]; . == $candidate.version)) as $isDismissed
| (if $isDismissed then null else $candidate end) as $target
| (if $target then $target.v else $cur end) as $new
| (if $candidate then $candidate.v else $cur end) as $chosen
# When the major version changes, only releases since the current one are listed.
| [$newer[] | select(.v[0] == $new[0] and .v <= $new and (.later or .v == $new))] as $releases
| [$newer[] | select(.allowed and (.ready | not) and .v > $chosen) | .version] as $pending
# The newest ready release that is not applied because of its update type.
| ([$newer[] | select((.allowed | not) and .ready and .v > $chosen)] | last) as $skipped
| ($target != null and $target.security and $today - ($target.date | days) < $cooldown) as $skippedCooldown
| (if $target then [$vulns[] | select(affects($new) | not) | del(.ranges)] else [] end) as $cves
| ($cves | length > 0) as $security
| ($new | vstr) as $newVersion
| {
    updated: ($target != null),
    dismissed: (if $isDismissed then $candidate.version else null end),
    known: any($stable[]; .v == $cur),
    new: $newVersion,
    integrity: ($target.integrity // ""),
    tarball: ($target.tarball // ""),
    updateType: ($target.type // ""),
    skipped: (if $skipped then {version: $skipped.version, type: $skipped.type} else null end),
    security: $security,
    pending: $pending,
    cves: $cves,
    title: (if $target then "chore(deps): \(if $security then "[security] " else "" end)bump \($name) from \($current) to \($newVersion)" else "" end),
    body: (if $target then
      [
        "Update \($name) in `\($path)` from `\($current)` to `\($newVersion)`.",
        (if $security then
          "> [!IMPORTANT]\n> This update includes security fixes."
          + (if $skippedCooldown then " It is applied without waiting for the \($cooldown)-day cooldown." else "" end)
        else empty end),
        ([
          "## Releases",
          "",
          "| Version | Date |",
          "| --- | --- |",
          ($releases | reverse | .[] | "| [\(.version)](\(releaseUrl)) | \(.date) |")
        ] | join("\n")),
        (if $security then
          [
            "## Fixed vulnerabilities",
            "",
            "| ID | Severity | Description |",
            "| --- | --- | --- |",
            ($cves[] as $c
              | ($c.ids | join(", ")) as $ids
              | "| \(if $c.url then "[\($ids)](\($c.url))" else $ids end) | \($c.severity | cell) | \($c.description | cell) |")
          ] | join("\n")
        else empty end),
        "---\n\n<sub>Generated by [update-package-manager](https://github.com/p-chan/update-package-manager).</sub>",
        # Read back to find the version of a closed pull request.
        "<!-- update-package-manager: \({path: $path, name: $name, version: $newVersion} | tojson) -->"
      ] | join("\n\n")
    else "" end)
  }
