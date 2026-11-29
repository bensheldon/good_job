# typed: false
# frozen_string_literal: true

module GoodJob
  module ActiveJobExtensions
    module InterruptErrors
      extend ActiveSupport::Concern

      included do
        around_perform do |job, block|
          interrupted_at = CurrentThread.execution_interrupted
          raise InterruptError, "Interrupted after starting perform at '#{interrupted_at}'" if interrupted_at.present? && CurrentThread.active_job_id == job.job_id

          block.call
        end
      end
    end
  end
end
