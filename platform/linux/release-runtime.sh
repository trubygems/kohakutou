#!/bin/bash
# Releases the runtime layer's two files, for each Ruby series and arch: the prebuilt runtime, and the koh binary made
# from it, which packages an app with no Ruby or compiler.
#
# usage: release-runtime.sh collect <dir>             puts them, manifest.json and SHA256SUMS in <dir>
#        release-runtime.sh publish <dir> <tag>       attaches what's in <dir> to the release on <tag>, made if need be,
#                                                     on GitHub with gh, otherwise on Gitea
#
# Only a runtime published from main can be released, so collect fails rather than building one. Nothing here runs
# what it pulls, so one job on either arch can do all of Linux. macOS's files need a Mac to fetch and check them, so
# platform/macos/release-runtime.sh and platform/windows/release-runtime.sh put them in <dir> first, and collect adds
# their .entries files to the manifest.
# Windows has no runtime yet.
#
# Env for publish: GITHUB_SERVER_URL, GITHUB_REPOSITORY and GITHUB_TOKEN
set -euo pipefail
cd "$(dirname "$0")/../.."

ARCHES="amd64 arm64"

die() { echo "$*" >&2; exit 1; }

collect() {
  local dir=$1 series version arch ref container file tool key line entries=""
  mkdir -p "$dir"
  while read -r series version; do
    for arch in $ARCHES; do
      ref=$(PLATFORM=linux/$arch KOH_RUBY_SERIES=$series docker/layers.sh ref runtime)
      key=${ref##*-}
      docker pull -q --platform "linux/$arch" "$ref" >/dev/null ||
        die "$ref isn't published. Only a commit whose runtime main has built can be released."
      file=koh-runtime-$version-linux-$arch
      container=$(docker create --platform "linux/$arch" "$ref" /koh-runtime)
      tool=koh-$version-linux-$arch
      docker cp -q "$container:/koh-runtime" "$dir/$file"
      docker cp -q "$container:/koh" "$dir/$tool"
      docker rm "$container" >/dev/null
      echo "$file: $(du -h "$dir/$file" | cut -f1), key $key"
      entries+="${entries:+,}
    {\"file\": \"$file\", \"ruby\": \"$version\", \"series\": \"$series\", \"os\": \"linux\", \"arch\": \"$arch\", \"key\": \"$key\", \"sha256\": \"$(sha256sum "$dir/$file" | cut -d' ' -f1)\", \"tool\": \"$tool\", \"tool_sha256\": \"$(sha256sum "$dir/$tool" | cut -d' ' -f1)\"}"
    done
  done < <(awk '!/^#/ && NF { print $1, $2 }' platform/ruby-versions)
  for other in "$dir"/macos*.entries "$dir"/windows*.entries; do
    [ -f "$other" ] || continue
    while IFS= read -r line; do
      entries+=",
$line"
    done < "$other"
    rm "$other"
  done
  printf '{\n  "commit": "%s",\n  "runtimes": [%s\n  ]\n}\n' "$(git rev-parse HEAD)" "$entries" > "$dir/manifest.json"
  (cd "$dir" && sha256sum koh-* manifest.json > SHA256SUMS)
}

api() {  # method path [curl args], prints the response. The token goes on stdin, as arguments can be read from the process list.
  local method=$1 path=$2; shift 2
  printf 'header = "Authorization: token %s"\n' "$GITHUB_TOKEN" |
    curl -fsS -K - --connect-timeout 10 -X "$method" "$@" "$GITHUB_SERVER_URL/api/v1/repos/$GITHUB_REPOSITORY/$path"
}

# GitHub, with gh: the same steps as publish below.
publish_github() {
  local dir=$1 tag=$2 have file name
  export GH_TOKEN=$GITHUB_TOKEN GH_REPO=$GITHUB_REPOSITORY
  if have=$(gh release view "$tag" --json assets -q '.assets[].name' 2>/dev/null); then
    echo "adding to the existing release for $tag"
  else
    # A draft until every file is there, so nobody finds half a release. --verify-tag, as the tag is what was tested.
    gh release create "$tag" --draft --verify-tag --title "$tag" \
      --notes "Prebuilt runtimes for Linux, macOS and Windows, and the koh binary that packages an app onto one. See manifest.json for what each one is."
    have=""
    # A draft left behind would be picked up by a rerun. It leaves the tag.
    trap 'gh release delete "$tag" --yes >/dev/null 2>&1 || true' EXIT
  fi
  for file in "$dir"/*; do
    name=$(basename "$file")
    if printf '%s\n' "$have" | grep -qxF "$name"; then echo "already has $name"; continue; fi
    echo "uploading $name"
    gh release upload "$tag" "$file"
  done
  gh release edit "$tag" --draft=false >/dev/null
  trap - EXIT
  echo "released $tag"
}

publish() {
  local dir=$1 tag=$2 release created="" file name
  case "$GITHUB_SERVER_URL" in https://github.com) publish_github "$dir" "$tag"; return ;; esac
  # A release made in Gitea's web UI makes the tag too, so it's already there when this runs. Keep it, and its text.
  if release=$(api GET "releases/tags/$tag" 2>/dev/null); then
    echo "adding to the existing release for $tag"
  else
    # A draft until every file is there, so nobody finds half a release.
    release=$(api POST releases -H 'Content-Type: application/json' \
           -d "{\"tag_name\": \"$tag\", \"name\": \"$tag\", \"draft\": true, \"body\": \"Prebuilt runtimes for Linux and macOS, and the koh binary that packages an app onto one. See manifest.json for what each one is.\"}")
    created=1
  fi
  # The release's own id comes first in the response.
  RELEASE_ID=$(printf '%s' "$release" | sed -n 's/^{"id":\([0-9]*\).*/\1/p')
  [ -n "$RELEASE_ID" ] || die "no release id in the response"
  # A draft left behind would be picked up by a rerun. A release this didn't make isn't its to delete.
  [ -z "$created" ] || trap 'api DELETE "releases/$RELEASE_ID" >/dev/null || true' EXIT
  for file in "$dir"/*; do
    name=$(basename "$file")
    if printf '%s' "$release" | grep -q "\"name\":\"$name\""; then
      echo "already has $name"
      continue
    fi
    echo "uploading $name"
    api POST "releases/$RELEASE_ID/assets?name=$name" -F "attachment=@$file" >/dev/null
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
