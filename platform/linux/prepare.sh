set -e
# Nothing to do on the gems-broker layer, whose gems are already installed.
sh /koh/platform/linux/install-gems.sh
if [ "$KOH_UPX" = 1 ]; then apk add --no-cache upx >/dev/null; fi
sh /koh/platform/linux/build.sh
