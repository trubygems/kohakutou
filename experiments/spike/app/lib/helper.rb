leaked_local = 1
module Helper; DIR = __dir__; FILE = __FILE__; def self.hi = 'helper-loaded'; end
module Str; refine(String) { def shout = upcase }; end
using Str
