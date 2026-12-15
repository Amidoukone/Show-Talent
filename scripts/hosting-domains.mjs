// Single source of truth for the hostnames site_pub is actually deployed to.
// Shared by check-production-hosting.mjs (which checks these origins serve
// this exact checkout) and generate-auth-action-domain-config.mjs (which
// maps each of these hostnames to its project's Web API key). Keeping one
// list means a future custom domain or hosting site only needs adding once:
// forgetting the second copy used to mean one script silently fell out of
// sync with the other.
export const HOSTING_ENVIRONMENTS = {
  production: {
    alias: 'adfoot-production',
    webAppId: '1:975666203662:web:75e8ffc66e6340bf32005f',
    androidAppId: '1:975666203662:android:b83dd7a29d1dcd5932005f',
    iosAppId: '1:975666203662:ios:5b190f523fd66f8632005f',
    hostnames: [
      'adfoot.org',
      'adfoot-production.web.app',
      'adfoot-production.firebaseapp.com',
    ],
    // Matches EMAIL_LINK_CUSTOM_HOST in functions/.env.production -- the
    // host real action links (reset/verify) actually point to, so it is
    // the one worth smoke-testing those paths against.
    emailLinkHost: 'adfoot.org',
  },
  staging: {
    alias: 'adfoot-staging',
    webAppId: '1:467972880318:web:91ee78273428c7ccadebef',
    androidAppId: '1:467972880318:android:fa66539d340b508fadebef',
    iosAppId: '1:467972880318:ios:c1c8e0a210a2ae3badebef',
    hostnames: [
      'adfoot-staging.web.app',
      'adfoot-staging.firebaseapp.com',
    ],
    // Matches EMAIL_LINK_CUSTOM_HOST in functions/.env.staging.
    emailLinkHost: 'adfoot-staging.firebaseapp.com',
  },
};
