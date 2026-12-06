require "spec"
require "../src/sshbridge/*"
require "../src/sshbridge/input/*"

# Redirects HOME and the XDG dirs to a fresh temporary directory per example.
module SpecEnv
  KEYS = %w(HOME XDG_CONFIG_HOME XDG_RUNTIME_DIR)

  def self.with_temp_home(&)
    saved = KEYS.to_h { |key| {key, ENV[key]?} }
    root = File.tempname("sshbridge-spec")
    Dir.mkdir_p(root)
    ENV["HOME"] = root
    ENV["XDG_CONFIG_HOME"] = File.join(root, ".config")
    ENV["XDG_RUNTIME_DIR"] = File.join(root, "run")
    yield Path[root]
  ensure
    saved.try &.each { |key, value| value ? (ENV[key] = value) : ENV.delete(key) }
    FileUtils.rm_rf(root) if root
  end
end

USER_KEY = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEQKfXQ8tVYtwRZ0kKk3wDtDTRgu+6Mf2nZqY6uVb8sB"
HOST_KEY = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBkv3v2B9hKqv1RiXo5PZQXkL6lB2Gm2l8xH6yTzE1aZ"

def sample_peer(name = "mainframe", address = "192.168.0.42") : SSHBridge::Peer
  SSHBridge::Peer.new(name, "spaceman", 22, address, HOST_KEY, USER_KEY)
end
