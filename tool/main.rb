# What the koh binary runs: the packer, packed with the Ruby it needs. See platform/linux/build-tool.sh.
require 'kohakutou/cli'
Kohakutou::CLI.run(ARGV)
