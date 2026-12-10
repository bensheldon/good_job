# typed: ignore
# frozen_string_literal: true

# The RSpec files under formal/ say how GoodJob should behave on the real code.
# An example that is tagged with a gap from gaps.yml is known to fail today:
#
#   it "...", gap: "completion-not-fenced" do
#
# RSpec runs it as pending. When a fix makes it pass, RSpec fails it with
# "Expected pending ... to fail", and that is the signal to remove the gap from
# gaps.yml. The example is then an ordinary example.
#
# An example with no gap, or with a gap that is not in gaps.yml, must pass.

require_relative "../spec/rails_helper"
require "yaml"

FORMAL_GAPS = YAML.load_file(File.expand_path("gaps.yml", __dir__)).index_by { |gap| gap.fetch("id") }

RSpec.configure do |config|
  config.before do |example|
    gap = FORMAL_GAPS[example.metadata[:gap]]
    pending("a known gap, #{gap.fetch('id')}: #{gap.fetch('title')}") if gap
  end
end
