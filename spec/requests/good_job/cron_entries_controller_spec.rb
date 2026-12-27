# frozen_string_literal: true

require 'rails_helper'

describe GoodJob::CronEntriesController do
  around do |example|
    orig_value = ActionController::Base.allow_forgery_protection
    ActionController::Base.allow_forgery_protection = false
    example.call
    ActionController::Base.allow_forgery_protection = orig_value
  end

  describe 'PUT #disable' do
    it 'disables cron' do
      cron_entry = GoodJob::CronEntry.find(:example)
      cron_entry.enable
      expect do
        put good_job.disable_cron_entry_path(cron_key: 'example')
      end.to change { cron_entry.enabled? }.from(true).to(false)
      expect(response).to have_http_status(:see_other)
    end
  end

  describe 'PUT #enable' do
    it 'disables cron' do
      cron_entry = GoodJob::CronEntry.find(:example)
      cron_entry.disable
      expect do
        put good_job.enable_cron_entry_path(cron_key: 'example')
      end.to change { cron_entry.enabled? }.from(false).to(true)
      expect(response).to have_http_status(:see_other)
    end
  end

  describe 'POST #enqueue' do
    before do
      allow(ExampleJob).to receive(:queue_adapter).and_return(GoodJob::Adapter.new(execution_mode: :external))
    end

    it 'enqueues a job' do
      expect do
        post good_job.enqueue_cron_entry_path(cron_key: 'example')
      end.to change(GoodJob::Job, :count).by(1)
      expect(response).to have_http_status(:see_other)
      expect(flash.to_h).to eq("notice" => "Cron entry has been enqueued.")
    end

    it 'shows an alert when the job is not enqueued' do
      stub_const 'AbortedJob', (Class.new(ActiveJob::Base) do
        before_enqueue { throw :abort }
      end)
      allow(GoodJob.configuration).to receive(:cron).and_return(aborted: { cron: "* * * * *", class: "AbortedJob" })

      expect do
        post good_job.enqueue_cron_entry_path(cron_key: 'aborted')
      end.not_to change(GoodJob::Job, :count)
      expect(response).to have_http_status(:see_other)
      expect(flash.to_h).to eq("alert" => "Cron entry was not enqueued.")
    end

    it 'uses the application I18n.default_locale' do
      original_default_locale = I18n.default_locale
      # with_locale restores the starting locale, which enqueuing within I18n.with_locale would otherwise replace
      I18n.with_locale(I18n.locale) do
        I18n.default_locale = :de

        post good_job.enqueue_cron_entry_path(cron_key: 'example')
        expect(GoodJob::Job.last.serialized_params).to include("locale" => "de")
      ensure
        I18n.default_locale = original_default_locale
      end
    end
  end
end
