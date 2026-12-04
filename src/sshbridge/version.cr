require "log"

# Bridges SSH between machines on a LAN: discovery, pairing, persistent
# connections, file transfer and remote commands, all on top of OpenSSH.
module SSHBridge
  VERSION = {{ `shards version "#{__DIR__}/../.."`.chomp.stringify }}

  # :nodoc:
  Log = ::Log.for("sshbridge")

  # :nodoc:
  class Error < Exception
  end
end
