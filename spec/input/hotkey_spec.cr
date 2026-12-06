require "../spec_helper"

describe SSHBridge::Input::Hotkey do
  it "parses modifiers and a key" do
    hotkey = SSHBridge::Input::Hotkey.parse("Ctrl+Alt+Space")
    hotkey.key.should eq 57
    hotkey.modifiers.should eq [{29_u16, 97_u16}, {56_u16, 100_u16}]
  end

  it "maps letters, digits and function keys" do
    SSHBridge::Input::Hotkey.parse("super+a").key.should eq 30
    SSHBridge::Input::Hotkey.parse("super+0").key.should eq 11
    SSHBridge::Input::Hotkey.parse("super+f12").key.should eq 88
  end

  it "matches with either side's modifier held" do
    hotkey = SSHBridge::Input::Hotkey.parse("ctrl+alt+space")
    hotkey.pressed?(57, Set{97_u16, 56_u16}).should be_true
    hotkey.pressed?(57, Set{29_u16}).should be_false
    hotkey.pressed?(30, Set{29_u16, 56_u16}).should be_false
  end

  it "rejects unknown keys, modifiers and bare keys" do
    expect_raises(SSHBridge::Error, /last part must be a key/) { SSHBridge::Input::Hotkey.parse("ctrl+nope") }
    expect_raises(SSHBridge::Error, /unknown modifier 'meta'/) { SSHBridge::Input::Hotkey.parse("meta+a") }
    expect_raises(SSHBridge::Error, /needs at least one modifier/) { SSHBridge::Input::Hotkey.parse("space") }
  end
end
