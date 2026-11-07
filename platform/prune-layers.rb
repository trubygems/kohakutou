#!/usr/bin/env ruby
# Prunes old layers from the registry, in kohakutou-build (docker/layers.sh's tags) and kohakutou-layers
# (platform/native-layers.sh's packages). A layer is named <what it is>-<key>, so everything before the key says which
# Ruby series and platform it's for, and the newest few of each are kept. Anything not named that way is left alone,
# which includes the digests a container image has as well as its tags. A layer that's gone is only rebuilt.
#
# usage: PACKAGES_TOKEN=... ruby platform/prune-layers.rb [--keep N] [--delete]
#
# It only lists what it would delete unless given --delete. The token needs read:package, and write:package to delete.
# Optional env: KOH_LAYER_SERVER, default https://git.local, and KOH_LAYER_OWNER, default you54f. A container's blobs
# go when Gitea's own cleanup next runs. Nothing here touches a runner's Docker images.
require 'json'
require 'net/http'
require 'uri'

module PruneLayers
  PACKAGES = { 'container' => 'kohakutou-build', 'generic' => 'kohakutou-layers' }.freeze
  NAMED = /\A(.+)-\h{12,}\z/

  # What to delete of [{ 'version' =>, 'created_at' => }], newest first within each kind of layer.
  def self.plan(versions, keep)
    versions.select { |v| v['version'].match?(NAMED) }
            .group_by { |v| v['version'][NAMED, 1] }
            .sort.flat_map { |_, same| same.sort_by { |v| [v['created_at'], v['version']] }.reverse.drop(keep) }
  end

  class Client
    def initialize(server, owner, token)
      @base = URI("#{server}/api/v1/packages/#{owner}")
      @token = token
    end

    def versions(type, name)
      found = []
      (1..).each do |page|
        got = JSON.parse(request(Net::HTTP::Get, "?type=#{type}&q=#{name}&limit=50&page=#{page}"))
        break found if got.empty?
        found.concat(got.select { |p| p['name'] == name })
      end
    end

    def delete(type, name, version)
      request(Net::HTTP::Delete, "/#{type}/#{name}/#{URI.encode_www_form_component(version)}")
    end

    private

    def request(method, rest)
      uri = URI("#{@base}#{rest}")
      req = method.new(uri)
      req['Authorization'] = "token #{@token}"
      res = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == 'https') { |http| http.request(req) }
      raise "#{method::METHOD} #{uri}: #{res.code} #{res.message}" unless res.is_a?(Net::HTTPSuccess)
      res.body
    end
  end

  def self.run(client, keep, delete, out = $stdout)
    PACKAGES.sum do |type, name|
      versions = client.versions(type, name)
      going = plan(versions, keep)
      out.puts "#{name}: #{versions.size} versions, #{going.size} to delete"
      going.each do |v|
        out.puts "  #{delete ? 'deleting' : 'would delete'} #{v['version']} (#{v['created_at']})"
        client.delete(type, name, v['version']) if delete
      end
      going.size
    end
  end
end

if $PROGRAM_NAME == __FILE__
  args = ARGV.dup
  delete = !args.delete('--delete').nil?
  at = args.index('--keep')
  keep = at ? Integer(args.slice!(at, 2)[1]) : 2
  abort 'usage: prune-layers.rb [--keep N] [--delete]' unless args.empty? && keep.positive?
  token = ENV['PACKAGES_TOKEN'] or abort 'PACKAGES_TOKEN is needed, even to list packages'
  client = PruneLayers::Client.new(ENV.fetch('KOH_LAYER_SERVER', 'https://git.local'),
                                   ENV.fetch('KOH_LAYER_OWNER', 'you54f'), token)
  count = PruneLayers.run(client, keep, delete)
  puts delete ? "deleted #{count}" : "#{count} to delete: run with --delete to do it"
end
