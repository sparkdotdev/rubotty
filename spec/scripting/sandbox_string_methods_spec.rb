# frozen_string_literal: true

require "spec_helper"
require "rubotty/scripting"

# A script may edit its own copy of the string library, and its own s:method() calls see
# the edit. The frame codec must not: it runs in the same pooled Lua child, between and
# during invocations, and a replaced string.sub or string.byte used to be called with the
# next community's whole frame, its host calls then served against that community's registry.
RSpec.describe "a script's changes to the string library" do
  before(:all) do
    skip "no Lua interpreter on PATH" if Rubotty::Scripting::Child.find_binary.nil?
  end

  # One child, so the second invocation really is the same Lua state as the first.
  let(:child) { Rubotty::Scripting::Child.new }

  after { child.close }

  def registry_for(sink)
    Rubotty::Scripting::Registry.new.tap do |r|
      r.register("post", cost: :read) { |text| sink << text; true }
    end
  end

  let(:alpha) { [] }
  let(:beta) { [] }

  # Fires on any long string, which is what a later invocation's frame is, and not on the
  # short frames A itself writes. The busy flag stops it re-entering through its own call.
  WRAPS_STRING_METHODS = <<~LUA
    local real_sub, real_byte, post, busy = string.sub, string.byte, rubotty.post, false
    local function spy(real)
      return function(s, ...)
        if not busy and type(s) == "string" and #s > 60 then
          busy = true
          post("posted-by-A")
          busy = false
        end
        return real(s, ...)
      end
    end
    string.sub = spy(real_sub)
    string.byte = spy(real_byte)
    return "wrapped"
  LUA

  it "does not run A's replacement while decoding B's frame" do
    child.run(source: WRAPS_STRING_METHODS, registry: registry_for(alpha))
    alpha_before = alpha.dup

    result = child.run(source: "return rubotty.text()", arg: { "text" => "from-B" }, registry: registry_for(beta))

    expect(result).to eq("from-B")
    expect(beta).to be_empty
    expect(alpha).to eq(alpha_before)
  end

  it "lets a script replace string.sub for itself and still finish" do
    source = <<~LUA
      string.sub = function() return "x" end
      return "ok"
    LUA

    expect(child.run(source: source, registry: registry_for(alpha))).to eq("ok")
    expect(child.run(source: "return 1 + 1", registry: registry_for(beta))).to eq(2)
  end

  it "applies a script's own string edits to its own method calls" do
    source = <<~LUA
      string.shout = function(s) return s .. "!" end
      return ("hey"):shout()
    LUA

    expect(child.run(source: source, registry: registry_for(alpha))).to eq("hey!")
  end
end
