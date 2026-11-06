# koh.dbsql damages data.txt inside the database. Reading it has to raise, not return nothing.
begin
  puts "read #{File.read('/__koh__/app/data.txt').inspect}"
rescue SystemCallError => e
  puts e.class
end
