# Stage C2 of docs/PLAN-outstanding.md: runs `koh exts --no-build` beside a build.sh's own extension loop and fails
# the build if they disagree. Sourced by each platform's build.sh; goes when C3 replaces the loops with koh exts.
#
# usage: shadow_exts <koh command> <work> <name> <os> <app> <gems> <ruby build> [--min]
#   Call after the loop (and any KOH_MIN drops), with ALLA, EXTA and GEMLIBS as the loop left them.
shadow_exts() {
  _koh=$1 _w=$2 _name=$3 _os=$4 _app=$5 _gems=$6 _rb=$7; shift 7
  _s=$_w/shadow; rm -rf "$_s"; mkdir -p "$_s"
  # The loop doesn't export these, and koh.libs may name them.
  KOH_LIBDIR=${KOH_LIBDIR:-} $_koh exts --gems "$_gems" --app "$_app" --work "$_s" --ruby-build "$_rb" --os "$_os" \
    --name "$_name" --no-build "$@" > "$_s/out.log" 2>&1 || { cat "$_s/out.log"; echo "koh exts failed"; exit 1; }
  _bad=""
  for f in extinit.c static_exts.h; do cmp -s "$_w/$f" "$_s/$f" || { diff "$_w/$f" "$_s/$f" || true; _bad="$_bad $f"; }; done
  cmp -s "$_w/$_name.skip" "$_s/$_name.skip" || { diff "$_w/$_name.skip" "$_s/$_name.skip" || true; _bad="$_bad skip"; }
  # Words, not spacing: the loop leaves leading and trailing spaces.
  for v in ALLA EXTA GEMLIBS; do
    _mine=$(eval echo "\$$v")
    _theirs=$(. "$_s/$_name.exts.rsp"; eval echo "\$$v" | sed "s#$_s/#$_w/#g")
    [ "$_mine" = "$_theirs" ] || { echo "$v, build.sh: $_mine"; echo "$v, koh exts: $_theirs"; _bad="$_bad $v"; }
  done
  [ -z "$_bad" ] || { echo "koh exts disagrees with build.sh's loop on:$_bad"; exit 1; }
  echo "koh exts agrees"
}
