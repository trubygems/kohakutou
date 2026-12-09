#!/bin/bash
# Builds the kohakutou gem for a rel-* tag and pushes it to the owner's RubyGems registry: GitHub Packages on GitHub,
# otherwise Gitea's.
#
# usage: release-gem.sh build <tag> <dir>    writes <dir>/kohakutou-<version>.gem, versioned from the tag
#        release-gem.sh push <dir>           needs PACKAGES_TOKEN, GITHUB_SERVER_URL and GITHUB_REPOSITORY_OWNER. On GitHub
#                                            the job token will do, with packages: write
#
# rel-0.0.13 makes 0.0.13, so the gem and `koh --version` match the release. The build runs in a pinned Alpine
# with its Ruby, as the runner has none; files go in and out with docker cp, as kohakutou.yml's do.
set -euo pipefail
cd "$(dirname "$0")/.."
die() { echo "release-gem: $*" >&2; exit 1; }

IMAGE=alpine:3.22@sha256:bfe7ceb9f09ec0566c48fb93356e45a47a00be5a1dd14fa5b909e7709c66b034

build() {
  local tag=$1 dir=$2 version
  version=${tag#rel-}
  [[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "$tag isn't rel-<major>.<minor>.<patch>"
  mkdir -p "$dir"
  container=$(docker create "$IMAGE" sh -c "apk add -q --no-cache ruby >/dev/null && cd /src &&
    sed -i \"s/VERSION = '[^']*'/VERSION = '$version'/\" lib/kohakutou/version.rb &&
    gem build -q kohakutou.gemspec -o /kohakutou.gem")
  trap 'docker rm -f "$container" >/dev/null 2>&1 || true' EXIT
  git archive --format=tar --prefix=src/ HEAD | docker cp - "$container:/"
  docker start -a "$container"
  docker cp -q "$container:/kohakutou.gem" "$dir/kohakutou-$version.gem"
  echo "built $dir/kohakutou-$version.gem"
}

push() {
  local dir=$1 gem code
  gem=$(ls "$dir"/kohakutou-*.gem) || die "no gem in $dir"
  [ -n "${PACKAGES_TOKEN:-}" ] || die "PACKAGES_TOKEN is needed to push"
  # The token goes on stdin, as arguments can be read from the process list. The body is the gem itself, as gem push
  # sends it: curl's default form type makes Gitea look for a multipart file.
  # On GitHub, its RubyGems registry, which takes the job token as gem push's credentials file has it.
  local auth="token $PACKAGES_TOKEN" url=$GITHUB_SERVER_URL/api/packages/$GITHUB_REPOSITORY_OWNER/rubygems/api/v1/gems
  if [ "$GITHUB_SERVER_URL" = https://github.com ]; then
    auth="Bearer $PACKAGES_TOKEN"; url=https://rubygems.pkg.github.com/$GITHUB_REPOSITORY_OWNER/api/v1/gems
  fi
  code=$(printf 'header = "Authorization: %s"\n' "$auth" |
    curl -sS -K - --connect-timeout 10 -o "$dir/response" -w '%{http_code}' -X POST \
      -H 'Content-Type: application/octet-stream' --data-binary "@$gem" "$url")
  cat "$dir/response" >&2; echo >&2
  case $code in
    200|201) echo "pushed $(basename "$gem")" ;;
    # A rerun of the same tag builds the same gem from the same commit.
    409) echo "$(basename "$gem") is already published" ;;
    *) grep -qi 'already' "$dir/response" && echo "$(basename "$gem") is already published" ||
         die "pushing $(basename "$gem") gave HTTP $code" ;;
  esac
  rm -f "$dir/response"
}

case ${1:-} in
  build) [ $# = 3 ] || die "usage: $0 build <tag> <dir>"; build "$2" "$3" ;;
  push) [ $# = 2 ] || die "usage: $0 push <dir>"; push "$2" ;;
  *) die "usage: $0 build <tag> <dir> | push <dir>" ;;
esac
