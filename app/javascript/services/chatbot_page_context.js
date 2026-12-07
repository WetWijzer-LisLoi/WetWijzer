// Public record identity and the language actually displayed, independent of the site's language.

// The key of a judgment page, /jurisprudence/<key>: a Belgian ECLI, a Council of State advisory opinion or a key of the
// historical Cassation collections.
const CASE_REFERENCE = /^(?:ECLI:BE:[A-Z0-9]{2,12}:\d{4}:[A-Z0-9.:]{1,40}|RVSADV:\d{1,7}(?:\.\d{1,7})*:(?:NL|FR)|(?:ARRCASS|PAS):\d{4}:\d{8}\.\d{1,3})$/
// The row id of a parliamentary page, /parliamentary_work/<id>: one language version of one document.
const ROW_ID = /^[1-9]\d{0,9}$/
const NUMAC = /^\d{4}[0-9A-Z]\d{5}$/
const LANGUAGES = ['nl', 'fr', 'de']

function historicalLawPage(meta, search) {
  const data = meta?.dataset
  if (data?.contextType !== 'law') return false
  if (data.lawAsOf || data.lawHistorical === 'true') return true
  // A Turbo article step updates the address without replacing the page metadata.
  return [...new URLSearchParams(search).keys()].some(key =>
    key === 'as_of' || /^(?:art_version|art_compare)(?:\[|$)/.test(key))
}

// A standalone history identifies its article in the page metadata. On a
// dated whole-law page, the fragment identifies the selected article or region.
export function lawHistoryFrom(meta, hash = globalThis.location?.hash, doc = globalThis.document, search = globalThis.location?.search) {
  const { lawAsOf: asOf, lawArticle, lawLanguage: language } = meta?.dataset || {}
  if (!asOf) return historicalLawPage(meta, search) ? { historicalPage: true } : null
  let article = lawArticle
  if (!article && hash) {
    let id = hash.replace(/^#/, '')
    try { id = decodeURIComponent(id) } catch (_) { /* use the literal fragment */ }
    const scope = doc.getElementById(id)?.closest('article')
    article = scope?.dataset?.historyArticle || scope?.querySelector('[data-history-article]')?.dataset?.historyArticle
  }
  return { article: article || null, asOf, language: language || null }
}

export function pageContextFrom(meta, search = globalThis.location?.search) {
  const data = meta?.dataset
  if (!data) return null
  const { contextType: kind, contextReference: reference, contextLanguage: language } = data
  if (typeof reference !== 'string' || !LANGUAGES.includes(language)) return null
  if (kind === 'jurisprudence' && CASE_REFERENCE.test(reference)) return { kind, reference, language }
  if (kind === 'parliamentary' && ROW_ID.test(reference)) return { kind, reference, language }
  if (kind === 'law' && NUMAC.test(reference) && !historicalLawPage(meta, search)) return { kind: 'legislation', reference, language }
  return null
}

// The server resolves this public tuple again when the reader opens the full chat.
export function chatLaunchPath(context) {
  if (!context) return '/chatbot'
  const { kind, reference, language } = context
  const pattern = { parliamentary: ROW_ID, jurisprudence: CASE_REFERENCE, legislation: NUMAC }[kind]
  if (!(pattern instanceof RegExp) || typeof reference !== 'string' || !pattern.test(reference) ||
      !LANGUAGES.includes(language)) return '/chatbot'
  const query = new URLSearchParams({
    context_kind: context.kind, context_reference: context.reference, context_language: context.language
  })
  return `/chatbot?${query.toString()}`
}

// The sign-in link of a chat message: back to the full chat, with the record of the page the reader asks from, read at
// the moment the message is shown. Without a page context it stays the bare /login?redirect_to=/chatbot.
export function chatLoginPath(doc = globalThis.document) {
  const meta = doc?.querySelector?.('meta[name="chatbot-context"]')
  const launch = chatLaunchPath(pageContextFrom(meta))
  return launch === '/chatbot' ? '/login?redirect_to=/chatbot' : `/login?redirect_to=${encodeURIComponent(launch)}`
}
