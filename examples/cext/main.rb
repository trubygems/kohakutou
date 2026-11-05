# Gems with their own C extensions and no other libraries.
require 'bcrypt'; require 'msgpack'; require 'bigdecimal'
puts BCrypt::Password.new(BCrypt::Password.create('secret', cost: 4)) == 'secret'
puts MessagePack.unpack({ 'a' => [1, 2] }.to_msgpack).inspect
puts((BigDecimal('0.1') + BigDecimal('0.2')).to_s)
