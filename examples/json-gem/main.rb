# A gem that replaces Ruby's own copy of an extension. Without the replacement, json 3.1's Ruby files
# run on Ruby's json 2.18 extension and crash while loading.
require 'json'
puts JSON::VERSION, JSON.generate({ a: [1] }), JSON.parse('{"b":2}').inspect
