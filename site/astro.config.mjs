import { defineConfig } from "astro/config";

// PUBLIC_SITE_URL sets the address used for canonical and social links.
export default defineConfig({
  site: process.env.PUBLIC_SITE_URL || "https://pocketsessions.org",
  trailingSlash: "always",
});
