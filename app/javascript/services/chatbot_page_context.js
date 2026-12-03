// The judgment or parliamentary document of the page the reader asks from (Sol 2026-11-30 04:01:06Z: launched from a
// judgment or a parliamentary record, the chat offered a prompt about "dit arrest" / "dit document", but the request
// carried only a law page's NUMAC). Read from the page's chatbot-context meta for the ask payload's page_context
// (buildAskPayload): the kind, the page's exact reference and the language of the text shown. Only the shapes the
// server accepts leave the browser (LegalChatbot::ViewedDocument); anything else sends nothing. A law page keeps its
// own field (law_numac).
// Pinned by test/javascript/chatbot_page_context_test.mjs.

// The key of a judgment page, /jurisprudence/<key>: a Belgian ECLI, a Council of State advisory opinion or a key of the
// historical Cassation collections.
const CASE_REFERENCE = /^(?:ECLI:BE:[A-Z0-9]{2,12}:\d{4}:[A-Z0-9.:]{1,40}|RVSADV:\d{1,7}(?:\.\d{1,7})*:(?:NL|FR)|(?:ARRCASS|PAS):\d{4}:\d{8}\.\d{1,3})$/
// The row id of a parliamentary page, /parliamentary_work/<id>: one language version of one document.
const ROW_ID = /^[1-9]\d{0,9}$/
const LANGUAGES = ['nl', 'fr', 'de']

// A standalone history identifies its article in the page metadata. On a
// dated whole-law page, the fragment identifies the selected article or region.
export function lawHistoryFrom(meta, hash = globalThis.location?.hash, doc = globalThis.document) {
  const { lawAsOf: asOf, lawArticle, lawLanguage: language } = meta?.dataset || {}
  if (!asOf) return null
  let article = lawArticle
  if (!article && hash) {
    let id = hash.replace(/^#/, '')
    try { id = decodeURIComponent(id) } catch (_) { /* use the literal fragment */ }
    const scope = doc.getElementById(id)?.closest('article')
    article = scope?.dataset?.historyArticle || scope?.querySelector('[data-history-article]')?.dataset?.historyArticle
  }
  return { article: article || null, asOf, language: language || null }
}

export function pageContextFrom(meta) {
  const data = meta?.dataset
  if (!data) return null
  const { contextType: kind, contextReference: reference, contextLanguage: language } = data
  if (typeof reference !== 'string' || !LANGUAGES.includes(language)) return null
  if (kind === 'jurisprudence' && CASE_REFERENCE.test(reference)) return { kind, reference, language }
  if (kind === 'parliamentary' && ROW_ID.test(reference)) return { kind, reference, language }
  return null
}

// 1.1.143 (Sol 2026-12-02 08:09:58Z and 09:40:12Z): the full chat opened from a parliamentary record keeps that record.
// Only the public tuple goes with it, the kind, the row id and the row's language; the server resolves the row again
// (ChatbotLaunch). Any other page, or no page context, opens a bare /chatbot.
export function chatLaunchPath(context) {
  if (!context || context.kind !== 'parliamentary') return '/chatbot'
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
