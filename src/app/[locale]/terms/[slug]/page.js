import { notFound } from 'next/navigation';
import Logo from '@/components/Logo';
import en from '../en.json';
import ro from '../ro.json';
import ru from '../ru.json';
import styles from './terms.module.css';

const games = {
  'the-last-elevator': ['The Last Elevator: Block 13', 'com.yali.thelastelevator'],
  reelhue: ['ReelHue', 'tech.regald.reelhue'],
  sizequest: ['SizeQuest', 'com.yali.sizequest'],
  'horse-zoom': ['Horse Zoom', 'com.yali.horsezoom'],
  typebox: ['TypeBox', 'com.yali.typebox'],
};

const languages = { en: 'English', ro: 'Română', ru: 'Русский' };
const translations = { en, ro, ru };
const effective = '2026-12-20';
const support = 'andreitest75@gmail.com';

export function generateStaticParams() {
  return Object.keys(games).map(slug => ({ slug }));
}

function documentFor({ locale, slug }) {
  if (!Object.hasOwn(games, slug) || !Object.hasOwn(translations, locale)) notFound();
  const [app, packageId] = games[slug];
  const copy = translations[locale];
  return { app, packageId, copy, intro: copy.scope.replace('{app}', app) };
}

export function generateMetadata({ params }) {
  const { app, copy, intro } = documentFor(params);
  const url = lang => `https://regald.tech/${lang}/terms/${params.slug}`;
  return {
    title: `${app} · ${copy.title} · Yali Apps`,
    description: intro,
    alternates: {
      canonical: url(params.locale),
      languages: Object.fromEntries(Object.keys(languages).map(lang => [lang, url(lang)])),
    },
  };
}

export default function TermsPage({ params }) {
  const { locale, slug } = params;
  const { app, packageId, copy, intro } = documentFor(params);
  const [play, features] = copy.apps[slug];
  const sections = { play, features, licence: copy.licence, fair: copy.fair, rights: copy.rights, contact: copy.contact };
  const date = new Intl.DateTimeFormat(locale, { dateStyle: 'long', timeZone: 'UTC' }).format(new Date(effective));

  return (
    <div lang={locale} className={styles.page}>
      <header className={styles.bar}>
        <a className={styles.brand} href={`/${locale}`}><Logo size={30} />Regald Tech</a>
        <nav className={styles.languages} aria-label={copy.language}>
          {Object.entries(languages).map(([lang, label]) => (
            <a key={lang} href={`/${lang}/terms/${slug}`} lang={lang} hrefLang={lang}
              aria-current={lang === locale ? 'page' : undefined}>{label}</a>
          ))}
        </nav>
      </header>
      <main>
        <div className={styles.heading}>
          <p className={styles.kicker}>Yali Apps <span>·</span> Google Play</p>
          <h1>{app}</h1>
          <p className={styles.subtitle}>{copy.title}</p>
          <p className={styles.date}>{copy.effective} <time dateTime={effective}>{date}</time></p>
        </div>
        <div className={styles.layout}>
          <nav aria-label={copy.contents} className={styles.contents}>
            <p>{copy.contents}</p>
            <ol>
              {Object.entries(sections).map(([id, [title]]) => (
                <li key={id}><a href={`#${id}`}>{title}</a></li>
              ))}
            </ol>
          </nav>
          <article>
            <p className={styles.intro}>{intro}</p>
            {Object.entries(sections).map(([id, [title, ...paragraphs]]) => (
              <section key={id} id={id}>
                <h2>{title}</h2>
                {paragraphs.map((text, i) => <p key={i}>{text.replace('{app}', app)}</p>)}
                {id === 'features' && slug === 'the-last-elevator' && (
                  <a href={`https://support.google.com/googleplay/answer/2479637?hl=${locale}`}>{copy.refunds}</a>
                )}
                {id === 'contact' && <a href={`mailto:${support}?subject=${encodeURIComponent(app)}`}>{support}</a>}
              </section>
            ))}
          </article>
        </div>
      </main>
      <footer className={styles.footer}><span>Yali Apps</span><code>{packageId}</code></footer>
    </div>
  );
}
