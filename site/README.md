# Pocket Sessions website

The public site for Pocket Sessions: Astro, plain pages, no docs section. Pages are in
`src/pages/`, the shared header and footer in `src/layouts/Base.astro`, all styles in
`src/styles/site.css`, and the logo in `src/assets/logo.svg` (copied to `public/favicon.svg`).

    pnpm install
    pnpm dev        # http://localhost:4321
    pnpm build      # static site in dist/

`dist/` is plain static files for any web server. Set `PUBLIC_SITE_URL` at build time to the
address the site is served from (default `https://pocketsessions.org`); it is used for
canonical and social links.

## Screenshots

`src/assets/screens/` holds iPhone screenshots of the app, 804 px wide. They were taken in the
simulator, signed out, with a handful of public podcasts followed, and the status bar set with
`xcrun simctl status_bar <device> override --time 9:41 --batteryState charged --batteryLevel 100`.
When the app changes, retake the screen and check the text on the page that shows it: every
option name and default on the site is meant to match what the app shows.
