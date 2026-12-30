const withNextIntl = require('next-intl/plugin')();

/** @type {import('next').NextConfig} */
const nextConfig = {
  // next-intl localizes bare game URLs before the static pages are served.
  async redirects() {
    return ['ultima-cursa', 'redraft'].flatMap((game) =>
      ['en', 'ro', 'ru'].map((locale) => ({
        source: `/${locale}/${game}`,
        destination: `/${game}/${locale === 'ro' ? 'index-ro.html' : 'index.html'}`,
        permanent: false,
      }))
    );
  },
  images: {
    remotePatterns: [
      { protocol: 'https', hostname: 'img.youtube.com' },
    ],
  },
};
module.exports = withNextIntl(nextConfig);
