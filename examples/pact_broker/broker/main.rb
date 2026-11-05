# The broker as a single binary: Puma serving config.ru out of the packed filesystem.
if ARGV[0] == 'probe'  # exercises the native gems without starting a server
  require 'nokogiri'; require 'sanitize'; require 'sqlite3'; require 'redcarpet'; require 'puma'
  html = Nokogiri::HTML5('<p class=a>hi<script>x</script></p>')
  xslt = Nokogiri::XSLT('<xsl:stylesheet version="1.0" xmlns:xsl="http://www.w3.org/1999/XSL/Transform"><xsl:output method="text"/><xsl:template match="/">got <xsl:value-of select="r"/></xsl:template></xsl:stylesheet>')
  db = SQLite3::Database.new(':memory:')
  puts "ruby #{RUBY_VERSION} nokogiri #{Nokogiri::VERSION} libxml #{Nokogiri::VERSION_INFO['libxml']['loaded']} sqlite #{db.get_first_value('select sqlite_version()')} puma #{Puma::Const::PUMA_VERSION}"
  puts "html5: #{html.at_css('p.a').text}"
  puts "xslt: #{xslt.transform(Nokogiri::XML('<r>42</r>')).to_s.strip}"
  puts "sanitize: #{Sanitize.fragment('<b>ok</b><script>x</script>')}"
  puts "markdown: #{Redcarpet::Markdown.new(Redcarpet::Render::HTML).render('**ok**').strip}"
  exit
end

require 'puma/cli'
port = ENV.fetch('PORT', '9292')
Puma::CLI.new(['--bind', "tcp://0.0.0.0:#{port}", '--threads', '0:8', '--environment', 'production',
               '/__crate__/app/config.ru', *ARGV]).run
