require "../spec_helper"

private def usec(time : LibInput::TimeVal) : Int64
  time.sec * 1_000_000 + time.usec
end

describe SSHBridge::Input::Sink::Clock do
  it "keeps the sender's spacing for frames that arrive in a burst" do
    clock = SSHBridge::Input::Sink::Clock.new
    clock.capture(1_000_000_u64, now: 50_000_000_i64)
    first = usec(clock.time)
    clock.capture(1_008_000_u64, now: 50_020_000_i64)
    clock.capture(1_016_000_u64, now: 50_020_010_i64)
    usec(clock.time).should eq(first + 16_000)
  end

  it "never stamps the future or goes backwards" do
    clock = SSHBridge::Input::Sink::Clock.new
    clock.capture(1_000_000_u64, now: 50_000_000_i64)
    clock.capture(1_100_000_u64, now: 50_010_000_i64)
    usec(clock.time).should eq(50_010_000)
    clock.capture(1_090_000_u64, now: 50_011_000_i64)
    usec(clock.time).should eq(50_010_000)
  end

  it "takes a new offset once stamps lag too far behind" do
    clock = SSHBridge::Input::Sink::Clock.new
    clock.capture(1_000_000_u64, now: 50_000_000_i64)
    clock.capture(2_000_000_u64, now: 51_200_000_i64)
    usec(clock.time).should eq(51_200_000)
  end

  it "leaves stamping to the kernel for unknown times" do
    clock = SSHBridge::Input::Sink::Clock.new
    clock.capture(1_000_000_u64, now: 50_000_000_i64)
    clock.capture(0_u64)
    usec(clock.time).should eq(0)
  end
end
