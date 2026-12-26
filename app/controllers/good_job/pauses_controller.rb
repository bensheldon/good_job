# typed: true
# frozen_string_literal: true

module GoodJob
  class PausesController < ApplicationController
    before_action :validate_type, only: [:create, :destroy]

    # Lists the paused queues, job classes and labels.
    #: () -> void
    def index
      @paused = GoodJob::Setting.paused
    end

    # Pauses a queue, job class or label.
    #: () -> void
    def create
      pause_type = params[:type].to_sym
      pause_value = params[:value].to_s

      GoodJob::Setting.pause(pause_type => pause_value)
      redirect_to({ action: :index }, notice: "Successfully paused #{params[:type]} '#{params[:value]}'", status: :see_other)
    end

    # Unpauses a queue, job class or label.
    #: () -> void
    def destroy
      pause_type = params[:type].to_sym
      pause_value = params[:value].to_s

      GoodJob::Setting.unpause(pause_type => pause_value)
      redirect_to({ action: :index }, notice: "Successfully unpaused #{params[:type]} '#{params[:value]}'", status: :see_other)
    end

    private

    # Checks that the pause type and value parameters are valid.
    # @raise [ActionController::BadRequest] if the type or value is invalid.
    #: () -> void
    def validate_type
      return if params[:type].in?(%w[queue job_class label]) && params[:value].to_s.present?

      raise ActionController::BadRequest, "Invalid type"
    end
  end
end
