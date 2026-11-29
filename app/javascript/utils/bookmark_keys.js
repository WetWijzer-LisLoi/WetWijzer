// The keys a bookmark can have (Bookmark::KEY_FORMAT on the server): a legislation or FiscoNet NUMAC, or, from the
// bookmark buttons of the search results, juris:<case id> for a judgment or advisory opinion and parl:<document id>
// for a parliamentary document. Sol 2026-11-28 13:23:39Z: such a key opens at its own source's page, never at /laws/.
import { uiText } from './ui_translations.js'

export const KEY_FORMAT = /^(?:[0-9A-Za-z_-]{1,50}|(?:juris|parl):[1-9][0-9]{0,17})$/
export const SOURCE_KEY = /^(?:juris|parl):[1-9][0-9]{0,17}$/
// The pages the server builds for those keys from the key alone (never from a stored url, which an import supplies); a
// parliamentary document's names it as saved, in its own language (same_language=1, Sol 2026-11-29 05:31:02Z).
export const SOURCE_PATH = /^\/(?:jurisprudence\/[^\s?#]+|parliamentary_work\/[0-9]+(?:\?same_language=1)?)$/

// Where a saved key opens (null: the title stays text): a judgment, an opinion or a parliamentary document at the path
// the server gave it; a NUMAC at its law, in the edition it was saved from when the server knows it (Sol 2026-11-28
// 14:44:14Z: a French result saved from the Dutch site reopened in Dutch), else in the page's language.
export function bookmarkHref(bookmark, locale) {
  if (SOURCE_KEY.test(bookmark.numac)) {
    return typeof bookmark.path === 'string' && SOURCE_PATH.test(bookmark.path) ? bookmark.path : null
  }
  const law = `/laws/${encodeURIComponent(bookmark.numac)}`
  if (typeof bookmark.path === 'string' && /^\?language_id=[123]$/.test(bookmark.path.slice(law.length)) &&
      bookmark.path.startsWith(law)) return bookmark.path
  return `${law}?language_id=${locale === 'nl' ? 1 : locale === 'de' ? 3 : 2}`
}

// The line under the title: the NUMAC of a law, the case number of a judgment, the source of the others.
export function bookmarkReference(bookmark) {
  if (bookmark.numac.startsWith('juris:')) {
    return typeof bookmark.reference === 'string' && bookmark.reference ? bookmark.reference : uiText('bookmarkJudgment')
  }
  if (bookmark.numac.startsWith('parl:')) return uiText('bookmarkParliamentary')
  return `NUMAC ${bookmark.numac}`
}
