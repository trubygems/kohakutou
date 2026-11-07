#!/bin/bash
# Releases the prebuilt runtimes: the runtime layer's one file, for each Ruby series and arch.
#
# usage: release-runtime.sh collect <dir>             puts the runtimes, manifest.json and SHA256SUMS in <dir>
#        release-runtime.sh publish <dir> <tag>       attaches what's in <dir> to a new release on <tag>
#
# Only a runtime published from main can be released, so collect fails rather than building one. Nothing here runs
# what it pulls, so one job on either arch can do all of them. Linux only for now, as macOS and Windows links put the
# database inside the binary, so those have no runtime to release.
#
# Env for publish: GITHUB_SERVER_URL, GITHUB_REPOSITORY and GITHUB_TOKEN
set -euo pipefail
cd "$(dirname "$0")/../.."

ARCHES="amd64 arm64"

die() { echo "$*" >&2; exit 1; }

collect() {
  local dir=$1 series version arch ref container file key entries=""
  mkdir -p "$dir"
  while read -r series version; do
    for arch in $ARCHES; do
      ref=$(PLATFORM=linux/$arch KOH_RUBY_SERIES=$series docker/layers.sh ref runtime)
      key=${ref##*-}
      docker pull -q --platform "linux/$arch" "$ref" >/dev/null ||
        die "$ref isn't published. Only a commit whose runtime main has built can be released."
      file=koh-runtime-$version-linux-$arch
      container=$(docker create --platform "linux/$arch" "$ref" /koh-runtime)
      docker cp -q "$container:/koh-runtime" "$dir/$file"
      docker rm "$container" >/dev/null
      echo "$file: $(du -h "$dir/$file" | cut -f1), key $key"
      entries+="${entries:+,}
    {\"file\": \"$file\", \"ruby\": \"$version\", \"series\": \"$series\", \"os\": \"linux\", \"arch\": \"$arch\", \"key\": \"$key\", \"sha256\": \"$(sha256sum "$dir/$file" | cut -d' ' -f1)\"}"
    done
  done < <(awk '!/^#/ && NF { print $1, $2 }' platform/ruby-versions)
  printf '{\n  "commit": "%s",\n  "runtimes": [%s\n  ]\n}\n' "$(git rev-parse HEAD)" "$entries" > "$dir/manifest.json"
  (cd "$dir" && sha256sum koh-runtime-* manifest.json > SHA256SUMS)
}

api() {  # method path [curl args], prints the response. The token goes on stdin, as arguments can be read from the process list.
  local method=$1 path=$2; shift 2
  printf 'header = "Authorization: token %s"\n' "$GITHUB_TOKEN" |
    curl -fsS -K - --connect-timeout 10 -X "$method" "$@" "$GITHUB_SERVER_URL/api/v1/repos/$GITHUB_REPOSITORY/$path"
}

publish() {
  local dir=$1 tag=$2 file
  # A draft until every file is there, so nobody finds half a release. The release's id comes first in the response.
  RELEASE_ID=$(api POST releases -H 'Content-Type: application/json' \
         -d "{\"tag_name\": \"$tag\", \"name\": \"$tag\", \"draft\": true, \"body\": \"Prebuilt runtimes for Linux. See manifest.json for what each one is.\"}" |
       grep -o '"id":[0-9]*' | head -1 | cut -d: -f2)
  [ -n "$RELEASE_ID" ] || die "no release id in the response"
  # A draft left behind would stop a rerun creating the release for this tag.
  trap 'api DELETE "releases/$RELEASE_ID" >/dev/null || true' EXIT
  for file in "$dir"/*; do
    echo "uploading $(basename "$file")"
    api POST "releases/$RELEASE_ID/assets?name=$(basename "$file")" -F "attachment=@$file" >/dev/null
  done
  api PATCH "releases/$RELEASE_ID" -H 'Content-Type: application/json' -d '{"draft": false}' >/dev/null
  trap - EXIT
  echo "released $tag"
}

case "${1:-}" in
  collect) [ $# = 2 ] || die "usage: $0 collect <dir>"; collect "$2" ;;
  publish) [ $# = 3 ] || die "usage: $0 publish <dir> <tag>"; publish "$2" "$3" ;;
  *) die "usage: $0 collect <dir> | publish <dir> <tag>" ;;
esac
