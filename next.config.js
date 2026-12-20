const withNextIntl = require('next-intl/plugin')();

/** @type {import('next').NextConfig} */
const nextConfig = {
  // next-intl localizes /ultima-cursa first. Redirect to keep the static pages' relative links valid.
  async redirects() {
    return ['en', 'ro', 'ru'].map((locale) => ({
      source: `/${locale}/ultima-cursa`,
      destination: locale === 'ro' ? '/ultima-cursa/index-ro.html' : '/ultima-cursa/index.html',
      permanent: false,
    }));
  },
  images: {
    remotePatterns: [
      { protocol: 'https', hostname: 'img.youtube.com' },
    ],
  },
};
module.exports = withNextIntl(nextConfig);
