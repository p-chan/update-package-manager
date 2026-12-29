# Reduces npm registry documents to the data that is used.
#
# Input: an array of the documents. Yarn has two: `yarn` for 1.x, and
# `@yarnpkg/cli-dist` for 2.x and later.
# Arguments:
#   $name - the name of the package manager

def stable: test("^[0-9]+\\.[0-9]+\\.[0-9]+$");

{
  # Yarn 2 and later are published as another package, so its tags are used, and
  # the `latest` tag of the first package is the limit for 1.x.
  tags: (
    (last | ."dist-tags")
    + if $name == "yarn" then {"latest-1": (first | ."dist-tags".latest)} else {} end
  ),
  releases: [
    to_entries[]
    | .key as $i
    | .value
    | (.time // {}) as $time
    | .versions[]
    | select(.version | stable)
    | (.version | split(".") | map(tonumber)) as $v
    | select($name != "yarn" or ($v[0] >= 2) == ($i == 1))
    | select($time[.version] | type == "string")
    | {
        version,
        v: $v,
        date: $time[.version][0:10],
        deprecated: ((.deprecated // "") != ""),
        integrity: (.dist.integrity // ""),
        tarball: (.dist.tarball // "")
      }
  ]
}
| if (.tags.latest | type == "string" and stable) and (.releases | length > 0) then .
  else error("no stable releases") end
