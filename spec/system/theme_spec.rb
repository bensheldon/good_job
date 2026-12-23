# frozen_string_literal: true

require 'rails_helper'

describe 'Light and Dark Themes', :js do
  let(:toggle) { 'button[data-theme-target="button"]' }

  it 'overrides the system theme and returns to following it' do
    visit good_job.jobs_path
    expect(page).to have_css('html[data-bs-theme="light"]')
    expect(page).to have_button('Dark mode')

    find(toggle).click
    expect(page).to have_css('html[data-bs-theme="dark"]')
    expect(page).to have_button('Light mode')
    expect(page.evaluate_script("localStorage.getItem('good_job-theme')")).to eq 'dark'

    visit good_job.jobs_path
    expect(page).to have_css('html[data-bs-theme="dark"]')

    find(toggle).click
    expect(page).to have_css('html[data-bs-theme="light"]')
    expect(page.evaluate_script("localStorage.getItem('good_job-theme')")).to be_nil
  end

  it 'follows a theme chosen in another tab' do
    visit good_job.jobs_path
    expect(page).to have_css('html[data-bs-theme="light"]')

    page.execute_script(<<~JS)
      localStorage.setItem('good_job-theme', 'dark');
      window.dispatchEvent(new StorageEvent('storage', { key: 'good_job-theme' }));
    JS
    expect(page).to have_css('html[data-bs-theme="dark"]')
    expect(page).to have_button('Light mode')

    page.execute_script(<<~JS)
      localStorage.clear();
      window.dispatchEvent(new StorageEvent('storage', { key: null }));
    JS
    expect(page).to have_css('html[data-bs-theme="light"]')
    expect(page).to have_button('Dark mode')
  end
end
