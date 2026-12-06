require "../spec_helper"

private def write(root : Path, relative : String, content : String) : Nil
  path = root / relative
  Dir.mkdir_p(path.parent)
  File.write(path, content)
end

describe SSHBridge::ShareStore do
  it "saves, loads and checks which peer a share is offered to" do
    SpecEnv.with_temp_home do |home|
      store = SSHBridge::ShareStore.load
      store["proj"] = SSHBridge::Share.new("proj", (home / "proj").to_s, ["mainframe"], false)
      store.save
      loaded = SSHBridge::ShareStore.load
      loaded.offered("proj", "mainframe").live?.should be_false
      expect_raises(SSHBridge::Error, "share 'proj' is not shared with laptop") { loaded.offered("proj", "laptop") }
      expect_raises(SSHBridge::Error, /no share 'proh'/) { loaded.fetch("proh") }
    end
  end

  it "takes an offered share into ~/Shared/NAME" do
    SpecEnv.with_temp_home do |home|
      store = SSHBridge::ShareStore.new
      share, added = store.accept("proj", "mainframe")
      added.should be_true
      share.path.should eq (home / "Shared" / "proj").to_s
      Dir.exists?(share.root).should be_true
      store.accept("proj", "mainframe")[1].should be_false
      store.accept("proj", "laptop")[0].peers.should eq ["mainframe", "laptop"]
      store["own"] = SSHBridge::Share.new("own", (home / "Shared").to_s, ["mainframe"])
      expect_raises(SSHBridge::Error, /overlaps share 'own'/) { store.accept("other", "mainframe") }
      expect_raises(SSHBridge::Error, /invalid share name/) { store.accept("../x", "mainframe") }
    end
  end

  it "accepts only plain share names" do
    SSHBridge::Share::NAME.matches?("my-proj.v2").should be_true
    SSHBridge::Share::NAME.matches?("../etc").should be_false
    SSHBridge::Share::NAME.matches?("Proj").should be_false
  end
end

describe SSHBridge::ShareTree do
  it "lists files and directories, skipping .git, ignored files and the trash" do
    SpecEnv.with_temp_home do |home|
      root = home / "proj"
      write(root, "src/main.cr", "puts 1")
      write(root, "with space.txt", "x")
      write(root, ".git/HEAD", "ref")
      write(root, ".gitignore", "build/\n")
      write(root, "build/out", "bin")
      write(root, ".sshbridgeignore", "*.log\n")
      write(root, "debug.log", "noise")
      write(root, ".sshbridge-trash/old/file", "gone")
      Dir.mkdir_p(root / "empty")
      manifest = SSHBridge::ShareTree.scan(root)
      manifest.files.keys.sort.should eq [".gitignore", ".sshbridgeignore", "src/main.cr", "with space.txt"]
      manifest.files["src/main.cr"][0].should eq 6
      manifest.dirs.should contain "empty"
      manifest.dirs.should contain "src"
    end
  end

  it "moves deleted files to the trash only while they are unchanged" do
    SpecEnv.with_temp_home do |home|
      root = home / "proj"
      write(root, "a/gone.txt", "old")
      write(root, "kept.txt", "old")
      state = SSHBridge::ShareTree.state?(root / "a/gone.txt").not_nil!
      edits = SSHBridge::Edits.new
      edits.trash["a/gone.txt"] = state
      edits.trash["kept.txt"] = {999_i64, 0_i64}
      SSHBridge::ShareTree.apply(root, edits)
      File.exists?(root / "a/gone.txt").should be_false
      Dir.exists?(root / "a").should be_false
      File.exists?(root / "kept.txt").should be_true
      Dir.glob((root / ".sshbridge-trash/*/a/gone.txt").to_s).size.should eq 1
    end
  end

  it "renames conflicting files and refuses paths outside the share" do
    SpecEnv.with_temp_home do |home|
      root = home / "proj"
      write(root, "notes.txt", "mine")
      edits = SSHBridge::Edits.new
      edits.renames["notes.txt"] = SSHBridge::ShareTree.conflict_name("notes.txt", "mainframe", "20261206-120000")
      SSHBridge::ShareTree.apply(root, edits)
      File.read(root / "notes.conflict-mainframe-20261206-120000.txt").should eq "mine"
      outside = SSHBridge::Edits.new
      outside.renames["../escape"] = "x"
      expect_raises(SSHBridge::Error) { SSHBridge::ShareTree.apply(root, outside) }
    end
  end

  it "names conflict copies after the machine and time" do
    SSHBridge::ShareTree.conflict_name("src/a.cr", "laptop", "T").should eq "src/a.conflict-laptop-T.cr"
    SSHBridge::ShareTree.conflict_name("Makefile", "laptop", "T").should eq "Makefile.conflict-laptop-T"
  end

  it "hashes file content" do
    SpecEnv.with_temp_home do |home|
      root = home / "proj"
      write(root, "a", "same")
      write(root, "b", "same")
      write(root, "c", "other")
      digests = SSHBridge::ShareTree.digest(root, %w(a b c missing))
      digests["a"].should eq digests["b"]
      digests["a"].should_not eq digests["c"]
      digests.has_key?("missing").should be_false
    end
  end
end

describe SSHBridge::ShareSync::Outcome do
  it "describes the sync from either side" do
    outcome = SSHBridge::ShareSync::Outcome.new(2, 1, 0, ["a.conflict-x-T.txt"])
    outcome.to_s.should eq "2 sent, 1 received, 0 moved to trash, 1 conflict(s)"
    outcome.mirrored.to_s.should eq "1 sent, 2 received, 0 moved to trash, 1 conflict(s)"
    SSHBridge::ShareSync::Outcome.from_json(outcome.to_json).pushed.should eq 2
  end
end

describe "SSHBridge::ShareStore#containing" do
  it "finds the share holding a path" do
    store = SSHBridge::ShareStore.new
    store["proj"] = SSHBridge::Share.new("proj", "/home/u/proj", ["mainframe"])
    store.containing(Path["/home/u/proj"]).try(&.name).should eq("proj")
    store.containing(Path["/home/u/proj/src/a"]).try(&.name).should eq("proj")
    store.containing(Path["/home/u/project"]).should be_nil
  end
end
