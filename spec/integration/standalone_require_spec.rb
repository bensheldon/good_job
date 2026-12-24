# frozen_string_literal: true

require "spec_helper"
require "open3"

RSpec.describe 'requiring good_job' do
  # Applications and gems may load GoodJob without first loading all of Rails.
  # Runs in a new process because this one has already loaded Rails.
  it 'loads its own dependencies' do
    script = <<~RUBY
      require "good_job"
      puts [ActiveModel, ActiveRecord, Rack].inspect
      puts ActiveRecord.autoload?(:Base).inspect
    RUBY

    output, status = Open3.capture2e("ruby", "-Ilib", "-e", script, chdir: File.expand_path("../..", __dir__))

    expect(status).to be_success, output
    expect(output.lines.last(2).map(&:strip)).to eq [
      "[ActiveModel, ActiveRecord, Rack]",
      '"active_record/base"', # Active Record must not be initialized before the application is
    ]
  end
end
