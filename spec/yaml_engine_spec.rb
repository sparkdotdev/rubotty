# frozen_string_literal: true

require "spec_helper"
require "open3"

# YAMLCamel is the one YAML engine in this repository. Source text is scanned, and
# whether Psych is loaded is deliberately not asserted: kramdown, a dashboard
# dependency, requires it, and no code of ours calls it.
RSpec.describe "the YAML engine" do
  root = File.expand_path("..", __dir__)

  # The patterns are assembled from fragments so this file does not match itself.
  engine = "YA" + "ML"
  library = "Psy" + "ch"
  banned = {
    "a require of the standard YAML library" => /\brequire\s+["']#{engine.downcase}["']/,
    "a require of #{library}" => /\brequire\s+["']#{library.downcase}["']/,
    "a call on #{engine}" => /(?<!\w)#{engine}\./,
    "a call on #{library}" => /(?<!\w)#{library}\./,
    "a to_#{engine.downcase} call" => /\.to_#{engine.downcase}\b/,
    "a #{engine}::Store" => /#{engine}::Store/,
    "a ruby -r#{engine.downcase} flag" => /-r#{engine.downcase}\b/
  }.freeze

  scanned_names = %r{\.(rb|ru|rake)\z|\A(Rakefile|Gemfile)\z|\Abin/|\A\.github/scripts/[^/]+\.py\z}
  skipped_prefixes = %w[vendor/yamlcamel-ruby/ docs/api/ spec/yaml_engine_spec.rb].freeze

  def tracked_files(root)
    out, status = Open3.capture2("git", "-C", root, "ls-files")
    expect(status).to be_success
    out.split("\n")
  end

  it "is not bypassed by Ruby code, specs, rackup files, the Rakefile or the CI helper scripts" do
    offences = tracked_files(root).filter_map do |file|
      next unless scanned_names.match?(file)
      next if skipped_prefixes.any? { |prefix| file.start_with?(prefix) }
      next unless File.file?(File.join(root, file))

      File.readlines(File.join(root, file), encoding: "UTF-8").each_with_index.filter_map do |line, index|
        next if line.lstrip.start_with?("#")

        banned.each_key.filter_map do |name|
          "#{file}:#{index + 1}: #{name}" if banned.fetch(name).match?(line)
        end
      end
    end.flatten

    expect(offences).to eq([]), "use YAMLCamel instead:\n  #{offences.join("\n  ")}"
  end

  it "catches each banned form it is built to catch" do
    samples = {
      %(require "#{engine.downcase}") => 1, %(require '#{library.downcase}') => 1,
      %(['ruby','-r#{engine.downcase}','-e']) => 1, %(#{engine}.safe_load(text)) => 1, %(x = #{library}.parse(text)) => 1,
      %(data.to_#{engine.downcase}) => 1, %(#{engine}::Store.new("f")) => 1
    }
    samples.each_key do |line|
      hits = banned.values.count { |pattern| pattern.match?(line) }
      expect(hits).to be >= 1, "expected #{line.inspect} to be caught"
    end
  end

  it "does not flag YAMLCamel or an identifier that merely ends in the engine name" do
    ["YAMLCamel.load(text)", "YAMLCamel::Error", "['ruby','-ryamlcamel']", "MY_#{engine}_FIXTURE.freeze", "sample#{engine}.size"].each do |line|
      hits = banned.values.count { |pattern| pattern.match?(line) }
      expect(hits).to eq(0), "expected #{line.inspect} to pass"
    end
  end
end
