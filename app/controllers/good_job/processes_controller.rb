# typed: true
# frozen_string_literal: true

module GoodJob
  class ProcessesController < GoodJob::ApplicationController
    # List active processes.
    #: -> void
    def index
      @processes = GoodJob::Process.active.order(created_at: :desc)
    end
  end
end
