# frozen_string_literal: true

require 'rails_helper'

describe 'Cron Schedules' do
  let(:cron_entry) { GoodJob::CronEntry.find(:example) }

  before do
    ActiveJob::Base.queue_adapter = GoodJob::Adapter.new(execution_mode: :external)
  end

  it 'can enqueue a cron_entry immediately', :js do
    visit '/good_job/cron_entries'
    expect(page).to have_text cron_entry.job_class
    expect(cron_entry.last_job_at).to be_nil

    within "##{dom_id(cron_entry)}" do
      accept_confirm { click_button "Enqueue cron entry now" }
    end

    wait_until do
      expect(cron_entry.last_job).to be_present
    end

    click_link "Job #{cron_entry.last_job.id}"
    expect(page).to have_text cron_entry.last_job.id
  end

  it 'can be enabled and disabled' do
    visit '/good_job/cron_entries'

    expect(cron_entry.enabled?).to be false

    within "##{dom_id(cron_entry)}" do
      accept_confirm { click_button "Enable cron entry" }
    end
    expect(cron_entry.enabled?).to be true

    within "##{dom_id(cron_entry)}" do
      accept_confirm { click_button "Disable cron entry" }
    end
    expect(cron_entry.enabled?).to be false
  end
end
