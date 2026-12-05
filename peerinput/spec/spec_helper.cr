require "spec"
require "file_utils"
require "../src/peerinput/error"
require "../src/peerinput/*"

# Redirects HOME and the XDG dirs to a fresh temporary directory per example.
module SpecEnv
  KEYS = %w(HOME XDG_CONFIG_HOME XDG_RUNTIME_DIR)

  def self.with_temp_home(&)
    saved = KEYS.to_h { |key| {key, ENV[key]?} }
    root = File.tempname("peerinput-spec")
    Dir.mkdir_p(root)
    ENV["HOME"] = root
    ENV["XDG_CONFIG_HOME"] = File.join(root, ".config")
    ENV["XDG_RUNTIME_DIR"] = File.join(root, "run")
    yield Path[root]
  ensure
    saved.try &.each { |key, value| value ? (ENV[key] = value) : ENV.delete(key) }
    FileUtils.rm_rf(root) if root
  end

  def self.write(path : Path, text : String) : Nil
    Dir.mkdir_p(path.parent)
    File.write(path, text)
  end
end
