# A gem that loads a shared library with FFI, answered from a library linked into the binary. The Ruby
# is what it would be anyway: it asks for libkohdemo.so by name.
require 'ffi'
module Demo
  extend FFI::Library
  ffi_lib 'libkohdemo.so'
  callback :transform, [:int], :int
  attach_function :koh_demo_add, %i[int int], :int
  attach_function :koh_demo_apply, %i[transform int], :int
  attach_function :koh_demo_name, [], :string
end
puts Demo.koh_demo_add(2, 3), Demo.koh_demo_apply(proc { |v| v * 2 }, 21), Demo.koh_demo_name
