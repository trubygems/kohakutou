# RubyGems loads this by name as it finishes loading. The binary is its own GEM_PATH: gems/ and
# specifications/ are packed. Setting it here keeps it out of the environment child processes inherit.
Gem.paths = { 'GEM_PATH' => File.expand_path('/__koh__'), 'GEM_HOME' => nil }
