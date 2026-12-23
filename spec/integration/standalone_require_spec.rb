# frozen_string_literal: true

require 'spec_helper'
require 'open3'

RSpec.describe 'requiring GoodJob' do
  it 'works without Active Model being loaded first' do
    output, status = Open3.capture2e("ruby", "-e", 'require "good_job"', chdir: File.expand_path("../..", __dir__))

    expect(status).to be_success, output
  end
end
