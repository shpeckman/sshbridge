require "socket"

module SSHBridge
  # :nodoc:
  #
  # Whitelists for every value that arrives from the network and ends up in
  # ssh_config, authorized_keys or known_hosts. Anything else is rejected so a
  # peer cannot inject options or extra lines.
  module Valid
    extend self

    NAME = /\A[a-z0-9][a-z0-9-]{0,62}\z/
    USER = /\A[a-z_][a-z0-9_.-]{0,31}\z/i
    KEY  = /\A(?:ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(?:256|384|521)|sk-ssh-ed25519@openssh\.com) [A-Za-z0-9+\/]+={0,2}\z/

    def name?(value : String) : Bool
      NAME.matches?(value)
    end

    def user?(value : String) : Bool
      USER.matches?(value)
    end

    def key?(value : String) : Bool
      KEY.matches?(value)
    end

    def port?(value : Int32) : Bool
      1 <= value <= 65535
    end

    def address?(value : String) : Bool
      Socket::IPAddress.valid?(value)
    end
  end
end
