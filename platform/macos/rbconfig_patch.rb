[RbConfig::CONFIG, RbConfig::MAKEFILE_CONFIG].each do |config|
  config["CC"] = (String.new << "xcrun clang")
  config["CXX"] = (String.new << "xcrun clang++")
  config["CPP"] = (String.new << "xcrun clang -E")
  config["LDSHARED"] = (String.new << "xcrun clang -dynamic -bundle")
  config["LDSHAREDXX"] = (String.new << "xcrun clang++ -dynamic -bundle")
  config["CFLAGS"] = config["cflags"].dup if config.key?("cflags")
  config["CXXFLAGS"] = config["cxxflags"].dup if config.key?("cxxflags")
  config["RUBY_EXEC_PREFIX"] = config["exec_prefix"].dup if config.key?("exec_prefix")
  config.delete("CC_VERSION")
end
