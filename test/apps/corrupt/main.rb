# koh.dbpatch damages data.txt inside the archive, which the checksum catches before this runs.
begin
  puts "read #{File.read('/__koh__/app/data.txt').inspect}"
rescue SystemCallError => e
  puts e.class
end
