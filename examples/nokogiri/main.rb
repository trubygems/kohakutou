# A gem with vendored C libraries: libxml2 and libxslt.
require 'nokogiri'
doc = Nokogiri::HTML('<ul><li class="a">one</li><li>two</li></ul>')
puts doc.css('li.a').text, doc.xpath('//li').size
xsl = Nokogiri::XSLT('<xsl:stylesheet version="1.0" xmlns:xsl="http://www.w3.org/1999/XSL/Transform"><xsl:output method="text"/><xsl:template match="/">xslt <xsl:value-of select="//b"/></xsl:template></xsl:stylesheet>')
puts xsl.apply_to(Nokogiri::XML('<a><b>ok</b></a>')).strip
