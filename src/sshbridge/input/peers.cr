require "json"

module PeerInput
  # :nodoc:
  #
  # Names of the peers sshbridge has paired with this machine.
  module Peers
    def self.names : Array(String)
      path = Paths.peers_file
      return [] of String unless File.exists?(path)
      JSON.parse(File.read(path)).as_a.compact_map(&.["name"]?.try(&.as_s?))
    rescue JSON::ParseException | TypeCastError
      raise Error.new("#{path}: not a sshbridge peer list")
    end
  end
end
