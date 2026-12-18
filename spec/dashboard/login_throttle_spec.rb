# frozen_string_literal: true

require "spec_helper"
require "rubotty/dashboard"

RSpec.describe Rubotty::Dashboard::LoginThrottle do
  let(:now) { [1000.0] }
  subject(:throttle) { described_class.new(clock: -> { now.first }) }

  def fail_times(key, count) = count.times { throttle.failure!(key) }

  it "lets an address with no failures through" do
    expect(throttle.blocked?("203.0.113.5")).to be(false)
  end

  it "blocks only after the allowed number of failures inside the window" do
    fail_times("203.0.113.5", described_class::MAX_FAILURES - 1)
    expect(throttle.blocked?("203.0.113.5")).to be(false)

    throttle.failure!("203.0.113.5")
    expect(throttle.blocked?("203.0.113.5")).to be(true)
  end

  it "keeps one address from blocking another" do
    fail_times("203.0.113.5", described_class::MAX_FAILURES)

    expect(throttle.blocked?("198.51.100.7")).to be(false)
  end

  it "forgets an address after a success" do
    fail_times("203.0.113.5", described_class::MAX_FAILURES)
    throttle.reset!("203.0.113.5")

    expect(throttle.blocked?("203.0.113.5")).to be(false)
  end

  it "unblocks once the window has passed" do
    fail_times("203.0.113.5", described_class::MAX_FAILURES)
    now[0] += described_class::WINDOW_SECONDS + 1

    expect(throttle.blocked?("203.0.113.5")).to be(false)
  end

  it "counts a failure after an aged out window as the first of a new one" do
    fail_times("203.0.113.5", described_class::MAX_FAILURES)
    now[0] += described_class::WINDOW_SECONDS + 1
    throttle.failure!("203.0.113.5")

    expect(throttle.blocked?("203.0.113.5")).to be(false)
  end

  it "says how long until a blocked address may try again" do
    fail_times("203.0.113.5", described_class::MAX_FAILURES)
    now[0] += 100

    expect(throttle.retry_after("203.0.113.5")).to eq(described_class::WINDOW_SECONDS - 100)
  end

  it "answers zero for an address that is not blocked" do
    expect(throttle.retry_after("203.0.113.5")).to eq(0)
  end

  it "bounds how many addresses it remembers, dropping aged out entries before live ones" do
    stub_const("#{described_class}::MAX_KEYS", 3)
    throttle.failure!("old")
    now[0] += described_class::WINDOW_SECONDS + 1
    %w[a b c].each { |key| throttle.failure!(key) }

    expect(throttle.size).to eq(3)
    expect(throttle.blocked?("old")).to be(false)
  end

  it "drops the oldest live entry when every entry is still live" do
    stub_const("#{described_class}::MAX_KEYS", 2)
    stub_const("#{described_class}::MAX_FAILURES", 1)
    %w[first second third].each do |key|
      throttle.failure!(key)
      now[0] += 1
    end

    expect(throttle.size).to eq(2)
    expect(throttle.blocked?("first")).to be(false)
    expect(throttle.blocked?("third")).to be(true)
  end
end
