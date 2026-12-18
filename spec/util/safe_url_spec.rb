# frozen_string_literal: true

require "spec_helper"

RSpec.describe Rubotty::Util::SafeUrl do
  describe ".web?" do
    it "accepts http and https urls, in any case, with surrounding space" do
      expect(described_class.web?("https://example.org/a.png")).to be(true)
      expect(described_class.web?("http://example.org/a.png")).to be(true)
      expect(described_class.web?("  HTTPS://example.org/a.png ")).to be(true)
    end

    it "refuses every other scheme, a bare path, a blank value and nil" do
      ["javascript:alert(1)", "data:text/html,x", "file:///etc/passwd", "ftp://example.org/a",
       "//example.org/a", "/uploads/a", "", "  ", nil].each do |value|
        expect(described_class.web?(value)).to be(false), "expected #{value.inspect} to be refused"
      end
    end
  end
end
