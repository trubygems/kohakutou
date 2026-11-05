# No loader: the db is a filesystem, so Ruby's own require, autoload and script loading just work.
# expand_path gives Windows its drive letter, without which autoload can't tell a file is already loading.
$LOAD_PATH.replace(File.read('/__crate__/__load_path').split("\n").map { |p| File.expand_path("/__crate__/#{p}") })
module Kernel; def gem(*) = false; private :gem; end
ENV['GEM_PATH'] = '/__crate__'; ENV.delete('GEM_HOME')  # for RubyGems, which loads on first use
autoload(:Gem, 'rubygems')
if (d = ENV.delete('CRATE_DEBUG_EVAL')) then eval(d, TOPLEVEL_BINDING); exit end
