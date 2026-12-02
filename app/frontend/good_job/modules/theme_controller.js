import { Controller } from "stimulus"

// A single dark mode toggle. The page follows the system theme unless the
// user picks the other one; picking the theme the system already uses
// clears the override and returns to following the system.
// https://lea.verou.me/blog/2026/dark-mode-toggles/
export default class extends Controller {
  static targets = [ "button" ]

  connect() {
    this.systemQuery = window.matchMedia('(prefers-color-scheme: dark)');
    this.systemChanged = () => this.render();
    this.systemQuery.addEventListener('change', this.systemChanged);
    this.render();
  }

  disconnect() {
    this.systemQuery.removeEventListener('change', this.systemChanged);
  }

  toggle() {
    const theme = this.currentTheme() === 'dark' ? 'light' : 'dark';
    if (theme === this.systemTheme()) {
      localStorage.removeItem('good_job-theme');
    } else {
      localStorage.setItem('good_job-theme', theme);
    }
    this.render();
  }

  // Follows a theme chosen in another tab.
  sync(event) {
    if (event.key === 'good_job-theme' || event.key === null) {
      this.render();
    }
  }

  render() {
    const theme = this.currentTheme();
    document.documentElement.setAttribute('data-bs-theme', theme);

    const dark = theme === 'dark';
    // The button names the mode it switches to.
    this.buttonTarget.querySelector('.theme-to-dark').classList.toggle('d-none', dark);
    this.buttonTarget.querySelector('.theme-to-light').classList.toggle('d-none', !dark);
  }

  // Matches the layout's inline script, which follows the system unless
  // light or dark is stored.
  currentTheme() {
    const theme = localStorage.getItem('good_job-theme');
    return ["light", "dark"].includes(theme) ? theme : this.systemTheme();
  }

  systemTheme() {
    return this.systemQuery.matches ? 'dark' : 'light';
  }
}
